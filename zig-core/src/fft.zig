//! Real FFT with split (planar) complex spectra: radix-4 Stockham, no bit reversal.

const std = @import("std");

const lanes = 4;
const V = @Vector(lanes, f32);

fn load(p: []const f32, i: usize) V {
    return p[i..][0..lanes].*;
}

fn store(p: []f32, i: usize, v: V) void {
    p[i..][0..lanes].* = v;
}

fn splat(x: f32) V {
    return @splat(x);
}

pub const Fft = struct {
    /// Real transform length (a power of two, at least 16).
    n: usize,
    /// Complex transform length, n / 2. Spectra hold `half + 1` bins.
    half: usize,
    /// Per radix-4 stage of length L: L/4 values each of w1r w1i w2r w2i w3r w3i.
    twiddle: []f32,
    /// cos and sin of -2*pi*k/n for k in 0..half.
    split_re: []f32,
    split_im: []f32,
    work: [4][]f32,
    storage: []f32,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, n: usize) !Fft {
        std.debug.assert(std.math.isPowerOfTwo(n) and n >= 16);
        const half = n / 2;
        var twiddle_len: usize = 0;
        var len = half;
        while (len >= 4) : (len /= 4) twiddle_len += len / 4 * 6;

        const storage = try allocator.alloc(f32, twiddle_len + 2 * half + 4 * half);
        var rest = storage;
        const take = struct {
            fn f(r: *[]f32, count: usize) []f32 {
                const s = r.*[0..count];
                r.* = r.*[count..];
                return s;
            }
        }.f;

        const twiddle = take(&rest, twiddle_len);
        var offset: usize = 0;
        len = half;
        while (len >= 4) : (len /= 4) {
            const quarter = len / 4;
            const tw = twiddle[offset..][0 .. quarter * 6];
            for (0..quarter) |p| {
                inline for (1..4) |j| {
                    const angle = -2.0 * std.math.pi * @as(f64, @floatFromInt(p * j)) / @as(f64, @floatFromInt(len));
                    tw[(2 * j - 2) * quarter + p] = @floatCast(@cos(angle));
                    tw[(2 * j - 1) * quarter + p] = @floatCast(@sin(angle));
                }
            }
            offset += quarter * 6;
        }

        const split_re = take(&rest, half);
        const split_im = take(&rest, half);
        for (0..half) |k| {
            const angle = -2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
            split_re[k] = @floatCast(@cos(angle));
            split_im[k] = @floatCast(@sin(angle));
        }
        var work: [4][]f32 = undefined;
        for (&work) |*w| w.* = take(&rest, half);

        return .{
            .n = n,
            .half = half,
            .twiddle = twiddle,
            .split_re = split_re,
            .split_im = split_im,
            .work = work,
            .storage = storage,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Fft) void {
        self.allocator.free(self.storage);
        self.* = undefined;
    }

    /// X[k] = sum x[j] e^(-2 pi i jk/n), k = 0...half.
    pub fn forward(self: *Fft, x: []const f32, re: []f32, im: []f32) void {
        @setFloatMode(.optimized);
        const half = self.half;
        const zr = self.work[0];
        const zi = self.work[1];
        for (0..half) |j| {
            zr[j] = x[2 * j];
            zi[j] = x[2 * j + 1];
        }
        const z = self.complex(zr, zi, self.work[2], self.work[3]);

        re[0] = z.re[0] + z.im[0];
        im[0] = 0;
        re[half] = z.re[0] - z.im[0];
        im[half] = 0;
        for (1..half) |k| {
            const ar = z.re[k];
            const ai = z.im[k];
            const br = z.re[half - k];
            const bi = -z.im[half - k];
            const er = 0.5 * (ar + br);
            const ei = 0.5 * (ai + bi);
            // Odd part times -i.
            const or_ = 0.5 * (ai - bi);
            const oi = -0.5 * (ar - br);
            const wr = self.split_re[k];
            const wi = self.split_im[k];
            re[k] = er + or_ * wr - oi * wi;
            im[k] = ei + or_ * wi + oi * wr;
        }
    }

    /// Inverse of `forward`, including the 1/n scale. The imaginary parts of
    /// bins 0 and `half` are ignored.
    pub fn inverse(self: *Fft, re: []const f32, im: []const f32, x: []f32) void {
        @setFloatMode(.optimized);
        const half = self.half;
        const zr = self.work[0];
        const zi = self.work[1];
        const scale = 1.0 / @as(f32, @floatFromInt(self.n));
        zr[0] = (re[0] + re[half]) * scale;
        zi[0] = (re[0] - re[half]) * scale;
        for (1..half) |k| {
            const ar = re[k];
            const ai = im[k];
            const br = re[half - k];
            const bi = -im[half - k];
            const er = ar + br;
            const ei = ai + bi;
            const dr = ar - br;
            const di = ai - bi;
            // Multiply the difference by i * conj(split twiddle).
            const wr = self.split_re[k];
            const wi = -self.split_im[k];
            const tr = dr * wr - di * wi;
            const ti = dr * wi + di * wr;
            zr[k] = (er - ti) * scale;
            zi[k] = (ei + tr) * scale;
        }
        // An inverse transform is a forward one with real and imaginary swapped.
        const z = self.complex(zi, zr, self.work[2], self.work[3]);
        for (0..half) |j| {
            x[2 * j] = z.im[j];
            x[2 * j + 1] = z.re[j];
        }
    }

    const Planar = struct { re: []f32, im: []f32 };

    fn complex(self: *const Fft, ar: []f32, ai: []f32, br: []f32, bi: []f32) Planar {
        var src = Planar{ .re = ar, .im = ai };
        var dst = Planar{ .re = br, .im = bi };
        var len = self.half;
        var stride: usize = 1;
        var tw = self.twiddle;
        while (len >= 4) : (len /= 4) {
            const quarter = len / 4;
            if (stride == 1) firstPass(src, dst, quarter, tw) else pass(src, dst, quarter, stride, tw);
            tw = tw[quarter * 6 ..];
            stride *= 4;
            std.mem.swap(Planar, &src, &dst);
        }
        if (len == 2) {
            @setFloatMode(.optimized);
            var q: usize = 0;
            while (q < stride) : (q += lanes) {
                const xr = load(src.re, q);
                const xi = load(src.im, q);
                const yr = load(src.re, q + stride);
                const yi = load(src.im, q + stride);
                store(dst.re, q, xr + yr);
                store(dst.im, q, xi + yi);
                store(dst.re, q + stride, xr - yr);
                store(dst.im, q + stride, xi - yi);
            }
            std.mem.swap(Planar, &src, &dst);
        }
        return src;
    }

    const Four = struct { r: [4]V, i: [4]V };

    inline fn butterfly(a: [4]V, b: [4]V, w: [6]V) Four {
        @setFloatMode(.optimized);
        const apc_r = a[0] + a[2];
        const apc_i = b[0] + b[2];
        const amc_r = a[0] - a[2];
        const amc_i = b[0] - b[2];
        const bpd_r = a[1] + a[3];
        const bpd_i = b[1] + b[3];
        const jbd_r = -(b[1] - b[3]);
        const jbd_i = a[1] - a[3];
        const r1 = amc_r - jbd_r;
        const im1 = amc_i - jbd_i;
        const r2 = apc_r - bpd_r;
        const im2 = apc_i - bpd_i;
        const r3 = amc_r + jbd_r;
        const im3 = amc_i + jbd_i;
        return .{
            .r = .{ apc_r + bpd_r, r1 * w[0] - im1 * w[1], r2 * w[2] - im2 * w[3], r3 * w[4] - im3 * w[5] },
            .i = .{ apc_i + bpd_i, r1 * w[1] + im1 * w[0], r2 * w[3] + im2 * w[2], r3 * w[5] + im3 * w[4] },
        };
    }

    /// Stride 1: vectorize across butterflies and interleave their outputs.
    fn firstPass(src: Planar, dst: Planar, quarter: usize, tw: []const f32) void {
        if (quarter < lanes) {
            for (0..quarter) |p| {
                var a: [4]V = undefined;
                var b: [4]V = undefined;
                var w: [6]V = undefined;
                for (0..4) |j| {
                    a[j] = splat(src.re[p + j * quarter]);
                    b[j] = splat(src.im[p + j * quarter]);
                }
                for (0..6) |j| w[j] = splat(tw[j * quarter + p]);
                const y = butterfly(a, b, w);
                for (0..4) |j| {
                    dst.re[4 * p + j] = y.r[j][0];
                    dst.im[4 * p + j] = y.i[j][0];
                }
            }
            return;
        }
        var p: usize = 0;
        while (p < quarter) : (p += lanes) {
            var a: [4]V = undefined;
            var b: [4]V = undefined;
            var w: [6]V = undefined;
            inline for (0..4) |j| {
                a[j] = load(src.re, p + j * quarter);
                b[j] = load(src.im, p + j * quarter);
            }
            inline for (0..6) |j| w[j] = load(tw, j * quarter + p);
            const y = butterfly(a, b, w);
            storeTransposed(dst.re, 4 * p, y.r);
            storeTransposed(dst.im, 4 * p, y.i);
        }
    }

    fn storeTransposed(p: []f32, at: usize, v: [4]V) void {
        const lo01 = @shuffle(f32, v[0], v[1], [4]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1) });
        const hi01 = @shuffle(f32, v[0], v[1], [4]i32{ 2, ~@as(i32, 2), 3, ~@as(i32, 3) });
        const lo23 = @shuffle(f32, v[2], v[3], [4]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1) });
        const hi23 = @shuffle(f32, v[2], v[3], [4]i32{ 2, ~@as(i32, 2), 3, ~@as(i32, 3) });
        const low = [4]i32{ 0, 1, ~@as(i32, 0), ~@as(i32, 1) };
        const high = [4]i32{ 2, 3, ~@as(i32, 2), ~@as(i32, 3) };
        store(p, at, @shuffle(f32, lo01, lo23, low));
        store(p, at + 4, @shuffle(f32, lo01, lo23, high));
        store(p, at + 8, @shuffle(f32, hi01, hi23, low));
        store(p, at + 12, @shuffle(f32, hi01, hi23, high));
    }

    /// Stride >= 4: one twiddle set per run of `stride` butterflies.
    fn pass(src: Planar, dst: Planar, quarter: usize, stride: usize, tw: []const f32) void {
        for (0..quarter) |p| {
            var w: [6]V = undefined;
            inline for (0..6) |j| w[j] = splat(tw[j * quarter + p]);
            var q: usize = 0;
            while (q < stride) : (q += lanes) {
                var a: [4]V = undefined;
                var b: [4]V = undefined;
                inline for (0..4) |j| {
                    a[j] = load(src.re, q + stride * (p + j * quarter));
                    b[j] = load(src.im, q + stride * (p + j * quarter));
                }
                const y = butterfly(a, b, w);
                inline for (0..4) |j| {
                    store(dst.re, q + stride * (4 * p + j), y.r[j]);
                    store(dst.im, q + stride * (4 * p + j), y.i[j]);
                }
            }
        }
    }
};

/// Zeroth-order modified Bessel function, for Kaiser windows.
pub fn besselI0(x: f64) f64 {
    var sum: f64 = 1;
    var term: f64 = 1;
    var k: f64 = 1;
    while (term > sum * 1e-16) : (k += 1) {
        term *= (x / (2 * k)) * (x / (2 * k));
        sum += term;
    }
    return sum;
}

/// Kaiser window evaluated at `x` in [-1, 1].
pub fn kaiser(x: f64, beta: f64) f64 {
    const inside = 1.0 - x * x;
    return if (inside <= 0) 0 else besselI0(beta * @sqrt(inside)) / besselI0(beta);
}

const testing = std.testing;

test "forward matches a direct DFT and inverse restores the input" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    for ([_]usize{ 16, 32, 64, 128, 256, 512 }) |n| {
        var fft = try Fft.init(testing.allocator, n);
        defer fft.deinit();
        const buf = try testing.allocator.alloc(f32, 2 * n + 2 * (n / 2 + 1));
        defer testing.allocator.free(buf);
        const x = buf[0..n];
        const back = buf[n .. 2 * n];
        const re = buf[2 * n ..][0 .. n / 2 + 1];
        const im = buf[2 * n + n / 2 + 1 ..][0 .. n / 2 + 1];
        for (x) |*v| v.* = random.float(f32) * 2 - 1;
        fft.forward(x, re, im);
        for (0..n / 2 + 1) |k| {
            var sr: f64 = 0;
            var si: f64 = 0;
            for (x, 0..) |v, j| {
                const angle = -2.0 * std.math.pi * @as(f64, @floatFromInt(j * k % n)) / @as(f64, @floatFromInt(n));
                sr += v * @cos(angle);
                si += v * @sin(angle);
            }
            try testing.expectApproxEqAbs(sr, re[k], 1e-4);
            try testing.expectApproxEqAbs(si, im[k], 1e-4);
        }
        fft.inverse(re, im, back);
        for (x, back) |a, b| try testing.expectApproxEqAbs(a, b, 1e-6);
    }
}

test "large transforms round-trip below -120 dB" {
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    for ([_]usize{ 8192, 16384, 32768 }) |n| {
        var fft = try Fft.init(testing.allocator, n);
        defer fft.deinit();
        const buf = try testing.allocator.alloc(f32, 2 * n + 2 * (n / 2 + 1));
        defer testing.allocator.free(buf);
        const x = buf[0..n];
        const back = buf[n .. 2 * n];
        const re = buf[2 * n ..][0 .. n / 2 + 1];
        const im = buf[2 * n + n / 2 + 1 ..][0 .. n / 2 + 1];
        for (x) |*v| v.* = random.float(f32) * 2 - 1;
        fft.forward(x, re, im);
        fft.inverse(re, im, back);
        for (x, back) |a, b| try testing.expectApproxEqAbs(a, b, 1e-6);
    }
}
