//! Look-ahead peak limiter. Keeps samples at or below full scale and leaves
//! everything else untouched, bit for bit.

const std = @import("std");

pub const Limiter = struct {
    /// Samples it looks ahead. Gain is lowered over this many samples before a
    /// peak, so peaks are never clipped and never cause a click.
    reach: usize,
    release: f64,

    /// Smallest gains still ahead, oldest first and increasing.
    pending: []Entry,
    first: usize = 0,
    count: usize = 0,
    /// Gain before smoothing: drops at once, recovers gradually. In 32 bits the
    /// last steps of the recovery would round to nothing.
    held: f64 = 1,
    recent: []f32,
    recent_at: usize = 0,
    /// Samples until every stored gain is 1 again.
    busy: usize = 0,

    const Entry = struct { index: i64, gain: f32 };

    pub fn init(allocator: std.mem.Allocator, sample_rate: f64) !Limiter {
        const reach: usize = @intFromFloat(0.002 * sample_rate);
        const pending = try allocator.alloc(Entry, reach + 1);
        errdefer allocator.free(pending);
        const recent = try allocator.alloc(f32, reach);
        @memset(recent, 1);
        return .{
            .reach = reach,
            .release = 1 - @exp(-1 / (0.12 * sample_rate)),
            .pending = pending,
            .recent = recent,
        };
    }

    pub fn deinit(self: *Limiter, allocator: std.mem.Allocator) void {
        allocator.free(self.pending);
        allocator.free(self.recent);
        self.* = undefined;
    }

    pub fn reset(self: *Limiter) void {
        self.count = 0;
        self.held = 1;
        @memset(self.recent, 1);
        self.busy = 0;
    }

    /// Call after a reset and after announcing the first `reach` samples. There
    /// was no time to lower the gain gradually, so it starts out lowered.
    pub fn settle(self: *Limiter) void {
        if (self.count == 0) return;
        self.held = self.entry(0).gain;
        @memset(self.recent, self.entry(0).gain);
    }

    /// Announces the peak level of the sample at `index`.
    pub fn look(self: *Limiter, index: i64, peak: f32) void {
        if (peak <= 1) return;
        const needed = 1 / peak;
        while (self.count > 0 and self.entry(self.count - 1).gain >= needed) self.count -= 1;
        self.entry(self.count).* = .{ .index = index, .gain = needed };
        self.count += 1;
        self.busy = std.math.maxInt(usize);
    }

    /// Gain for the sample at `index`. Every sample up to `index + reach` must
    /// have been announced.
    pub fn gain(self: *Limiter, index: i64) f32 {
        if (self.busy == 0) return 1;
        while (self.count > 0 and self.entry(0).index < index) {
            self.first = (self.first + 1) % self.pending.len;
            self.count -= 1;
        }
        const needed: f64 = if (self.count > 0) self.entry(0).gain else 1;
        const recovered = self.held + (1 - self.held) * self.release;
        self.held = if (recovered > 0.99999) needed else @min(needed, recovered);
        self.recent[self.recent_at] = @floatCast(self.held);
        self.recent_at = (self.recent_at + 1) % self.recent.len;
        if (self.count > 0 or self.held < 1) {
            self.busy = self.recent.len;
        } else {
            self.busy -= 1;
            if (self.busy == 0) return 1;
        }
        var sum: f64 = 0;
        for (self.recent) |g| sum += g;
        return @floatCast(sum / @as(f64, @floatFromInt(self.recent.len)));
    }

    fn entry(self: *Limiter, i: usize) *Entry {
        return &self.pending[(self.first + i) % self.pending.len];
    }
};

const testing = std.testing;

fn run(limiter: *Limiter, in: []const f32, out: []f32) void {
    for (in[0..limiter.reach], 0..) |x, i| limiter.look(@intCast(i), @abs(x));
    limiter.settle();
    for (in, out, 0..) |x, *y, i| {
        const ahead = i + limiter.reach;
        if (ahead < in.len) limiter.look(@intCast(ahead), @abs(in[ahead]));
        y.* = x * limiter.gain(@intCast(i));
    }
}

test "quiet audio passes unchanged and loud audio never exceeds full scale" {
    var limiter = try Limiter.init(testing.allocator, 48000);
    defer limiter.deinit(testing.allocator);
    var in: [48000]f32 = undefined;
    var out: [48000]f32 = undefined;
    var random = std.Random.DefaultPrng.init(3);
    for (&in) |*x| x.* = random.random().float(f32) * 2 - 1;
    in[100] = 1;
    run(&limiter, &in, &out);
    try testing.expectEqualSlices(f32, &in, &out);

    // Boosted by 12 dB, with single spikes among quiet passages.
    limiter.reset();
    for (&in, 0..) |*x, i| x.* *= if (i % 7000 < 3000) 4 else 0.1;
    in[5000] = -9;
    run(&limiter, &in, &out);
    var top: f32 = 0;
    for (out) |y| top = @max(top, @abs(y));
    try testing.expect(top <= 1.0000002);
    // The spike itself comes out at full scale rather than being ducked further.
    try testing.expectApproxEqAbs(@as(f32, -1), out[5000], 0.001);
}

test "gain changes gradually and returns to exactly one" {
    var limiter = try Limiter.init(testing.allocator, 48000);
    defer limiter.deinit(testing.allocator);
    var in: [96000]f32 = @splat(0.5);
    var out: [96000]f32 = undefined;
    in[20000] = 4;
    run(&limiter, &in, &out);
    for (1..20000) |i| try testing.expect(@abs(out[i] - out[i - 1]) < 0.5 / 80.0);
    try testing.expectEqualSlices(f32, in[0..19000], out[0..19000]);
    try testing.expectEqualSlices(f32, in[95000..], out[95000..]);
}
