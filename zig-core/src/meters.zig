//! Everything the meters show, computed from the audio being heard.
//!
//! Loudness, levels and the waveform process every sample exactly once and in
//! order, however often the display asks. The spectrum, spectrogram and scope look
//! at a window centered on the sample being heard.

const std = @import("std");
const loudness_mod = @import("loudness.zig");
const Loudness = loudness_mod.Loudness;
const Scope = @import("scope.zig").Scope;
const Spectrogram = @import("spectrogram.zig").Spectrogram;
const Spectrum = @import("spectrum.zig").Spectrum;
const Stream = @import("stream.zig").Stream;

/// Bass, middle, treble, and all of them together.
pub const bands = 3;
const groups = bands + 1;
const low_split_hz = 250.0;
const high_split_hz = 5000.0;

pub const columns_per_second = 200;
/// Finished columns that are kept, about ten seconds.
pub const history = 2048;

/// A few milliseconds of audio, as one line of the scrolling waveform.
pub const Column = extern struct {
    lowest: f32 = 0,
    highest: f32 = 0,
    /// Loudness of each band, as root mean square.
    band: [bands]f32 = @splat(0),
};

pub const Levels = extern struct {
    /// LUFS. Minus infinity for silence.
    momentary: f32,
    short_term: f32,
    integrated: f32,
    max_momentary: f32,
    max_short_term: f32,
    /// LU.
    range: f32,
    /// dBTP since the track began, per channel.
    true_peak: [2]f32,
    /// dBFS, falling back at 20 dB per second.
    peak: [2]f32,
    /// dBFS over 300 ms.
    rms: [2]f32,
    /// -1 to 1 over 300 ms: bass, middle, treble, all.
    correlation: [groups]f32,
};

pub const Meters = struct {
    allocator: std.mem.Allocator,
    sample_rate: f64,
    column_len: usize,

    loudness: Loudness,
    spectrum: Spectrum,
    spectrogram: Spectrogram,
    scope: Scope,

    /// Next sample to process, and where the current track began.
    position: i64 = 0,
    program: i64 = 0,
    started: bool = false,

    crossover: Crossover,
    /// Recent samples split into bands, for the stereo display.
    split: *[2 * bands][split_len]f32,
    current: Sums = .{},
    sums: []Sums,
    columns: []Column,
    peak: [2]f32 = .{ 0, 0 },

    /// Columns that make up 300 ms.
    const window = 60;

    const Sums = struct {
        lowest: f32 = 0,
        highest: f32 = 0,
        left: [groups]f64 = @splat(0),
        right: [groups]f64 = @splat(0),
        product: [groups]f64 = @splat(0),
    };

    pub fn create(allocator: std.mem.Allocator, sample_rate: f64) !*Meters {
        const self = try allocator.create(Meters);
        errdefer allocator.destroy(self);
        const column_len: usize = @intFromFloat(@round(sample_rate / columns_per_second));
        var loudness = try Loudness.init(allocator, sample_rate);
        errdefer loudness.deinit();
        var spectrogram = try Spectrogram.init(allocator, sample_rate, column_len);
        errdefer spectrogram.deinit();
        var scope = try Scope.init(allocator, sample_rate);
        errdefer scope.deinit();
        const sums = try allocator.alloc(Sums, history);
        errdefer allocator.free(sums);
        const columns = try allocator.alloc(Column, history);
        errdefer allocator.free(columns);
        const split = try allocator.create([2 * bands][split_len]f32);
        split.* = @splat(@splat(0));
        @memset(sums, .{});
        @memset(columns, .{});
        self.* = .{
            .allocator = allocator,
            .sample_rate = sample_rate,
            .column_len = column_len,
            .loudness = loudness,
            .spectrum = .init(allocator, sample_rate),
            .spectrogram = spectrogram,
            .scope = scope,
            .crossover = .init(sample_rate),
            .split = split,
            .sums = sums,
            .columns = columns,
        };
        return self;
    }

    pub fn destroy(self: *Meters) void {
        const allocator = self.allocator;
        self.loudness.deinit();
        self.spectrum.deinit();
        self.spectrogram.deinit();
        self.scope.deinit();
        allocator.free(self.sums);
        allocator.free(self.columns);
        allocator.destroy(self.split);
        allocator.destroy(self);
    }

    /// Continues another meter's measurement of the same track, after the output
    /// moved to a device with a different sample rate.
    pub fn inherit(self: *Meters, other: *const Meters) void {
        self.loudness.inherit(&other.loudness);
    }

    /// Processes everything up to `position`. The track being heard began at
    /// `program`, where its measurements start.
    pub fn advance(self: *Meters, stream: *const Stream, position: i64, program: i64) void {
        const available: i64 = @intCast(stream.left.len / 2);
        if (!self.started or position - self.position > available or self.position - position > available) {
            // Start, or resume after not being called for a long time.
            self.position = @max(program, position - available);
            if (!self.started) self.program = program;
            self.started = true;
        }
        if (program != self.program) {
            // Past the crossfade a skip makes, so the old track leaves no trace.
            const begins = program + @as(i64, @intCast(stream.fade_len)) + loudness_mod.peak_delay;
            if (position >= begins) {
                self.process(stream, begins);
                self.loudness.resetProgram();
                self.program = program;
            }
        }
        self.process(stream, position);
    }

    fn process(self: *Meters, stream: *const Stream, end: i64) void {
        var left: [512]f32 = undefined;
        var right: [512]f32 = undefined;
        const column_len: i64 = @intCast(self.column_len);
        while (self.position < end) {
            const column = @divFloor(self.position, column_len);
            const count: usize = @intCast(@min(left.len, @min(end, (column + 1) * column_len) - self.position));
            const l = left[0..count];
            const r = right[0..count];
            stream.copy(self.position, l, r);
            self.loudness.push(l, r);
            self.separate(l, r);
            self.position += @intCast(count);
            if (@mod(self.position, column_len) == 0) self.finishColumn(column);
        }
    }

    fn separate(self: *Meters, left: []const f32, right: []const f32) void {
        const s = &self.current;
        for (left, right, 0..) |l, r, i| {
            const mid = 0.5 * (l + r);
            s.lowest = @min(s.lowest, mid);
            s.highest = @max(s.highest, mid);
            self.peak[0] = @max(self.peak[0], @abs(l));
            self.peak[1] = @max(self.peak[1], @abs(r));
            const parts = self.crossover.split(.{ l, r });
            const at: usize = @intCast(@mod(self.position + @as(i64, @intCast(i)), split_len));
            for (parts, 0..) |part, b| {
                self.split[2 * b][at] = @floatCast(part[0]);
                self.split[2 * b + 1][at] = @floatCast(part[1]);
                s.left[b] += part[0] * part[0];
                s.right[b] += part[1] * part[1];
                s.product[b] += part[0] * part[1];
            }
            s.left[bands] += @as(f64, l) * l;
            s.right[bands] += @as(f64, r) * r;
            s.product[bands] += @as(f64, l) * r;
        }
    }

    fn finishColumn(self: *Meters, index: i64) void {
        const slot: usize = @intCast(@mod(index, history));
        self.sums[slot] = self.current;
        const n: f64 = @floatFromInt(self.column_len);
        var column = Column{ .lowest = self.current.lowest, .highest = self.current.highest };
        for (&column.band, self.current.left[0..bands], self.current.right[0..bands]) |*b, l, r| {
            b.* = @floatCast(@sqrt(0.5 * (l + r) / n));
        }
        self.columns[slot] = column;
        self.current = .{};
    }

    /// Newest finished column of the waveform.
    pub fn newestColumn(self: *const Meters) i64 {
        return @divFloor(self.position, @as(i64, @intCast(self.column_len))) - 1;
    }

    /// `elapsed` is the time since the last call and drives how peaks fall.
    pub fn levels(self: *Meters, elapsed: f32) Levels {
        var total = Sums{};
        const newest = self.newestColumn();
        for (0..window) |back| {
            const s = &self.sums[@intCast(@mod(newest - @as(i64, @intCast(back)), history))];
            for (0..groups) |g| {
                total.left[g] += s.left[g];
                total.right[g] += s.right[g];
                total.product[g] += s.product[g];
            }
        }
        const samples: f64 = @floatFromInt(window * self.column_len);
        const m = &self.loudness;
        var out = Levels{
            .momentary = @floatCast(m.momentary()),
            .short_term = @floatCast(m.shortTerm()),
            .integrated = @floatCast(m.integrated()),
            .max_momentary = @floatCast(m.max_momentary),
            .max_short_term = @floatCast(m.max_short_term),
            .range = @floatCast(m.range()),
            .true_peak = .{ decibels(m.peaks.max[0]), decibels(m.peaks.max[1]) },
            .peak = .{ decibels(self.peak[0]), decibels(self.peak[1]) },
            // A full-scale sine reads -3 dB, as in AES17's plain RMS.
            .rms = .{
                @floatCast(10 * std.math.log10(total.left[bands] / samples)),
                @floatCast(10 * std.math.log10(total.right[bands] / samples)),
            },
            .correlation = undefined,
        };
        for (&out.correlation, total.left, total.right, total.product) |*c, l, r, p| {
            // Mono in one channel only has no meaningful phase, nor has silence.
            c.* = if (l > 1e-9 and r > 1e-9) @floatCast(p / @sqrt(l * r)) else 0;
        }
        const fall = std.math.pow(f32, 10, -elapsed);
        for (&self.peak) |*p| p.* *= fall;
        return out;
    }

    /// The latest samples of each band as (left, right) pairs, oldest first.
    pub fn stereo(self: *const Meters, out: [][2 * bands]f32) void {
        const count: i64 = @intCast(out.len);
        for (out, 0..) |*o, i| {
            const at: usize = @intCast(@mod(self.position - count + @as(i64, @intCast(i)), split_len));
            for (o, self.split) |*v, *s| v.* = s[at];
        }
    }

    const split_len = 16384;
};

fn decibels(x: f32) f32 {
    return 20 * std.math.log10(x);
}

/// Splits stereo into three bands with 24 dB per octave slopes.
pub const Crossover = struct {
    const V = @Vector(2, f64);

    low: [2]Section,
    above_low: [2]Section,
    middle: [2]Section,
    high: [2]Section,

    pub fn init(sample_rate: f64) Crossover {
        return .{
            .low = @splat(.butterworth(low_split_hz / sample_rate, false)),
            .above_low = @splat(.butterworth(low_split_hz / sample_rate, true)),
            .middle = @splat(.butterworth(high_split_hz / sample_rate, false)),
            .high = @splat(.butterworth(high_split_hz / sample_rate, true)),
        };
    }

    pub fn split(self: *Crossover, x: V) [bands]V {
        const rest = self.above_low[1].step(self.above_low[0].step(x));
        return .{
            self.low[1].step(self.low[0].step(x)),
            self.middle[1].step(self.middle[0].step(rest)),
            self.high[1].step(self.high[0].step(rest)),
        };
    }

    const Section = struct {
        b0: V,
        b1: V,
        a1: V,
        a2: V,
        s1: V = @splat(0),
        s2: V = @splat(0),

        /// Second order; `frequency` is a fraction of the sample rate.
        fn butterworth(frequency: f64, high_pass: bool) Section {
            const k = @tan(std.math.pi * frequency);
            const a0 = 1 + std.math.sqrt2 * k + k * k;
            const b0 = if (high_pass) 1 / a0 else k * k / a0;
            return .{
                .b0 = @splat(b0),
                .b1 = @splat(if (high_pass) -2 * b0 else 2 * b0),
                .a1 = @splat(2 * (k * k - 1) / a0),
                .a2 = @splat((1 - std.math.sqrt2 * k + k * k) / a0),
            };
        }

        inline fn step(self: *Section, x: V) V {
            const y = self.b0 * x + self.s1;
            self.s1 = self.b1 * x - self.a1 * y + self.s2;
            self.s2 = self.b0 * x - self.a2 * y;
            return y;
        }
    };
};

const testing = std.testing;

fn fill(stream: *Stream, from: usize, hz: f64, left: f64, right: f64) void {
    for (stream.left[from..], stream.right[from..], from..) |*l, *r, i| {
        const x = @sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / stream.sample_rate);
        l.* = @floatCast(left * x);
        r.* = @floatCast(right * x);
    }
    stream.written.store(@intCast(stream.left.len), .monotonic);
}

test "readings do not depend on how often the display asks" {
    const stream = try Stream.create(testing.allocator, 48000);
    defer stream.destroy();
    var random = std.Random.DefaultPrng.init(9);
    for (stream.left, stream.right) |*l, *r| {
        l.* = random.random().floatNorm(f32) * 0.1;
        r.* = l.* + random.random().floatNorm(f32) * 0.05;
    }
    stream.written.store(@intCast(stream.left.len), .monotonic);
    const often = try Meters.create(testing.allocator, 48000);
    defer often.destroy();
    const seldom = try Meters.create(testing.allocator, 48000);
    defer seldom.destroy();
    var at: i64 = 0;
    while (at < 120000) : (at += 97) often.advance(stream, at, 0);
    at = 0;
    while (at < 120000) : (at += 9700) seldom.advance(stream, at, 0);
    often.advance(stream, 120000, 0);
    seldom.advance(stream, 120000, 0);
    const a = often.levels(0);
    const b = seldom.levels(0);
    try testing.expectApproxEqAbs(a.integrated, b.integrated, 1e-4);
    try testing.expectEqual(a.true_peak, b.true_peak);
    try testing.expectEqual(a.rms, b.rms);
    try testing.expectEqual(a.correlation, b.correlation);
    try testing.expectEqualSlices(f32, &often.columns[400].band, &seldom.columns[400].band);
}

test "levels and correlation" {
    const stream = try Stream.create(testing.allocator, 48000);
    defer stream.destroy();
    const cases = [_]struct { hz: f64, right: f64, group: usize, correlation: f32 }{
        .{ .hz = 60, .right = 0.5, .group = 0, .correlation = 1 },
        .{ .hz = 1000, .right = -0.5, .group = 1, .correlation = -1 },
        .{ .hz = 12000, .right = 0.5, .group = 2, .correlation = 1 },
    };
    for (cases) |case| {
        fill(stream, 0, case.hz, 0.5, case.right);
        const m = try Meters.create(testing.allocator, 48000);
        defer m.destroy();
        m.advance(stream, 60000, 0);
        const l = m.levels(0);
        try testing.expectApproxEqAbs(@as(f32, -6.02), l.peak[0], 0.1);
        try testing.expectApproxEqAbs(@as(f32, -9.03), l.rms[1], 0.05);
        try testing.expectApproxEqAbs(case.correlation, l.correlation[case.group], 0.001);
        try testing.expectApproxEqAbs(case.correlation, l.correlation[bands], 0.001);
        // Its own band carries it. A column is shorter than a bass cycle, so
        // average over 50 ms, which is whole cycles of every test tone.
        var energy: [bands]f64 = @splat(0);
        for (0..10) |back| {
            const c = m.columns[@intCast(m.newestColumn() - @as(i64, @intCast(back)))];
            for (&energy, c.band) |*e, b| e.* += @as(f64, b) * b / 10;
        }
        try testing.expectApproxEqAbs(@as(f64, 0.125), energy[case.group], 0.006);
        try testing.expect(energy[(case.group + 1) % bands] < 0.0025);
    }
}

test "a new track is measured on its own" {
    const stream = try Stream.create(testing.allocator, 48000);
    defer stream.destroy();
    fill(stream, 0, 1000, 0.5, 0.5);
    fill(stream, 48000, 1000, 0.05, 0.05);
    const m = try Meters.create(testing.allocator, 48000);
    defer m.destroy();
    m.advance(stream, 47000, 0);
    try testing.expectApproxEqAbs(@as(f32, -6.0), m.levels(0).integrated, 0.1);
    m.advance(stream, 96000, 48000);
    try testing.expectApproxEqAbs(@as(f32, -26.0), m.levels(0).integrated, 0.1);
    try testing.expectApproxEqAbs(@as(f32, -26.0), m.levels(0).true_peak[0], 0.1);
}
