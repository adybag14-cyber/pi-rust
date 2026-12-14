//! Maintainer-only fixture checks and projections. Not installed with pi.
const std = @import("std");
const c = @import("common.zig");
const contracts = @import("contracts.zig");
const ucd = @import("ucd.zig");
const projections = @import("projections.zig");
const archive = @import("catalog.zig");
const differential = @import("differential.zig");

const usage =
    \\Usage: zig build tools -- <command> <input> [--check|--write]
    \\
    \\  cli-contracts <Pi checkout>   Compare pinned literal option spellings
    \\  rpc-contracts <Pi checkout>   Compare pinned JSONL declaration shapes
    \\  edit-cases <Pi checkout>      Project 26 pinned editor input/assertions
    \\  prompt-cases <Pi checkout>    Project 109 pinned argument/template assertions
    \\  model-cases <Pi checkout>     Project pinned model resolution oracle
    \\  model-catalog <Pi AI .tgz>    Project pinned provider metadata
    \\  model-words <UCD directory>   Project Unicode 17 model word/case data
    \\  graphemes <UCD directory>     Project Unicode 17 grapheme tables and cases
    \\  word-boundaries <UCD dir>  Project Unicode 17 default word boundary data
    \\  verify-fixtures <input dir>   Verify all nine pinned input projections
    \\  compare-cli <old.log> <new.log> [--partial]
    \\                               Compare exact named per-host CLI results
    \\  normalization <UCD dir>       Project Unicode 17 normalization tables
    \\       [--verify-cases]         Also verify the optional conformance file
    \\
    \\Read-only unless --write is explicitly given. No network or upstream
    \\execution. Use the exact inputs identified in the project documentation.
    \\
;

const Options = struct {
    command: []const u8,
    input: []const u8,
    write: bool = false,
    verify_cases: bool = false,
};

fn args(raw: []const [:0]const u8) !Options {
    if (raw.len < 2 or std.mem.startsWith(u8, raw[1], "-")) return error.ExpectedCommandAndInput;
    var out: Options = .{ .command = raw[0], .input = raw[1] };
    var mode: ?bool = null;
    for (raw[2..]) |option| {
        if (c.eql(option, "--check") or c.eql(option, "--write")) {
            if (mode != null) return error.ConflictingModes;
            mode = c.eql(option, "--write");
        } else if (c.eql(option, "--verify-cases") and !out.verify_cases) {
            out.verify_cases = true;
        } else return error.UnknownOption;
    }
    out.write = mode orelse false;
    return out;
}

fn start(init: std.process.Init) !void {
    const ctx: c.Context = .{ .a = init.arena.allocator(), .io = init.io };
    const raw = try init.minimal.args.toSlice(ctx.a);
    if (raw.len == 1 or (raw.len == 2 and c.eql(raw[1], "--help"))) {
        var buffer: [1024]u8 = undefined;
        var writer = std.Io.File.stdout().writer(ctx.io, &buffer);
        try writer.interface.writeAll(usage);
        try writer.interface.flush();
        return;
    }
    if (raw.len > 1 and c.eql(raw[1], "compare-cli")) {
        if (raw.len != 4 and !(raw.len == 5 and c.eql(raw[4], "--partial")))
            return error.ExpectedLegacyAndNativeLogs;
        return differential.compare(ctx, raw[2], raw[3], raw.len == 5);
    }
    const selected = try args(raw[1..]);
    if (selected.verify_cases and !c.eql(selected.command, "normalization")) return error.UnknownOption;
    if (c.eql(selected.command, "cli-contracts")) {
        if (selected.write) return error.CheckOnlyCommand;
        try contracts.cli(ctx, selected.input);
    } else if (c.eql(selected.command, "rpc-contracts")) {
        try contracts.rpc(ctx, selected.input, selected.write);
    } else if (c.eql(selected.command, "edit-cases")) {
        try projections.edits(ctx, selected.input, selected.write);
    } else if (c.eql(selected.command, "prompt-cases")) {
        try projections.prompts(ctx, selected.input, selected.write);
    } else if (c.eql(selected.command, "model-cases")) {
        try projections.modelReferences(ctx, selected.input, selected.write);
    } else if (c.eql(selected.command, "model-catalog")) {
        try archive.catalog(ctx, selected.input, selected.write);
    } else if (c.eql(selected.command, "model-words")) {
        try ucd.modelWords(ctx, selected.input, selected.write);
    } else if (c.eql(selected.command, "graphemes")) {
        try ucd.graphemes(ctx, selected.input, selected.write);
    } else if (c.eql(selected.command, "word-boundaries")) {
        try ucd.wordBoundaries(ctx, selected.input, selected.write);
    } else if (c.eql(selected.command, "normalization")) {
        try ucd.normalization(ctx, selected.input, selected.write, selected.verify_cases);
    } else if (c.eql(selected.command, "verify-fixtures")) {
        if (selected.write) return error.CheckOnlyCommand;
        const checkout = try std.fs.path.join(ctx.a, &.{ selected.input, "pi" });
        const data = try std.fs.path.join(ctx.a, &.{ selected.input, "ucd" });
        const tgz = try std.fs.path.join(ctx.a, &.{ selected.input, "pi-ai-1.10.0.tgz" });
        try contracts.cli(ctx, checkout);
        try contracts.rpc(ctx, checkout, false);
        try projections.edits(ctx, checkout, false);
        try projections.prompts(ctx, checkout, false);
        try projections.modelReferences(ctx, checkout, false);
        try archive.catalog(ctx, tgz, false);
        try ucd.modelWords(ctx, data, false);
        try ucd.graphemes(ctx, data, false);
        try ucd.normalization(ctx, data, false, true);
    } else return error.UnknownCommand;
}

pub fn main(init: std.process.Init) void {
    start(init) catch |err| {
        std.debug.print("pi-tools: {s}\n{s}", .{ @errorName(err), usage });
        std.process.exit(1);
    };
}

test "maintenance switches are read-only unless write is explicit" {
    const t = std.testing;
    try t.expect(!(try args(&.{ "rpc-contracts", "/tmp/pi" })).write);
    try t.expect((try args(&.{ "rpc-contracts", "/tmp/pi", "--write" })).write);
    try t.expectError(error.ConflictingModes, args(&.{ "rpc-contracts", "/tmp/pi", "--check", "--write" }));
    try t.expectError(error.UnknownOption, args(&.{ "rpc-contracts", "/tmp/pi", "--output" }));
    _ = contracts;
    _ = ucd;
    _ = projections;
    _ = archive;
    _ = differential;
}
