//! Decoded stereo audio addressed by absolute sample index. Single threaded.

const std = @import("std");

pub const Source = struct {
    left: []f32,
    right: []f32,
    mask: usize,
    /// Valid samples are begin <= index < end. Reads outside are silence.
    begin: i64 = 0,
    end: i64 = 0,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, min_capacity: usize) !Source {
        const capacity = try std.math.ceilPowerOfTwo(usize, min_capacity);
        const left = try allocator.alloc(f32, capacity);
        errdefer allocator.free(left);
        const right = try allocator.alloc(f32, capacity);
        return .{ .left = left, .right = right, .mask = capacity - 1, .allocator = allocator };
    }

    pub fn deinit(self: *Source) void {
        self.allocator.free(self.left);
        self.allocator.free(self.right);
        self.* = undefined;
    }

    pub fn reset(self: *Source, at: i64) void {
        self.begin = at;
        self.end = at;
    }

    /// Samples that fit without discarding anything at or after `keep`.
    pub fn room(self: *const Source, keep: i64) usize {
        const oldest = @max(self.begin, @min(keep, self.end));
        return self.left.len - @as(usize, @intCast(self.end - oldest));
    }

    pub fn append(self: *Source, left: []const f32, right: []const f32) void {
        std.debug.assert(left.len == right.len and left.len <= self.left.len);
        const at = self.slot(self.end);
        const first = @min(left.len, self.left.len - at);
        @memcpy(self.left[at..][0..first], left[0..first]);
        @memcpy(self.right[at..][0..first], right[0..first]);
        @memcpy(self.left[0 .. left.len - first], left[first..]);
        @memcpy(self.right[0 .. right.len - first], right[first..]);
        for (0..left.len) |i| {
            const j = (at + i) & self.mask;
            self.left[j] = sane(self.left[j]);
            self.right[j] = sane(self.right[j]);
        }
        self.end += @intCast(left.len);
        self.begin = @max(self.begin, self.end - @as(i64, @intCast(self.left.len)));
    }

    /// Forgets samples at or after `at`.
    pub fn truncate(self: *Source, at: i64) void {
        self.end = std.math.clamp(at, self.begin, self.end);
    }

    pub fn copy(self: *const Source, at: i64, left: []f32, right: []f32) void {
        const len: i64 = @intCast(left.len);
        const from = std.math.clamp(self.begin, at, at + len);
        const to = std.math.clamp(self.end, from, at + len);
        const lead: usize = @intCast(from - at);
        const count: usize = @intCast(to - from);
        @memset(left[0..lead], 0);
        @memset(right[0..lead], 0);
        const start = self.slot(from);
        const first = @min(count, self.left.len - start);
        @memcpy(left[lead..][0..first], self.left[start..][0..first]);
        @memcpy(right[lead..][0..first], self.right[start..][0..first]);
        @memcpy(left[lead + first ..][0 .. count - first], self.left[0 .. count - first]);
        @memcpy(right[lead + first ..][0 .. count - first], self.right[0 .. count - first]);
        @memset(left[lead + count ..], 0);
        @memset(right[lead + count ..], 0);
    }

    /// A damaged float file can hold NaN or infinity, which would otherwise stay
    /// in every filter and accumulator downstream.
    fn sane(x: f32) f32 {
        return if (@abs(x) <= 64) x else 0;
    }

    fn slot(self: *const Source, index: i64) usize {
        return @as(usize, @truncate(@as(u64, @bitCast(index)))) & self.mask;
    }
};

const testing = std.testing;

test "reads outside the valid range are silent and wrapping is seamless" {
    var source = try Source.init(testing.allocator, 8);
    defer source.deinit();
    source.reset(-3);
    var a: [6]f32 = undefined;
    for (&a, 0..) |*v, i| v.* = @floatFromInt(i + 1);
    source.append(&a, &a);
    var l: [10]f32 = undefined;
    var r: [10]f32 = undefined;
    source.copy(-5, &l, &r);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 1, 2, 3, 4, 5, 6, 0, 0 }, &l);
    source.append(&a, &a);
    try testing.expectEqual(@as(i64, 1), source.begin);
    source.copy(0, &l, &r);
    try testing.expectEqualSlices(f32, &.{ 0, 5, 6, 1, 2, 3, 4, 5, 6, 0 }, &r);
    try testing.expectEqual(@as(usize, 5), source.room(6));
    source.append(&.{ std.math.nan(f32), std.math.inf(f32) }, &.{ -std.math.inf(f32), 0.5 });
    source.copy(9, l[0..2], r[0..2]);
    try testing.expectEqualSlices(f32, &.{ 0, 0 }, l[0..2]);
    try testing.expectEqualSlices(f32, &.{ 0, 0.5 }, r[0..2]);
    source.truncate(4);
    source.copy(0, &l, &r);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 }, &l);
}
