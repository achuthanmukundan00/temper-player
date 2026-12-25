//! Audio on its way to the output device.
//!
//! The engine thread renders ahead into a ring, and the device's callback reads
//! from it. Samples are addressed by an index that only grows: a seek or a new
//! track replaces audio that has not been played yet. Every index is therefore
//! heard once, at a known time, which is what the meters synchronize to.
//!
//! Threads: `callback` runs on the device's thread and never blocks. `positionAt`,
//! `copy` and the plain atomics may be used from anywhere. Everything else
//! belongs to the engine thread.

const std = @import("std");
const Deck = @import("deck.zig").Deck;
const Limiter = @import("limiter.zig").Limiter;

const Atomic = std.atomic.Value;
const never = std.math.maxInt(i64);

pub const Stream = struct {
    allocator: std.mem.Allocator,
    sample_rate: f64,
    left: []f32,
    right: []f32,
    mask: usize,

    // Engine thread.
    deck: Deck,
    /// Stream index of the deck's sample 0.
    offset: i64 = 0,
    /// The deck was restarted and has not reached the ring yet.
    cued: bool = false,
    block_left: []f32,
    block_right: []f32,
    fade_len: usize,

    // Written by the engine thread, read by the callback.
    written: Atomic(i64) = .init(0),
    /// Where the last track ends, once that is known.
    finish: Atomic(i64) = .init(never),
    playing: Atomic(bool) = .init(false),
    volume: Atomic(f32) = .init(1),
    mono: Atomic(bool) = .init(false),

    // Written by the callback.
    read: Atomic(i64) = .init(0),
    /// Nothing is being consumed and nothing will be until `playing` is set.
    idle: Atomic(bool) = .init(true),
    callbacks: Atomic(u32) = .init(0),
    underruns: Atomic(u32) = .init(0),
    largest_callback: Atomic(u32) = .init(512),
    /// Lowest limiter gain since it was last collected.
    lowest_gain: Atomic(f32) = .init(1),
    clock: Clock = .{},

    // Callback thread only.
    fade: f32 = 0,
    gain: f32 = 1,
    /// Volume each announced sample was measured with.
    gains: []f32,
    limiter: Limiter,

    pub fn create(allocator: std.mem.Allocator, sample_rate: f64) !*Stream {
        const self = try allocator.create(Stream);
        errdefer allocator.destroy(self);
        // Two seconds behind for the meters, even through a wireless speaker.
        const capacity = try std.math.ceilPowerOfTwo(usize, @intFromFloat(2.6 * sample_rate));
        var deck = try Deck.init(allocator, sample_rate);
        errdefer deck.deinit();
        deck.reset(0, 0);
        var limiter = try Limiter.init(allocator, sample_rate);
        errdefer limiter.deinit(allocator);
        const samples = try allocator.alloc(f32, 2 * capacity + 2 * deck.shifter.block);
        errdefer allocator.free(samples);
        @memset(samples, 0);
        const rest = samples[2 * capacity ..];
        self.* = .{
            .allocator = allocator,
            .sample_rate = sample_rate,
            .left = samples[0..capacity],
            .right = samples[capacity..][0..capacity],
            .mask = capacity - 1,
            .deck = deck,
            .block_left = rest[0..deck.shifter.block],
            .block_right = rest[deck.shifter.block..],
            .fade_len = @intFromFloat(0.010 * sample_rate),
            .gains = try allocator.alloc(f32, try std.math.ceilPowerOfTwo(usize, limiter.reach + 1)),
            .limiter = limiter,
        };
        return self;
    }

    /// The device must have stopped calling back.
    pub fn destroy(self: *Stream) void {
        const allocator = self.allocator;
        self.deck.deinit();
        self.limiter.deinit(allocator);
        allocator.free(self.gains);
        allocator.free(self.left.ptr[0 .. 2 * self.left.len + 2 * self.block_left.len]);
        allocator.destroy(self);
    }

    // MARK: Engine thread

    /// Starts over with different audio. What is already in the ring keeps
    /// playing until `pump` has the new audio ready. The first appended sample
    /// lies `preroll` samples before the point where playback will begin.
    pub fn cue(self: *Stream, preroll: usize) void {
        self.deck.reset(0, @intCast(preroll));
        self.cued = true;
    }

    /// Forgets appended audio from `count` samples after the cue onward, so
    /// something else can follow. False if it has been rendered already.
    pub fn truncate(self: *Stream, count: i64) bool {
        const deck = &self.deck;
        const used = deck.shifter.state.position + @as(i64, @intCast(deck.shifter.lookahead()));
        if (count < used or count > deck.source.end) return false;
        deck.source.truncate(count);
        deck.ended = false;
        return true;
    }

    pub fn setCents(self: *Stream, cents: f64) void {
        const before = self.deck.shifter.target;
        self.deck.shifter.setCents(cents);
        if (self.cued or self.deck.shifter.target == before) return;
        // Apply it to what was rendered ahead, as soon as is safe.
        const block: i64 = @intCast(self.deck.shifter.block);
        const from = @divFloor(self.earliestChange() - self.offset + block - 1, block) * block;
        if (from >= self.deck.shifter.state.position) return;
        self.written.store(from + self.offset, .release);
        if (!self.deck.shifter.rewind(from)) {
            // Too far back to be remembered, which needs an enormous device
            // buffer. The new pitch arrives with the next rendered block.
            self.written.store(self.deck.shifter.state.position + self.offset, .release);
        }
    }

    /// Renders until the ring is `ahead` samples in front of the reader or there
    /// is nothing left to render. Returns true while more input would help.
    pub fn pump(self: *Stream, ahead: usize) bool {
        const deck = &self.deck;
        if (self.cued) {
            if (!deck.render(self.block_left, self.block_right)) return true;
            self.splice();
        }
        while (true) {
            const at = deck.shifter.state.position + self.offset;
            const goal = self.read.load(.acquire) + @as(i64, @intCast(@max(ahead, 2 * self.margin())));
            const last = if (deck.ended) deck.source.end + self.offset else never;
            self.finish.store(last, .release);
            if (at >= @min(goal, last)) return false;
            if (!deck.render(self.block_left, self.block_right)) return true;
            self.put(at);
            self.written.store(at + @as(i64, @intCast(self.block_left.len)), .release);
        }
    }

    /// Puts the first block of new audio in place, fading over from the old.
    fn splice(self: *Stream) void {
        self.finish.store(never, .release);
        const old_end = self.written.load(.monotonic);
        const at = self.earliestChange();
        self.written.store(at, .release);
        const audible = !self.idle.load(.acquire);
        if (audible) {
            const len: f32 = @floatFromInt(self.fade_len);
            for (0..@min(self.fade_len, self.block_left.len)) |i| {
                const index = at + @as(i64, @intCast(i));
                const in = (@as(f32, @floatFromInt(i)) + 0.5) / len;
                const out: f32 = if (index < old_end) 1 - in else 0;
                const old = self.slot(index);
                self.block_left[i] = self.block_left[i] * in + self.left[old] * out;
                self.block_right[i] = self.block_right[i] * in + self.right[old] * out;
            }
        }
        self.offset = at;
        self.cued = false;
        self.put(at);
        self.written.store(at + @as(i64, @intCast(self.block_left.len)), .release);
    }

    fn put(self: *Stream, at: i64) void {
        // The final block runs past the end of the last track.
        const end = if (self.deck.ended) self.deck.source.end + self.offset else never;
        for (self.block_left, self.block_right, 0..) |l, r, i| {
            const index = at + @as(i64, @intCast(i));
            const s = self.slot(index);
            self.left[s] = if (index < end) l else 0;
            self.right[s] = if (index < end) r else 0;
        }
    }

    /// First index that can still be rewritten without racing the callback.
    fn earliestChange(self: *const Stream) i64 {
        const read = self.read.load(.acquire);
        if (self.idle.load(.acquire)) return read;
        return @max(read, @min(self.written.load(.monotonic), read + @as(i64, @intCast(self.margin()))));
    }

    fn margin(self: *const Stream) usize {
        const callback_len = self.largest_callback.load(.monotonic);
        return 2 * callback_len + self.limiter.reach + self.fade_len + self.deck.shifter.block;
    }

    /// Call after the device stopped, so changes no longer wait for a callback.
    pub fn detach(self: *Stream) void {
        self.fade = 0;
        self.idle.store(true, .release);
    }

    pub fn setPlaying(self: *Stream, playing: bool) void {
        if (playing) self.idle.store(false, .release);
        self.playing.store(playing, .release);
    }

    // MARK: Any thread

    /// Copies audio around `at`. Whatever is not there reads as silence.
    pub fn copy(self: *const Stream, at: i64, left: []f32, right: []f32) void {
        const end = self.written.load(.acquire);
        const begin = end - @as(i64, @intCast(self.left.len)) + @as(i64, @intCast(4 * self.block_left.len));
        for (left, right, 0..) |*l, *r, i| {
            const index = at + @as(i64, @intCast(i));
            const inside = index >= begin and index < end;
            const s = self.slot(index);
            l.* = if (inside) self.left[s] else 0;
            r.* = if (inside) self.right[s] else 0;
        }
    }

    /// Index leaving the device at `seconds`, on the host clock.
    pub fn positionAt(self: *const Stream, seconds: f64) f64 {
        return self.clock.lookup(seconds, self.sample_rate) orelse
            @floatFromInt(self.read.load(.acquire));
    }

    pub fn takeLowestGain(self: *Stream) f32 {
        return self.lowest_gain.swap(1, .monotonic);
    }

    // MARK: Device thread

    /// `seconds` is when the first sample reaches the device. Returns whether
    /// anything but silence was produced.
    pub fn callback(self: *Stream, left: []f32, right: []f32, seconds: f64) bool {
        _ = self.callbacks.fetchAdd(1, .monotonic);
        if (left.len > self.largest_callback.load(.monotonic)) {
            self.largest_callback.store(@intCast(left.len), .monotonic);
        }
        const start = self.read.load(.monotonic);
        const playing = self.playing.load(.acquire);
        const written = self.written.load(.acquire);
        const finish = self.finish.load(.acquire);
        const used = self.play(left, right, start, playing, @min(written, finish), written >= finish);
        @memset(left[used..], 0);
        @memset(right[used..], 0);
        if (self.mono.load(.monotonic)) {
            for (left, right) |*l, *r| {
                l.* = 0.5 * (l.* + r.*);
                r.* = l.*;
            }
        }
        self.clock.record(seconds, start, @intCast(used));
        self.read.store(start + @as(i64, @intCast(used)), .release);
        if (used == 0 and !playing) self.idle.store(true, .release);
        return used > 0;
    }

    /// Returns the number of samples taken from the ring.
    fn play(self: *Stream, left: []f32, right: []f32, start: i64, playing: bool, end: i64, complete: bool) usize {
        const reach: i64 = @intCast(self.limiter.reach);
        const fade_step = 1 / @as(f32, @floatFromInt(self.fade_len));
        const count: i64 = @intCast(left.len);
        const available = @max(0, end - start);
        // Fade out before running dry. Once dry, wait for a comfortable amount.
        const reserve = count + reach + @as(i64, @intCast(self.fade_len));
        const enough = complete or available >= if (self.fade > 0) reserve else reserve + count;
        if (playing and !enough and self.fade == 1) _ = self.underruns.fetchAdd(1, .monotonic);
        const rising = playing and enough;
        if (self.fade == 0) {
            if (!rising or available == 0) return 0;
            self.prime(start, end);
        }

        const target = self.volume.load(.monotonic);
        var lowest: f32 = 1;
        const usable: usize = @intCast(@min(available, count));
        for (left[0..usable], right[0..usable], 0..) |*l, *r, i| {
            const index = start + @as(i64, @intCast(i));
            self.announce(index + reach, end, target);
            self.fade = if (rising) @min(1, self.fade + fade_step) else @max(0, self.fade - fade_step);
            if (self.fade == 0) return i;
            const reduction = self.limiter.gain(index);
            lowest = @min(lowest, reduction);
            const g = self.gains[self.gainSlot(index)] * reduction * self.fade;
            const s = self.slot(index);
            l.* = self.left[s] * g;
            r.* = self.right[s] * g;
        }
        if (lowest < self.lowest_gain.load(.monotonic)) self.lowest_gain.store(lowest, .monotonic);
        // The last track ended: the next audio starts afresh.
        if (complete and available <= count) self.fade = 0;
        return usable;
    }

    /// Prepares to play from `start` after silence.
    fn prime(self: *Stream, start: i64, end: i64) void {
        self.limiter.reset();
        self.gain = self.volume.load(.monotonic);
        for (0..self.limiter.reach) |i| self.announce(start + @as(i64, @intCast(i)), end, self.gain);
        self.limiter.settle();
    }

    /// Shows the limiter a sample that will be played shortly.
    fn announce(self: *Stream, index: i64, end: i64, target: f32) void {
        const difference = target - self.gain;
        self.gain = if (@abs(difference) < 1e-5) target else self.gain + difference * @as(f32, @floatCast(200 / self.sample_rate));
        self.gains[self.gainSlot(index)] = self.gain;
        if (index >= end) return;
        const s = self.slot(index);
        self.limiter.look(index, self.gain * @max(@abs(self.left[s]), @abs(self.right[s])));
    }

    fn slot(self: *const Stream, index: i64) usize {
        return @as(usize, @truncate(@as(u64, @bitCast(index)))) & self.mask;
    }

    fn gainSlot(self: *const Stream, index: i64) usize {
        return @as(usize, @truncate(@as(u64, @bitCast(index)))) & (self.gains.len - 1);
    }
};

/// Remembers when each callback's audio reaches the device. Entries go back far
/// enough to answer for audio still traveling to a wireless speaker.
const Clock = struct {
    const size = 1024;

    entries: [size]Entry = @splat(.{}),
    next: Atomic(u32) = .init(0),

    const Entry = struct {
        seconds: Atomic(f64) = .init(0),
        index: Atomic(i64) = .init(0),
        count: Atomic(i64) = .init(0),
    };

    fn record(self: *Clock, seconds: f64, index: i64, count: i64) void {
        const n = self.next.load(.monotonic);
        const e = &self.entries[n % size];
        e.seconds.store(seconds, .monotonic);
        e.index.store(index, .monotonic);
        e.count.store(count, .monotonic);
        self.next.store(n +% 1, .release);
    }

    fn lookup(self: *const Clock, seconds: f64, sample_rate: f64) ?f64 {
        const next = self.next.load(.acquire);
        // The oldest entries may be overwritten while they are being read.
        const usable = @min(next, size - 8);
        if (usable == 0) return null;
        for (1..usable + 1) |back| {
            const e = &self.entries[(next -% @as(u32, @intCast(back))) % size];
            const began = e.seconds.load(.monotonic);
            if (began > seconds and back < usable) continue;
            const played = std.math.clamp((seconds - began) * sample_rate, 0, @as(f64, @floatFromInt(e.count.load(.monotonic))));
            return @as(f64, @floatFromInt(e.index.load(.monotonic))) + played;
        }
        unreachable;
    }
};

const testing = std.testing;

/// Plays a stream the way a device would, keeping everything that comes out.
const Bench = struct {
    const rate = 48000;
    const frames = 480;

    stream: *Stream,
    left: std.ArrayList(f32) = .empty,
    right: std.ArrayList(f32) = .empty,
    time: f64 = 100,

    fn init() !Bench {
        return .{ .stream = try Stream.create(testing.allocator, rate) };
    }

    fn deinit(self: *Bench) void {
        self.left.deinit(testing.allocator);
        self.right.deinit(testing.allocator);
        self.stream.destroy();
    }

    /// Appends `len` samples of a sine that is continuous across calls.
    fn feed(self: *Bench, len: usize, hz: f64, amplitude: f64, from: usize) void {
        var l: [512]f32 = undefined;
        var at: usize = 0;
        while (at < len) {
            const n = @min(l.len, len - at);
            for (l[0..n], from + at..) |*x, i| x.* = tone(i, hz, amplitude);
            std.debug.assert(self.stream.deck.append(l[0..n], l[0..n]) == n);
            at += n;
        }
    }

    fn step(self: *Bench) !void {
        const l = try self.left.addManyAsSlice(testing.allocator, frames);
        const r = try self.right.addManyAsSlice(testing.allocator, frames);
        _ = self.stream.callback(l, r, self.time);
        self.time += @as(f64, frames) / rate;
    }

    fn run(self: *Bench, callbacks: usize) !void {
        for (0..callbacks) |_| {
            _ = self.stream.pump(16800);
            try self.step();
        }
    }

    /// Largest jump between neighbors, which a click would dominate.
    fn largestStep(self: *const Bench, from: usize) f32 {
        var worst: f32 = 0;
        for (self.left.items[from .. self.left.items.len - 1], self.left.items[from + 1 ..]) |a, b| worst = @max(worst, @abs(b - a));
        return worst;
    }
};

fn tone(i: usize, hz: f64, amplitude: f64) f32 {
    return @floatCast(amplitude * @sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / Bench.rate));
}

test "audio passes through bit for bit once it has faded in" {
    var bench = try Bench.init();
    defer bench.deinit();
    bench.stream.cue(0);
    bench.feed(96000, 440, 0.9, 0);
    bench.stream.deck.ended = true;
    bench.stream.setPlaying(true);
    try bench.run(210);
    for (bench.left.items[480..96000], 480..) |x, i| try testing.expectEqual(tone(i, 440, 0.9), x);
    // Ends exactly at the last sample.
    for (bench.left.items[96000..]) |x| try testing.expectEqual(@as(f32, 0), x);
    try testing.expectEqual(@as(i64, 96000), bench.stream.read.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), bench.stream.underruns.load(.monotonic));
}

test "a seek replaces what was rendered ahead without a gap or a click" {
    var bench = try Bench.init();
    defer bench.deinit();
    bench.stream.cue(0);
    bench.feed(96000, 440, 0.5, 0);
    bench.stream.setPlaying(true);
    try bench.run(40);
    const before = bench.left.items.len;
    // The new position starts at another phase of the same tone.
    bench.stream.cue(4096);
    // Not enough yet: the old audio carries on.
    try testing.expect(bench.stream.pump(16800));
    try bench.step();
    bench.feed(96000, 440, 0.5, 200000);
    try bench.run(20);
    const at: usize = @intCast(bench.stream.offset);
    try testing.expect(at > before and at < before + 5000);
    for (bench.left.items[at + 480 ..], 480..) |x, i| try testing.expectEqual(tone(200000 + 4096 + i, 440, 0.5), x);
    try testing.expect(bench.largestStep(0) < 1.2 * 0.5 * 2 * std.math.pi * 440.0 / 48000.0);
}

test "pitch changes are heard promptly and without a click" {
    var bench = try Bench.init();
    defer bench.deinit();
    bench.stream.cue(0);
    bench.feed(180000, 440, 0.5, 0);
    bench.stream.setPlaying(true);
    try bench.run(50);
    const before = bench.left.items.len;
    bench.stream.setCents(1200);
    try bench.run(60);
    try testing.expect(bench.largestStep(0) < 1.1 * 0.5 * 2 * std.math.pi * 880.0 / 48000.0);
    // An octave up within a tenth of a second: twice the zero crossings.
    var crossings: usize = 0;
    const heard = bench.left.items[before + 4800 ..][0..9600];
    for (heard[0 .. heard.len - 1], heard[1..]) |a, b| crossings += @intFromBool(a < 0 and b >= 0);
    try testing.expectApproxEqAbs(@as(f64, 176), @as(f64, @floatFromInt(crossings)), 2);
}

test "pausing fades, holds the position and resumes there" {
    var bench = try Bench.init();
    defer bench.deinit();
    bench.stream.cue(0);
    bench.feed(96000, 440, 0.5, 0);
    bench.stream.setPlaying(true);
    try bench.run(30);
    bench.stream.setPlaying(false);
    try bench.run(5);
    try testing.expect(bench.stream.idle.load(.monotonic));
    const held = bench.stream.read.load(.monotonic);
    try testing.expectEqual(@as(f32, 0), bench.left.items[bench.left.items.len - 1]);
    try bench.run(100);
    try testing.expectEqual(held, bench.stream.read.load(.monotonic));
    try testing.expectEqual(@as(f64, @floatFromInt(held)), bench.stream.positionAt(bench.time));
    bench.stream.setPlaying(true);
    const resumed = bench.left.items.len;
    try bench.run(10);
    try testing.expectEqual(tone(@as(usize, @intCast(held)) + 1000, 440, 0.5), bench.left.items[resumed + 1000]);
    try testing.expect(bench.largestStep(0) < 1.2 * 0.5 * 2 * std.math.pi * 440.0 / 48000.0);
}

test "what comes next can be exchanged until it is rendered" {
    var bench = try Bench.init();
    defer bench.deinit();
    bench.stream.cue(0);
    bench.feed(48000, 440, 0.5, 0);
    bench.feed(20000, 100, 0.1, 0);
    bench.stream.deck.ended = true;
    bench.stream.setPlaying(true);
    try bench.run(10);
    try testing.expect(bench.stream.truncate(48000));
    bench.feed(20000, 440, 0.5, 48000);
    try bench.run(100);
    for (bench.left.items[480..], 480..) |x, i| {
        if (i < 48000) try testing.expectEqual(tone(i, 440, 0.5), x);
    }
    try testing.expectEqual(tone(50000, 440, 0.5), bench.stream.left[50000]);
    try testing.expect(!bench.stream.truncate(48000));
}

test "running dry fades out and recovers by itself" {
    var bench = try Bench.init();
    defer bench.deinit();
    bench.stream.cue(0);
    bench.feed(30000, 440, 0.5, 0);
    bench.stream.setPlaying(true);
    try bench.run(100);
    try testing.expectEqual(@as(u32, 1), bench.stream.underruns.load(.monotonic));
    const held: usize = @intCast(bench.stream.read.load(.monotonic));
    bench.feed(90000, 440, 0.5, 30000);
    const resumed = bench.left.items.len;
    try bench.run(30);
    // Nothing is skipped or repeated.
    try testing.expectEqual(tone(held + 5000, 440, 0.5), bench.left.items[resumed + 5000]);
    try testing.expect(bench.largestStep(0) < 1.2 * 0.5 * 2 * std.math.pi * 440.0 / 48000.0);
}

test "volume above full scale is limited, never clipped" {
    var bench = try Bench.init();
    defer bench.deinit();
    bench.stream.cue(0);
    bench.feed(150000, 100, 0.8, 0);
    bench.stream.volume.store(4, .monotonic);
    bench.stream.setPlaying(true);
    try bench.run(200);
    var top: f32 = 0;
    for (bench.left.items) |x| top = @max(top, @abs(x));
    try testing.expect(top <= 1.0000002 and top > 0.99);
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 3.2), bench.stream.takeLowestGain(), 0.01);
    // The waveform keeps its shape: a clipped sine would be flat around its top.
    const w = bench.left.items[48000..][0..480];
    const middle = std.mem.indexOfMax(f32, w);
    try testing.expect(w[middle -| 40] < 0.97 * w[middle]);
}

test "the clock follows what is audible, through pauses" {
    var bench = try Bench.init();
    defer bench.deinit();
    bench.stream.cue(0);
    bench.feed(96000, 440, 0.5, 0);
    bench.stream.setPlaying(true);
    try bench.run(20);
    // Callbacks run ahead of what is audible, so the past is what matters.
    try testing.expectApproxEqAbs(@as(f64, 4800.5), bench.stream.positionAt(100 + 4800.5 / 48000.0), 0.01);
    bench.stream.setPlaying(false);
    try bench.run(100);
    const held: f64 = @floatFromInt(bench.stream.read.load(.monotonic));
    try testing.expectApproxEqAbs(@as(f64, 4800), bench.stream.positionAt(100.1), 0.01);
    try testing.expectEqual(held, bench.stream.positionAt(bench.time + 5));
}

test "seeking while paused moves the position without a sound" {
    var bench = try Bench.init();
    defer bench.deinit();
    bench.stream.cue(0);
    bench.feed(48000, 440, 0.5, 0);
    bench.stream.setPlaying(true);
    try bench.run(20);
    bench.stream.setPlaying(false);
    try bench.run(5);
    const silent = bench.left.items.len;
    const held = bench.stream.read.load(.monotonic);
    bench.stream.cue(0);
    bench.feed(48000, 440, 0.5, 100000);
    try bench.run(5);
    try testing.expectEqual(held, bench.stream.offset);
    for (bench.left.items[silent..]) |x| try testing.expectEqual(@as(f32, 0), x);
    // The meters can already look at the new audio.
    var l: [4]f32 = undefined;
    var r: [4]f32 = undefined;
    bench.stream.copy(held + 1000, &l, &r);
    try testing.expectEqual(tone(101000, 440, 0.5), l[0]);
    bench.stream.setPlaying(true);
    try bench.run(5);
    try testing.expectEqual(tone(101000, 440, 0.5), bench.left.items[silent + 5 * Bench.frames + 1000]);
}
