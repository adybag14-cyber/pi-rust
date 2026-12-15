//! Standalone consumer smoke test: exercise the dependency's public
//! pi_zig module, not the parent project's internal build graph.
//! Use b.path("main.zig") in place of pi.path(...) for your own app.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const pi = b.dependency("pi_zig", .{ .target = target, .optimize = optimize });
    const app = b.createModule(.{
        .root_source_file = pi.path("examples/embedded.zig"),
        .target = target,
        .optimize = optimize,
    });
    app.addImport("pi_zig", pi.module("pi_zig"));
    const exe = b.addExecutable(.{ .name = "consumer", .root_module = app });
    const run = b.addRunArtifact(exe);
    run.expectStdOutEqual("Hello Zig\nTwo turns\n");
    b.default_step.dependOn(&run.step);

    // A second, independently written user app must compile from this
    // standalone package and link only the dependency's public module.
    const external = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
    });
    external.addImport("pi_zig", pi.module("pi_zig"));
    const inspect = b.addExecutable(.{ .name = "archive-consumer", .root_module = external });
    const verify = b.addRunArtifact(inspect);
    verify.expectStdOutEqual("Independent archive SDK contract passed\n");
    b.default_step.dependOn(&verify.step);
}
