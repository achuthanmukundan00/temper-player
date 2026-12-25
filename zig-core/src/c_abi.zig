//! C interface. Declarations and documentation are in temperplayer.h.

const std = @import("std");
const Stream = @import("stream.zig").Stream;
const meters_mod = @import("meters.zig");
const Meters = meters_mod.Meters;
const Scan = @import("scan.zig").Scan;
const Report = @import("scan.zig").Report;
const spectrogram = @import("spectrogram.zig");
const spectrum = @import("spectrum.zig");

const allocator = std.heap.smp_allocator;

fn size(n: i32) usize {
    return @intCast(@max(0, n));
}

// MARK: Stream

export fn tp_stream_create(sample_rate: f64) ?*Stream {
    if (!(sample_rate >= 8000 and sample_rate <= 768000)) return null;
    return Stream.create(allocator, sample_rate) catch null;
}

export fn tp_stream_destroy(s: *Stream) void {
    s.destroy();
}

/// The shifter looks half a long window back from the first sample it renders.
export fn tp_stream_preroll(s: *const Stream) i32 {
    return @intCast(s.deck.shifter.long.window.len);
}

export fn tp_stream_cue(s: *Stream, preroll: i32) void {
    s.cue(size(preroll));
}

export fn tp_stream_room(s: *const Stream) i32 {
    return @intCast(s.deck.room());
}

export fn tp_stream_append(s: *Stream, left: [*]const f32, right: [*]const f32, count: i32) i32 {
    return @intCast(s.deck.append(left[0..size(count)], right[0..size(count)]));
}

export fn tp_stream_truncate(s: *Stream, count: i64) bool {
    return s.truncate(count);
}

export fn tp_stream_end_input(s: *Stream) void {
    s.deck.ended = true;
}

export fn tp_stream_appended(s: *const Stream) i64 {
    return s.deck.source.end;
}

export fn tp_stream_origin(s: *const Stream, origin: *i64) bool {
    origin.* = s.offset;
    return !s.cued;
}

export fn tp_stream_pump(s: *Stream, ahead: i32) bool {
    return s.pump(size(ahead));
}

export fn tp_stream_set_cents(s: *Stream, cents: f64) void {
    s.setCents(cents);
}

export fn tp_stream_set_playing(s: *Stream, playing: bool) void {
    s.setPlaying(playing);
}

export fn tp_stream_detach(s: *Stream) void {
    s.detach();
}

export fn tp_stream_set_volume(s: *Stream, gain: f32) void {
    s.volume.store(if (gain >= 0 and gain <= 16) gain else 0, .monotonic);
}

export fn tp_stream_set_mono(s: *Stream, mono: bool) void {
    s.mono.store(mono, .monotonic);
}

export fn tp_stream_read_index(s: *const Stream) i64 {
    return s.read.load(.acquire);
}

export fn tp_stream_finished(s: *const Stream) bool {
    return s.read.load(.acquire) >= s.finish.load(.acquire);
}

export fn tp_stream_idle(s: *const Stream) bool {
    return s.idle.load(.acquire);
}

export fn tp_stream_callbacks(s: *const Stream) u32 {
    return s.callbacks.load(.monotonic);
}

export fn tp_stream_underruns(s: *const Stream) u32 {
    return s.underruns.load(.monotonic);
}

export fn tp_stream_take_lowest_gain(s: *Stream) f32 {
    return s.takeLowestGain();
}

export fn tp_stream_position_at(s: *const Stream, seconds: f64) f64 {
    return s.positionAt(seconds);
}

// MARK: Device callback

const TimeStamp = extern struct {
    sample_time: f64,
    host_time: u64,
    rate_scalar: f64,
    word_clock_time: u64,
    smpte: [24]u8,
    flags: u32,
    reserved: u32,
};

const BufferList = extern struct {
    count: u32,
    buffers: [2]extern struct { channels: u32, bytes: u32, data: ?[*]f32 },
};

const Timebase = extern struct { numer: u32, denom: u32 };
extern "c" fn mach_timebase_info(info: *Timebase) c_int;
extern "c" fn mach_absolute_time() u64;

export fn tp_stream_render(
    context: *anyopaque,
    flags: *u32,
    time: *const TimeStamp,
    bus: u32,
    frames: u32,
    list: ?*BufferList,
) i32 {
    _ = bus;
    const s: *Stream = @ptrCast(@alignCast(context));
    const buffers = list orelse return -50;
    if (buffers.count != 2) return -50;
    const left = (buffers.buffers[0].data orelse return -50)[0..frames];
    const right = (buffers.buffers[1].data orelse return -50)[0..frames];
    const valid = time.flags & 2 != 0;
    var base: Timebase = undefined;
    _ = mach_timebase_info(&base);
    const ticks: f64 = @floatFromInt(if (valid) time.host_time else mach_absolute_time());
    const seconds = ticks * @as(f64, @floatFromInt(base.numer)) / @as(f64, @floatFromInt(base.denom)) * 1e-9;
    if (!s.callback(left, right, seconds)) flags.* |= 1 << 4; // output is silence
    return 0;
}

// MARK: Meters

export fn tp_meters_create(sample_rate: f64) ?*Meters {
    return Meters.create(allocator, sample_rate) catch null;
}

export fn tp_meters_destroy(m: *Meters) void {
    m.destroy();
}

export fn tp_meters_inherit(m: *Meters, other: *const Meters) void {
    m.inherit(other);
}

export fn tp_meters_advance(m: *Meters, s: *const Stream, position: i64, program: i64) void {
    m.advance(s, position, program);
}

export fn tp_meters_levels(m: *Meters, elapsed: f32, out: *meters_mod.Levels) void {
    out.* = m.levels(elapsed);
}

export fn tp_meters_column_len(m: *const Meters) i32 {
    return @intCast(m.column_len);
}

export fn tp_meters_newest_column(m: *const Meters) i64 {
    return m.newestColumn();
}

export fn tp_meters_column(m: *const Meters, index: i64, out: *meters_mod.Column) void {
    const kept = index >= 0 and index <= m.newestColumn() and index > m.newestColumn() - meters_mod.history;
    out.* = if (kept) m.columns[@intCast(@mod(index, meters_mod.history))] else .{};
}

export fn tp_meters_spectrum(
    m: *Meters,
    s: *const Stream,
    position: i64,
    options: *const spectrum.Options,
    elapsed: f32,
    curve: [*]f32,
    held: [*]f32,
    width: i32,
    loudest: *spectrum.Tone,
) bool {
    const n = size(width);
    if (n < 2) return false;
    m.spectrum.update(s, position, options.*, n, if (elapsed < 0) null else elapsed) catch return false;
    @memcpy(curve[0..n], m.spectrum.curve.items);
    @memcpy(held[0..n], m.spectrum.held.items);
    loudest.* = m.spectrum.loudest;
    return true;
}

export fn tp_meters_spectrogram(m: *Meters, s: *const Stream, position: i64, classic: bool) i64 {
    m.spectrogram.update(s, position, if (classic) .classic else .sharp);
    return m.spectrogram.newest;
}

export fn tp_meters_spectrogram_column(m: *Meters, index: i64, out: [*]f16) void {
    @memcpy(out[0..spectrogram.rows], m.spectrogram.column(index));
}

export fn tp_meters_scope(m: *Meters, s: *const Stream, position: i64, out: [*]f32, count: i32, hz: *f64) f64 {
    m.scope.trace(s, position, out[0..size(count)]);
    hz.* = m.scope.hz;
    return m.scope.seconds;
}

export fn tp_meters_stereo(m: *const Meters, out: [*][2 * meters_mod.bands]f32, count: i32) void {
    m.stereo(out[0..size(count)]);
}

// MARK: File scan

export fn tp_scan_create(sample_rate: f64, total: i64, columns: i32) ?*Scan {
    if (!(sample_rate >= 1000 and sample_rate <= 768000) or columns < 1) return null;
    return Scan.create(allocator, sample_rate, @intCast(@max(0, total)), size(columns)) catch null;
}

export fn tp_scan_destroy(scan: *Scan) void {
    scan.destroy();
}

export fn tp_scan_push(scan: *Scan, left: [*]const f32, right: [*]const f32, count: i32) void {
    scan.push(left[0..size(count)], right[0..size(count)]);
}

export fn tp_scan_report(scan: *const Scan, out: *Report) void {
    out.* = scan.report();
}

export fn tp_scan_column(scan: *const Scan, index: i32, out: *meters_mod.Column) void {
    out.* = if (size(index) < scan.columns.len) scan.column(size(index)) else .{};
}
