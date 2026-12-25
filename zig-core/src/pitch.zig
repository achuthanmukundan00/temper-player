//! Pitch shifting: a phase vocoder stretches the audio, then a band-limited
//! resampler reads it back at the shifted rate so its duration is unchanged.
//!
//! Phases follow "Phase Vocoder Done Right" (Prusa and Holighaus, 2017): each
//! frame's phase spreads from its loudest bins outward, across time or frequency,
//! whichever neighbor is louder. Sustained tones stay continuous and transients
//! stay sharp without detecting either.
//!
//! Two bands split the work: long windows resolve bass and chords, short ones
//! keep drums crisp. They share phases where they meet.
//!
//! What is stored per bin is not a phase but a rotation relative to the input.
//! Both channels share it, which preserves the stereo image, and it is exactly 1
//! when nothing is shifted, which makes entering and leaving bypass seamless.
//!
//! Output sample n always corresponds to input sample n. There is no latency to
//! compensate and nothing to drift.

const std = @import("std");
const Fft = @import("fft.zig").Fft;
const kaiser = @import("fft.zig").kaiser;
const Source = @import("source.zig").Source;

const lanes = 4;
const V = @Vector(lanes, f32);

pub const max_cents = 2400.0;

/// Resampler: windowed sinc, interpolated between tabulated phases.
const taps = 48;
const phases = 512;

/// Highest input frequency kept, as a fraction of the sample rate. Images start
/// at 1 minus this, where the resampler's stop band begins.
const band_limit = 0.46;

const snapshot_count = 48;

// At 44.1 and 48 kHz. Everything doubles above 64 kHz.
const block_len = 512;
const long_window = 6144;
const short_window = 2048;
const short_hop = 256;
/// Short frames per long frame.
const short_per_long = 4;
const crossover_hz = 1500.0;

const State = struct {
    /// Bypassed until something is shifted, and again once nothing is.
    active: bool = false,
    /// Next output sample, equal to the input sample it corresponds to.
    position: i64 = 0,
    ratio: f64 = 1,
    /// Reader position in `stretched`.
    reader: f64 = 0,
    /// Center of the last long frame, in `stretched` and in the input.
    center: i64 = 0,
    input: i64 = 0,
    /// Long frames synthesized since every rotation became exactly 1.
    settled: u32 = 0,
};

pub const Shifter = struct {
    arena: std.heap.ArenaAllocator,
    /// Output is produced in blocks of this many samples.
    block: usize,
    hop_unit: usize,
    long: Band,
    short: Band,
    kernel: []f32,

    target: f64 = 1,
    state: State = .{},
    stretched: [2][]f32,

    snapshots: [snapshot_count]Snapshot,
    snapshot_head: usize = 0,

    pub fn init(allocator: std.mem.Allocator, sample_rate: f64) !Shifter {
        const scale: usize = if (sample_rate > 64000) 2 else 1;
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        var long = try Band.init(a, long_window * scale);
        var short = try Band.init(a, short_window * scale);
        try joinBands(a, &long, &short, crossover_hz / sample_rate, 512 * scale);

        // Room for the first frames, a block at the highest ratio, and overlap.
        const stretched_len = 3 * long.window.len + 4 * block_len * scale;
        var self = Shifter{
            .arena = undefined,
            .block = block_len * scale,
            .hop_unit = short_hop * scale,
            .long = long,
            .short = short,
            .kernel = try makeKernel(a),
            .stretched = .{ try a.alloc(f32, stretched_len), try a.alloc(f32, stretched_len) },
            .snapshots = undefined,
        };
        const snapshot_len = self.long.stateLen() + self.short.stateLen() + 2 * stretched_len;
        for (&self.snapshots) |*s| s.* = .{ .data = try a.alloc(f32, snapshot_len) };
        self.arena = arena;
        return self;
    }

    pub fn deinit(self: *Shifter) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Starts over at `position`. A shift that is already dialed in applies from
    /// the first sample.
    pub fn reset(self: *Shifter, position: i64) void {
        self.state = .{ .position = position, .ratio = self.target };
        for (&self.snapshots) |*s| s.valid = false;
        if (self.target != 1) self.engage();
    }

    pub fn setCents(self: *Shifter, cents: f64) void {
        const limited = std.math.clamp(if (std.math.isFinite(cents)) cents else 0, -max_cents, max_cents);
        self.target = if (limited == 0) 1 else @exp2(limited / 1200.0);
    }

    /// Input needed beyond `position` before the next block can be rendered.
    pub fn lookahead(self: *const Shifter) usize {
        const half = self.long.window.len / 2;
        const slowest = @min(1.0, @min(self.state.ratio, self.target));
        const span: f64 = @floatFromInt(half + self.hop_unit * short_per_long + taps);
        return self.block + half + @as(usize, @intFromFloat(@ceil(span / slowest)));
    }

    /// Oldest input sample still needed, including by a rewind.
    pub fn oldestNeeded(self: *const Shifter) i64 {
        const span: i64 = @intCast((snapshot_count + 8) * self.block + 2 * self.long.window.len);
        return self.state.position - span;
    }

    /// Renders one block and advances `position` by it.
    pub fn render(self: *Shifter, source: *const Source, left: []f32, right: []f32) void {
        std.debug.assert(left.len == self.block and right.len == self.block);
        self.save();
        const from = self.state.ratio;
        const to = glide(from, self.target);
        if (!self.state.active) {
            if (from == 1 and to == 1) {
                source.copy(self.state.position, left, right);
                self.state.position += @intCast(self.block);
                return;
            }
            self.engage();
        }
        self.renderShifted(source, from, to, left, right);
        // Leave once every frame the reader can still meet is an exact copy.
        const copies = self.state.settled * self.hop(1);
        if (copies > self.long.window.len + self.hop(1)) self.state.active = false;
    }

    /// Returns to an earlier block boundary so it can be rendered again with a
    /// different ratio. False when that block is no longer remembered.
    pub fn rewind(self: *Shifter, position: i64) bool {
        for (0..snapshot_count) |back| {
            const i = (self.snapshot_head + snapshot_count - 1 - back) % snapshot_count;
            const s = &self.snapshots[i];
            if (!s.valid or s.state.position != position) continue;
            self.restore(s);
            // Everything from here on is about to be replaced.
            for (0..back + 1) |j| self.snapshots[(i + j) % snapshot_count].valid = false;
            self.snapshot_head = i;
            return true;
        }
        return false;
    }

    // MARK: Rendering

    /// Distance between long frames in `stretched`. Input frames stay dense when
    /// the audio is being squeezed.
    fn hop(self: *const Shifter, ratio: f64) usize {
        const unit: f64 = @floatFromInt(self.hop_unit);
        return short_per_long * @max(16, @as(usize, @intFromFloat(@round(unit * @min(1, ratio)))));
    }

    /// Begins stretching at the current position. The frames before it are plain
    /// copies of the input, so the first shifted sample joins on exactly.
    fn engage(self: *Shifter) void {
        for (self.stretched) |s| @memset(s, 0);
        const half: i64 = @intCast(self.long.window.len / 2);
        const s = &self.state;
        s.active = true;
        s.settled = 0;
        s.center = half;
        s.reader = @floatFromInt(2 * half + 2 * taps);
        s.input = s.position - half - 2 * taps;
        self.long.reset(s.input);
        self.short.reset(s.input);
    }

    fn renderShifted(self: *Shifter, source: *const Source, from: f64, to: f64, left: []f32, right: []f32) void {
        const s = &self.state;
        const n: f64 = @floatFromInt(self.block);
        var travel = n * 0.5 * (from + to);
        if (from == 1 and to == 1) {
            // Settle on whole samples so the resampler becomes exact.
            travel = @round(s.reader + n) - s.reader;
        }
        // Frames up to here can still change what the reader is about to touch.
        const reach = @as(i64, @intFromFloat(s.reader + travel)) + taps / 2 + 2 + @as(i64, @intCast(self.long.window.len / 2));
        while (s.center + @as(i64, @intCast(self.hop(to))) < reach) self.synthesize(source, travel, to);

        const mean = travel / n;
        const bend = (to - from) / n;
        for (left, right, 0..) |*l, *r, i| {
            const t: f64 = @floatFromInt(i);
            // Ratio moves linearly across the block and covers `travel` in total.
            const at = s.reader + t * mean + 0.5 * bend * t * (t - n);
            const frame = self.interpolate(at);
            l.* = frame[0];
            r.* = frame[1];
        }
        s.reader += travel;
        s.ratio = to;
        s.position += @intCast(self.block);
        self.discardRead();
    }

    fn interpolate(self: *const Shifter, at: f64) [2]f32 {
        @setFloatMode(.optimized);
        const whole = @floor(at);
        const base = @as(usize, @intFromFloat(whole)) - (taps / 2 - 1);
        const phase = (at - whole) * phases;
        const row: usize = @min(phases - 1, @as(usize, @intFromFloat(phase)));
        const mix: V = @splat(@floatCast(phase - @as(f64, @floatFromInt(row))));
        const lower = self.kernel[row * taps ..][0..taps];
        const upper = self.kernel[(row + 1) * taps ..][0..taps];
        const xl = self.stretched[0][base..][0..taps];
        const xr = self.stretched[1][base..][0..taps];
        var sum_l: V = @splat(0);
        var sum_r: V = @splat(0);
        comptime var i = 0;
        inline while (i < taps) : (i += lanes) {
            const lo: V = lower[i..][0..lanes].*;
            const hi: V = upper[i..][0..lanes].*;
            const h = lo + mix * (hi - lo);
            sum_l += h * @as(V, xl[i..][0..lanes].*);
            sum_r += h * @as(V, xr[i..][0..lanes].*);
        }
        return .{ @reduce(.Add, sum_l), @reduce(.Add, sum_r) };
    }

    /// Slides `stretched` back once the reader has moved far enough.
    fn discardRead(self: *Shifter) void {
        const reader: usize = @intFromFloat(self.state.reader);
        if (reader < taps + self.block) return;
        const drop = reader - taps;
        for (self.stretched) |s| {
            std.mem.copyForwards(f32, s[0 .. s.len - drop], s[drop..]);
            @memset(s[s.len - drop ..], 0);
        }
        self.state.reader -= @floatFromInt(drop);
        self.state.center -= @intCast(drop);
    }

    /// Input sample the reader will be at when it reaches `center`.
    fn inputAt(self: *const Shifter, center: i64, travel: f64, to: f64) i64 {
        const n: f64 = @floatFromInt(self.block);
        const distance = @as(f64, @floatFromInt(center)) - self.state.reader;
        const ahead = if (distance <= 0)
            distance
        else if (distance <= travel)
            distance * n / travel
        else
            n + (distance - travel) / to;
        return self.state.position + @as(i64, @intFromFloat(@round(ahead)));
    }

    /// Adds one long frame and the short frames leading up to it.
    fn synthesize(self: *Shifter, source: *const Source, travel: f64, to: f64) void {
        const s = &self.state;
        const step: i64 = @intCast(self.hop(to));
        const short_step = @divExact(step, short_per_long);
        const center = s.center + step;
        const input = self.inputAt(center, travel, to);
        const settling = s.ratio == 1 and to == 1 and self.target == 1;
        const spacing = input - s.input;
        // The stretch between these frames, which differs from the ratio while
        // it is changing.
        const actual = if (spacing > 0) @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(spacing)) else to;
        var frame = Band.Frame{
            .source = source,
            .input = input,
            .step = step,
            .stretch = std.math.clamp(actual, to / 1.5, to * 1.5),
            // Leave out what the resampler would fold into the audible range.
            .limit = if (settling) 0.5 else @min(band_limit, 0.49 / @max(to, self.target)),
        };

        self.long.advance(frame, null);
        var exact = settling and self.long.relax(s.settled > 0);
        self.long.add(frame, center, self.stretched);

        frame.step = short_step;
        for (1..short_per_long + 1) |j| {
            const i: i64 = @intCast(j);
            frame.input = s.input + @divFloor(spacing * i, short_per_long);
            self.short.advance(frame, if (j == short_per_long) &self.long else null);
            if (j == short_per_long and settling and !self.short.relax(s.settled > 0)) exact = false;
            self.short.add(frame, s.center + short_step * i, self.stretched);
        }
        s.settled = if (exact) s.settled + 1 else 0;
        s.center = center;
        s.input = input;
    }

    // MARK: Snapshots

    fn save(self: *Shifter) void {
        const s = &self.snapshots[self.snapshot_head];
        self.snapshot_head = (self.snapshot_head + 1) % snapshot_count;
        s.state = self.state;
        s.valid = true;
        if (!self.state.active) return;
        var rest = self.long.save(s.data);
        rest = self.short.save(rest);
        for (self.stretched) |live| {
            const len = self.extent();
            @memcpy(rest[0..len], live[0..len]);
            rest = rest[len..];
        }
    }

    fn restore(self: *Shifter, s: *const Snapshot) void {
        self.state = s.state;
        if (!self.state.active) return;
        var rest: []const f32 = self.long.restore(s.data, self.state.input);
        rest = self.short.restore(rest, self.state.input);
        for (self.stretched) |live| {
            const len = self.extent();
            @memcpy(live[0..len], rest[0..len]);
            @memset(live[len..], 0);
            rest = rest[len..];
        }
    }

    /// Length of `stretched` that frames have written to.
    fn extent(self: *const Shifter) usize {
        return @as(usize, @intCast(self.state.center)) + self.long.window.len / 2;
    }

    const Snapshot = struct { valid: bool = false, state: State = .{}, data: []f32 };
};

/// One resolution of the vocoder, covering part of the spectrum.
const Band = struct {
    fft: Fft,
    window: []f32,
    /// Bins from `low` to `high` belong to this band; `mask` is its share of each.
    low: usize = 0,
    high: usize,
    mask: []f32,
    /// Bins from `low` to `joint` are also in the band below.
    joint: usize = 0,

    /// Input position of the current frame.
    input: i64 = 0,
    now: Spectra,
    /// False when `now` must be recomputed from `input`.
    now_valid: bool = false,
    prev: Spectra,
    before: Spectra,

    rot_re: []f32,
    rot_im: []f32,
    power: []f32,

    next_re: []f32,
    next_im: []f32,
    next_power: []f32,
    turn_re: []f32,
    turn_im: []f32,
    frame: [2][]f32,
    padded: []f32,
    queue: BucketQueue,
    norm: f32,

    /// Real and imaginary parts for each channel.
    const Spectra = [4][]f32;

    const Frame = struct {
        source: *const Source,
        input: i64,
        step: i64,
        stretch: f64,
        /// Highest frequency to keep, as a fraction of the sample rate.
        limit: f64,
    };

    fn init(a: std.mem.Allocator, window_len: usize) !Band {
        const fft_len = try std.math.ceilPowerOfTwo(usize, 2 * window_len);
        const bins = fft_len / 2 + 1;
        const window = try a.alloc(f32, window_len);
        var energy: f64 = 0;
        for (window, 0..) |*w, i| {
            const x = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(window_len));
            const value = 0.5 - 0.5 * @cos(x);
            w.* = @floatCast(value);
            energy += value * value;
        }
        const mask = try a.alloc(f32, bins);
        @memset(mask, 1);
        var self = Band{
            .fft = try Fft.init(a, fft_len),
            .window = window,
            .high = bins,
            .mask = mask,
            .now = undefined,
            .prev = undefined,
            .before = undefined,
            .rot_re = try a.alloc(f32, bins),
            .rot_im = try a.alloc(f32, bins),
            .power = try a.alloc(f32, bins),
            .next_re = try a.alloc(f32, bins),
            .next_im = try a.alloc(f32, bins),
            .next_power = try a.alloc(f32, bins),
            .turn_re = try a.alloc(f32, bins + lanes),
            .turn_im = try a.alloc(f32, bins + lanes),
            .frame = .{ try a.alloc(f32, window_len), try a.alloc(f32, window_len) },
            .padded = try a.alloc(f32, fft_len),
            .queue = try BucketQueue.init(a, 2 * bins),
            .norm = @floatCast(1.0 / energy),
        };
        for (0..4) |i| {
            self.now[i] = try a.alloc(f32, bins);
            self.prev[i] = try a.alloc(f32, bins);
            self.before[i] = try a.alloc(f32, bins);
        }
        return self;
    }

    fn reset(self: *Band, input: i64) void {
        @memset(self.rot_re, 1);
        @memset(self.rot_im, 0);
        @memset(self.power, 0);
        self.input = input;
        self.now_valid = false;
    }

    fn stateLen(self: *const Band) usize {
        return 3 * (self.high - self.low);
    }

    fn save(self: *const Band, out: []f32) []f32 {
        const n = self.high - self.low;
        @memcpy(out[0..n], self.rot_re[self.low..self.high]);
        @memcpy(out[n..][0..n], self.rot_im[self.low..self.high]);
        @memcpy(out[2 * n ..][0..n], self.power[self.low..self.high]);
        return out[3 * n ..];
    }

    fn restore(self: *Band, in: []const f32, input: i64) []const f32 {
        const n = self.high - self.low;
        @memcpy(self.rot_re[self.low..self.high], in[0..n]);
        @memcpy(self.rot_im[self.low..self.high], in[n..][0..n]);
        @memcpy(self.power[self.low..self.high], in[2 * n ..][0..n]);
        self.input = input;
        self.now_valid = false;
        return in[3 * n ..];
    }

    /// Moves to the next frame and works out its rotations. `below` is the
    /// neighboring band at the same instant; its phases are adopted where the
    /// bands overlap, so a tone on the boundary adds up instead of canceling.
    fn advance(self: *Band, frame: Frame, below: ?*const Band) void {
        if (!self.now_valid) self.analyze(frame.source, self.input, &self.now);
        std.mem.swap(Spectra, &self.now, &self.prev);
        self.analyze(frame.source, frame.input, &self.now);
        self.now_valid = true;
        self.measurePower();

        if (frame.input - frame.step == self.input) {
            // Unstretched: rotations carry over unchanged.
            std.mem.swap([]f32, &self.power, &self.next_power);
        } else {
            self.analyze(frame.source, frame.input - frame.step, &self.before);
            self.turnInTime();
            self.turnAcrossBins(@floatCast(frame.stretch - 1));
            self.spread(below);
        }
        self.input = frame.input;
    }

    /// Spectra of both channels around `center`, with phase measured at `center`.
    fn analyze(self: *Band, source: *const Source, center: i64, out: *const Spectra) void {
        const half = self.window.len / 2;
        source.copy(center - @as(i64, @intCast(half)), self.frame[0], self.frame[1]);
        const tail = self.padded.len - half;
        for (self.frame, 0..) |frame, channel| {
            for (self.padded[0..half], frame[half..], self.window[half..]) |*p, x, w| p.* = x * w;
            @memset(self.padded[half..tail], 0);
            for (self.padded[tail..], frame[0..half], self.window[0..half]) |*p, x, w| p.* = x * w;
            self.fft.forward(self.padded, out[2 * channel], out[2 * channel + 1]);
        }
    }

    /// Both channels' power, used only to order the bins. Each bin takes the
    /// largest value next to it, which bridges the nulls between a tone's side
    /// lobes. Otherwise the lobes are islands that never lock to their tone.
    fn measurePower(self: *Band) void {
        @setFloatMode(.optimized);
        const n = &self.now;
        const raw = self.turn_re[0..self.next_power.len];
        for (raw, n[0], n[1], n[2], n[3]) |*p, lr, li, rr, ri| p.* = lr * lr + li * li + rr * rr + ri * ri;
        const out = self.next_power;
        const last = out.len - 1;
        out[0] = @max(raw[0], raw[1]);
        out[last] = @max(raw[last - 1], raw[last]);
        for (out[1..last], raw[0 .. last - 1], raw[1..last], raw[2..]) |*o, a, b, c| o.* = @max(a, @max(b, c));
    }

    /// Advances rotations through time: the output moved `step` samples since the
    /// previous frame, so compare against the input that far back.
    fn turnInTime(self: *Band) void {
        @setFloatMode(.optimized);
        const p = &self.prev;
        const b = &self.before;
        for (self.low..self.high) |k| {
            const re = p[0][k] * b[0][k] + p[1][k] * b[1][k] + p[2][k] * b[2][k] + p[3][k] * b[3][k];
            const im = p[1][k] * b[0][k] - p[0][k] * b[1][k] + p[3][k] * b[2][k] - p[2][k] * b[3][k];
            const square = re * re + im * im;
            // Silence has no phase. Keep the rotation rather than losing it.
            const audible = square > 1e-36;
            const scale = 1.0 / @sqrt(if (audible) square else 1);
            const ur = if (audible) re * scale else 1;
            const ui = if (audible) im * scale else 0;
            const rr = self.rot_re[k];
            const ri = self.rot_im[k];
            self.rot_re[k] = rr * ur - ri * ui;
            self.rot_im[k] = rr * ui + ri * ur;
        }
    }

    /// The extra rotation from each bin to the next. Phase slope across frequency
    /// is an event's offset from the frame's center, so it stretches as well.
    fn turnAcrossBins(self: *Band, extra: f32) void {
        @setFloatMode(.optimized);
        const n = &self.now;
        const last = self.now[0].len - 1;
        var k = self.low;
        while (k < self.high) : (k += lanes) {
            // The final group is padded with whatever precedes the end.
            const at = @min(k, last - lanes);
            var re: V = @splat(0);
            var im: V = @splat(0);
            inline for (.{ 0, 2 }) |c| {
                const ar: V = n[c][at..][0..lanes].*;
                const ai: V = n[c + 1][at..][0..lanes].*;
                const br: V = n[c][at + 1 ..][0..lanes].*;
                const bi: V = n[c + 1][at + 1 ..][0..lanes].*;
                re += br * ar + bi * ai;
                im += bi * ar - br * ai;
            }
            // A real event lies inside the window, which is at most half the
            // transform, so its slope is under a quarter turn. Anything steeper is
            // the sign change between side lobes and must not be stretched.
            const turn = sinCos(atan(im, re) * @as(V, @splat(extra)));
            self.turn_re[at..][0..lanes].* = turn.cos;
            self.turn_im[at..][0..lanes].* = turn.sin;
        }
    }

    /// Phase gradient heap integration.
    fn spread(self: *Band, below: ?*const Band) void {
        const bins = self.now[0].len;
        const queue = &self.queue;
        queue.clear();
        const done = queue.done[0..bins];
        @memset(done[self.low..self.high], false);
        var remaining = self.high - self.low;
        for (self.low..self.high) |k| queue.push(@intCast(k), self.power[k]);
        if (below) |other| {
            const ratio = (other.now[0].len - 1) / (bins - 1);
            for (self.low..self.joint) |k| {
                self.next_re[k] = other.rot_re[k * ratio];
                self.next_im[k] = other.rot_im[k * ratio];
                done[k] = true;
                queue.push(@intCast(bins + k), self.next_power[k]);
            }
            remaining -= self.joint - self.low;
        }
        while (remaining > 0) {
            const node = queue.pop() orelse break;
            if (node < bins) {
                const k = node;
                if (done[k]) continue;
                done[k] = true;
                remaining -= 1;
                self.next_re[k] = self.rot_re[k];
                self.next_im[k] = self.rot_im[k];
                queue.push(@intCast(bins + k), self.next_power[k]);
                continue;
            }
            const k = node - bins;
            const re = self.next_re[k];
            const im = self.next_im[k];
            if (k + 1 < self.high and !done[k + 1]) {
                done[k + 1] = true;
                remaining -= 1;
                const tr = self.turn_re[k];
                const ti = self.turn_im[k];
                self.next_re[k + 1] = re * tr - im * ti;
                self.next_im[k + 1] = re * ti + im * tr;
                queue.push(@intCast(bins + k + 1), self.next_power[k + 1]);
            }
            if (k > self.low and !done[k - 1]) {
                done[k - 1] = true;
                remaining -= 1;
                const tr = self.turn_re[k - 1];
                const ti = -self.turn_im[k - 1];
                self.next_re[k - 1] = re * tr - im * ti;
                self.next_im[k - 1] = re * ti + im * tr;
                queue.push(@intCast(bins + k - 1), self.next_power[k - 1]);
            }
        }
        // Keep rotations at unit length.
        for (self.next_re[self.low..self.high], self.next_im[self.low..self.high]) |*re, *im| {
            const g = 1.5 - 0.5 * (re.* * re.* + im.* * im.*);
            re.* *= g;
            im.* *= g;
        }
        std.mem.swap([]f32, &self.rot_re, &self.next_re);
        std.mem.swap([]f32, &self.rot_im, &self.next_im);
        std.mem.swap([]f32, &self.power, &self.next_power);
    }

    /// With the shift back at zero, eases every rotation toward 1. Returns true
    /// once all of them are exactly 1.
    fn relax(self: *Band, already: bool) bool {
        if (already) return true;
        var worst: f32 = 0;
        const re = self.rot_re[self.low..self.high];
        const im = self.rot_im[self.low..self.high];
        for (re, im) |*r, *i| {
            const angle = std.math.atan2(i.*, r.*) * 0.6;
            worst = @max(worst, @abs(angle));
            r.* = @cos(angle);
            i.* = @sin(angle);
        }
        if (worst > 1e-3) return false;
        @memset(re, 1);
        @memset(im, 0);
        return true;
    }

    /// Adds this band's share of the current frame to the output.
    fn add(self: *Band, frame: Frame, center: i64, out: [2][]f32) void {
        @setFloatMode(.optimized);
        const half = self.window.len / 2;
        const tail = self.padded.len - half;
        const start: usize = @intCast(center - @as(i64, @intCast(half)));
        const top = @as(usize, @intFromFloat(frame.limit * @as(f64, @floatFromInt(self.fft.n)))) + 1;
        const high = @min(self.high, @max(self.low, top));
        const gain = self.norm * @as(f32, @floatFromInt(frame.step));
        const yr = self.turn_re[0..self.now[0].len];
        const yi = self.turn_im[0..self.now[0].len];
        for (out, 0..) |stretched, channel| {
            const re = self.now[2 * channel];
            const im = self.now[2 * channel + 1];
            @memset(yr[0..self.low], 0);
            @memset(yi[0..self.low], 0);
            for (self.low..high) |k| {
                const g = gain * self.mask[k];
                yr[k] = g * (re[k] * self.rot_re[k] - im[k] * self.rot_im[k]);
                yi[k] = g * (re[k] * self.rot_im[k] + im[k] * self.rot_re[k]);
            }
            @memset(yr[high..], 0);
            @memset(yi[high..], 0);
            self.fft.inverse(yr, yi, self.padded);
            for (stretched[start..][0..half], self.padded[tail..], self.window[0..half]) |*s, x, w| s.* += x * w;
            for (stretched[start + half ..][0..half], self.padded[0..half], self.window[half..]) |*s, x, w| s.* += x * w;
        }
    }
};

/// Divides the spectrum at `cutoff` (a fraction of the sample rate) so that the
/// two bands add up to exactly the input when neither is rotated.
///
/// Windowing a frame twice multiplies a mask's impulse response by the window's
/// autocorrelation, which differs between the bands. The upper mask makes up for
/// the difference, and is one minus the lower one apart from that.
fn joinBands(a: std.mem.Allocator, long: *Band, short: *Band, cutoff: f64, reach: usize) !void {
    const response = try a.alloc(f64, reach + 1);
    for (response, 0..) |*h, i| {
        const x: f64 = @floatFromInt(i);
        const sinc = if (i == 0) 2 * cutoff else @sin(2 * std.math.pi * cutoff * x) / (std.math.pi * x);
        h.* = sinc * kaiser(x / @as(f64, @floatFromInt(reach + 1)), 7.0);
    }
    const long_table = try cosineTable(a, long.fft.n);
    var lowest: usize = 0;
    for (0..long.mask.len) |k| {
        const share = cosineSum(response, k, long_table);
        long.mask[k] = @floatCast(share);
        if (@abs(share) > 1e-5) lowest = k;
    }
    long.high = @min(long.mask.len, lowest + 2);
    @memset(long.mask[long.high..], 0);

    const compensated = try a.alloc(f64, reach + 1);
    for (compensated, response, 0..) |*c, h, lag| {
        c.* = h * autocorrelation(long.window, lag) / autocorrelation(short.window, lag);
    }
    const short_table = try cosineTable(a, short.fft.n);
    short.low = short.mask.len;
    short.joint = 0;
    for (0..short.mask.len) |k| {
        const share = cosineSum(compensated, k, short_table);
        short.mask[k] = @floatCast(1 - share);
        if (@abs(1 - share) > 1e-5) short.low = @min(short.low, k);
        if (@abs(share) > 1e-3) short.joint = k + 1;
    }
    short.low = short.low -| 1;
    @memset(short.mask[0..short.low], 0);
}

/// One cycle of a cosine in `n` steps. Computing each value on the spot instead
/// would take a noticeable part of a second.
fn cosineTable(a: std.mem.Allocator, n: usize) ![]f64 {
    const table = try a.alloc(f64, n);
    for (table, 0..) |*c, i| c.* = @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)));
    return table;
}

fn cosineSum(half_response: []const f64, bin: usize, table: []const f64) f64 {
    var sum = half_response[0];
    var at: usize = 0;
    for (half_response[1..]) |h| {
        at = (at + bin) & (table.len - 1);
        sum += 2 * h * table[at];
    }
    return sum;
}

/// Normalized to 1 at lag 0.
fn autocorrelation(window: []const f32, lag: usize) f64 {
    var at: f64 = 0;
    var zero: f64 = 0;
    for (window) |w| zero += @as(f64, w) * w;
    for (window[0 .. window.len - lag], window[lag..]) |x, y| at += @as(f64, x) * y;
    return at / zero;
}

/// Moves most of the way to the target each block: a knob glides, a step takes
/// about 50 ms.
fn glide(from: f64, target: f64) f64 {
    const next = from * std.math.pow(f64, target / from, 0.4);
    return if (@abs(@log2(target / next)) < 0.5 / 1200.0) target else next;
}

fn makeKernel(allocator: std.mem.Allocator) ![]f32 {
    const kernel = try allocator.alloc(f32, (phases + 1) * taps);
    for (0..phases + 1) |p| {
        const offset = @as(f64, @floatFromInt(p)) / phases;
        const row = kernel[p * taps ..][0..taps];
        var sum: f64 = 0;
        for (row, 0..) |*h, i| {
            const x = @as(f64, @floatFromInt(i)) - (taps / 2 - 1) - offset;
            const sinc = if (@abs(x) < 1e-9) 1.0 else if (x == @round(x)) 0.0 else @sin(std.math.pi * x) / (std.math.pi * x);
            const value = sinc * kaiser(x / (taps / 2), 9.0);
            h.* = @floatCast(value);
            sum += value;
        }
        for (row) |*h| h.* = @floatCast(h.* / sum);
    }
    return kernel;
}

/// Max-priority queue keyed on magnitude, exact to about 0.1 dB, O(1) per operation.
const BucketQueue = struct {
    const shift = 18;
    const buckets = 1 << (31 - shift);
    const none = std.math.maxInt(u32);

    heads: []u32,
    links: []u32,
    done: []bool,
    top: usize = 0,

    fn init(allocator: std.mem.Allocator, nodes: usize) !BucketQueue {
        return .{
            .heads = try allocator.alloc(u32, buckets),
            .links = try allocator.alloc(u32, nodes),
            .done = try allocator.alloc(bool, nodes),
        };
    }

    fn clear(self: *BucketQueue) void {
        @memset(self.heads, none);
        self.top = 0;
    }

    /// `priority` is finite and not negative; its float bits sort like its value.
    fn push(self: *BucketQueue, node: u32, priority: f32) void {
        const bucket = (@as(u32, @bitCast(priority)) & 0x7fff_ffff) >> shift;
        self.links[node] = self.heads[bucket];
        self.heads[bucket] = node;
        self.top = @max(self.top, bucket);
    }

    fn pop(self: *BucketQueue) ?u32 {
        while (self.heads[self.top] == none) {
            if (self.top == 0) return null;
            self.top -= 1;
        }
        const node = self.heads[self.top];
        self.heads[self.top] = self.links[node];
        return node;
    }
};

/// atan(y / x), in -pi/2 to pi/2. Largest error is about 1e-5 radians.
fn atan(y: V, x: V) V {
    @setFloatMode(.optimized);
    const ax = @abs(x);
    const ay = @abs(y);
    const a = @min(ax, ay) / (@max(ax, ay) + @as(V, @splat(1e-30)));
    const s = a * a;
    var r: V = @splat(-0.01172120);
    inline for (.{ 0.05265332, -0.11643287, 0.19354346, -0.33262347, 0.99997726 }) |c| r = r * s + @as(V, @splat(c));
    r *= a;
    r = @select(f32, ay > ax, @as(V, @splat(std.math.pi / 2.0)) - r, r);
    return @select(f32, (y < @as(V, @splat(0))) != (x < @as(V, @splat(0))), -r, r);
}

fn sinCos(x: V) struct { sin: V, cos: V } {
    @setFloatMode(.optimized);
    const tau: V = @splat(2.0 * std.math.pi);
    const wrapped = x - tau * @round(x / tau);
    // Work at half the angle, then double it.
    const h = wrapped * @as(V, @splat(0.5));
    const h2 = h * h;
    var s: V = @splat(2.7557319e-6);
    inline for (.{ -1.9841270e-4, 8.3333333e-3, -1.6666667e-1, 1.0 }) |c| s = s * h2 + @as(V, @splat(c));
    s *= h;
    var c: V = @splat(-2.7557319e-7);
    inline for (.{ 2.4801587e-5, -1.3888889e-3, 4.1666667e-2, -0.5, 1.0 }) |k| c = c * h2 + @as(V, @splat(k));
    return .{ .sin = @as(V, @splat(2)) * s * c, .cos = @as(V, @splat(1)) - @as(V, @splat(2)) * s * s };
}

const testing = std.testing;

/// Feeds a signal through a shifter, switching to `changed` cents at `change_at`.
const Bench = struct {
    source: Source,
    shifter: Shifter,

    fn init(rate: f64, left: []const f32, right: []const f32) !Bench {
        var source = try Source.init(testing.allocator, left.len);
        errdefer source.deinit();
        source.reset(0);
        source.append(left, right);
        return .{ .source = source, .shifter = try Shifter.init(testing.allocator, rate) };
    }

    fn deinit(self: *Bench) void {
        self.shifter.deinit();
        self.source.deinit();
    }

    /// Renders whole blocks from the shifter's position until `left` is full.
    fn render(self: *Bench, left: []f32, right: []f32) void {
        const block = self.shifter.block;
        var at: usize = 0;
        while (at + block <= left.len) : (at += block) {
            self.shifter.render(&self.source, left[at..][0..block], right[at..][0..block]);
        }
    }
};

const Signal = struct {
    left: []f32,
    right: []f32,

    fn init(len: usize) !Signal {
        const left = try testing.allocator.alloc(f32, len);
        errdefer testing.allocator.free(left);
        return .{ .left = left, .right = try testing.allocator.alloc(f32, len) };
    }

    fn deinit(self: Signal) void {
        testing.allocator.free(self.left);
        testing.allocator.free(self.right);
    }

    fn fillNoise(self: Signal) void {
        var random = std.Random.DefaultPrng.init(1);
        for (self.left, self.right) |*l, *r| {
            l.* = random.random().floatNorm(f32) * 0.1;
            r.* = 0.5 * l.* + random.random().floatNorm(f32) * 0.05;
        }
    }
};

test "zero cents is bit exact" {
    for ([_]f64{ 44100, 48000, 96000 }) |rate| {
        const in = try Signal.init(65536);
        defer in.deinit();
        const out = try Signal.init(65536);
        defer out.deinit();
        in.fillNoise();
        var bench = try Bench.init(rate, in.left, in.right);
        defer bench.deinit();
        bench.render(out.left, out.right);
        try testing.expectEqualSlices(f32, in.left, out.left);
        try testing.expectEqualSlices(f32, in.right, out.right);
    }
}

test "a shifted sine is pure, in tune and at the same level" {
    for ([_]f64{ 48000, 96000 }) |rate| {
        for ([_]f64{ 55, 440, 5000 }) |hz| {
            for ([_]f64{ -1200, -300, 100, 700, 1200 }) |cents| {
                const seconds: usize = @intFromFloat(2 * rate);
                const in = try Signal.init(seconds);
                defer in.deinit();
                const out = try Signal.init(seconds);
                defer out.deinit();
                for (in.left, in.right, 0..) |*l, *r, i| {
                    l.* = @floatCast(0.5 * @sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / rate));
                    r.* = -l.*;
                }
                var bench = try Bench.init(rate, in.left, in.right);
                defer bench.deinit();
                bench.shifter.setCents(cents);
                bench.shifter.reset(0);
                bench.render(out.left, out.right);
                const span = seconds / 4;
                const fit = fitSine(out.left[seconds / 2 ..][0..span], hz * @exp2(cents / 1200) / rate);
                try testing.expectApproxEqAbs(@as(f64, 0.5), fit.amplitude, 0.001);
                // Everything that is not the expected tone, relative to it.
                try testing.expect(fit.residual_db < -65);
                for (out.left[seconds / 2 ..][0..span], out.right[seconds / 2 ..][0..span]) |l, r| {
                    try testing.expectApproxEqAbs(-l, r, 1e-6);
                }
            }
        }
    }
}

test "events keep their time and stay sharp" {
    for ([_]f64{ -700, 100, 1200 }) |cents| {
        const in = try Signal.init(65536);
        defer in.deinit();
        const out = try Signal.init(65536);
        defer out.deinit();
        @memset(in.left, 0);
        @memset(in.right, 0);
        const at = 40000;
        in.left[at] = 1;
        in.right[at] = 1;
        var bench = try Bench.init(48000, in.left, in.right);
        defer bench.deinit();
        bench.shifter.setCents(cents);
        bench.shifter.reset(0);
        bench.render(out.left, out.right);
        var near: f64 = 0;
        var all: f64 = 0;
        for (out.left, 0..) |x, i| {
            all += x * x;
            if (i + 24 >= at and i <= at + 24) near += x * x;
        }
        try testing.expect(near > 0.95 * all);
    }
}

test "rewinding repeats exactly and a new shift joins without a click" {
    const len = 96 * block_len;
    const in = try Signal.init(len);
    defer in.deinit();
    const out = try Signal.init(len);
    defer out.deinit();
    const again = try Signal.init(len);
    defer again.deinit();
    for (in.left, in.right, 0..) |*l, *r, i| {
        l.* = @floatCast(0.5 * @sin(2 * std.math.pi * 220.0 * @as(f64, @floatFromInt(i)) / 48000.0));
        r.* = l.*;
    }
    // From bypass and from an existing shift, to a shift and back to none.
    for ([_][2]f64{ .{ 0, 300 }, .{ 300, 700 }, .{ 300, 0 }, .{ -1200, 1200 } }) |cents| {
        var bench = try Bench.init(48000, in.left, in.right);
        defer bench.deinit();
        bench.shifter.setCents(cents[0]);
        bench.shifter.reset(0);
        const split = 40 * block_len;
        const head = 64 * block_len;
        bench.render(out.left[0..head], out.right[0..head]);

        try testing.expect(bench.shifter.rewind(split));
        bench.render(again.left[split..head], again.right[split..head]);
        try testing.expectEqualSlices(f32, out.left[split..head], again.left[split..head]);

        try testing.expect(bench.shifter.rewind(split));
        bench.shifter.setCents(cents[1]);
        bench.render(out.left[split..], out.right[split..]);
        // A click is a jump in curvature that a sine at these pitches never has.
        // The ends are left out because the sine starts and stops abruptly there.
        const top = 220.0 * @exp2(@max(cents[0], cents[1]) / 1200);
        const curve = 0.5 * std.math.pow(f64, 2 * std.math.pi * top / 48000.0, 2);
        var worst: f64 = 0;
        for (out.left[split / 2 .. len - 16 * block_len], 0..) |x, i| {
            const next = out.left[split / 2 + i + 1];
            const after = out.left[split / 2 + i + 2];
            worst = @max(worst, @abs(@as(f64, after) - 2 * @as(f64, next) + x));
        }
        try testing.expect(worst < 1.1 * curve);
        try testing.expect(!bench.shifter.rewind(split - 1));
        try testing.expect(!bench.shifter.rewind(0));
    }
}

/// Least-squares fit of a sine at `frequency` cycles per sample.
fn fitSine(x: []const f32, frequency: f64) struct { amplitude: f64, residual_db: f64 } {
    var m: [3]f64 = .{ 0, 0, 0 };
    var v: [2]f64 = .{ 0, 0 };
    for (x, 0..) |s, i| {
        const angle = 2 * std.math.pi * frequency * @as(f64, @floatFromInt(i));
        const c = @cos(angle);
        const d = @sin(angle);
        m[0] += c * c;
        m[1] += c * d;
        m[2] += d * d;
        v[0] += c * s;
        v[1] += d * s;
    }
    const det = m[0] * m[2] - m[1] * m[1];
    const a = (v[0] * m[2] - v[1] * m[1]) / det;
    const b = (v[1] * m[0] - v[0] * m[1]) / det;
    var rest: f64 = 0;
    var total: f64 = 0;
    for (x, 0..) |s, i| {
        const angle = 2 * std.math.pi * frequency * @as(f64, @floatFromInt(i));
        const fit = a * @cos(angle) + b * @sin(angle);
        rest += (s - fit) * (s - fit);
        total += fit * fit;
    }
    return .{ .amplitude = @sqrt(a * a + b * b), .residual_db = 10 * std.math.log10(rest / total) };
}
