const builtin = @import("builtin");
const std = @import("std");
const cel = @import("cel");

const NsTimer = struct {
    start_ns: u64,

    pub fn start() NsTimer {
        return .{ .start_ns = now() };
    }

    pub fn read(self: NsTimer) u64 {
        return now() - self.start_ns;
    }

    fn now() u64 {
        if (comptime builtin.os.tag.isDarwin()) {
            return std.c.mach_absolute_time();
        }
        const clock_id: std.c.clockid_t = .MONOTONIC;
        var ts: std.c.timespec = undefined;
        const rc = std.c.clock_gettime(clock_id, &ts);
        std.debug.assert(rc == 0);
        return (@as(u64, @intCast(ts.sec)) * std.time.ns_per_s) + @as(u64, @intCast(ts.nsec));
    }
};

const PosixWriter = struct {
    pub const Error = error{};

    pub fn writeAll(_: PosixWriter, bytes: []const u8) Error!void {
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = std.c.write(1, bytes[off..].ptr, bytes.len - off);
            if (rc < 0) return;
            off += @intCast(rc);
        }
    }

    pub fn print(self: PosixWriter, comptime fmt: []const u8, args: anytype) Error!void {
        var buf: [4096]u8 = undefined;
        const output = std.fmt.bufPrint(&buf, fmt, args) catch return;
        return self.writeAll(output);
    }
};

const PerfCase = struct {
    name: []const u8,
    source: []const u8,
    iterations: usize = 10_000,
    setup: ?*const fn (allocator: std.mem.Allocator, environment: *cel.Env, activation: *cel.Activation) anyerror!void = null,
};

const Stats = struct {
    alloc_calls: usize = 0,
    resize_calls: usize = 0,
    remap_calls: usize = 0,
    free_calls: usize = 0,
    bytes_allocated: usize = 0,
    bytes_freed: usize = 0,
    current_in_use: usize = 0,
    peak_in_use: usize = 0,
};

const CountingAllocator = struct {
    child: std.mem.Allocator,
    stats: Stats = .{},

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn init(child: std.mem.Allocator) CountingAllocator {
        return .{ .child = child };
    }

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn reset(self: *CountingAllocator) void {
        self.stats = .{};
    }

    fn recordAlloc(self: *CountingAllocator, len: usize) void {
        self.stats.alloc_calls += 1;
        self.stats.bytes_allocated += len;
        self.stats.current_in_use += len;
        self.stats.peak_in_use = @max(self.stats.peak_in_use, self.stats.current_in_use);
    }

    fn recordFree(self: *CountingAllocator, len: usize) void {
        self.stats.free_calls += 1;
        self.stats.bytes_freed += len;
        self.stats.current_in_use -= len;
    }

    fn adjustCurrent(self: *CountingAllocator, old_len: usize, new_len: usize) void {
        if (new_len >= old_len) {
            const extra = new_len - old_len;
            self.stats.bytes_allocated += extra;
            self.stats.current_in_use += extra;
            self.stats.peak_in_use = @max(self.stats.peak_in_use, self.stats.current_in_use);
        } else {
            const freed = old_len - new_len;
            self.stats.bytes_freed += freed;
            self.stats.current_in_use -= freed;
        }
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.recordAlloc(len);
        return memory;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) {
            self.stats.resize_calls += 1;
            self.adjustCurrent(memory.len, new_len);
        }
        return ok;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const out = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.stats.remap_calls += 1;
        self.adjustCurrent(memory.len, new_len);
        return out;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.recordFree(memory.len);
    }
};

const perf_cases = [_]PerfCase{
    .{
        .name = "scalar-mix",
        .source = "((int('42') + 8) * 3) > 100 && bool('True') && string(123u) == '123'",
        .iterations = 20_000,
    },
    .{
        .name = "macro-pipeline",
        .source = "[1, 2, 3, 4, 5, 6].filter(x, x % 2 == 0).map(x, x * x)",
        .iterations = 10_000,
    },
    .{
        .name = "quoted-field",
        .source = "{'content-type': 'application/json', 'content-length': 145}.`content-type` == 'application/json'",
        .iterations = 25_000,
    },
};

pub fn main() !void {
    const case_filter: ?[]const u8 = if (std.c.getenv("CEL_PERF_CASE")) |ptr| std.mem.sliceTo(ptr, 0) else null;
    const borrowed_eval = if (std.c.getenv("CEL_PERF_BORROWED")) |ptr| !std.mem.eql(u8, std.mem.sliceTo(ptr, 0), "0") else false;
    const repeat_count: usize = if (std.c.getenv("CEL_PERF_REPEAT")) |ptr| std.fmt.parseInt(usize, std.mem.sliceTo(ptr, 0), 10) catch 1 else 1;

    const stdout = PosixWriter{};
    stdout.writeAll("cel.zig perf harness\n") catch {};
    stdout.writeAll(
        "case parse_ns check_ns compile_ns eval_ns_per_iter parse_allocs check_allocs compile_allocs eval_allocs parse_peak check_peak compile_peak eval_peak\n",
    ) catch {};

    var repeat_index: usize = 0;
    while (repeat_index < repeat_count) : (repeat_index += 1) {
        for (perf_cases) |case| {
            if (case_filter) |filter| {
                if (!std.mem.eql(u8, filter, case.name)) continue;
            }
            try runCase(stdout, case, borrowed_eval);
        }
    }

    // --- Cost calibration ---
    try runCostCalibration(stdout);

    // --- Env/overlay benchmarks ---
    try runEnvBenchmarks(stdout);

    // --- Memory tracking ---
    try runMemoryBenchmarks(stdout);

    try runPreparedBenchmarks(stdout);
}

/// What `compileOptimized` costs for more patterns than it prepares.
fn runPreparedBenchmarks(writer: anytype) !void {
    writer.writeAll("\n=== prepared patterns ===\n") catch {};
    writer.writeAll("engine pattern calls prepared compile_ms optimized_ms peak_bytes\n") catch {};

    const allocator = std.heap.page_allocator;
    for ([_]struct { engine: []const u8, library: ?cel.Library, pattern: []const u8, calls: usize }{
        .{ .engine = "small", .library = null, .pattern = "(a{100}){99}", .calls = 200 },
        .{ .engine = "small", .library = null, .pattern = "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", .calls = 12_000 },
        .{ .engine = "re2", .library = cel.re2, .pattern = "(\\\\pL|\\\\pN){300}", .calls = 200 },
        .{ .engine = "re2", .library = cel.re2, .pattern = "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", .calls = 12_000 },
    }) |case| {
        var environment = try cel.Env.initDefault(allocator);
        defer environment.deinit();
        try environment.addVarTyped("s", environment.types.builtins.string_type);
        if (case.library) |library| try environment.addLibrary(library);

        var source: std.ArrayListUnmanaged(u8) = .empty;
        defer source.deinit(allocator);
        try source.append(allocator, '[');
        for (0..case.calls) |_| {
            try source.appendSlice(allocator, "s.matches('");
            try source.appendSlice(allocator, case.pattern);
            try source.appendSlice(allocator, "'),");
        }
        source.items[source.items.len - 1] = ']';

        const unprepared = NsTimer.start();
        var compiled = try cel.compile(allocator, &environment, source.items);
        const compiled_ns = unprepared.read();
        compiled.deinit();

        var counter = CountingAllocator.init(allocator);
        const timer = NsTimer.start();
        var program = try cel.compileOptimized(counter.allocator(), &environment, source.items);
        const optimized_ns = timer.read();
        defer program.deinit();
        var prepared: usize = 0;
        for (program.prepared.items) |maybe| prepared += @intFromBool(maybe != null);

        try writer.print("{s} {s} {d} {d} {d} {d} {d}\n", .{
            case.engine,                      case.pattern,
            case.calls,                       prepared,
            compiled_ns / std.time.ns_per_ms, optimized_ns / std.time.ns_per_ms,
            counter.stats.peak_in_use,
        });
    }
}

fn runCase(writer: anytype, case: PerfCase, borrowed_eval: bool) !void {
    var environment = try cel.Env.initDefault(std.heap.page_allocator);
    defer environment.deinit();

    var activation = cel.Activation.init(std.heap.page_allocator);
    defer activation.deinit();

    if (case.setup) |setup| {
        try setup(std.heap.page_allocator, &environment, &activation);
    }

    var parse_counter = CountingAllocator.init(std.heap.page_allocator);
    var timer = NsTimer.start();
    var parsed_only = try cel.parseExpr(parse_counter.allocator(), case.source);
    const parse_ns = timer.read();
    parsed_only.deinit();

    const parsed_for_check = try cel.parseExpr(std.heap.page_allocator, case.source);
    var check_counter = CountingAllocator.init(std.heap.page_allocator);
    timer = NsTimer.start();
    var checked_program = try cel.compileParsed(check_counter.allocator(), &environment, parsed_for_check);
    const check_ns = timer.read();
    checked_program.deinit();

    var compile_counter = CountingAllocator.init(std.heap.page_allocator);
    timer = NsTimer.start();
    var program = try cel.compile(compile_counter.allocator(), &environment, case.source);
    const compile_ns = timer.read();

    var eval_counter = CountingAllocator.init(std.heap.page_allocator);
    {
        var scratch = cel.EvalScratch.init(eval_counter.allocator());
        defer scratch.deinit();
        timer = NsTimer.start();
        var i: usize = 0;
        while (i < case.iterations) : (i += 1) {
            if (borrowed_eval) {
                const result = try cel.evaluateBorrowedWithScratch(&scratch, &program, &activation);
                std.mem.doNotOptimizeAway(result);
            } else {
                var result = try cel.evaluateWithScratch(&scratch, &program, &activation);
                std.mem.doNotOptimizeAway(result);
                result.deinit(eval_counter.allocator());
            }
        }
    }
    const total_eval_ns = timer.read();

    program.deinit();

    if (parse_counter.stats.current_in_use != 0) {
        return error.ParseAllocatorLeak;
    }
    if (check_counter.stats.current_in_use != 0) {
        return error.CheckAllocatorLeak;
    }
    if (compile_counter.stats.current_in_use != 0) {
        return error.CompileAllocatorLeak;
    }
    if (eval_counter.stats.current_in_use != 0) {
        return error.EvalAllocatorLeak;
    }

    try writer.print(
        "{s} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n",
        .{
            case.name,
            parse_ns,
            check_ns,
            compile_ns,
            @divTrunc(total_eval_ns, case.iterations),
            parse_counter.stats.alloc_calls,
            check_counter.stats.alloc_calls,
            compile_counter.stats.alloc_calls,
            eval_counter.stats.alloc_calls,
            parse_counter.stats.peak_in_use,
            check_counter.stats.peak_in_use,
            compile_counter.stats.peak_in_use,
            eval_counter.stats.peak_in_use,
        },
    );
}

// =========================================================================
// Cost calibration: measure actual runtime cost of different CEL operations
// and compare against the static cost model.
// =========================================================================

const CostCase = struct {
    name: []const u8,
    source: []const u8,
    iterations: usize = 50_000,
    needs_vars: bool = false,
    /// Leaves the result in the scratch arena, so that the time is not that of
    /// a page allocation for its copy.
    borrowed: bool = false,
    /// Runs `matches` on the engine of `cel.re2`.
    re2: bool = false,
};

const cost_cases = [_]CostCase{
    .{ .name = "literal", .source = "42" },
    .{ .name = "ident", .source = "x", .needs_vars = true },
    .{ .name = "binary_lit", .source = "1 + 2" },
    .{ .name = "binary_var", .source = "x + y", .needs_vars = true },
    .{ .name = "list_create_3", .source = "[1, 2, 3]" },
    .{ .name = "map_create_2", .source = "{'a': 1, 'b': 2}" },
    .{ .name = "fn_call", .source = "size('hello')" },
    .{ .name = "regex_match", .source = "'hello'.matches('h.*o')" },
    .{ .name = "comprehension_100", .source = "[1,2,3,4,5,6,7,8,9,10].map(x, x * x)", .iterations = 10_000 },
    // The work that `src/eval/limits.zig` charges, to compare with the time of
    // one node. `s` is 64 KiB of `a`, and `l` is 1,000 integers.
    .{ .name = "copy_128KiB_and_join_128KiB", .source = "size(s + s)", .iterations = 2_000, .needs_vars = true, .borrowed = true },
    .{ .name = "compare_64KiB_after_copy_128KiB", .source = "s == s", .iterations = 2_000, .needs_vars = true, .borrowed = true },
    .{ .name = "copy_l", .source = "size(l)", .iterations = 5_000, .needs_vars = true, .borrowed = true },
    .{ .name = "copy_l_and_compare_1000", .source = "-1 in l", .iterations = 5_000, .needs_vars = true, .borrowed = true },
    .{ .name = "regex_64KiB", .source = "s.matches('(a|b)c')", .iterations = 50, .needs_vars = true, .borrowed = true },
    // One search loop of `cel.re2` each: the Pike VM takes a long text, the
    // backtracker a short one (`u` is 8 KiB) and the one-pass engine an
    // anchored pattern.
    .{ .name = "re2_pike_64KiB", .source = "s.matches('(a|b)c')", .iterations = 50, .needs_vars = true, .borrowed = true, .re2 = true },
    .{ .name = "re2_backtrack_8KiB", .source = "u.matches('(a|b)c')", .iterations = 500, .needs_vars = true, .borrowed = true, .re2 = true },
    .{ .name = "re2_one_pass_64KiB", .source = "s.matches('^a*$')", .iterations = 200, .needs_vars = true, .borrowed = true, .re2 = true },
    .{ .name = "offset_time_zone", .source = "t.getHours('+01:00')", .needs_vars = true, .borrowed = true },
    .{ .name = "named_time_zone", .source = "t.getHours('Europe/London')", .needs_vars = true, .borrowed = true },
};

fn runCostCalibration(writer: anytype) !void {
    return runCostCalibrationCases(writer, &cost_cases);
}

fn runCostCalibrationCases(writer: anytype, cases: []const CostCase) !void {
    writer.writeAll("\n=== cost calibration ===\n") catch {};
    writer.writeAll("operation ns_per_eval static_min static_max ratio units\n") catch {};

    var environment = try cel.Env.initDefault(std.heap.page_allocator);
    defer environment.deinit();

    const b = environment.types.builtins;
    try environment.addVarTyped("x", b.int_type);
    try environment.addVarTyped("y", b.int_type);

    var activation = cel.Activation.init(std.heap.page_allocator);
    defer activation.deinit();
    try activation.put("x", .{ .int = 10 });
    try activation.put("y", .{ .int = 20 });
    try environment.addVarTyped("s", b.string_type);
    try environment.addVarTyped("t", b.timestamp_type);
    try environment.addVarTyped("l", try environment.types.listOf(b.int_type));
    const text: [64 << 10]u8 = @splat('a');
    try activation.putString("s", &text);
    try environment.addVarTyped("u", b.string_type);
    try activation.putString("u", text[0 .. 8 << 10]);
    var re2_environment = try environment.extend(std.heap.page_allocator);
    defer re2_environment.deinit();
    try re2_environment.addLibrary(cel.re2);
    try activation.put("t", .{ .timestamp = .{ .seconds = 1_700_000_000, .nanos = 0 } });
    var numbers: [1000]cel.Value = @splat(.{ .int = 1 });
    try activation.put("l", .{ .list = .fromOwnedSlice(&numbers) });

    // First, measure baseline (literal) to compute ratios
    var baseline_ns: u64 = 1; // fallback

    for (cases, 0..) |case, case_idx| {
        var program = try cel.compile(std.heap.page_allocator, if (case.re2) &re2_environment else &environment, case.source);
        defer program.deinit();

        const estimate = cel.estimateCost(&program);

        var eval_counter = CountingAllocator.init(std.heap.page_allocator);
        {
            var scratch = cel.EvalScratch.init(eval_counter.allocator());
            defer scratch.deinit();
            const timer = NsTimer.start();
            var i: usize = 0;
            while (i < case.iterations) : (i += 1) {
                if (case.borrowed) {
                    std.mem.doNotOptimizeAway(try cel.evaluateBorrowedWithScratch(&scratch, &program, &activation));
                    continue;
                }
                var result = try cel.evaluateWithScratch(&scratch, &program, &activation);
                std.mem.doNotOptimizeAway(result);
                result.deinit(eval_counter.allocator());
            }
            const total_ns = timer.read();
            const ns_per_eval = @divTrunc(total_ns, case.iterations);

            if (case_idx == 0) {
                baseline_ns = @max(ns_per_eval, 1);
            }

            // ratio = ns_per_eval / baseline_ns, printed as X.Xx
            // Use fixed-point: multiply by 10 then format
            const ratio_x10 = @divTrunc(ns_per_eval * 10, baseline_ns);
            const ratio_whole = @divTrunc(ratio_x10, 10);
            const ratio_frac = ratio_x10 % 10;

            // What a budget counts for one evaluation.
            var units: u64 = 0;
            std.mem.doNotOptimizeAway(try cel.evaluateBorrowedWithScratchOptions(&scratch, &program, &activation, .{ .cost = &units }));

            try writer.print("{s} {d} {d} {d} {d}.{d}x {d}\n", .{
                case.name,
                ns_per_eval,
                estimate.min,
                estimate.max,
                ratio_whole,
                ratio_frac,
                units,
            });
        }
    }
}

// =========================================================================
// Env/overlay benchmarks
// =========================================================================

fn runEnvBenchmarks(writer: anytype) !void {
    return runEnvBenchmarksIterations(writer, 1_000);
}

fn runEnvBenchmarksIterations(writer: anytype, iterations: usize) !void {
    writer.writeAll("\n=== env benchmarks ===\n") catch {};
    writer.writeAll("operation ns allocs peak_bytes\n") catch {};

    // Env.init time
    {
        var counter = CountingAllocator.init(std.heap.page_allocator);
        const timer = NsTimer.start();
        var i: usize = 0;
        while (i < iterations) : (i += 1) {
            var environment = try cel.Env.initDefault(counter.allocator());
            environment.deinit();
        }
        const total_ns = timer.read();
        try writer.print("env_init {d} {d} {d}\n", .{
            @divTrunc(total_ns, iterations),
            @divTrunc(counter.stats.alloc_calls, iterations),
            counter.stats.peak_in_use,
        });
    }

    // Env.extend time (overlay creation)
    {
        var base_env = try cel.Env.initDefault(std.heap.page_allocator);
        defer base_env.deinit();

        var counter = CountingAllocator.init(std.heap.page_allocator);
        const timer = NsTimer.start();
        var i: usize = 0;
        while (i < iterations) : (i += 1) {
            var child = try base_env.extend(counter.allocator());
            child.deinit();
        }
        const total_ns = timer.read();
        try writer.print("env_extend {d} {d} {d}\n", .{
            @divTrunc(total_ns, iterations),
            @divTrunc(counter.stats.alloc_calls, iterations),
            counter.stats.peak_in_use,
        });
    }

    // TypeProvider shared vs separate
    {
        // Shared: multiple envs referencing one TypeProvider
        var shared_provider = try cel.TypeProvider.init(std.heap.page_allocator);
        defer shared_provider.deinit();

        var counter_shared = CountingAllocator.init(std.heap.page_allocator);
        const timer_shared = NsTimer.start();
        var i: usize = 0;
        while (i < iterations) : (i += 1) {
            var env_shared = cel.Env.initWithProvider(counter_shared.allocator(), &shared_provider);
            env_shared.deinit();
        }
        const shared_ns = timer_shared.read();
        try writer.print("type_provider_shared {d} {d} {d}\n", .{
            @divTrunc(shared_ns, iterations),
            @divTrunc(counter_shared.stats.alloc_calls, iterations),
            counter_shared.stats.peak_in_use,
        });

        // Separate: each env owns its own TypeProvider
        var counter_separate = CountingAllocator.init(std.heap.page_allocator);
        const timer_separate = NsTimer.start();
        i = 0;
        while (i < iterations) : (i += 1) {
            var env_sep = try cel.Env.initDefault(counter_separate.allocator());
            env_sep.deinit();
        }
        const separate_ns = timer_separate.read();
        try writer.print("type_provider_separate {d} {d} {d}\n", .{
            @divTrunc(separate_ns, iterations),
            @divTrunc(counter_separate.stats.alloc_calls, iterations),
            counter_separate.stats.peak_in_use,
        });
    }
}

// =========================================================================
// Memory tracking: measure retained memory for core objects
// =========================================================================

fn runMemoryBenchmarks(writer: anytype) !void {
    writer.writeAll("\n=== memory retained ===\n") catch {};
    writer.writeAll("object bytes allocs\n") catch {};

    // Memory retained by a compiled Program
    {
        var env_alloc = try cel.Env.initDefault(std.heap.page_allocator);
        defer env_alloc.deinit();
        const b = env_alloc.types.builtins;
        try env_alloc.addVarTyped("x", b.int_type);
        try env_alloc.addVarTyped("y", b.int_type);

        var counter = CountingAllocator.init(std.heap.page_allocator);
        var program = try cel.compile(counter.allocator(), &env_alloc, "x + y > 10 && [1,2,3].exists(e, e > 1)");
        const retained = counter.stats.current_in_use;
        const allocs = counter.stats.alloc_calls;
        program.deinit();

        try writer.print("program {d} {d}\n", .{ retained, allocs });
    }

    // Memory retained by an Env
    {
        var counter = CountingAllocator.init(std.heap.page_allocator);
        var environment = try cel.Env.initDefault(counter.allocator());
        const b = environment.types.builtins;
        try environment.addVarTyped("x", b.int_type);
        try environment.addVarTyped("y", b.int_type);
        try environment.addVarTyped("name", b.string_type);
        const retained = counter.stats.current_in_use;
        const allocs = counter.stats.alloc_calls;
        environment.deinit();

        try writer.print("env {d} {d}\n", .{ retained, allocs });
    }

    // Memory retained by a TypeProvider
    {
        var counter = CountingAllocator.init(std.heap.page_allocator);
        const provider = try cel.TypeProvider.init(counter.allocator());
        const retained = counter.stats.current_in_use;
        const allocs = counter.stats.alloc_calls;
        _ = provider;
        // Note: we intentionally leak here to measure retained; provider.deinit()
        // would zero out current_in_use. The page_allocator backing doesn't care.

        try writer.print("type_provider {d} {d}\n", .{ retained, allocs });
    }
}

const TestWriter = struct {
    buffer: std.ArrayListUnmanaged(u8) = .empty,

    fn deinit(self: *TestWriter, allocator: std.mem.Allocator) void {
        self.buffer.deinit(allocator);
    }

    fn writeAll(self: *TestWriter, bytes: []const u8) std.mem.Allocator.Error!void {
        try self.buffer.appendSlice(std.testing.allocator, bytes);
    }

    fn print(self: *TestWriter, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!void {
        var buf: [4096]u8 = undefined;
        const out = std.fmt.bufPrint(&buf, fmt, args) catch unreachable;
        try self.writeAll(out);
    }

    fn contains(self: *const TestWriter, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.buffer.items, needle) != null;
    }
};

test "CountingAllocator tracks alloc and reset" {
    var counter = CountingAllocator.init(std.testing.allocator);
    const alloc = counter.allocator();

    var bytes = try alloc.alloc(u8, 16);
    bytes = try alloc.realloc(bytes, 32);
    alloc.free(bytes);

    try std.testing.expect(counter.stats.alloc_calls >= 1);
    try std.testing.expect(counter.stats.bytes_allocated >= 16);
    try std.testing.expectEqual(@as(usize, 0), counter.stats.current_in_use);

    counter.reset();
    try std.testing.expectEqual(Stats{}, counter.stats);
}

test "runCase smoke" {
    var writer = TestWriter{};
    defer writer.deinit(std.testing.allocator);

    try runCase(&writer, .{
        .name = "smoke",
        .source = "1 + 1 == 2",
        .iterations = 1,
    }, false);

    try std.testing.expect(writer.contains("smoke"));
}

test "runCostCalibrationCases smoke" {
    var writer = TestWriter{};
    defer writer.deinit(std.testing.allocator);

    const cases = [_]CostCase{
        .{ .name = "literal", .source = "42", .iterations = 1 },
        .{ .name = "ident", .source = "x", .iterations = 1, .needs_vars = true },
    };
    try runCostCalibrationCases(&writer, &cases);
    try std.testing.expect(writer.contains("cost calibration"));
    try std.testing.expect(writer.contains("literal"));
}

test "runEnvBenchmarksIterations smoke" {
    var writer = TestWriter{};
    defer writer.deinit(std.testing.allocator);

    try runEnvBenchmarksIterations(&writer, 1);
    try std.testing.expect(writer.contains("env benchmarks"));
    try std.testing.expect(writer.contains("env_init"));
}

test "runMemoryBenchmarks smoke" {
    var writer = TestWriter{};
    defer writer.deinit(std.testing.allocator);

    try runMemoryBenchmarks(&writer);
    try std.testing.expect(writer.contains("memory retained"));
    try std.testing.expect(writer.contains("program"));
}
