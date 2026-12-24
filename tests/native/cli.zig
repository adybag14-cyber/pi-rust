//! Zig black-box tests: spawn the real executable, not library stand-ins.
const std = @import("std");
const builtin = @import("builtin");
const Case = @import("case.zig");
const proc = @import("process.zig");
const registry = @import("registry.zig");
const Io = std.Io;

const CaseFn = *const fn (*Case) anyerror!void;

const Entry = struct {
    name: []const u8,
    run: CaseFn,
};

const cases = [_]Entry{
    .{ .name = "runner_captures_final_stdout_stderr_and_exit", .run = harnessOutput },
    .{ .name = "runner_enforces_one_deadline_after_streams_close", .run = harnessTimeout },
    .{ .name = "runner_rejects_excess_output", .run = harnessLimit },
    .{ .name = "runner_deadline_with_open_pipes", .run = harnessHeldOpen },
    .{ .name = "runner_preserves_the_original_cli_catalogue", .run = harnessLegacyRegistry },
    .{ .name = "native_offline_mock_prompt_stdout", .run = mockPrompt },
    .{ .name = "native_no_credentials_are_inherited", .run = mockDoesNotUseCredentials },
} ++ named(@import("terminal_cases.zig").cases) ++
    named(@import("offline_cases.zig").cases) ++
    named(@import("provider_cases.zig").cases) ++
    named(@import("session_cases.zig").cases) ++
    named(@import("contract_cli_cases.zig").cases) ++
    named(@import("tree_cases.zig").cases) ++ named(@import("branch_summary_cases.zig").cases) ++ named(@import("prompt_cases.zig").cases) ++
    named(@import("tool_cases.zig").cases) ++ named(@import("wire_cases.zig").cases) ++ named(@import("compact_cases.zig").cases) ++
    named(@import("policy_cases.zig").cases) ++ named(@import("archive_cases.zig").cases) ++ named(@import("profile_cases.zig").cases) ++ named(@import("search_cases.zig").cases) ++ named(@import("edit_cases.zig").cases) ++ named(@import("read_cases.zig").cases) ++ named(@import("stats_cases.zig").cases) ++ named(@import("export_cases.zig").cases) ++ named(@import("persist_cases.zig").cases) ++ named(@import("stream_cases.zig").cases) ++ named(@import("live_cases.zig").cases) ++ named(@import("rpc_turn_cases.zig").cases) ++ named(@import("model_cases.zig").cases) ++ named(@import("output_cases.zig").cases) ++ named(@import("history_cases.zig").cases) ++ named(@import("mcp_cases.zig").cases) ++ named(@import("custom_cases.zig").cases) ++ named(@import("selector_cases.zig").cases) ++ named(@import("skill_cases.zig").cases) ++ named(@import("catalog_cases.zig").cases) ++ named(@import("wire_stream_cases.zig").cases) ++ named(@import("retries_cases.zig").cases);

fn named(comptime values: anytype) [values.len]Entry {
    var out: [values.len]Entry = undefined;
    inline for (values, 0..) |entry, index| {
        out[index] = .{ .name = entry[0], .run = entry[1] };
    }
    return out;
}

pub fn main(init: std.process.Init) void {
    start(init) catch |err| {
        std.debug.print("pi-cli-tests: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn start(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const raw = try init.minimal.args.toSlice(a);
    if (raw.len == 10 and Case.eql(raw[8], "--fixture-tree-summary-host"))
        return @import("branch_summary_cases.zig").host(init, raw);
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        if (raw.len > 4 and Case.eql(raw[1], "--fixture-pty-job-owner"))
            return @import("posix_pty.zig").ownedJobSupervisor(a, io, raw[2..]);
    }
    if (raw.len == 2 and Case.eql(raw[1], "draft.txt")) {
        // This test-only entry point is reached via the configured editor
        // path, with exactly the owned exchange directory as cwd.
        return externalDraftFixture(a, io, init.environ_map);
    }
    if (raw.len == 2 and Case.eql(raw[1], "--fixture-output")) {
        try Io.File.stdout().writeStreamingAll(io, "stdout-body\nfinal stdout");
        try Io.File.stderr().writeStreamingAll(io, "stderr-body\nfinal stderr");
        std.process.exit(17);
    }
    if (raw.len == 2 and Case.eql(raw[1], "--fixture-close-and-hold")) {
        // This child is a private fixture created by the harness, never pi
        // itself or another process. EOF must not defeat the harness deadline.
        Io.File.stdout().close(io);
        Io.File.stderr().close(io);
        try Io.sleep(io, .fromSeconds(5), .awake);
        return;
    }
    if (raw.len == 2 and Case.eql(raw[1], "--fixture-pipes-hold")) {
        try Io.sleep(io, .fromSeconds(5), .awake);
        return;
    }
    if (raw.len == 2 and (Case.eql(raw[1], "--fixture-excess") or Case.eql(raw[1], "--fixture-excess-stderr"))) {
        const block = [_]u8{'x'} ** 1024;
        const pipe = if (Case.eql(raw[1], "--fixture-excess")) Io.File.stdout() else Io.File.stderr();
        for (0..512) |_| try pipe.writeStreamingAll(io, &block);
        try Io.sleep(io, .fromSeconds(5), .awake);
        return;
    }

    if (comptime builtin.os.tag == .windows) {
        if (raw.len == 4 and Case.eql(raw[1], "--fixture-observe-conpty-viewport"))
            return @import("windows_pty.zig").observeViewport(io, raw[2], raw[3]);
        if (raw.len == 4 and Case.eql(raw[1], "--fixture-observe-conpty-composer"))
            return @import("windows_pty.zig").observeIdleComposer(io, raw[2], raw[3]);
        if (raw.len == 5 and Case.eql(raw[1], "--fixture-conpty-output-only"))
            return @import("windows_pty.zig").observeRedirectedOutput(init, raw[2], raw[3], raw[4]);
    }

    if (raw.len < 3) return error.ExpectedBinaryAndScratch;
    try registry.validate(a, registry.original_names, registry.original_count, &cases);
    // Zig supplies relative artifact paths when its cache lives in the
    // checkout (including hosted CI); resolve before changing child cwd.
    const location = try std.process.currentPathAlloc(io, a);
    const binary = try Io.Dir.cwd().realPathFileAlloc(io, raw[1], a);
    const scratch = if (std.fs.path.isAbsolute(raw[2])) raw[2] else try std.fs.path.resolve(a, &.{ location, raw[2] });
    var filter: ?[]const u8 = null;
    var list_only = false;
    var i: usize = 3;
    while (i < raw.len) : (i += 1) {
        if (Case.eql(raw[i], "--list") and !list_only) {
            list_only = true;
        } else if (Case.eql(raw[i], "--filter") and filter == null and i + 1 < raw.len) {
            i += 1;
            filter = raw[i];
        } else return error.UnrecognizedCaseSelector;
    }

    const self = if (std.fs.path.isAbsolute(raw[0])) raw[0] else try Io.Dir.cwd().realPathFileAlloc(io, raw[0], a);
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, scratch);
    var random: [12]u8 = undefined;
    io.random(&random);
    const sid = std.fmt.bytesToHex(random, .lower);
    const run_path = try std.fs.path.join(a, &.{ scratch, &sid });
    try cwd.createDir(io, run_path, .default_dir);
    defer cwd.deleteTree(io, run_path) catch |err| {
        std.debug.print("could not remove owned fixture root {s}: {s}\n", .{ run_path, @errorName(err) });
    };

    var failed: usize = 0;
    var passed: usize = 0;
    var skipped: usize = 0;
    var selected: usize = 0;
    for (&cases, 0..) |*entry, index| {
        if (filter) |match| if (std.mem.indexOf(u8, entry.name, match) == null) continue;
        selected += 1;
        if (list_only) {
            var buffer: [256]u8 = undefined;
            var writer = Io.File.stdout().writer(io, &buffer);
            try writer.interface.print("{s}\n", .{entry.name});
            try writer.interface.flush();
            continue;
        }
        var case_alloc = std.heap.ArenaAllocator.init(init.gpa);
        defer case_alloc.deinit();
        const isolated = case_alloc.allocator();
        const directory = try std.fmt.allocPrint(isolated, "{d}", .{index});
        var ctx = try Case.create(isolated, io, run_path, binary, self, init.environ_map, directory);
        const result = entry.run(&ctx);
        // Even assertion failures may not leave user-facing state or clutter.
        const removed = ctx.deinit();
        result catch |err| {
            if (err == error.SkipZigTest) {
                std.debug.print("SKIP {s}: {s}\n", .{ entry.name, skipReason(entry.name) });
                skipped += 1;
            } else {
                std.debug.print("FAIL {s}: {s}\n", .{ entry.name, @errorName(err) });
                failed += 1;
            }
            try removed;
            continue;
        };
        try removed;
        std.debug.print("PASS {s}\n", .{entry.name});
        passed += 1;
    }
    if (selected == 0) return error.NoMatchingCase;
    if (list_only) return;
    std.debug.print("Zig CLI native: {d} passed; {d} failed; {d} skipped; {d} selected.\n", .{ passed, failed, skipped, selected });
    if (failed != 0) return error.CaseFailed;
}

fn externalDraftFixture(a: std.mem.Allocator, io: Io, child_env: *const std.process.Environ.Map) !void {
    const name = "draft.txt";
    const here = try std.process.currentPathAlloc(io, a);
    const leaf = std.fs.path.basename(here);
    const prefix = "pi-editor-";
    if (!std.mem.startsWith(u8, leaf, prefix) or leaf.len != prefix.len + 32 or
        !Case.eql(std.fs.path.basename(std.fs.path.dirname(here) orelse return error.UnownedDraftFixture), "agent"))
        return error.UnownedDraftFixture;
    for (leaf[prefix.len..]) |b| if (!((b >= '0' and b <= '9') or (b >= 'a' and b <= 'f')))
        return error.UnownedDraftFixture;
    const dir = Io.Dir.cwd();
    const named_stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
    if (named_stat.kind != .file or named_stat.nlink != 1 or named_stat.size > 64) return error.UnownedDraftFixture;
    const normal = try dir.openFile(io, name, .{ .mode = .read_write, .follow_symlinks = false, .allow_directory = false });
    const version = builtin.zig_version;
    const file = if (comptime builtin.os.tag == .windows and version.major == 0 and version.minor == 16 and version.patch == 0) changed: {
        var adjusted = normal;
        adjusted.flags.nonblocking = true;
        break :changed adjusted;
    } else normal;
    var fail = false;
    {
        defer file.close(io);
        const opened = try file.stat(io);
        if (opened.kind != .file or opened.nlink != 1 or opened.inode != named_stat.inode or opened.size != named_stat.size)
            return error.UnownedDraftFixture;
        var contents: [65]u8 = undefined;
        const got = try file.readPositionalAll(io, &contents, 0);
        if (got != opened.size) return error.UnownedDraftFixture;
        fail = Case.eql(contents[0..got], "retain original draft");
        if (!fail and !Case.eql(contents[0..got], "edit this owned draft")) return error.UnownedDraftFixture;
        if (!fail and (!child_env.contains("TERM") or child_env.contains("OSC7577_TOKEN")))
            return error.UnexpectedFixtureEditorEnvironment;
        const replacement = if (fail) "test rejected editor write" else "/help\nreturned π";
        try file.writePositionalAll(io, replacement, 0);
        try file.setLength(io, replacement.len);
    }
    if (fail) std.process.exit(19);
}

fn harnessLegacyRegistry(ctx: *Case) !void {
    const Id = struct { name: []const u8 };
    const retained = &[_]Id{ Id{ .name = "test_alpha" }, Id{ .name = "test_beta" } };
    const newer = retained.* ++ [_]Id{.{ .name = "test_delta" }};
    const given = "test_alpha\ntest_beta\n";
    try registry.validate(ctx.a, given, 2, retained);
    try registry.validate(ctx.a, "test_alpha\r\ntest_beta\r\n", 2, &newer);
    try std.testing.expectError(error.MissingLegacyCliCase, registry.validate(ctx.a, "test_alpha\ntest_gamma\n", 2, retained));
    try std.testing.expectError(error.DuplicateCliCase, registry.validate(ctx.a, given, 2, &[_]Id{ retained[0], retained[1], retained[1] }));
    try std.testing.expectError(error.MalformedLegacyRegistry, registry.validate(ctx.a, "test_alpha\ntest_alpha\n", 2, retained));
    try std.testing.expectError(error.MalformedLegacyRegistry, registry.validate(ctx.a, "test_beta\ntest_alpha\n", 2, retained));
    try std.testing.expectError(error.MalformedLegacyRegistry, registry.validate(ctx.a, "test_alpha\ntest_b-eta\n", 2, retained));
    try std.testing.expectError(error.MalformedLegacyRegistry, registry.validate(ctx.a, "test_alpha\n\ntest_beta\n", 3, retained));
    try std.testing.expectError(error.MalformedLegacyRegistry, registry.validate(ctx.a, given, 3, retained));
}

fn harnessOutput(ctx: *Case) !void {
    const out = try proc.collect(ctx.a, ctx.io, .{
        .cwd = ctx.root,
        .argv = &.{ ctx.runner, "--fixture-output" },
        .environ = &ctx.env,
    });
    try std.testing.expect(out.term == .exited and out.term.exited == 17);
    try std.testing.expectEqualStrings("stdout-body\nfinal stdout", out.stdout);
    try std.testing.expectEqualStrings("stderr-body\nfinal stderr", out.stderr);
}

fn harnessTimeout(ctx: *Case) !void {
    const deadline = proc.now(ctx.io, 4000);
    try std.testing.expectError(error.ChildWaitTimeout, proc.collect(ctx.a, ctx.io, .{
        .cwd = ctx.root,
        .argv = &.{ ctx.runner, "--fixture-close-and-hold" },
        .environ = &ctx.env,
        .timeout_ms = 1250,
    }));
    try std.testing.expect(!proc.expired(ctx.io, deadline));
}

fn harnessLimit(ctx: *Case) !void {
    const deadline = proc.now(ctx.io, 4000);
    for ([_][]const u8{ "--fixture-excess", "--fixture-excess-stderr" }) |flag| {
        try std.testing.expectError(error.StreamTooLong, proc.collect(ctx.a, ctx.io, .{
            .cwd = ctx.root,
            .argv = &.{ ctx.runner, flag },
            .environ = &ctx.env,
            .each_limit = 1024,
            .timeout_ms = 1800,
        }));
    }
    try std.testing.expect(!proc.expired(ctx.io, deadline));
}

fn harnessHeldOpen(ctx: *Case) !void {
    const deadline = proc.now(ctx.io, 4000);
    try std.testing.expectError(error.Timeout, proc.collect(ctx.a, ctx.io, .{
        .cwd = ctx.root,
        .argv = &.{ ctx.runner, "--fixture-pipes-hold" },
        .environ = &ctx.env,
        .timeout_ms = 1250,
    }));
    try std.testing.expect(!proc.expired(ctx.io, deadline));
}

fn mockPrompt(ctx: *Case) !void {
    try ctx.answers(&.{"Hello from Zig."});
    const out = try ctx.pi(&.{ "--no-tools", "--no-session", "-p", "fixture only" }, .{});
    try std.testing.expectEqualStrings("Hello from Zig.\n", out.stdout);
    try std.testing.expectEqualStrings("", out.stderr);
    try std.testing.expect(!(try ctx.exists("sessions")));
}

fn mockDoesNotUseCredentials(ctx: *Case) !void {
    for ([_][]const u8{ "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GITHUB_TOKEN", "SSH_AUTH_SOCK" }) |name| {
        try std.testing.expect(ctx.env.get(name) == null);
    }
    try std.testing.expectError(error.NonLoopbackFixture, ctx.pi(
        &.{ "--base-url", "https://example.invalid", "--api-key", "dummy" },
        .{ .mock = false },
    ));
    try std.testing.expectError(error.CredentialUnsafeForFixture, ctx.pi(
        &.{ "--base-url", "http://127.0.0.1:1/", "--api-key", "not-the-fake-key" },
        .{ .mock = false },
    ));
}

fn skipReason(name: []const u8) []const u8 {
    const known = std.StaticStringMap([]const u8).initComptime(.{
        .{ "test_fullscreen_and_truecolor_are_interactive_only", "PTY-backed terminal color test" },
        .{ "test_fullscreen_editor_keyboard_history_paste_and_terminal_restore", "PTY-backed native key editor" },
        .{ "test_fullscreen_pty_already_exited_child_retains_last_bytes", "POSIX PTY; Windows uses ConPTY" },
        .{ "test_posix_fullscreen_suspend_restores_own_pty_and_resumes_exact_draft", "requires POSIX foreground job control; Windows verifies the non-suspending fallback" },
        .{ "test_redirected_stdout_with_terminal_stdin_is_one_shot_without_consuming_input", "POSIX terminal stdin and redirected stdout" },
        .{ "test_direct_rpc_shell_async_abort_does_not_store_cancelled_output", "POSIX shell replaces itself with fixture sleep" },
        .{ "test_optional_output_deadline", "exec replaces sh with the test process on POSIX" },
        .{ "test_dangling_parent_link_never_redirects_reads_or_edits", "unprivileged Windows symlink creation is not portable" },
        .{ "test_dangling_link_stops_variant_search_even_when_an_alternative_exists", "unprivileged Windows symlink creation is not portable" },
        .{ "test_windows_fullscreen_console_uses_unicode_without_changing_code_pages", "Windows ConPTY Unicode editor" },
        .{ "test_windows_owned_conpty_composer_observations_and_split_input", "Windows owned ConPTY fixture control" },
        .{ "test_windows_fullscreen_idle_composer_repaints_after_width_and_height_resize_without_input", "Windows owned ConPTY composer" },
        .{ "test_windows_normal_shell_child_telemetry_default_and_override", "Windows shell child environment" },
        .{ "test_windows_drive_aliases_resolve_attachments_in_the_same_fixture", "Windows drive aliases" },
    });
    return known.get(name) orelse "unmapped skip";
}
