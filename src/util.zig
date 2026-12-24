pub const cpu_time = @import("util/cpu_time.zig");
pub const diagnostic = @import("util/diagnostic.zig");
pub const fmt = @import("util/fmt.zig");
pub const go_number = @import("util/go_number.zig");
pub const inline_list = @import("util/inline_list.zig");
pub const prefix_index = @import("util/prefix_index.zig");
pub const search = @import("util/search.zig");
pub const sort = @import("util/sort.zig");
pub const utf8 = @import("util/utf8.zig");

test {
    _ = fmt;
    _ = go_number;
    _ = prefix_index;
    _ = search;
    _ = sort;
    _ = utf8;
}
