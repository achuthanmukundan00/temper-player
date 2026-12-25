//! Loudness and true peak per ITU-R BS.1770, with the momentary, short-term,
//! integrated and range measures of EBU Tech 3341 and 3342.

const std = @import("std");
const kaiser = @import("fft.zig").kaiser;

/// Reported for silence.
pub const floor_lufs = -std.math.inf(f64);

/// Energy is summed in 1 ms segments, and windows are sums of segments.
const segments_per_second = 1000;
const momentary_segments = 400;
const short_term_segments = 3000;
/// Gating blocks start every 100 ms.
const hop_segments = 100;

const absolute_gate = -70.0;

pub const peak_delay = 32;

pub const Loudness = struct {
    allocator: std.mem.Allocator,
    sample_rate: f64,
    weighting: KWeighting,
    peaks: TruePeak,

    segments: []f64,
    /// Segments finished since the last reset.
    count: u64 = 0,
    energy: f64 = 0,
    position: u64 = 0,
    segment_end: u64 = 0,

    momentary_sum: f64 = 0,
    short_term_sum: f64 = 0,
    /// First segment that belongs to the current program.
    program_start: u64 = 0,

    max_momentary: f64 = floor_lufs,
    max_short_term: f64 = floor_lufs,
    blocks: *Histogram,
    levels: *Histogram,

    pub fn init(allocator: std.mem.Allocator, sample_rate: f64) !Loudness {
        const segments = try allocator.alloc(f64, short_term_segments);
        errdefer allocator.free(segments);
        const blocks = try allocator.create(Histogram);
        errdefer allocator.destroy(blocks);
        var self = Loudness{
            .allocator = allocator,
            .sample_rate = sample_rate,
            .weighting = KWeighting.init(sample_rate),
            .peaks = TruePeak.init(sample_rate),
            .segments = segments,
            .blocks = blocks,
            .levels = try allocator.create(Histogram),
        };
        self.reset();
        return self;
    }

    pub fn deinit(self: *Loudness) void {
        self.allocator.free(self.segments);
        self.allocator.destroy(self.blocks);
        self.allocator.destroy(self.levels);
        self.* = undefined;
    }

    /// Forgets everything, as if silence had come before.
    pub fn reset(self: *Loudness) void {
        self.weighting.reset();
        self.peaks.reset();
        @memset(self.segments, 0);
        self.count = 0;
        self.energy = 0;
        self.position = 0;
        self.segment_end = self.boundary(1);
        self.momentary_sum = 0;
        self.short_term_sum = 0;
        self.resetProgram();
    }

    /// Restarts integrated loudness, range and maxima, for a new track. The
    /// momentary and short-term windows keep sliding. True peak looks back
    /// `peak_delay` samples, so call this that long after the track begins.
    pub fn resetProgram(self: *Loudness) void {
        self.program_start = self.count;
        self.max_momentary = floor_lufs;
        self.max_short_term = floor_lufs;
        self.peaks.max = .{ 0, 0 };
        self.blocks.* = .{};
        self.levels.* = .{};
    }

    /// Continues another meter's measurement of the same program.
    pub fn inherit(self: *Loudness, other: *const Loudness) void {
        self.max_momentary = other.max_momentary;
        self.max_short_term = other.max_short_term;
        self.peaks.max = other.peaks.max;
        self.blocks.* = other.blocks.*;
        self.levels.* = other.levels.*;
    }

    pub fn push(self: *Loudness, left: []const f32, right: []const f32) void {
        self.peaks.push(left, right);
        var at: usize = 0;
        while (at < left.len) {
            const count: usize = @intCast(@min(left.len - at, self.segment_end - self.position));
            self.energy += self.weighting.energy(left[at..][0..count], right[at..][0..count]);
            self.position += count;
            at += count;
            if (self.position == self.segment_end) self.finishSegment();
        }
    }

    /// The last 400 ms.
    pub fn momentary(self: *const Loudness) f64 {
        return self.windowLoudness(self.momentary_sum, momentary_segments);
    }

    /// The last 3 seconds.
    pub fn shortTerm(self: *const Loudness) f64 {
        return self.windowLoudness(self.short_term_sum, short_term_segments);
    }

    /// The whole program, gated.
    pub fn integrated(self: *const Loudness) f64 {
        const ungated = self.blocks.mean(absolute_gate) orelse return floor_lufs;
        return self.blocks.mean(ungated - 10) orelse floor_lufs;
    }

    /// Loudness range in LU.
    pub fn range(self: *const Loudness) f64 {
        const ungated = self.levels.mean(absolute_gate) orelse return 0;
        return self.levels.spread(ungated - 20, 0.10, 0.95);
    }

    fn finishSegment(self: *Loudness) void {
        const n = self.segments.len;
        const slot: usize = @intCast(self.count % n);
        self.momentary_sum += self.energy - self.segments[(slot + n - momentary_segments) % n];
        self.short_term_sum += self.energy - self.segments[slot];
        self.segments[slot] = self.energy;
        self.energy = 0;
        self.count += 1;
        self.segment_end = self.boundary(self.count + 1);
        if (slot == n - 1) {
            // Sum afresh so rounding errors never build up.
            self.short_term_sum = 0;
            for (self.segments) |e| self.short_term_sum += e;
            self.momentary_sum = 0;
            for (self.segments[n - momentary_segments ..]) |e| self.momentary_sum += e;
        }

        const elapsed = self.count - self.program_start;
        const on_hop = elapsed % hop_segments == 0;
        if (elapsed >= momentary_segments) {
            const value = self.momentary();
            self.max_momentary = @max(self.max_momentary, value);
            if (on_hop) self.blocks.add(value);
        }
        if (elapsed >= short_term_segments) {
            const value = self.shortTerm();
            self.max_short_term = @max(self.max_short_term, value);
            if (on_hop) self.levels.add(value);
        }
    }

    /// Sample at which segment `n` begins.
    fn boundary(self: *const Loudness, n: u64) u64 {
        return @intFromFloat(@as(f64, @floatFromInt(n)) * self.sample_rate / segments_per_second);
    }

    fn windowLoudness(self: *const Loudness, sum: f64, segments: u64) f64 {
        const samples = @as(f64, @floatFromInt(segments)) * self.sample_rate / segments_per_second;
        return toLufs(sum / samples);
    }
};

fn toLufs(energy: f64) f64 {
    return if (energy > 1e-15) -0.691 + 10 * std.math.log10(energy) else floor_lufs;
}

fn toEnergy(lufs: f64) f64 {
    return std.math.pow(f64, 10, (lufs + 0.691) / 10);
}

/// Loudness values in steps of 0.01 LU, which bounds memory for any duration.
const Histogram = struct {
    const lowest = absolute_gate;
    const steps_per_lu = 100;
    const size = 100 * steps_per_lu;

    counts: [size]u32 = @splat(0),
    energies: [size]f64 = @splat(0),

    fn add(self: *Histogram, lufs: f64) void {
        if (!(lufs >= lowest)) return;
        const i = @min(size - 1, @as(usize, @intFromFloat((lufs - lowest) * steps_per_lu)));
        self.counts[i] += 1;
        self.energies[i] += toEnergy(lufs);
    }

    fn first(gate: f64) usize {
        return @intFromFloat(std.math.clamp(@round((gate - lowest) * steps_per_lu), 0, size));
    }

    /// Mean loudness of everything at or above `gate`.
    fn mean(self: *const Histogram, gate: f64) ?f64 {
        var count: u64 = 0;
        var energy: f64 = 0;
        for (self.counts[first(gate)..], self.energies[first(gate)..]) |c, e| {
            count += c;
            energy += e;
        }
        return if (count == 0) null else toLufs(energy / @as(f64, @floatFromInt(count)));
    }

    /// Distance between two percentiles of everything at or above `gate`.
    fn spread(self: *const Histogram, gate: f64, low: f64, high: f64) f64 {
        const from = first(gate);
        var count: u64 = 0;
        for (self.counts[from..]) |c| count += c;
        if (count == 0) return 0;
        return self.percentile(from, count, high) - self.percentile(from, count, low);
    }

    fn percentile(self: *const Histogram, from: usize, count: u64, fraction: f64) f64 {
        const rank: u64 = @intFromFloat(@round(@as(f64, @floatFromInt(count - 1)) * fraction));
        var seen: u64 = 0;
        for (self.counts[from..], from..) |c, i| {
            seen += c;
            if (seen > rank) return lowest + @as(f64, @floatFromInt(i)) / steps_per_lu;
        }
        unreachable;
    }
};

/// The two filters of BS.1770, derived for any sample rate from the analog
/// prototypes behind the published 48 kHz coefficients.
const KWeighting = struct {
    const V = @Vector(2, f64);

    shelf: Biquad,
    high_pass: Biquad,
    state: [4]V = @splat(@splat(0)),

    const Biquad = struct {
        b0: f64,
        b1: f64,
        b2: f64,
        a1: f64,
        a2: f64,
    };

    fn init(sample_rate: f64) KWeighting {
        return .{ .shelf = shelving(sample_rate), .high_pass = highPass(sample_rate) };
    }

    fn reset(self: *KWeighting) void {
        self.state = @splat(@splat(0));
    }

    fn shelving(sample_rate: f64) Biquad {
        const q = 0.7071752369554196;
        const k = @tan(std.math.pi * 1681.974450955533 / sample_rate);
        const vh = std.math.pow(f64, 10, 3.999843853973347 / 20.0);
        const vb = std.math.pow(f64, vh, 0.4996667741545416);
        const a0 = 1 + k / q + k * k;
        return .{
            .b0 = (vh + vb * k / q + k * k) / a0,
            .b1 = 2 * (k * k - vh) / a0,
            .b2 = (vh - vb * k / q + k * k) / a0,
            .a1 = 2 * (k * k - 1) / a0,
            .a2 = (1 - k / q + k * k) / a0,
        };
    }

    fn highPass(sample_rate: f64) Biquad {
        const q = 0.5003270373238773;
        const k = @tan(std.math.pi * 38.13547087602444 / sample_rate);
        const a0 = 1 + k / q + k * k;
        return .{ .b0 = 1, .b1 = -2, .b2 = 1, .a1 = 2 * (k * k - 1) / a0, .a2 = (1 - k / q + k * k) / a0 };
    }

    /// Filters both channels and returns their summed energy.
    fn energy(self: *KWeighting, left: []const f32, right: []const f32) f64 {
        var s = self.state;
        var sum: V = @splat(0);
        for (left, right) |l, r| {
            const x = step(self.shelf, s[0..2], .{ l, r });
            const y = step(self.high_pass, s[2..4], x);
            sum += y * y;
        }
        self.state = s;
        return @reduce(.Add, sum);
    }

    inline fn step(f: Biquad, s: *[2]V, x: V) V {
        const y = @as(V, @splat(f.b0)) * x + s[0];
        s[0] = @as(V, @splat(f.b1)) * x - @as(V, @splat(f.a1)) * y + s[1];
        s[1] = @as(V, @splat(f.b2)) * x - @as(V, @splat(f.a2)) * y;
        return y;
    }
};

/// Peak of the waveform between samples, found by oversampling.
const TruePeak = struct {
    const taps = peak_delay;
    const chunk = 256;
    const lanes = 8;
    const V = @Vector(lanes, f32);

    /// Filters for the positions between two samples.
    kernel: [7][taps]f32,
    between: usize,
    /// The last `taps - 1` samples, followed by room for new ones.
    history: [2][taps - 1 + chunk]f32,

    /// Since the program began, per channel.
    max: [2]f32 = .{ 0, 0 },

    fn init(sample_rate: f64) TruePeak {
        // A tone at 0.45 times the sample rate reads at most 0.14 dB low at 8x.
        const factor: usize = if (sample_rate < 88200) 8 else 4;
        var self = TruePeak{ .kernel = undefined, .between = factor - 1, .history = undefined };
        for (self.kernel[0..self.between], 1..) |*row, i| {
            const offset = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(factor));
            var sum: f64 = 0;
            var exact: [taps]f64 = undefined;
            for (&exact, 0..) |*h, k| {
                const x = @as(f64, @floatFromInt(k)) - (taps / 2 - 1) - offset;
                h.* = @sin(std.math.pi * x) / (std.math.pi * x) * kaiser(x / (taps / 2.0), 6.0);
                sum += h.*;
            }
            for (row, exact) |*h, e| h.* = @floatCast(e / sum);
        }
        self.reset();
        return self;
    }

    fn reset(self: *TruePeak) void {
        self.history = @splat(@splat(0));
        self.max = .{ 0, 0 };
    }

    fn push(self: *TruePeak, left: []const f32, right: []const f32) void {
        for ([_][]const f32{ left, right }, 0..) |channel, c| {
            var rest = channel;
            var peak: f32 = 0;
            while (rest.len > 0) {
                const count = @min(rest.len, chunk);
                peak = @max(peak, self.scan(&self.history[c], rest[0..count]));
                rest = rest[count..];
            }
            self.max[c] = @max(self.max[c], peak);
        }
    }

    fn scan(self: *const TruePeak, history: *[taps - 1 + chunk]f32, new: []const f32) f32 {
        @setFloatMode(.optimized);
        @memcpy(history[taps - 1 ..][0..new.len], new);
        // Rounded up to whole vectors. The surplus repeats older samples' slots,
        // which hold real audio only if they are cleared first.
        const rounded = std.mem.alignForward(usize, new.len, lanes);
        @memset(history[taps - 1 + new.len .. taps - 1 + rounded], 0);
        var top: V = @splat(0);
        var i: usize = 0;
        while (i < rounded) : (i += lanes) {
            top = @max(top, @abs(@as(V, history[taps - 1 + i ..][0..lanes].*)));
            for (self.kernel[0..self.between]) |*row| {
                var sum: V = @splat(0);
                for (row, 0..) |h, k| {
                    const x: V = history[i + k ..][0..lanes].*;
                    sum += x * @as(V, @splat(h));
                }
                top = @max(top, @abs(sum));
            }
        }
        std.mem.copyForwards(f32, history[0 .. taps - 1], history[new.len..][0 .. taps - 1]);
        return @reduce(.Max, top);
    }
};

const testing = std.testing;

/// A meter fed with the test signals of the EBU documents.
const Bench = struct {
    meter: Loudness,
    rate: f64,
    at: u64 = 0,

    fn init(rate: f64) !Bench {
        return .{ .meter = try Loudness.init(testing.allocator, rate), .rate = rate };
    }

    fn deinit(self: *Bench) void {
        self.meter.deinit();
    }

    /// 1 kHz in both channels at a peak level in dBFS.
    fn tone(self: *Bench, seconds: f64, dbfs: f64) void {
        const amplitude = std.math.pow(f64, 10, dbfs / 20);
        var left: usize = @intFromFloat(@round(seconds * self.rate));
        var chunk: [441]f32 = undefined;
        while (left > 0) {
            const count = @min(left, chunk.len);
            for (chunk[0..count]) |*x| {
                x.* = @floatCast(amplitude * @sin(2 * std.math.pi * 1000 * @as(f64, @floatFromInt(self.at)) / self.rate));
                self.at += 1;
            }
            self.meter.push(chunk[0..count], chunk[0..count]);
            left -= count;
        }
    }

    fn silence(self: *Bench, seconds: f64) void {
        self.tone(seconds, -std.math.inf(f64));
    }
};

const rates = [_]f64{ 44100, 48000, 96000, 22050 };

test "weighting matches the coefficients published for 48 kHz" {
    const s = KWeighting.shelving(48000);
    try testing.expectApproxEqAbs(1.53512485958697, s.b0, 1e-9);
    try testing.expectApproxEqAbs(-2.69169618940638, s.b1, 1e-9);
    try testing.expectApproxEqAbs(1.19839281085285, s.b2, 1e-9);
    try testing.expectApproxEqAbs(-1.69065929318241, s.a1, 1e-9);
    try testing.expectApproxEqAbs(0.73248077421585, s.a2, 1e-9);
    const h = KWeighting.highPass(48000);
    try testing.expectApproxEqAbs(-1.99004745483398, h.a1, 1e-9);
    try testing.expectApproxEqAbs(0.99007225036621, h.a2, 1e-9);
}

test "EBU Tech 3341 cases 1 to 5: steady and gated tones" {
    const Tone = struct { f64, f64 };
    const cases = [_]struct { tones: []const Tone, integrated: f64 }{
        .{ .tones = &.{.{ 20, -23 }}, .integrated = -23 },
        .{ .tones = &.{.{ 20, -33 }}, .integrated = -33 },
        .{ .tones = &.{ .{ 10, -36 }, .{ 60, -23 }, .{ 10, -36 } }, .integrated = -23 },
        .{ .tones = &.{ .{ 10, -72 }, .{ 10, -36 }, .{ 60, -23 }, .{ 10, -36 }, .{ 10, -72 } }, .integrated = -23 },
        .{ .tones = &.{ .{ 20, -26 }, .{ 20.1, -20 }, .{ 20, -26 } }, .integrated = -23 },
    };
    for (rates) |rate| {
        for (cases) |case| {
            var bench = try Bench.init(rate);
            defer bench.deinit();
            for (case.tones) |t| bench.tone(t[0], t[1]);
            try testing.expectApproxEqAbs(case.integrated, bench.meter.integrated(), 0.1);
            if (case.tones.len == 1) {
                try testing.expectApproxEqAbs(case.integrated, bench.meter.momentary(), 0.1);
                try testing.expectApproxEqAbs(case.integrated, bench.meter.shortTerm(), 0.1);
            }
        }
    }
}

test "EBU Tech 3341 case 9: short-term stays constant" {
    for (rates) |rate| {
        var bench = try Bench.init(rate);
        defer bench.deinit();
        for (0..5) |i| {
            // Read at every 10 ms once the window is full.
            for ([_]struct { usize, f64 }{ .{ 134, -20 }, .{ 166, -30 } }) |part| {
                for (0..part[0]) |_| {
                    bench.tone(0.01, part[1]);
                    if (i > 0) try testing.expectApproxEqAbs(@as(f64, -23), bench.meter.shortTerm(), 0.1);
                }
            }
        }
    }
}

test "EBU Tech 3341 cases 10 and 11: maximum short-term" {
    for (rates) |rate| {
        for (0..20) |i| {
            const step: f64 = @floatFromInt(i);
            var bench = try Bench.init(rate);
            defer bench.deinit();
            bench.silence(step * 0.15);
            bench.tone(3, -23);
            bench.silence(1);
            try testing.expectApproxEqAbs(@as(f64, -23), bench.meter.max_short_term, 0.1);
        }
        var live = try Bench.init(rate);
        defer live.deinit();
        for (0..20) |i| {
            const step: f64 = @floatFromInt(i);
            live.silence(step * 0.15);
            live.tone(3, -38 + step);
            live.silence(3 - step * 0.15);
            try testing.expectApproxEqAbs(-38 + step, live.meter.max_short_term, 0.1);
        }
    }
}

test "EBU Tech 3341 case 12: momentary stays constant" {
    for (rates) |rate| {
        var bench = try Bench.init(rate);
        defer bench.deinit();
        for (0..25) |i| {
            for ([_]struct { usize, f64 }{ .{ 18, -20 }, .{ 22, -30 } }) |part| {
                for (0..part[0]) |_| {
                    bench.tone(0.01, part[1]);
                    if (i > 2) try testing.expectApproxEqAbs(@as(f64, -23), bench.meter.momentary(), 0.1);
                }
            }
        }
    }
}

test "EBU Tech 3341 cases 13 and 14: maximum momentary" {
    for (rates) |rate| {
        for (0..20) |i| {
            const step: f64 = @floatFromInt(i);
            var bench = try Bench.init(rate);
            defer bench.deinit();
            bench.silence(step * 0.02);
            bench.tone(0.4, -23);
            bench.silence(1);
            try testing.expectApproxEqAbs(@as(f64, -23), bench.meter.max_momentary, 0.1);
        }
        var live = try Bench.init(rate);
        defer live.deinit();
        for (0..20) |i| {
            const step: f64 = @floatFromInt(i);
            live.silence(step * 0.02);
            live.tone(0.4, -38 + step);
            live.silence(0.4 - step * 0.02);
            try testing.expectApproxEqAbs(-38 + step, live.meter.max_momentary, 0.1);
        }
    }
}

test "EBU Tech 3341 cases 15 to 19: true peak of tones" {
    const cases = [_]struct { divisor: f64, amplitude: f64, degrees: f64, dbtp: f64 }{
        .{ .divisor = 4, .amplitude = 0.50, .degrees = 0, .dbtp = -6 },
        .{ .divisor = 4, .amplitude = 0.50, .degrees = 45, .dbtp = -6 },
        .{ .divisor = 6, .amplitude = 0.50, .degrees = 60, .dbtp = -6 },
        .{ .divisor = 8, .amplitude = 0.50, .degrees = 67.5, .dbtp = -6 },
        .{ .divisor = 4, .amplitude = 1.41, .degrees = 45, .dbtp = 3 },
    };
    for ([_]f64{ 44100, 48000, 96000, 192000 }) |rate| {
        for (cases) |case| {
            var signal: [9600]f32 = undefined;
            for (&signal, 0..) |*x, i| {
                const t: f64 = @floatFromInt(i);
                const angle = 2 * std.math.pi * (t / case.divisor + case.degrees / 360);
                x.* = @floatCast(case.amplitude * @sin(angle) * taper(t, signal.len, rate));
            }
            var meter = try Loudness.init(testing.allocator, rate);
            defer meter.deinit();
            meter.push(&signal, &signal);
            try expectTruePeak(case.dbtp, meter.peaks.max[0]);
            try expectTruePeak(case.dbtp, meter.peaks.max[1]);
        }
    }
}

test "EBU Tech 3341 cases 20 to 23: true peak of one louder cycle" {
    const rate = 48000.0;
    const length = 9600;
    // One cycle at fs/4 inside a tone at fs/6, continuous in phase, made at 4x.
    const fine = try testing.allocator.alloc(f64, 4 * length);
    defer testing.allocator.free(fine);
    const start = 4 * length / 2 / 24 * 24;
    for (fine, 0..) |*x, i| {
        const t: f64 = @floatFromInt(i);
        const in_cycle = i >= start and i < start + 16;
        const after: f64 = if (i >= start + 16) 16 else 0;
        const angle = if (in_cycle) (t - start) / 16 else (t - after - start) / 24;
        const amplitude: f64 = if (in_cycle) 1 else 0.5;
        x.* = amplitude * @sin(2 * std.math.pi * angle) * taper(t / 4, length, rate);
    }
    for (0..4) |offset| {
        var signal: [length]f32 = undefined;
        for (&signal, 0..) |*x, i| {
            // Anti-aliased to half the final rate.
            var sum: f64 = 0;
            var weight: f64 = 0;
            const middle: i64 = @intCast(4 * i + offset);
            var k: i64 = -128;
            while (k <= 128) : (k += 1) {
                const d = @as(f64, @floatFromInt(k)) / 4;
                const h = (if (k == 0) 1 else @sin(std.math.pi * d) / (std.math.pi * d)) * kaiser(d / 32.25, 8);
                weight += h;
                if (middle + k >= 0 and middle + k < fine.len) sum += h * fine[@intCast(middle + k)];
            }
            x.* = @floatCast(sum / weight);
        }
        var meter = try Loudness.init(testing.allocator, rate);
        defer meter.deinit();
        meter.push(&signal, &signal);
        try expectTruePeak(0, meter.peaks.max[0]);
    }
}

fn taper(t: f64, length: usize, rate: f64) f64 {
    const fade = 0.01 * rate;
    return @min(1, @min(t, @as(f64, @floatFromInt(length)) - 1 - t) / fade);
}

fn expectTruePeak(expected: f64, peak: f32) !void {
    const dbtp = 20 * std.math.log10(@as(f64, peak));
    if (dbtp > expected + 0.2 or dbtp < expected - 0.4) {
        std.debug.print("expected {d} dBTP, measured {d:.3}\n", .{ expected, dbtp });
        return error.TruePeakOutOfTolerance;
    }
}

test "EBU Tech 3342 cases 1 to 4: loudness range" {
    const cases = [_]struct { levels: []const f64, range: f64 }{
        .{ .levels = &.{ -20, -30 }, .range = 10 },
        .{ .levels = &.{ -20, -15 }, .range = 5 },
        .{ .levels = &.{ -40, -20 }, .range = 20 },
        .{ .levels = &.{ -50, -35, -20, -35, -50 }, .range = 15 },
    };
    for (rates) |rate| {
        for (cases) |case| {
            var bench = try Bench.init(rate);
            defer bench.deinit();
            for (case.levels) |level| bench.tone(20, level);
            try testing.expectApproxEqAbs(case.range, bench.meter.range(), 1);
        }
    }
}

test "a new program starts from scratch while the windows keep sliding" {
    var bench = try Bench.init(48000);
    defer bench.deinit();
    bench.tone(5, -10);
    bench.tone(@as(f64, peak_delay) / 48000, -30);
    bench.meter.resetProgram();
    try testing.expectEqual(floor_lufs, bench.meter.integrated());
    try testing.expectApproxEqAbs(@as(f64, -10), bench.meter.shortTerm(), 0.1);
    bench.tone(5, -30);
    try testing.expectApproxEqAbs(@as(f64, -30), bench.meter.integrated(), 0.1);
    try testing.expectApproxEqAbs(@as(f64, -30), 20 * std.math.log10(@as(f64, bench.meter.peaks.max[0])), 0.1);
    bench.silence(4);
    try testing.expectEqual(floor_lufs, bench.meter.momentary());
}
