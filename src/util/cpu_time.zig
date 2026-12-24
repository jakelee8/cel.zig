//! The clock of the tests that bound the time of some work. A loaded host does
//! not stretch CPU time, as it does wall-clock time.

const std = @import("std");

/// The CPU time that this thread has used, in nanoseconds.
pub fn threadNanoseconds() u64 {
    var ts: std.c.timespec = undefined;
    const rc = std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts);
    std.debug.assert(rc == 0);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}
