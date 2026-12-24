//! What the root file of a program sets for this library, in the way of
//! `std_options`:
//!
//! ```zig
//! pub const cel_options: cel.Options = .{ .regex_unicode = false };
//! ```

const root = @import("root");

pub const Options = struct {
    /// The Unicode tables of the `cel.re2` engine. Without them `(?i)` folds
    /// ASCII letters only, with `k` and `s` also U+212A and U+017F, and a
    /// pattern with `\p`, `\P` or another letter under `(?i)` is invalid.
    regex_unicode: bool = true,
};

pub const options: Options = if (@hasDecl(root, "cel_options")) root.cel_options else .{};
