//! Spectrum at one moment, in dBFS: a full-scale sine reads 0 dB at any frequency.

const std = @import("std");
const Fft = @import("fft.zig").Fft;
const Stream = @import("stream.zig").Stream;

pub const low_hz = 20.0;
pub const high_hz = 20000.0;

/// Reported for silence.
pub const floor_db = -140.0;

pub const Options = extern struct {
    /// Window length in samples at 44.1 and 48 kHz: 1024 to 16384.
    window: i32 = 8192,
    /// dB per octave added above 1 kHz and removed below, so music looks level.
    tilt: f32 = 4.5,
    /// How fast the curve falls, in dB per second. Rises are immediate.
    fall: f32 = 45,
};

pub const Tone = extern struct { hz: f32 = 0, db: f32 = floor_db };

pub const Spectrum = struct {
    allocator: std.mem.Allocator,
    sample_rate: f64,
    fft: ?Fft = null,
    window: []f32 = &.{},
    samples: [2][]f32 = .{ &.{}, &.{} },
    padded: []f32 = &.{},
    re: []f32 = &.{},
    im: []f32 = &.{},
    /// Level of each bin in dB, untilted.
    level: []f32 = &.{},
    /// Curves at display resolution.
    curve: std.ArrayList(f32) = .empty,
    held: std.ArrayList(f32) = .empty,
    /// The highest point of the tilted spectrum. Its level is untilted.
    loudest: Tone = .{},

    pub fn init(allocator: std.mem.Allocator, sample_rate: f64) Spectrum {
        return .{ .allocator = allocator, .sample_rate = sample_rate };
    }

    pub fn deinit(self: *Spectrum) void {
        self.release();
        self.curve.deinit(self.allocator);
        self.held.deinit(self.allocator);
    }

    fn release(self: *Spectrum) void {
        if (self.fft) |*fft| fft.deinit();
        self.fft = null;
        const a = self.allocator;
        for ([_][]f32{ self.window, self.samples[0], self.samples[1], self.padded, self.re, self.im, self.level }) |s| a.free(s);
        self.window = &.{};
        self.samples = .{ &.{}, &.{} };
        self.padded = &.{};
        self.re = &.{};
        self.im = &.{};
        self.level = &.{};
    }

    fn resize(self: *Spectrum, window_len: usize) !void {
        if (self.window.len == window_len) return;
        self.release();
        errdefer self.release();
        const a = self.allocator;
        self.window = try a.alloc(f32, window_len);
        var sum: f64 = 0;
        for (self.window, 0..) |*w, i| {
            const x = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(window_len));
            const value = 0.5 - 0.5 * @cos(x);
            w.* = @floatCast(value);
            sum += value;
        }
        // Scaled so a sine's bin holds its amplitude.
        for (self.window) |*w| w.* = @floatCast(w.* * 2 / sum);
        for (&self.samples) |*s| s.* = try a.alloc(f32, window_len);
        // Twice the window, so a tone between two bins still reads correctly.
        self.fft = try Fft.init(a, 2 * window_len);
        self.padded = try a.alloc(f32, 2 * window_len);
        self.re = try a.alloc(f32, window_len + 1);
        self.im = try a.alloc(f32, window_len + 1);
        self.level = try a.alloc(f32, window_len + 1);
    }

    /// Computes the curve at `width` points spaced evenly in pitch. `elapsed` is
    /// the time since the last call, or null to forget the past.
    pub fn update(self: *Spectrum, stream: *const Stream, position: i64, options: Options, width: usize, elapsed: ?f32) !void {
        const scale: usize = if (self.sample_rate > 64000) 2 else 1;
        const requested: usize = @intCast(std.math.clamp(options.window, 1024, 16384));
        try self.resize(scale * std.math.floorPowerOfTwo(usize, requested));
        const fresh = self.curve.items.len != width or elapsed == null;
        try self.curve.resize(self.allocator, width);
        try self.held.resize(self.allocator, width);
        if (fresh) {
            @memset(self.curve.items, floor_db);
            @memset(self.held.items, floor_db);
        }
        self.analyze(stream, position);

        const dt = elapsed orelse 0;
        const per_hz = @as(f64, @floatFromInt(2 * self.window.len)) / self.sample_rate;
        const octaves = @log2(@as(f64, high_hz) / low_hz);
        const step = octaves / @as(f64, @floatFromInt(@max(1, width - 1)));
        for (self.curve.items, self.held.items, 0..) |*y, *top, i| {
            const octave = @as(f64, @floatFromInt(i)) * step;
            const from = low_hz * @exp2(octave - step / 2) * per_hz;
            const to = low_hz * @exp2(octave + step / 2) * per_hz;
            const tilt = options.tilt * @as(f32, @floatCast(octave - @log2(1000.0 / @as(f64, low_hz))));
            const value = @max(floor_db, self.highest(from, to) + tilt);
            y.* = @max(value, y.* - options.fall * dt);
            top.* = @max(y.*, top.* - 6 * dt);
        }
        self.findLoudest(options.tilt);
    }

    fn analyze(self: *Spectrum, stream: *const Stream, position: i64) void {
        @setFloatMode(.optimized);
        stream.copy(position - @as(i64, @intCast(self.window.len / 2)), self.samples[0], self.samples[1]);
        @memset(self.level, 0);
        for (self.samples) |samples| {
            for (self.padded[0..samples.len], samples, self.window) |*p, x, w| p.* = x * w;
            @memset(self.padded[samples.len..], 0);
            self.fft.?.forward(self.padded, self.re, self.im);
            // Averaged power of both channels, which nothing can cancel.
            for (self.level, self.re, self.im) |*l, re, im| l.* += 0.5 * (re * re + im * im);
        }
        for (self.level) |*l| l.* = 10 * std.math.log10(l.* + 1e-14);
    }

    /// Highest level between two fractional bins.
    fn highest(self: *const Spectrum, from: f64, to: f64) f32 {
        const last: f64 = @floatFromInt(self.level.len - 1);
        if (from >= last) return floor_db;
        var top = @max(self.at(from), self.at(@min(to, last)));
        // One bin further on each side, whose peak may lie within the range.
        var k: usize = @intFromFloat(from);
        const end: usize = @intFromFloat(@ceil(@min(to, last)));
        while (k <= end) : (k += 1) {
            const bin: f64 = @floatFromInt(k);
            if (bin >= from and bin <= to) top = @max(top, self.level[k]);
            if (self.vertex(k)) |peak| {
                if (peak.bin >= from and peak.bin <= to) top = @max(top, peak.db);
            }
        }
        return top;
    }

    /// Smooth curve through the bins. In dB a window's main lobe is nearly a
    /// parabola, which this follows closely.
    fn at(self: *const Spectrum, bin: f64) f32 {
        const max = self.level.len - 1;
        const k: usize = @intFromFloat(@min(bin, @as(f64, @floatFromInt(max - 1))));
        const t: f32 = @floatCast(bin - @as(f64, @floatFromInt(k)));
        const a = self.level[k -| 1];
        const b = self.level[k];
        const c = self.level[k + 1];
        const d = self.level[@min(k + 2, max)];
        const curved = b + 0.5 * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)));
        // Between nulls the levels jump, and a cubic would overshoot.
        return std.math.clamp(curved, @min(b, c), @max(b, c) + 0.4);
    }

    /// Top of the parabola through a local maximum.
    fn vertex(self: *const Spectrum, k: usize) ?struct { bin: f64, db: f32 } {
        if (k == 0 or k + 1 >= self.level.len) return null;
        const a = self.level[k - 1];
        const b = self.level[k];
        const c = self.level[k + 1];
        if (b < a or b < c or a + c >= 2 * b) return null;
        const t = 0.5 * (a - c) / (a - 2 * b + c);
        return .{ .bin = @as(f64, @floatFromInt(k)) + t, .db = b - 0.25 * (a - c) * t };
    }

    fn findLoudest(self: *Spectrum, tilt: f32) void {
        const per_bin = self.sample_rate / @as(f64, @floatFromInt(2 * self.window.len));
        const first: usize = @intFromFloat(@ceil(low_hz / per_bin));
        const last = @min(self.level.len - 2, @as(usize, @intFromFloat(high_hz / per_bin)));
        var best: f32 = -1000;
        self.loudest = .{};
        for (first..last) |k| {
            if (self.level[k] < -100) continue;
            const p = self.vertex(k) orelse continue;
            const hz: f32 = @floatCast(p.bin * per_bin);
            const height = p.db + tilt * @log2(hz / 1000);
            if (height > best) {
                best = height;
                self.loudest = .{ .hz = hz, .db = p.db };
            }
        }
    }
};

const testing = std.testing;

fn sineStream(rate: f64, hz: f64, amplitude: f64, right: f32) !*Stream {
    const stream = try Stream.create(testing.allocator, rate);
    // The tests look around sample 60000, at most a 32768 sample window.
    for (stream.left[40000..80000], stream.right[40000..80000], 40000..) |*l, *r, i| {
        l.* = @floatCast(amplitude * @sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / rate));
        r.* = right * l.*;
    }
    stream.written.store(@intCast(stream.left.len), .monotonic);
    return stream;
}

test "a sine reads its true level and frequency anywhere" {
    var spectrum = Spectrum.init(testing.allocator, 48000);
    defer spectrum.deinit();
    var wide = Spectrum.init(testing.allocator, 96000);
    defer wide.deinit();
    for ([_]*Spectrum{ &spectrum, &wide }) |s| {
        for ([_]i32{ 2048, 8192, 16384 }) |window| {
            var hz: f64 = 90;
            while (hz < 19000) : (hz *= 1.0937) {
                const stream = try sineStream(s.sample_rate, hz, 0.25, 1);
                defer stream.destroy();
                try s.update(stream, 60000, .{ .window = window, .tilt = 0 }, 900, null);
                const top = std.mem.max(f32, s.curve.items);
                try testing.expectApproxEqAbs(@as(f32, -12.0412), top, 0.1);
                try testing.expectApproxEqAbs(@as(f32, -12.0412), s.loudest.db, 0.1);
                // Within 3 cents, or a hundredth of a hertz per sample of window.
                const tolerance = @max(hz * 0.0017, 80.0 / @as(f64, @floatFromInt(window)) * 1.5);
                try testing.expectApproxEqAbs(hz, @as(f64, s.loudest.hz), tolerance);
            }
        }
    }
}

test "opposite channels do not cancel and tilt pivots at 1 kHz" {
    var s = Spectrum.init(testing.allocator, 48000);
    defer s.deinit();
    const stream = try sineStream(48000, 4000, 0.5, -1);
    defer stream.destroy();
    try s.update(stream, 60000, .{ .tilt = 4.5 }, 1200, null);
    try testing.expectApproxEqAbs(@as(f32, -6.02 + 9), std.mem.max(f32, s.curve.items), 0.1);
    try testing.expectApproxEqAbs(@as(f32, -6.02), s.loudest.db, 0.1);
}

test "the curve falls at the chosen speed" {
    var s = Spectrum.init(testing.allocator, 48000);
    defer s.deinit();
    const stream = try sineStream(48000, 1000, 1, 1);
    defer stream.destroy();
    try s.update(stream, 60000, .{ .tilt = 0, .fall = 40 }, 500, null);
    @memset(stream.left, 0);
    @memset(stream.right, 0);
    for (0..30) |_| try s.update(stream, 60000, .{ .tilt = 0, .fall = 40 }, 500, 1.0 / 60.0);
    try testing.expectApproxEqAbs(@as(f32, -20), std.mem.max(f32, s.curve.items), 0.1);
}
