//! Measures a whole file: loudness with the same code as the live meter, and an
//! overview of the waveform for the seek bar.

const std = @import("std");
const Loudness = @import("loudness.zig").Loudness;
const meters = @import("meters.zig");
const Column = meters.Column;

pub const Report = extern struct {
    /// LUFS, LU and dBTP. Minus infinity for silence.
    integrated: f64,
    range: f64,
    true_peak: f64,
    /// dBFS.
    sample_peak: f64,
    /// Peak to loudness ratio in LU: how much louder peaks are than the whole.
    dynamics: f64,
    correlation: f64,
    dc_offset: f64,
};

pub const Scan = struct {
    allocator: std.mem.Allocator,
    loudness: Loudness,
    crossover: meters.Crossover,
    columns: []Column,
    /// Samples summed into each column.
    counts: []u32,
    total: u64,
    position: u64 = 0,
    peak: f32 = 0,
    sum: [2]f64 = .{ 0, 0 },
    square: [2]f64 = .{ 0, 0 },
    product: f64 = 0,

    pub fn create(allocator: std.mem.Allocator, sample_rate: f64, total: u64, columns: usize) !*Scan {
        const self = try allocator.create(Scan);
        errdefer allocator.destroy(self);
        var loudness = try Loudness.init(allocator, sample_rate);
        errdefer loudness.deinit();
        const c = try allocator.alloc(Column, columns);
        errdefer allocator.free(c);
        const counts = try allocator.alloc(u32, columns);
        @memset(c, .{});
        @memset(counts, 0);
        self.* = .{
            .allocator = allocator,
            .loudness = loudness,
            .crossover = .init(sample_rate),
            .columns = c,
            .counts = counts,
            .total = @max(1, total),
        };
        return self;
    }

    pub fn destroy(self: *Scan) void {
        const allocator = self.allocator;
        self.loudness.deinit();
        allocator.free(self.columns);
        allocator.free(self.counts);
        allocator.destroy(self);
    }

    pub fn push(self: *Scan, left: []const f32, right: []const f32) void {
        self.loudness.push(left, right);
        for (left, right) |l, r| {
            self.peak = @max(self.peak, @max(@abs(l), @abs(r)));
            self.sum[0] += l;
            self.sum[1] += r;
            self.square[0] += @as(f64, l) * l;
            self.square[1] += @as(f64, r) * r;
            self.product += @as(f64, l) * r;
            const at: usize = @intCast(@min(self.columns.len - 1, self.position * self.columns.len / self.total));
            const c = &self.columns[at];
            const mid = 0.5 * (l + r);
            c.lowest = @min(c.lowest, mid);
            c.highest = @max(c.highest, mid);
            for (&c.band, self.crossover.split(.{ l, r })) |*b, p| b.* += @floatCast(0.5 * (p[0] * p[0] + p[1] * p[1]));
            self.counts[at] += 1;
            self.position += 1;
        }
    }

    pub fn report(self: *const Scan) Report {
        const n: f64 = @floatFromInt(@max(1, self.position));
        const true_peak = 20 * std.math.log10(@as(f64, @max(self.loudness.peaks.max[0], self.loudness.peaks.max[1])));
        const integrated = self.loudness.integrated();
        const power = self.square[0] * self.square[1];
        return .{
            .integrated = integrated,
            .range = self.loudness.range(),
            .true_peak = true_peak,
            .sample_peak = 20 * std.math.log10(@as(f64, self.peak)),
            .dynamics = if (std.math.isFinite(integrated)) true_peak - integrated else 0,
            .correlation = if (power > 0) self.product / @sqrt(power) else 0,
            .dc_offset = 0.5 * (self.sum[0] + self.sum[1]) / n,
        };
    }

    pub fn column(self: *const Scan, i: usize) Column {
        var c = self.columns[i];
        const n: f32 = @floatFromInt(@max(1, self.counts[i]));
        for (&c.band) |*b| b.* = @sqrt(b.* / n);
        return c;
    }
};

test "a file scan reports known values" {
    const testing = std.testing;
    const scan = try Scan.create(testing.allocator, 48000, 480000, 100);
    defer scan.destroy();
    var buffer: [480]f32 = undefined;
    for (0..1000) |chunk| {
        // Quiet first half, loud second half.
        const amplitude: f64 = if (chunk < 500) 0.01 else 0.5;
        for (&buffer, 0..) |*x, i| {
            x.* = @floatCast(amplitude * @sin(2 * std.math.pi * 1000 * @as(f64, @floatFromInt(chunk * 480 + i)) / 48000) + 0.001);
        }
        scan.push(&buffer, &buffer);
    }
    const r = scan.report();
    try testing.expectApproxEqAbs(@as(f64, -6.02), r.integrated, 0.15);
    try testing.expectApproxEqAbs(@as(f64, -6.0), r.true_peak, 0.05);
    try testing.expectApproxEqAbs(@as(f64, 1), r.correlation, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 0.001), r.dc_offset, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.011), scan.column(20).highest, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.3535), scan.column(80).band[1], 0.01);
}
