const std = @import("std");

const cel_spec_url = "https://github.com/google/cel-spec.git";
/// The last commit of cel-spec that holds `tests/simple/testdata`.
const cel_spec_commit = "3dd8162270505540492e4198a35717c173e1506a";
const cel_spec_dir = ".cache/cel-spec";

const conformance_suites = [_][]const u8{
    "basic",        "bindings_ext", "block_ext",  "comparisons", "conversions",
    "dynamic",      "encoders_ext", "enums",      "fields",      "fp_math",
    "integer_math", "lists",        "lists_ext",  "logic",       "macros",
    "macros2",      "math_ext",     "namespace",  "network_ext", "optionals",
    "parse",        "plumbing",     "proto2",     "proto2_ext",  "proto3",
    "sets_ext",     "string",       "string_ext", "timestamps",  "type_deduction",
    "wrappers",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // A freestanding target has no libc and no process to run a benchmark in.
    const freestanding = target.result.os.tag == .freestanding;

    const cel_mod = b.addModule("cel", .{
        .root_source_file = b.path("src/cel.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (freestanding) null else true,
    });

    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "cel",
        .root_module = cel_mod,
    });
    b.installArtifact(lib);

    // -----------------------------------------------------------------------
    // Executables
    // -----------------------------------------------------------------------

    const perf_exe = b.addExecutable(.{
        .name = "cel-perf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/perf.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    perf_exe.root_module.addImport("cel", cel_mod);
    if (!freestanding) b.installArtifact(perf_exe);

    const example_exe = b.addExecutable(.{
        .name = "cel-example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/simple/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    example_exe.root_module.addImport("cel", cel_mod);

    const typed_example_exe = b.addExecutable(.{
        .name = "cel-example-typed",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/typed/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    typed_example_exe.root_module.addImport("cel", cel_mod);

    const protobuf_example_exe = b.addExecutable(.{
        .name = "cel-example-protobuf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/protobuf/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    protobuf_example_exe.root_module.addImport("cel", cel_mod);

    const custom_lib_example_exe = b.addExecutable(.{
        .name = "cel-example-custom-library",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/custom_library/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    custom_lib_example_exe.root_module.addImport("cel", cel_mod);

    // -----------------------------------------------------------------------
    // Tests
    // -----------------------------------------------------------------------

    // Core library tests (run via root module)
    const unit_tests = b.addTest(.{
        .root_module = cel_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    // Fuzz tests
    const fuzz_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    fuzz_tests.root_module.addImport("cel", cel_mod);

    // Perf regression tests
    const perf_regression_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/perf_regression.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    perf_regression_tests.root_module.addImport("cel", cel_mod);

    // Differential tests
    const differential_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/differential.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    differential_tests.root_module.addImport("cel", cel_mod);

    // -----------------------------------------------------------------------
    // Build steps
    // -----------------------------------------------------------------------

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&b.addRunArtifact(fuzz_tests).step);
    test_step.dependOn(&b.addRunArtifact(perf_regression_tests).step);
    if (!freestanding) {
        addRegexPrograms(b, target, test_step);
        addReadmeStep(b, target, optimize, cel_mod, test_step);
    }
    addRegexSizes(b, target);
    addFuzzStep(b, fuzz_tests.root_module);

    addConformanceStep(b, target, optimize, cel_mod);

    const differential_step = b.step("test-differential", "Run cel-go differential tests");
    differential_step.dependOn(&b.addRunArtifact(differential_tests).step);

    const perf_step = b.step("perf", "Run perf harness");
    perf_step.dependOn(&b.addRunArtifact(perf_exe).step);

    // The stack weights of the parser are of Debug frames, whatever
    // `-Doptimize` says.
    const stack_probe_exe = b.addExecutable(.{
        .name = "cel-stack-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/stack_probe.zig"),
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
        }),
    });
    stack_probe_exe.root_module.addImport("cel", b.createModule(.{
        .root_source_file = b.path("src/cel.zig"),
        .target = target,
        .optimize = .Debug,
        .link_libc = true,
    }));
    const stack_probe_step = b.step("stack-probe", "Measure the stack weight of each expression node kind");
    stack_probe_step.dependOn(&b.addRunArtifact(stack_probe_exe).step);

    const example_step = b.step("example", "Run simple usage example");
    example_step.dependOn(&b.addRunArtifact(example_exe).step);

    const typed_example_step = b.step("example-typed", "Run typed usage example");
    typed_example_step.dependOn(&b.addRunArtifact(typed_example_exe).step);

    const protobuf_example_step = b.step("example-protobuf", "Run protobuf usage example");
    protobuf_example_step.dependOn(&b.addRunArtifact(protobuf_example_exe).step);

    const custom_lib_example_step = b.step("example-custom-library", "Run custom library example");
    custom_lib_example_step.dependOn(&b.addRunArtifact(custom_lib_example_exe).step);
}

/// Adds `test-readme`, which compiles and runs the Zig examples of the README,
/// and makes `test` do so too.
fn addReadmeStep(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    cel_mod: *std.Build.Module,
    test_step: *std.Build.Step,
) void {
    const generator = b.addExecutable(.{
        .name = "readme-examples",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/readme_examples.zig"),
            .target = b.graph.host,
        }),
    });
    const generate = b.addRunArtifact(generator);
    generate.addFileArg(b.path("README.md"));
    const examples = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = generate.addOutputFileArg("readme_examples.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    examples.root_module.addImport("cel", cel_mod);
    const run = b.addRunArtifact(examples);
    b.step("test-readme", "Compile and run the Zig examples of the README").dependOn(&run.step);
    test_step.dependOn(&run.step);
}

/// Adds `fuzz`, which runs the fuzz targets of `test/fuzz.zig`, or the one of
/// `-Dfuzz-target`. It fuzzes with `--fuzz`, and else runs each target once.
fn addFuzzStep(b: *std.Build, module: *std.Build.Module) void {
    const step = b.step("fuzz", "Run the fuzz targets, with --fuzz as fuzzers");
    const Target = enum { lexer, parser, eval };
    const chosen = b.option(Target, "fuzz-target", "The one target of `fuzz`");
    const filter = if (chosen) |name| b.fmt("fuzz {s}", .{@tagName(name)}) else "fuzz ";
    // The self-hosted backend writes no coverage for the fuzzer to read.
    const tests = b.addTest(.{ .root_module = module, .filters = b.dupeStrings(&.{filter}), .use_llvm = true });
    step.dependOn(&b.addRunArtifact(tests).step);
}

/// Runs `test/regex_program.zig` in each build of the regex engines, and checks
/// that a build holds the sources of `cel.re2` and its tables only when it uses
/// them.
fn addRegexPrograms(b: *std.Build, target: std.Build.ResolvedTarget, test_step: *std.Build.Step) void {
    for ([_]struct { name: []const u8, re2: bool, unicode: bool }{
        .{ .name = "regex-small", .re2 = false, .unicode = true },
        .{ .name = "regex-re2", .re2 = true, .unicode = true },
        .{ .name = "regex-re2-no-unicode", .re2 = true, .unicode = false },
    }) |build_of| {
        const config = b.addOptions();
        config.addOption(bool, "re2", build_of.re2);
        config.addOption(bool, "unicode", build_of.unicode);
        const program = b.addExecutable(.{
            .name = build_of.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/regex_program.zig"),
                .target = target,
                .optimize = .Debug,
                .link_libc = true,
            }),
        });
        program.root_module.addOptions("config", config);
        // A module of its own, so that the root file of each build sets the
        // options of the library.
        program.root_module.addImport("cel", b.createModule(.{
            .root_source_file = b.path("src/cel.zig"),
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
        }));
        test_step.dependOn(&b.addRunArtifact(program).step);

        for ([_]struct { symbols: []const u8, present: bool }{
            .{ .symbols = "library.re2.", .present = build_of.re2 },
            .{ .symbols = "library.re2.unicode_tables", .present = build_of.re2 and build_of.unicode },
        }) |expected| {
            const script = if (expected.present) "grep -qF \"$1\" \"$2\"" else "! grep -qF \"$1\" \"$2\"";
            const search = b.addSystemCommand(&.{ "sh", "-c", script, "sh", expected.symbols });
            search.addArtifactArg(program);
            test_step.dependOn(&search.step);
        }
    }
}

/// Adds `regex-sizes`, which installs `test/regex_size.zig` to
/// `zig-out/regex-sizes` in each build of the regex engines, as small and
/// stripped.
fn addRegexSizes(b: *std.Build, target: std.Build.ResolvedTarget) void {
    const step = b.step("regex-sizes", "Build a program with each regex engine, to measure its size");
    const freestanding = target.result.os.tag == .freestanding;
    for ([_]struct { name: []const u8, re2: bool, unicode: bool }{
        .{ .name = "small", .re2 = false, .unicode = true },
        .{ .name = "re2", .re2 = true, .unicode = true },
        .{ .name = "re2-no-unicode", .re2 = true, .unicode = false },
    }) |build_of| {
        const config = b.addOptions();
        config.addOption(bool, "re2", build_of.re2);
        config.addOption(bool, "unicode", build_of.unicode);
        const program = b.addExecutable(.{
            .name = build_of.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/regex_size.zig"),
                .target = target,
                .optimize = .ReleaseSmall,
                .strip = true,
                .link_libc = if (freestanding) null else true,
            }),
        });
        program.root_module.addOptions("config", config);
        program.root_module.addImport("cel", b.createModule(.{
            .root_source_file = b.path("src/cel.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .strip = true,
            .link_libc = if (freestanding) null else true,
        }));
        if (freestanding) {
            program.entry = .disabled;
            program.rdynamic = true;
        }
        step.dependOn(&b.addInstallArtifact(program, .{ .dest_dir = .{ .override = .{ .custom = "regex-sizes" } } }).step);
    }
}

/// Adds `test-conformance`, which needs git, Go and protoc: it fetches the
/// pinned cel-spec, extracts the cases as JSON and runs them.
fn addConformanceStep(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    cel_mod: *std.Build.Module,
) void {
    const step = b.step("test-conformance", "Run conformance suite");
    const suite = b.option([]const u8, "suite", "The one conformance suite to run");
    const suites: []const []const u8 = if (suite) |name| b.dupeStrings(&.{name}) else &conformance_suites;

    const fetch = b.addSystemCommand(&.{ "sh", "tools/conformance/fetch.sh", cel_spec_dir, cel_spec_url, cel_spec_commit });
    fetch.setCwd(b.path("."));
    // The checkout is outside the build cache, so each build looks at it.
    fetch.has_side_effects = true;
    const spec_head = fetch.addOutputFileArg("cel-spec-head");

    const extract = b.addSystemCommand(&.{ "go", "run", "." });
    extract.setCwd(b.path("tools/conformance"));
    for ([_][]const u8{ "main.go", "go.mod", "go.sum" }) |name| {
        extract.addFileInput(b.path(b.fmt("tools/conformance/{s}", .{name})));
    }
    // The protos and the Go types of the checkout follow from its commit.
    extract.addFileInput(spec_head);
    extract.addArg("--proto");
    extract.addDirectoryArg(b.path(cel_spec_dir ++ "/proto"));
    extract.addArg("--out");
    const data = extract.addOutputDirectoryArg("conformance");

    const runner = b.addExecutable(.{
        .name = "cel-conformance",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/conformance.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    runner.root_module.addImport("cel", cel_mod);
    const run = b.addRunArtifact(runner);
    run.addFileArg(data.path(b, "descriptors.json"));
    for (suites) |name| {
        extract.addFileArg(b.path(b.fmt("{s}/tests/simple/testdata/{s}.textproto", .{ cel_spec_dir, name })));
        run.addFileArg(data.path(b, b.fmt("{s}.json", .{name})));
    }
    step.dependOn(&run.step);

    // For tools that run the cases outside this build, such as `make coverage`.
    const install = b.addInstallDirectory(.{ .source_dir = data, .install_dir = .prefix, .install_subdir = "conformance" });
    b.step("conformance-data", "Install the conformance cases as JSON").dependOn(&install.step);
}
