const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("pi_zig", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "pi",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "pi_zig", .module = mod },
            },
        }),
    });
    // Strip debug info for smaller release artifacts; also avoids Windows PDB install issues.
    if (optimize != .Debug) {
        exe.root_module.strip = true;
    } else if (target.result.os.tag == .windows) {
        exe.root_module.strip = true;
    }

    b.installArtifact(exe);

    const run_step = b.step("run", "Run pi");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // Developer-only comparison, not a dependency of install, test or check.
    // The JS reference emits data. It never loads upstream code or a package.
    const reference = b.addSystemCommand(&.{"node"});
    reference.addFileArg(b.path("tests/grapheme_reference.mjs"));
    reference.has_side_effects = true; // rerun after a local ICU/Node change
    const parity = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tui/grapheme_reference.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    parity.root_module.addAnonymousImport("intl-cases", .{
        .root_source_file = reference.captureStdOut(.{ .basename = "cases.txt" }),
    });
    b.step("test-grapheme-parity", "Compare Unicode 17 cursor breaks with Node Intl.Segmenter").dependOn(&b.addRunArtifact(parity).step);

    const path_reference = b.addSystemCommand(&.{"node"});
    path_reference.addFileArg(b.path("tests/path_reference.mjs"));
    path_reference.has_side_effects = true;
    const path_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/agent/tool_path_reference.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    path_test.root_module.addAnonymousImport("path-cases", .{
        .root_source_file = path_reference.captureStdOut(.{ .basename = "paths.jsonl" }),
    });
    b.step("test-path-parity", "Compare local filename spellings with a Node Unicode 17 oracle").dependOn(&b.addRunArtifact(path_test).step);

    const edit_reference = b.addSystemCommand(&.{"node"});
    edit_reference.addFileArg(b.path("tests/edit_reference.mjs"));
    edit_reference.has_side_effects = true;
    const edit_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/agent/edit_reference.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    edit_test.root_module.addAnonymousImport("edit-cases", .{
        .root_source_file = edit_reference.captureStdOut(.{ .basename = "edits.jsonl" }),
    });
    b.step("test-edit-parity", "Compare byte-level edit output with a Node Unicode 17 oracle").dependOn(&b.addRunArtifact(edit_test).step);

    const model_reference = b.addSystemCommand(&.{"node"});
    model_reference.addFileArg(b.path("tests/model_reference.mjs"));
    model_reference.has_side_effects = true;
    const model_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/model_search_reference.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    model_test.root_module.addAnonymousImport("model-cases", .{
        .root_source_file = model_reference.captureStdOut(.{ .basename = "models.jsonl" }),
    });
    b.step("test-model-parity", "Compare model searches and all Unicode scalars with a Node Unicode 17 oracle").dependOn(&b.addRunArtifact(model_test).step);

    const projection_reference = b.addSystemCommand(&.{"node"});
    projection_reference.addFileArg(b.path("tests/projection_reference.mjs"));
    projection_reference.has_side_effects = true;
    const projection_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/projection_reference.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    projection_test.root_module.addAnonymousImport("projection-cases", .{
        .root_source_file = projection_reference.captureStdOut(.{ .basename = "projections.jsonl" }),
    });
    b.step("test-projection-parity", "Compare Pi v3 source and message positions with an offline Node oracle").dependOn(&b.addRunArtifact(projection_test).step);

    // Supply an official, unmodified NormalizationTest.txt on demand.
    // This step is not a dependency of test or install.
    const nfd_step = b.step("test-normalization", "Check NFD, NFC, NFKD and NFKC against Unicode 17.0.0");
    if (b.option(std.Build.LazyPath, "normalization-cases", "Path to Unicode 17 NormalizationTest.txt")) |cases| {
        const nfd = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/agent/normalization_reference.zig"),
            .target = target,
            .optimize = optimize,
        }) });
        nfd.root_module.addAnonymousImport("normalization-cases", .{ .root_source_file = cases });
        nfd_step.dependOn(&b.addRunArtifact(nfd).step);
    } else nfd_step.dependOn(&b.addFail("Supply -Dnormalization-cases=/path/to/NormalizationTest.txt").step);

    // Optional black-box tests exercise the actual installed native executable.
    // Neither the default build nor unit tests require Python or network access.
    const python = b.option([]const u8, "python", "Python 3.10+ executable for CLI tests") orelse
        if (@import("builtin").os.tag == .windows) "python" else "python3";
    const cli_tests = b.addSystemCommand(&.{ python, "-I", "-B" });
    cli_tests.addFileArg(b.path("tests/cli.py"));
    cli_tests.setEnvironmentVariable("PI_TEST_BIN", b.getInstallPath(.bin, exe.out_filename));
    cli_tests.step.dependOn(b.getInstallStep());
    const cli_step = b.step("test-cli", "Run offline native CLI tests (requires Python 3.10+)");
    cli_step.dependOn(&cli_tests.step);
    const example = b.addExecutable(.{
        .name = "pi-embedded",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/embedded.zig"),
            .target = target,
            .optimize = optimize,
            .strip = true,
            .imports = &.{.{ .name = "pi_zig", .module = mod }},
        }),
    });
    const run_example = b.addRunArtifact(example);
    b.step("example", "Run an in-memory, offline SDK session").dependOn(&run_example.step);
    const test_example = b.addRunArtifact(example);
    test_example.expectStdOutEqual("Hello Zig\nTwo turns\n");
    b.step("test-sdk", "Build and verify the offline SDK example").dependOn(&test_example.step);
    // The maintainer is a host-side tool, not installed or needed by consumers.
    const tools_module = b.createModule(.{
        .root_source_file = b.path("tools/native/main.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const projection_tool = b.addExecutable(.{ .name = "pi-tools", .root_module = tools_module });
    const run_tool = b.addRunArtifact(projection_tool);
    run_tool.setCwd(b.path(""));
    if (b.args) |args| run_tool.addArgs(args);
    b.step("tools", "Run Zig-only offline maintainer projections").dependOn(&run_tool.step);
    const test_tool = b.addTest(.{ .root_module = tools_module });
    b.step("test-tools", "Run maintainer parser tests").dependOn(&b.addRunArtifact(test_tool).step);

    // Run the actual target executable in separate per-case scratch dirs.
    // This Zig-only suite is additive until the legacy checklist is complete.
    const cli_native_mod = b.createModule(.{
        .root_source_file = b.path("tests/native/cli.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = b.graph.host.result.os.tag != .windows,
        .strip = true,
    });
    if (b.graph.host.result.os.tag == .linux) cli_native_mod.linkSystemLibrary("util", .{});
    cli_native_mod.addAnonymousImport("cli-contract-pin", .{ .root_source_file = b.path("tests/cli-options.json") });
    cli_native_mod.addAnonymousImport("rpc-contract-pin", .{ .root_source_file = b.path("tests/rpc-commands.json") });
    cli_native_mod.addAnonymousImport("sequence-demo", .{ .root_source_file = b.path("examples/offline-sequence.json") });
    cli_native_mod.addAnonymousImport("edit-cases-pin", .{ .root_source_file = b.path("tests/edit-cases.json") });
    cli_native_mod.addAnonymousImport("model-catalog-pin", .{ .root_source_file = b.path("src/coding_agent/pi-models.json") });
    cli_native_mod.addAnonymousImport("read-demo", .{ .root_source_file = b.path("examples/offline-read.json") });
    const cli_native_runner = b.addExecutable(.{ .name = "pi-native-cli-tests", .root_module = cli_native_mod });
    const cli_native_run = b.addRunArtifact(cli_native_runner);
    cli_native_run.addArtifactArg(exe);
    _ = cli_native_run.addOutputDirectoryArg("pi-cli-native-scratch");
    cli_native_run.has_side_effects = true;
    if (b.args) |args| cli_native_run.addArgs(args);
    b.step("test-cli-native", "Run Zig CLI tests through the real binary").dependOn(&cli_native_run.step);

    const check_step = b.step("check", "Run unit, native CLI and embedding tests");
    check_step.dependOn(&test_example.step);
    check_step.dependOn(test_step);
    check_step.dependOn(cli_step);
}
