//! Substring search in time linear in the lengths of the text and the needle:
//! the two-way algorithm of Crochemore and Perrin. `std.mem.indexOf` can take
//! their product, which data can reach.

const std = @import("std");

/// The first occurrence of `needle` in `haystack`.
pub fn find(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    var finder = Finder.init(haystack, needle);
    return finder.next();
}

/// The occurrences of a needle that is not empty, in order. They can overlap.
pub const Finder = struct {
    haystack: []const u8,
    needle: []const u8,
    /// The needle is split here: the right part is compared first.
    split: usize,
    /// How far to move after the right part matched.
    shift: usize,
    /// Whether `shift` is a period of the whole needle. A move by it then keeps
    /// the first `memory` bytes matched.
    periodic: bool,
    pos: usize = 0,
    memory: usize = 0,

    pub fn init(haystack: []const u8, needle: []const u8) Finder {
        std.debug.assert(needle.len != 0);
        const forward = maximalSuffix(needle, .lt);
        const backward = maximalSuffix(needle, .gt);
        const suffix = if (forward.start > backward.start) forward else backward;
        const periodic = std.mem.eql(u8, needle[0..suffix.start], needle[suffix.period..][0..suffix.start]);
        return .{
            .haystack = haystack,
            .needle = needle,
            .split = suffix.start,
            .shift = if (periodic) suffix.period else @max(suffix.start, needle.len - suffix.start) + 1,
            .periodic = periodic,
        };
    }

    /// Continues at `from`, leaving out the occurrences that start before it.
    pub fn seek(self: *Finder, from: usize) void {
        self.pos = from;
        self.memory = 0;
    }

    pub fn next(self: *Finder) ?usize {
        const needle = self.needle;
        while (self.pos <= self.haystack.len and needle.len <= self.haystack.len - self.pos) {
            const window = self.haystack[self.pos..][0..needle.len];
            var right = @max(self.split, self.memory);
            while (right < needle.len and needle[right] == window[right]) right += 1;
            if (right < needle.len) {
                self.seek(self.pos + right - self.split + 1);
                continue;
            }
            var left = self.split;
            while (left > self.memory and needle[left - 1] == window[left - 1]) left -= 1;
            const found = left <= self.memory;
            const at = self.pos;
            self.pos += self.shift;
            self.memory = if (self.periodic) needle.len - self.shift else 0;
            if (found) return at;
        }
        return null;
    }
};

/// The start and the period of the greatest suffix of `text`, by the order of
/// bytes that `smaller` names.
fn maximalSuffix(text: []const u8, smaller: std.math.Order) struct { start: usize, period: usize } {
    var start: usize = 0;
    var candidate: usize = 1;
    var matched: usize = 0;
    var period: usize = 1;
    while (candidate + matched < text.len) {
        const order = std.math.order(text[candidate + matched], text[start + matched]);
        if (order == .eq) {
            if (matched + 1 == period) {
                candidate += period;
                matched = 0;
            } else {
                matched += 1;
            }
        } else if (order == smaller) {
            candidate += matched + 1;
            matched = 0;
            period = candidate - start;
        } else {
            start = candidate;
            candidate += 1;
            matched = 0;
            period = 1;
        }
    }
    return .{ .start = start, .period = period };
}

test "the search finds what comparing at each position finds" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    var haystack: [64]u8 = undefined;
    var needle: [12]u8 = undefined;
    for (0..50_000) |_| {
        const letters = random.intRangeAtMost(u8, 1, 3);
        const text = haystack[0..random.uintLessThan(usize, haystack.len)];
        const part = needle[0..random.intRangeAtMost(usize, 1, needle.len)];
        for (text) |*byte| byte.* = 'a' + random.uintLessThan(u8, letters);
        for (part) |*byte| byte.* = 'a' + random.uintLessThan(u8, letters);

        var finder = Finder.init(text, part);
        for (0..text.len) |i| {
            if (std.mem.startsWith(u8, text[i..], part)) try std.testing.expectEqual(@as(?usize, i), finder.next());
        }
        try std.testing.expectEqual(@as(?usize, null), finder.next());
        try std.testing.expectEqual(std.mem.indexOf(u8, text, part), find(text, part));
    }
}
