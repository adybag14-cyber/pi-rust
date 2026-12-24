const std = @import("std");

// An optional developer parity check can use frozen output from the same
// external oracle. Supplying it never starts Node, and the native parity test
// still enforces its complete fixture counts and expected values.
fn parityFixture(
    b: *std.Build,
    option: []const u8,
    description: []const u8,
    script: []const u8,
    generated_name: []const u8,
) std.Build.LazyPath {
    if (b.option(std.Build.LazyPath, option, description)) |existing| return existing;
    const reference = b.addSystemCommand(&.{"node"});
    reference.addFileArg(b.path(script));
    reference.has_side_effects = true; // recheck the current independent oracle
    return reference.captureStdOut(.{ .basename = generated_name });
}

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
    const parity = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tui/grapheme_reference.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    parity.root_module.addAnonymousImport("intl-cases", .{
        .root_source_file = parityFixture(b, "grapheme-cases", "Replay frozen Unicode 17 grapheme fixture text, without Node", "tests/grapheme_reference.mjs", "cases.txt"),
    });
    b.step("test-grapheme-parity", "Compare Unicode 17 cursor breaks with Node Intl.Segmenter").dependOn(&b.addRunArtifact(parity).step);

    const path_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/agent/tool_path_reference.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    path_test.root_module.addAnonymousImport("path-cases", .{
        .root_source_file = parityFixture(b, "path-cases", "Replay frozen same-platform path/URL fixture JSONL, without Node", "tests/path_reference.mjs", "paths.jsonl"),
    });
    b.step("test-path-parity", "Compare local filename spellings with a Node Unicode 17 oracle").dependOn(&b.addRunArtifact(path_test).step);

    const edit_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/agent/edit_reference.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    edit_test.root_module.addAnonymousImport("edit-cases", .{
        .root_source_file = parityFixture(b, "edit-cases", "Replay frozen byte-oriented edit fixture JSONL, without Node", "tests/edit_reference.mjs", "edits.jsonl"),
    });
    b.step("test-edit-parity", "Compare byte-level edit output with a Node Unicode 17 oracle").dependOn(&b.addRunArtifact(edit_test).step);

    const model_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/model_search_reference.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    model_test.root_module.addAnonymousImport("model-cases", .{
        .root_source_file = parityFixture(b, "model-cases", "Replay frozen Unicode/model-search text digest and JSONL, without Node", "tests/model_reference.mjs", "models.jsonl"),
    });
    b.step("test-model-parity", "Compare model searches and all Unicode scalars with a Node Unicode 17 oracle").dependOn(&b.addRunArtifact(model_test).step);

    const projection_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/projection_reference.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    projection_test.root_module.addAnonymousImport("projection-cases", .{
        .root_source_file = parityFixture(b, "projection-cases", "Replay frozen Pi v3 source/branch projection fixture JSONL, without Node", "tests/projection_reference.mjs", "projections.jsonl"),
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
    const run_tool_tests = b.addRunArtifact(test_tool);
    b.step("test-tools", "Run maintainer parser tests").dependOn(&run_tool_tests.step);

    // Run the actual target executable in separate per-case scratch dirs.
    // Every shipped CLI regression uses the native Zig fixture runner.
    const cli_native_mod = b.createModule(.{
        .root_source_file = b.path("tests/native/cli.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = b.graph.host.result.os.tag != .windows,
        .strip = true,
    });
    if (b.graph.host.result.os.tag == .linux) cli_native_mod.linkSystemLibrary("util", .{});
    // The in-process MCP transport case uses the public SDK, only in the host test runner.
    cli_native_mod.addImport("pi_zig", b.createModule(.{
        .root_source_file = b.path("src/native_fixture_root.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }));
    cli_native_mod.addAnonymousImport("cli-contract-pin", .{ .root_source_file = b.path("tests/cli-options.json") });
    cli_native_mod.addAnonymousImport("rpc-contract-pin", .{ .root_source_file = b.path("tests/rpc-commands.json") });
    cli_native_mod.addAnonymousImport("sequence-demo", .{ .root_source_file = b.path("examples/offline-sequence.json") });
    cli_native_mod.addAnonymousImport("edit-cases-pin", .{ .root_source_file = b.path("tests/edit-cases.json") });
    cli_native_mod.addAnonymousImport("model-catalog-pin", .{ .root_source_file = b.path("src/coding_agent/pi-models.json") });
    cli_native_mod.addAnonymousImport("read-demo", .{ .root_source_file = b.path("examples/offline-read.json") });
    const cli_native_runner = b.addExecutable(.{ .name = "pi-native-cli-tests", .root_module = cli_native_mod });
    const cli_native_run = b.addRunArtifact(cli_native_runner);
    if (b.option(std.Build.LazyPath, "test-cli-bin", "Existing compatible Pi executable to validate")) |bin| {
        cli_native_run.addFileArg(bin);
    } else {
        cli_native_run.addArg(b.getInstallPath(.bin, exe.out_filename));
        cli_native_run.step.dependOn(b.getInstallStep());
    }
    _ = cli_native_run.addOutputDirectoryArg("pi-cli-native-scratch");
    cli_native_run.has_side_effects = true;
    if (b.args) |args| cli_native_run.addArgs(args);
    const cli_step = b.step("test-cli", "Run offline CLI regression tests using Zig");
    cli_step.dependOn(&cli_native_run.step);
    b.step("test-cli-native", "Alias for the native Zig CLI regressions").dependOn(cli_step);

    const check_step = b.step("check", "Run unit, native CLI, SDK and maintainer tests");
    if (b.graph.host.result.os.tag == .windows) {
        // Keep parallel compilation. After the other full-check work has
        // finished, execute one Zig test-runner protocol at a time.
        const check_mod_tests = b.addRunArtifact(mod_tests);
        const check_exe_tests = b.addRunArtifact(exe_tests);
        const check_tool_tests = b.addRunArtifact(test_tool);
        check_mod_tests.step.dependOn(&test_example.step);
        check_mod_tests.step.dependOn(cli_step);
        check_mod_tests.step.dependOn(&exe_tests.step);
        check_mod_tests.step.dependOn(&test_tool.step);
        check_exe_tests.step.dependOn(&check_mod_tests.step);
        check_tool_tests.step.dependOn(&check_exe_tests.step);
        check_step.dependOn(&check_tool_tests.step);
    } else {
        check_step.dependOn(&test_example.step);
        check_step.dependOn(test_step);
        check_step.dependOn(cli_step);
        check_step.dependOn(&run_tool_tests.step);
    }
}
