const std = @import("std");
const cel = @import("cel");

test "scratch-backed scalar evaluation allocates nothing" {
    const Helpers = struct {
        fn twice(_: std.mem.Allocator, args: []const cel.value.Value) cel.env.EvalError!cel.value.Value {
            if (args.len != 1 or args[0] != .int) return cel.value.RuntimeError.NoMatchingOverload;
            return .{ .int = args[0].int * 2 };
        }
    };

    var environment = try cel.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const int_type = environment.types.builtins.int_type;
    for ([_][]const u8{ "a", "b", "c" }) |name| try environment.addVarTyped(name, int_type);
    _ = try environment.addFunction("twice", false, &.{int_type}, int_type, Helpers.twice);

    var activation = cel.Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("a", .{ .int = 1 });
    try activation.put("b", .{ .int = 2 });
    try activation.put("c", .{ .int = 9 });

    // Any allocation of the scratch fails.
    var storage: [1]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(storage[0..]);
    var scratch = cel.EvalScratch.init(fba.allocator());
    defer scratch.deinit();

    for ([_][]const u8{ "a < b && c == 9", "twice(c) == 18" }) |source| {
        var program = try cel.compile(std.testing.allocator, &environment, source);
        defer program.deinit();
        // The second evaluation reuses the scratch of the first.
        for (0..2) |_| {
            var result = try cel.evaluateWithScratch(&scratch, &program, &activation);
            defer result.deinit(fba.allocator());
            try std.testing.expect(result.bool);
        }
    }
}

test "borrowed scratch evaluation supports repeated composite results" {
    var environment = try cel.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var program = try cel.compile(
        std.testing.allocator,
        &environment,
        "[1, 2, 3, 4, 5, 6].filter(x, x % 2 == 0).map(x, x * x)",
    );
    defer program.deinit();

    var activation = cel.Activation.init(std.testing.allocator);
    defer activation.deinit();

    var storage: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(storage[0..]);
    var scratch = cel.EvalScratch.init(fba.allocator());
    defer scratch.deinit();

    // A clone of a borrowed result outlives the evaluations after it.
    var owned = try (try cel.evaluateBorrowedWithScratch(&scratch, &program, &activation)).clone(std.testing.allocator);
    defer owned.deinit(std.testing.allocator);

    var i: usize = 0;
    while (i < 10_000) : (i += 1) {
        const result = try cel.evaluateBorrowedWithScratch(&scratch, &program, &activation);
        try std.testing.expect(result == .list);
        try std.testing.expectEqual(@as(usize, 3), result.list.items.len);
        try std.testing.expectEqual(@as(i64, 4), result.list.items[0].int);
        try std.testing.expectEqual(@as(i64, 16), result.list.items[1].int);
        try std.testing.expectEqual(@as(i64, 36), result.list.items[2].int);
    }
    for ([_]i64{ 4, 16, 36 }, owned.list.items) |want, item| try std.testing.expectEqual(want, item.int);
}

const now = cel.util.cpu_time.threadNanoseconds;

/// The shortest of the times that three runs of `run` return.
fn fastest(context: anytype, comptime run: fn (@TypeOf(context)) anyerror!u64) !u64 {
    var best: u64 = std.math.maxInt(u64);
    for (0..3) |_| best = @min(best, try run(context));
    return best;
}

/// A list of `count` bytes literals of 32 bytes. With `colliding`, the second
/// word varies and the first one cancels the hash of each, so that all have one
/// `std.hash.Wyhash`.
fn bytesLiterals(allocator: std.mem.Allocator, count: usize, colliding: bool) ![]u8 {
    var prng = std.Random.DefaultPrng.init(1);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '[');
    var first: u64 = 0;
    for (0..count) |i| {
        var key: [32]u8 = @splat('a');
        if (colliding) {
            std.mem.writeInt(u64, key[0..8], 0xe7037ed1a0b428db, .little);
            std.mem.writeInt(u64, key[8..16], i, .little);
            const hash = std.hash.Wyhash.hash(0, &key);
            if (i == 0) first = hash;
            try std.testing.expectEqual(first, hash);
        } else prng.random().bytes(key[0..16]);
        try out.appendSlice(allocator, "b'");
        for (key) |byte| try out.print(allocator, "\\x{x:0>2}", .{byte});
        try out.appendSlice(allocator, "',");
    }
    try out.appendSlice(allocator, "b''].size() > 0");
    return out.toOwnedSlice(allocator);
}

fn parse(source: []const u8) !u64 {
    const start = now();
    var tree = try cel.parseExpr(std.testing.allocator, source);
    tree.deinit();
    return now() - start;
}

test "literals that collide under a hash parse as fast as random ones" {
    // A hash map takes over ten times as long for this many colliding keys.
    const count = 2000;
    const random = try bytesLiterals(std.testing.allocator, count, false);
    defer std.testing.allocator.free(random);
    const colliding = try bytesLiterals(std.testing.allocator, count, true);
    defer std.testing.allocator.free(colliding);
    const base = try fastest(@as([]const u8, random), parse);
    try std.testing.expect(try fastest(@as([]const u8, colliding), parse) < 4 * base);
}

/// The time to intern the map types, without that of their children.
fn internMaps(pairs: []const [2]cel.TypeRef) !u64 {
    var types = try cel.TypeProvider.init(std.testing.allocator);
    defer types.deinit();
    // The children of each pair, in the order that gave their references.
    var child = types.builtins.int_type;
    for (0..map_children) |_| child = try types.listOf(child);
    const start = now();
    for (pairs) |pair| _ = try types.mapOf(pair[0], pair[1]);
    return now() - start;
}

/// The types that the pairs are of. Enough for `map_count` colliding pairs.
const map_children = 1000;
/// A hash map takes over five times as long for this many colliding pairs.
const map_count = 400;

test "map types that collide under a hash intern as fast as random ones" {
    var types = try cel.TypeProvider.init(std.testing.allocator);
    defer types.deinit();
    var pool: [map_children]cel.TypeRef = undefined;
    var child = types.builtins.int_type;
    for (&pool) |*ref| {
        child = try types.listOf(child);
        ref.* = child;
    }

    var random: [map_count][2]cel.TypeRef = undefined;
    var colliding: [map_count][2]cel.TypeRef = undefined;
    var prng = std.Random.DefaultPrng.init(1);
    for (&random) |*pair| pair.* = .{
        pool[prng.random().uintLessThan(usize, pool.len)],
        pool[prng.random().uintLessThan(usize, pool.len)],
    };
    // Pairs whose hash, seeded with the tag of a map, ends in the same bits.
    const tag = @backingInt(@as(std.meta.Tag(cel.env.types.TypeSpec), .map));
    var found: usize = 0;
    outer: for (pool) |key| for (pool) |value| {
        var hasher = std.hash.Wyhash.init(tag);
        hasher.update(std.mem.asBytes(&key));
        hasher.update(std.mem.asBytes(&value));
        if (hasher.final() & 2047 != 0) continue;
        colliding[found] = .{ key, value };
        found += 1;
        if (found == map_count) break :outer;
    };
    try std.testing.expectEqual(map_count, found);

    const base = try fastest(@as([]const [2]cel.TypeRef, &random), internMaps);
    try std.testing.expect(try fastest(@as([]const [2]cel.TypeRef, &colliding), internMaps) < 4 * base);
}
