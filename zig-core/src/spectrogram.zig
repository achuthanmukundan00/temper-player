//! Scrolling spectrogram. In the sharp style every bit of energy is moved to the
//! time and pitch it came from (reassignment), so tones are thin lines and drum
//! hits are thin columns instead of the blur a transform normally leaves.
//!
//! Low frequencies use a longer window than high ones. Reassigned energy does not
//! depend on window length, so the two join without a seam. The low part is
//! worked out from thinned samples, which costs far less and loses nothing.

const std = @import("std");
const Fft = @import("fft.zig").Fft;
const Stream = @import("stream.zig").Stream;
const spectrum = @import("spectrum.zig");

pub const rows = 512;
/// Finished columns that are kept, about ten seconds.
pub const history = 2048;

const low_hz = spectrum.low_hz;
const octaves = @log2(@as(f64, spectrum.high_hz) / spectrum.low_hz);
const rows_per_octave = rows / octaves;
const split_hz = 700.0;

pub const Style = enum(i32) { sharp = 0, classic = 1 };

pub const Spectrogram = struct {
    arena: std.heap.ArenaAllocator,
    sample_rate: f64,
    column_len: usize,
    /// One window over everything, for the classic style.
    whole: View,
    long: View,
    short: View,
    /// Columns that energy can move away from its frame.
    reach: usize,

    padded: []f32,
    /// Spectra with the window, the window times time, and its derivative.
    re: [3][]f32,
    im: [3][]f32,
    samples: [2][]f32,

    /// Energy of columns that may still receive some.
    energy: []f32,
    open: usize,
    levels: []f16,
    /// Next frame to analyze, and the newest column that is complete.
    next: i64 = 0,
    newest: i64 = -1,
    started: bool = false,

    /// One window and the frequencies it is responsible for.
    const View = struct {
        fft: Fft,
        /// Every how many samples of the stream it looks at one, and the low-pass
        /// filter that makes this possible.
        every: usize,
        filter: []f32,
        windows: [3][]f32,
        /// Turns squared bins into energy that adds up to a sine's squared amplitude.
        scale: f32,
        from_hz: f64,
        to_hz: f64,
    };

    pub fn init(allocator: std.mem.Allocator, sample_rate: f64, column_len: usize) !Spectrogram {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const scale: usize = if (sample_rate > 64000) 2 else 1;
        const long_len = 4096 * scale;
        const short_len = 1536 * scale;
        // 1024 samples at about 12 kHz.
        const every = 4 * scale;
        const bins = long_len / 2 + 1;
        const reach = (long_len / 2 + column_len - 1) / column_len;
        const open = 2 * reach + 2;
        var self = Spectrogram{
            .arena = undefined,
            .sample_rate = sample_rate,
            .column_len = column_len,
            .whole = try makeView(a, long_len, long_len, 1, 0, 1e9),
            .long = try makeView(a, long_len / every, long_len / every, every, 0, split_hz),
            .short = try makeView(a, short_len, long_len / 2, 1, split_hz, 1e9),
            .reach = reach,
            .padded = try a.alloc(f32, long_len),
            .re = undefined,
            .im = undefined,
            .samples = .{ try a.alloc(f32, long_len + 8 * every), try a.alloc(f32, long_len + 8 * every) },
            .energy = try a.alloc(f32, open * rows),
            .open = open,
            .levels = try a.alloc(f16, history * rows),
        };
        for (&self.re, &self.im) |*re, *im| {
            re.* = try a.alloc(f32, bins);
            im.* = try a.alloc(f32, bins);
        }
        @memset(self.energy, 0);
        @memset(self.levels, spectrum.floor_db);
        self.arena = arena;
        return self;
    }

    pub fn deinit(self: *Spectrogram) void {
        self.arena.deinit();
    }

    fn makeView(a: std.mem.Allocator, len: usize, fft_len: usize, every: usize, from_hz: f64, to_hz: f64) !View {
        var windows: [3][]f32 = undefined;
        for (&windows) |*w| w.* = try a.alloc(f32, len);
        var sum: f64 = 0;
        var square: f64 = 0;
        const n: f64 = @floatFromInt(len);
        for (0..len) |i| {
            const x = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / n;
            const w = 0.5 - 0.5 * @cos(x);
            windows[0][i] = @floatCast(w);
            windows[1][i] = @floatCast(w * (@as(f64, @floatFromInt(i)) - n / 2));
            windows[2][i] = @floatCast(0.5 * @sin(x) * 2 * std.math.pi / n);
            sum += w;
            square += w * w;
        }
        // A sine's bins hold A * sum / 2 at the peak and the energy below in total.
        const scale = 4.0 / (@as(f64, @floatFromInt(fft_len)) * square);
        // Passes a sixteenth of the new rate unchanged and stops what would fold onto it.
        const filter = try a.alloc(f32, if (every > 1) 8 * every else 0);
        var total: f64 = 0;
        for (filter, 0..) |*h, i| {
            const taps: f64 = @floatFromInt(filter.len);
            const x = @as(f64, @floatFromInt(i)) - taps / 2;
            const u = x * std.math.pi / @as(f64, @floatFromInt(every));
            const phase = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / taps;
            const taper = 0.35875 - 0.48829 * @cos(phase) + 0.14128 * @cos(2 * phase) - 0.01168 * @cos(3 * phase);
            const value = taper * if (x == 0) 1.0 else @sin(u) / u;
            h.* = @floatCast(value);
            total += value;
        }
        for (filter) |*h| h.* = @floatCast(h.* / total);
        return .{ .fft = try Fft.init(a, fft_len), .every = every, .filter = filter, .windows = windows, .scale = @floatCast(scale), .from_hz = from_hz, .to_hz = to_hz };
    }

    /// Completes columns up to the one being heard at `position`. Does a bounded
    /// amount of work, so catching up is spread over several calls.
    pub fn update(self: *Spectrogram, stream: *const Stream, position: i64, style: Style) void {
        const current = @divFloor(position, @as(i64, @intCast(self.column_len))) - 1;
        const target = current + @as(i64, @intCast(self.reach));
        const oldest = target - history / 2;
        if (!self.started or self.next > target + 1 + @as(i64, @intCast(self.reach)) or self.next < oldest) {
            // The first call, or a long pause in calls.
            const blank_from = if (self.started) self.newest + 1 else oldest - history;
            self.started = true;
            self.next = @max(oldest, 0);
            @memset(self.energy, 0);
            var c = @max(blank_from, self.next - history);
            while (c < self.next) : (c += 1) @memset(self.levelsOf(c), spectrum.floor_db);
            self.newest = self.next - 1 - @as(i64, @intCast(self.reach));
        }
        var budget: usize = 64;
        while (self.next <= target and budget > 0) : (budget -= 1) {
            switch (style) {
                .sharp => self.reassign(stream, self.next),
                .classic => self.plain(stream, self.next),
            }
            self.finish(self.next - @as(i64, @intCast(self.reach)));
            self.next += 1;
        }
    }

    /// Levels in dBFS from the lowest pitch up.
    pub fn column(self: *Spectrogram, index: i64) []const f16 {
        return self.levelsOf(index);
    }

    fn levelsOf(self: *Spectrogram, index: i64) []f16 {
        const slot: usize = @intCast(@mod(index, history));
        return self.levels[slot * rows ..][0..rows];
    }

    fn energyOf(self: *Spectrogram, index: i64) []f32 {
        const slot: usize = @intCast(@mod(index, @as(i64, @intCast(self.open))));
        return self.energy[slot * rows ..][0..rows];
    }

    fn finish(self: *Spectrogram, index: i64) void {
        const energy = self.energyOf(index);
        if (index >= 0) {
            for (self.levelsOf(index), energy) |*level, e| level.* = @floatCast(@max(spectrum.floor_db, 10 * std.math.log10(e + 1e-14)));
            self.newest = index;
        }
        @memset(energy, 0);
    }

    fn center(self: *const Spectrogram, frame: i64) i64 {
        const len: i64 = @intCast(self.column_len);
        return frame * len + @divFloor(len, 2);
    }

    fn reassign(self: *Spectrogram, stream: *const Stream, frame: i64) void {
        const middle = self.center(frame);
        for ([_]*View{ &self.long, &self.short }) |view| {
            const len = view.windows[0].len;
            const needed = len * view.every + view.filter.len;
            stream.copy(middle - @as(i64, @intCast(needed / 2)), self.samples[0][0..needed], self.samples[1][0..needed]);
            for (self.samples) |samples| {
                if (view.every > 1) thin(samples[0..needed], view.every, view.filter);
                for (view.windows, self.re, self.im) |w, re, im| self.transform(&view.fft, samples[0..len], w, re, im);
                self.deposit(view, frame);
            }
        }
    }

    /// Keeps one filtered sample out of `every`, in place at the start.
    fn thin(samples: []f32, every: usize, filter: []const f32) void {
        @setFloatMode(.optimized);
        const lanes = 8;
        const count = (samples.len - filter.len) / every;
        for (0..count) |i| {
            const from = samples[i * every ..][0..filter.len];
            var sum: @Vector(lanes, f32) = @splat(0);
            var j: usize = 0;
            while (j < filter.len) : (j += lanes) {
                const x: @Vector(lanes, f32) = from[j..][0..lanes].*;
                const h: @Vector(lanes, f32) = filter[j..][0..lanes].*;
                sum += x * h;
            }
            samples[i] = @reduce(.Add, sum);
        }
    }

    /// Transforms with phase measured at the middle of the window.
    fn transform(self: *Spectrogram, fft: *Fft, samples: []const f32, window: []const f32, re: []f32, im: []f32) void {
        const half = samples.len / 2;
        const padded = self.padded[0..fft.n];
        const tail = fft.n - half;
        for (padded[0..half], samples[half..], window[half..]) |*p, x, w| p.* = x * w;
        @memset(padded[half..tail], 0);
        for (padded[tail..], samples[0..half], window[0..half]) |*p, x, w| p.* = x * w;
        fft.forward(padded, re, im);
    }

    fn deposit(self: *Spectrogram, view: *const View, frame: i64) void {
        const n: f64 = @floatFromInt(view.fft.n);
        const every: f64 = @floatFromInt(view.every);
        const hz_per_bin = self.sample_rate / every / n;
        const bins_per_radian: f32 = @floatCast(n / (2 * std.math.pi));
        const per_column: f32 = @floatCast(every / @as(f64, @floatFromInt(self.column_len)));
        const limit: f32 = @floatFromInt(self.reach);
        // A little past the edges, for energy that moves across.
        const first: usize = @intFromFloat(@max(1, view.from_hz / hz_per_bin - 8));
        const last: usize = @intFromFloat(@min(@as(f64, @floatFromInt(view.fft.half)), @min(view.to_hz, spectrum.high_hz) / hz_per_bin + 8));
        const silent = 1e-13 / view.scale;
        for (first..last) |k| {
            const hr = self.re[0][k];
            const hi = self.im[0][k];
            const power = hr * hr + hi * hi;
            if (power < silent) continue;
            const later = (self.re[1][k] * hr + self.im[1][k] * hi) / power;
            const lower = (self.im[2][k] * hr - self.re[2][k] * hi) / power;
            const bin = @as(f32, @floatFromInt(k)) - lower * bins_per_radian;
            const hz = bin * @as(f32, @floatCast(hz_per_bin));
            if (!(hz >= view.from_hz and hz < view.to_hz and hz > low_hz)) continue;
            const row = @log2(hz / low_hz) * @as(f32, @floatCast(rows_per_octave)) - 0.5;
            if (row >= rows) continue;
            const shift = std.math.clamp(@round(later * per_column), -limit, limit);
            const cells = self.energyOf(frame + @as(i64, @intFromFloat(shift)));
            // Shared between the two nearest rows, so slow glides move smoothly.
            const below = @floor(row);
            const upper = row - below;
            const e = 0.5 * power * view.scale;
            const r: i32 = @intFromFloat(below);
            if (r >= 0) cells[@intCast(r)] += e * (1 - upper);
            if (r + 1 < rows) cells[@intCast(r + 1)] += e * upper;
        }
    }

    fn plain(self: *Spectrogram, stream: *const Stream, frame: i64) void {
        const window = self.whole.windows[0];
        stream.copy(self.center(frame) - @as(i64, @intCast(window.len / 2)), self.samples[0][0..window.len], self.samples[1][0..window.len]);
        const cells = self.energyOf(frame);
        const bins_per_hz = @as(f64, @floatFromInt(self.whole.fft.n)) / self.sample_rate;
        // Bins hold half the amplitude times the window's sum, which is len / 2.
        const scale = 0.5 * 16 / std.math.pow(f32, @floatFromInt(window.len), 2);
        for (self.samples) |samples| {
            self.transform(&self.whole.fft, samples[0..window.len], window, self.re[0], self.im[0]);
            for (cells, 0..) |*cell, r| {
                const bin = low_hz * @exp2((@as(f64, @floatFromInt(r)) + 0.5) / rows_per_octave) * bins_per_hz;
                const k: usize = @intFromFloat(bin);
                if (k + 1 > self.whole.fft.half) break;
                const t: f32 = @floatCast(bin - @floor(bin));
                const a = self.re[0][k] * self.re[0][k] + self.im[0][k] * self.im[0][k];
                const b = self.re[0][k + 1] * self.re[0][k + 1] + self.im[0][k + 1] * self.im[0][k + 1];
                cell.* += scale * (a + t * (b - a));
            }
        }
    }
};

const testing = std.testing;

fn fill(rate: f64, context: anytype, comptime signal: fn (@TypeOf(context), f64) f64) !*Stream {
    const stream = try Stream.create(testing.allocator, rate);
    for (stream.left, stream.right, 0..) |*l, *r, i| {
        l.* = @floatCast(signal(context, @as(f64, @floatFromInt(i)) / rate));
        r.* = l.*;
    }
    stream.written.store(@intCast(stream.left.len), .monotonic);
    return stream;
}

fn rowOf(hz: f64) f64 {
    return @log2(hz / low_hz) * rows_per_octave - 0.5;
}

test "a tone is one or two rows at its true pitch and level" {
    for ([_]f64{ 44100, 48000, 96000 }) |rate| {
        for ([_]f64{ 60, 300, 690, 720, 3000, 12000 }) |hz| {
            const stream = try fill(rate, hz, struct {
                fn f(f0: f64, t: f64) f64 {
                    return 0.5 * @sin(2 * std.math.pi * f0 * t);
                }
            }.f);
            defer stream.destroy();
            const len: usize = @intFromFloat(@round(rate / 200));
            var s = try Spectrogram.init(testing.allocator, rate, len);
            defer s.deinit();
            for (0..40) |_| s.update(stream, @intFromFloat(rate), .sharp);
            try testing.expectEqual(@divFloor(@as(i64, @intFromFloat(rate)), @as(i64, @intCast(len))) - 1, s.newest);
            const c = s.column(s.newest);
            var energy: f64 = 0;
            var weighted: f64 = 0;
            var near: f64 = 0;
            const row = rowOf(hz);
            for (c, 0..) |level, r| {
                const e = std.math.pow(f64, 10, @as(f64, level) / 10);
                energy += e;
                weighted += e * @as(f64, @floatFromInt(r));
                if (@abs(@as(f64, @floatFromInt(r)) - row) < 1.5) near += e;
            }
            try testing.expectApproxEqAbs(@as(f64, -6.02), 10 * std.math.log10(energy), 0.15);
            try testing.expectApproxEqAbs(row, weighted / energy, 0.1);
            try testing.expect(near > 0.98 * energy);
        }
    }
}

test "a click is one column at its true time" {
    const at = 1.2345;
    const stream = try fill(48000, @as(f64, at), struct {
        fn f(when: f64, t: f64) f64 {
            return if (@abs(t - when) < 0.4 / 48000.0) 1 else 0;
        }
    }.f);
    defer stream.destroy();
    var s = try Spectrogram.init(testing.allocator, 48000, 240);
    defer s.deinit();
    for (0..40) |_| s.update(stream, 48000 * 2, .sharp);
    var energy: f64 = 0;
    var inside: f64 = 0;
    const expected: i64 = @intFromFloat(at * 200);
    var c = expected - 30;
    while (c < expected + 30) : (c += 1) {
        for (s.column(c)) |level| {
            const e = std.math.pow(f64, 10, @as(f64, level) / 10) - 1e-14;
            energy += e;
            if (c == expected) inside += e;
        }
    }
    try testing.expect(inside > 0.95 * energy);
}

test "classic style shows a tone where it belongs" {
    const stream = try fill(48000, @as(f64, 1000), struct {
        fn f(f0: f64, t: f64) f64 {
            return 0.5 * @sin(2 * std.math.pi * f0 * t);
        }
    }.f);
    defer stream.destroy();
    var s = try Spectrogram.init(testing.allocator, 48000, 240);
    defer s.deinit();
    for (0..40) |_| s.update(stream, 48000, .classic);
    const c = s.column(s.newest);
    // Up to 1.5 dB low between two bins, as usual for this window.
    try testing.expectApproxEqAbs(@as(f16, -6.8), std.mem.max(f16, c), 0.8);
    try testing.expectApproxEqAbs(rowOf(1000), @as(f64, @floatFromInt(std.mem.indexOfMax(f16, c))), 2);
}
