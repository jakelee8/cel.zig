const span = @import("../parse/span.zig");

pub const Severity = enum {
    err,
    warning,
};

pub const Diagnostic = struct {
    severity: Severity,
    where: span.Span,
    message: []const u8,
};

const std = @import("std");
