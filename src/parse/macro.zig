//! Macros that a host declares. The parser expands one where it reads a call of
//! it, so a compiled program holds no trace of the macro.

const std = @import("std");
const ast = @import("ast.zig");

/// What a call of a macro becomes. It holds no node of the tree: the parser
/// makes a node for each template that it meets, so one template that is used
/// in two places is made twice. What no text has is `error.InvalidMacro`: a
/// double that is not finite, a string that is not UTF-8, or a name that holds
/// a backtick.
pub const Template = union(enum) {
    /// The argument at this place. Its first use takes the parsed argument,
    /// each later one a copy of it.
    arg: u32,
    /// The receiver of the call, taken and copied as `arg` is.
    target,
    int: i64,
    uint: u64,
    double: f64,
    string: []const u8,
    bytes: []const u8,
    boolean: bool,
    null_value,
    /// An identifier. A leading dot names it from the root.
    ident: []const u8,
    /// A name that no name of the source can meet, for a variable that the
    /// expansion binds. Equal numbers give the same name.
    fresh: u32,
    unary: struct { op: ast.UnaryOp, expr: *const Template },
    binary: struct { op: ast.BinaryOp, left: *const Template, right: *const Template },
    conditional: struct { condition: *const Template, then: *const Template, otherwise: *const Template },
    list: []const *const Template,
    map: []const Entry,
    select: struct { target: *const Template, field: []const u8 },
    index: struct { target: *const Template, index: *const Template },
    /// A function call. A leading dot names the function from the root. The
    /// call is not expanded again.
    call: struct { name: []const u8, args: []const *const Template },
    /// A receiver call. A loop or a binding is written as the call of a
    /// standard macro, such as `all` or `cel.bind`.
    receiver_call: struct { target: *const Template, name: []const u8, args: []const *const Template },

    pub const Entry = struct { key: *const Template, value: *const Template };
};

/// The call that a macro expands.
pub const CallSite = struct {
    /// The tree that the arguments are read from. It is valid during
    /// `Macro.expand`.
    tree: *const ast.Ast,
    target: ?ast.Index,
    args: []const ast.Index,

    pub fn arg(self: CallSite, index: usize) ast.Node {
        return self.tree.node(self.args[index]);
    }
};

pub const Macro = struct {
    name: []const u8,
    /// Whether it is written as `x.name()`.
    receiver: bool = false,
    /// The argument count that it takes. Null takes any.
    args: ?u32,
    context: ?*anyopaque = null,
    /// Returns what the call becomes, or null when the macro does not take
    /// the call, which then stays a call. What it allocates on `arena` lives
    /// until the parser has made the nodes.
    expand: *const fn (context: ?*anyopaque, arena: std.mem.Allocator, call: CallSite) std.mem.Allocator.Error!?*const Template,

    pub fn takes(self: Macro, name: []const u8, receiver: bool, args: u32) bool {
        return self.receiver == receiver and (self.args == null or self.args.? == args) and std.mem.eql(u8, self.name, name);
    }
};

/// Whether a macro of the language has this name, in whichever library it is.
pub fn isStandardName(name: []const u8) bool {
    const standard = std.StaticStringMap(void).initComptime(.{
        .{"has"},               .{"all"},        .{"exists"},        .{"exists_one"},
        .{"existsOne"},         .{"filter"},     .{"map"},           .{"sortBy"},
        .{"optMap"},            .{"optFlatMap"}, .{"transformList"}, .{"transformMap"},
        .{"transformMapEntry"},
    });
    return standard.has(name);
}
