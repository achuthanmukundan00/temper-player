//! Oscilloscope that follows the pitch: the same point of the waveform's cycle is
//! always drawn in the same place, so a held note stands still.

const std = @import("std");
const Fft = @import("fft.zig").Fft;
const Stream = @import("stream.zig").Stream;

const lowest_hz = 28.0;
const highest_hz = 1600.0;

pub const Scope = struct {
    arena: std.heap.ArenaAllocator,
    sample_rate: f64,
    len: usize,
    fft: Fft,
    left: []f32,
    right: []f32,
    mid: []f32,
    padded: []f32,
    re: []f32,
    im: []f32,
    /// Pitch being followed, or 0 when there is none.
    hz: f64 = 0,
    /// Duration drawn by the last trace.
    seconds: f64 = 0,

    pub fn init(allocator: std.mem.Allocator, sample_rate: f64) !Scope {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const len: usize = if (sample_rate > 64000) 8192 else 4096;
        var self = Scope{
            .arena = undefined,
            .sample_rate = sample_rate,
            .len = len,
            .fft = try Fft.init(a, 2 * len),
            .left = try a.alloc(f32, len),
            .right = try a.alloc(f32, len),
            .mid = try a.alloc(f32, len),
            .padded = try a.alloc(f32, 2 * len),
            .re = try a.alloc(f32, len + 1),
            .im = try a.alloc(f32, len + 1),
        };
        self.arena = arena;
        return self;
    }

    pub fn deinit(self: *Scope) void {
        self.arena.deinit();
    }

    /// Draws the waveform around `position` into `out`, evenly spaced in time.
    pub fn trace(self: *Scope, stream: *const Stream, position: i64, out: []f32) void {
        const middle: f64 = @floatFromInt(self.len / 2);
        stream.copy(position - @as(i64, @intCast(self.len / 2)), self.left, self.right);
        for (self.mid, self.left, self.right) |*m, l, r| m.* = 0.5 * (l + r);

        const period = self.findPeriod();
        // Whole cycles, at least two of them and at least 8 ms.
        const shortest = 0.008 * self.sample_rate;
        const span = if (period) |p| p * @max(2, @ceil(shortest / p)) else 0.020 * self.sample_rate;
        self.hz = if (period) |p| self.sample_rate / p else 0;
        self.seconds = span / self.sample_rate;

        const begin = middle - span / 2;
        const start = if (period) |p| self.cycleStart(begin, p) else self.crossing(begin);
        const step = span / @as(f64, @floatFromInt(@max(1, out.len - 1)));
        for (out, 0..) |*y, i| y.* = self.sampleAt(start + @as(f64, @floatFromInt(i)) * step);
    }

    /// Normalized autocorrelation after McLeod and Wyvill (2005).
    fn findPeriod(self: *Scope) ?f64 {
        const n = self.len;
        @memcpy(self.padded[0..n], self.mid);
        @memset(self.padded[n..], 0);
        self.fft.forward(self.padded, self.re, self.im);
        for (self.re, self.im) |*re, *im| {
            re.* = re.* * re.* + im.* * im.*;
            im.* = 0;
        }
        self.fft.inverse(self.re, self.im, self.padded);
        const r = self.padded;
        if (r[0] < 1e-7 * @as(f32, @floatFromInt(n))) return null;

        const longest = @min(n / 2, @as(usize, @intFromFloat(self.sample_rate / lowest_hz)));
        const shortest: usize = @intFromFloat(self.sample_rate / highest_hz);
        // Energy that overlaps at each lag, so long periods are not penalized.
        var energy: f64 = 2 * @as(f64, r[0]);
        for (1..longest + 2) |lag| {
            const a = self.mid[lag - 1];
            const b = self.mid[n - lag];
            energy -= @as(f64, a) * a + @as(f64, b) * b;
            r[lag] = @floatCast(2 * r[lag] / @max(energy, 1e-9));
        }
        r[0] = 1;
        var lag: usize = 1;
        while (lag <= longest and r[lag] > 0) lag += 1;
        const search_from = @max(lag, shortest);
        if (search_from >= longest) return null;
        var top: f32 = 0;
        for (r[search_from..longest]) |v| top = @max(top, v);
        if (top < 0.6) return null;
        // The first peak nearly as high as the highest is the fundamental.
        for (search_from..longest) |i| {
            if (r[i] < 0.9 * top or r[i] < r[i - 1] or r[i] < r[i + 1]) continue;
            const a = r[i - 1];
            const b = r[i];
            const c = r[i + 1];
            const bend = a - 2 * b + c;
            const offset = if (bend < 0) 0.5 * (a - c) / bend else 0;
            return @as(f64, @floatFromInt(i)) + offset;
        }
        return null;
    }

    /// Start of the cycle nearest to `begin`, from the phase of the fundamental.
    fn cycleStart(self: *const Scope, begin: f64, period: f64) f64 {
        var re: f64 = 0;
        var im: f64 = 0;
        const turn = 2 * std.math.pi / period;
        // Over whole cycles, where overtones cancel out exactly.
        const n: f64 = @floatFromInt(self.len);
        const cycles = @floor(n / period) * period;
        const from = 0.5 * (n - cycles);
        for (self.mid, 0..) |x, i| {
            const t: f64 = @floatFromInt(i);
            if (t < from or t > from + cycles) continue;
            const w = 0.5 - 0.5 * @cos(2 * std.math.pi * (t - from) / cycles);
            re += w * x * @cos(turn * t);
            im -= w * x * @sin(turn * t);
        }
        // The fundamental is cos(turn * t + phase); it rises through zero at -pi/2.
        const phase = std.math.atan2(im, re);
        const first = (-std.math.pi / 2.0 - phase) / turn;
        return first + @round((begin - first) / period) * period;
    }

    /// First rising zero crossing after `begin`, ignoring fine detail.
    fn crossing(self: *const Scope, begin: f64) f64 {
        const smooth: f32 = @floatCast(1 - @exp(-2 * std.math.pi * 300.0 / self.sample_rate));
        const from: usize = @intFromFloat(begin);
        const to = from + @as(usize, @intFromFloat(0.010 * self.sample_rate));
        var state: f32 = 0;
        var previous: f32 = 0;
        for (self.mid[from / 2 .. to], from / 2..) |x, i| {
            state += smooth * (x - state);
            if (i > from and previous < 0 and state >= 0) return @floatFromInt(i);
            previous = state;
        }
        return begin;
    }

    fn sampleAt(self: *const Scope, at: f64) f32 {
        const last: f64 = @floatFromInt(self.mid.len - 3);
        const x = std.math.clamp(at, 1, last);
        const k: usize = @intFromFloat(x);
        const t: f32 = @floatCast(x - @floor(x));
        const a = self.mid[k - 1];
        const b = self.mid[k];
        const c = self.mid[k + 1];
        const d = self.mid[k + 2];
        return b + 0.5 * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)));
    }
};

const testing = std.testing;

test "a held note stands still and its pitch is right" {
    for ([_]f64{ 44100, 96000 }) |rate| {
        for ([_]f64{ 41.2, 110, 440, 1245 }) |hz| {
            const stream = try Stream.create(testing.allocator, rate);
            defer stream.destroy();
            for (stream.left, stream.right, 0..) |*l, *r, i| {
                const t = 2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / rate;
                // Rich in overtones, with a weak fundamental.
                l.* = @floatCast(0.1 * @sin(t) + 0.3 * @sin(2 * t + 1) + 0.2 * @sin(3 * t + 2) + 0.1 * @sin(5 * t));
                r.* = l.*;
            }
            stream.written.store(@intCast(stream.left.len), .monotonic);
            var scope = try Scope.init(testing.allocator, rate);
            defer scope.deinit();
            var first: [512]f32 = undefined;
            scope.trace(stream, 50000, &first);
            for (0..50) |i| {
                var trace: [512]f32 = undefined;
                scope.trace(stream, @intCast(50000 + i * 797), &trace);
                try testing.expectApproxEqRel(hz, scope.hz, 0.002);
                // A twentieth of the height: under half a pixel sideways.
                for (first, trace) |a, b| try testing.expectApproxEqAbs(a, b, 0.05);
            }
        }
    }
}

test "noise and silence have no pitch" {
    const stream = try Stream.create(testing.allocator, 48000);
    defer stream.destroy();
    stream.written.store(@intCast(stream.left.len), .monotonic);
    var scope = try Scope.init(testing.allocator, 48000);
    defer scope.deinit();
    var trace: [256]f32 = undefined;
    scope.trace(stream, 50000, &trace);
    try testing.expectEqual(@as(f64, 0), scope.hz);
    for (trace) |x| try testing.expectEqual(@as(f32, 0), x);
    var random = std.Random.DefaultPrng.init(5);
    for (stream.left, stream.right) |*l, *r| {
        l.* = random.random().floatNorm(f32) * 0.2;
        r.* = l.*;
    }
    scope.trace(stream, 50000, &trace);
    try testing.expectEqual(@as(f64, 0), scope.hz);
}
