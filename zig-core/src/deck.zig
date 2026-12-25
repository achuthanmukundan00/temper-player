//! Decoded audio plus the pitch shifter that reads it.

const std = @import("std");
const Shifter = @import("pitch.zig").Shifter;
const Source = @import("source.zig").Source;

pub const Deck = struct {
    source: Source,
    shifter: Shifter,
    /// No more audio is coming, so render without waiting for lookahead.
    ended: bool = false,

    pub fn init(allocator: std.mem.Allocator, sample_rate: f64) !Deck {
        var shifter = try Shifter.init(allocator, sample_rate);
        errdefer shifter.deinit();
        // Four seconds covers a slow disk; the history covers rewinds.
        const seconds: usize = @intFromFloat(4 * sample_rate);
        const source = try Source.init(allocator, seconds);
        return .{ .source = source, .shifter = shifter };
    }

    pub fn deinit(self: *Deck) void {
        self.shifter.deinit();
        self.source.deinit();
    }

    /// Discards everything. The next appended sample has index `position - preroll`.
    pub fn reset(self: *Deck, position: i64, preroll: i64) void {
        self.source.reset(position - preroll);
        self.shifter.reset(position);
        self.ended = false;
    }

    /// Samples that can be appended now.
    pub fn room(self: *const Deck) usize {
        return self.source.room(self.shifter.oldestNeeded());
    }

    pub fn append(self: *Deck, left: []const f32, right: []const f32) usize {
        const count = @min(left.len, self.room());
        self.source.append(left[0..count], right[0..count]);
        return count;
    }

    pub fn ready(self: *const Deck) bool {
        return self.ended or
            self.source.end - self.shifter.state.position >= @as(i64, @intCast(self.shifter.lookahead()));
    }

    pub fn render(self: *Deck, left: []f32, right: []f32) bool {
        if (!self.ready()) return false;
        self.shifter.render(&self.source, left, right);
        return true;
    }
};
