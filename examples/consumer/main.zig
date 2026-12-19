//! A fixture consumer compiled from this standalone package. It depends on
//! the public pi_zig module only, with no provider, tools or filesystem.
const std = @import("std");
const pi = @import("pi_zig");
const sdk = pi.sdk;
const eq = std.mem.eql;

const first_line =
    \\{"type":"session","version":3,"id":"standalone-archive","timestamp":"2026-12-15T00:00:00.000Z","cwd":"."}
;
const lines =
    \\{"type":"message","id":"begin","parentId":null,"message":{"role":"user","content":"Question"}}
    \\{"type":"message","id":"left","parentId":"begin","message":{"role":"assistant","content":"Alternate fixture"}}
    \\{"type":"message","id":"right","parentId":"begin","message":{"role":"assistant","content":"Active fixture"}}
;

fn validate(a: std.mem.Allocator) !void {
    const bytes = try a.dupe(u8, first_line ++ "\n" ++ lines ++ "\n");
    defer a.free(bytes);

    var scanned = try sdk.inspectJsonlHeader(a, bytes);
    defer scanned.deinit();
    var current = try sdk.inspectJsonl(a, bytes, .active);
    defer current.deinit();
    var alternative = try sdk.inspectPiProjection(a, bytes, "left");
    defer alternative.deinit();

    var visible = try sdk.inspectJsonlTranscript(a, bytes, "left");
    defer visible.deinit();
    if (sdk.inspectJsonlTranscript(a, bytes, "unknown-entry")) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.UnexpectedArchiveBranch;
    } else |err| {
        if (err != error.UnknownEntry) return err;
    }

    // The independent results must not borrow even the header strings from
    // the caller's archived input, and selecting one branch must not leak
    // a sibling into the other branch.
    @memset(bytes, 0);

    if (scanned.format != .pi or (scanned.version orelse 0) != 3 or
        !eq(u8, scanned.id, "standalone-archive")) return error.HeaderNotOwned;
    if (current.entries.len != 2 or current.leaf == null or
        !eq(u8, current.leaf.?, "right") or !eq(u8, current.entries[0].content, "Question") or
        !eq(u8, current.entries[1].content, "Active fixture")) return error.ActiveScopeMismatch;
    const history = alternative.history;
    if (history.entries.len != 2 or history.leaf == null or
        !eq(u8, history.leaf.?, "left") or !eq(u8, history.entries[0].content, "Question") or
        !eq(u8, history.entries[1].content, "Alternate fixture")) return error.AlternateScopeMismatch;

    if (visible.rows.len != 2 or !eq(u8, visible.rows[0].entryId, "begin") or
        !eq(u8, visible.rows[1].entryId, "left") or
        !eq(u8, visible.rows[1].text orelse return error.MissingVisibleSnapshot, "Alternate fixture"))
        return error.VisibleSnapshotMismatch;

    // The header-only reader deliberately does not certify the body.
    const broken = first_line ++ "\n" ++ "{broken document";
    var header_only = try sdk.inspectJsonlHeader(a, broken);
    defer header_only.deinit();
    if (!eq(u8, header_only.id, scanned.id)) return error.HeaderScopeMismatch;
    if (sdk.inspectJsonl(a, broken, .active)) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.AcceptedMalformedBody;
    } else |err| {
        if (err == error.OutOfMemory) return err;
    }
}

fn validateMigration(a: std.mem.Allocator) !void {
    const legacy =
        \\{"type":"session","id":"archive","cwd":"."}
        \\{"type":"message","message":{"role":"user","content":"input"}}
        \\{"type":"message","message":{"role":"hookMessage","content":"inert"}}
    ;
    var input = legacy.*;
    var upgraded: sdk.MigratedArchive = try sdk.migrateSessionEntries(a, &input);
    defer upgraded.deinit();
    if (!eq(u8, &input, legacy)) return error.SourceMutated;
    @memset(&input, 0);
    if (upgraded.entries != 2 or upgraded.original_version != 1) return error.WrongMigration;
    var view = try sdk.inspectJsonl(a, upgraded.bytes, .active);
    defer view.deinit();
    if (view.entries.len != 2 or !eq(u8, view.entries[1].role, "custom") or
        !eq(u8, view.entries[0].content, "input") or !eq(u8, view.leaf orelse return error.MissingLeaf, "legacy-2"))
        return error.InvalidUpgradedView;
}

const NativeHook = struct {
    value: u8 = 0,
    outcomes: u8 = 0,
    activity: u8 = 0,

    fn observe(ctx: ?*anyopaque, event: sdk.NativePromptActivity) void {
        const self: *NativeHook = @ptrCast(@alignCast(ctx.?));
        self.activity = switch (event) {
            .prompt_started => if (self.activity == 0) 1 else 99,
            .user_entry => if (self.activity == 1) 2 else 99,
            else => 99,
        };
    }

    fn outcome(ctx: ?*anyopaque, result: sdk.NativePromptOutcome) void {
        const self: *NativeHook = @ptrCast(@alignCast(ctx.?));
        self.outcomes = if (result == .failed and self.outcomes == 0 and self.activity == 2) 1 else 99;
    }

    fn receive(ctx: ?*anyopaque, event: sdk.NativeLifecycleEvent) void {
        const self: *NativeHook = @ptrCast(@alignCast(ctx.?));
        if (!eq(u8, event.extension_id, "archive.hook")) {
            self.value = 99;
            return;
        }
        self.value = switch (event.kind) {
            .session_start => if (self.value == 0) 1 else 99,
            .shutdown => if (self.value == 1) 2 else 99,
        };
    }

    fn noModel(_: *anyopaque, _: std.mem.Allocator, _: []const pi.ai.ChatMessage, _: []const u8) anyerror!pi.ai.ModelResponse {
        return error.UnexpectedModelCall;
    }

    fn verify(init: std.process.Init) !void {
        var hook: NativeHook = .{};
        {
            var session = try sdk.createAgentSession(init.gpa, init.io, .{
                .client = .{ .ptr = &hook, .completeFn = noModel },
                .native_extension = .{
                    .id = "archive.hook",
                    .manifest = "{\"id\":\"archive.hook\",\"version\":1,\"capability\":\"lifecycle-prompt-activity\"}",
                    .context = &hook,
                    .receive = receive,
                    .observe_prompt = outcome,
                    .observe_activity = observe,
                },
            });
            defer session.deinit();
            if (session.prompt("owned archive fixture", null)) |value| {
                var owned = value;
                owned.deinit(init.gpa);
                return error.UnexpectedArchiveResult;
            } else |err| {
                if (err != error.UnexpectedModelCall) return err;
            }
            if (hook.value != 1 or hook.outcomes != 1 or !(try session.detachNativeExtension()) or try session.detachNativeExtension()) return error.LifecycleScope;
        }
        if (hook.value != 2) return error.DuplicateShutdown;
    }
};

fn validateMcp(a: std.mem.Allocator) !void {
    const config = "{\"mcpServers\":{\"owned\":{\"command\":\"NEVER-RUN-ME\"}}}";
    var input = config.*;
    var result: sdk.McpConfigSnapshot = try sdk.inspectMcpConfig(a, &input, null);
    defer result.deinit();
    @memset(&input, 0);
    if (result.servers.len != 1 or !eq(u8, result.servers[0].name, "owned") or
        result.servers[0].kind != .stdio or !result.servers[0].enabled or
        result.servers[0].scope != .user) return error.McpConfigScope;
}

fn validateMcpTemplateAdmission(a: std.mem.Allocator) !void {
    const data =
        \\{"mcpServers":{"owned":{"url":"http://127.0.0.1:8034/mcp","headers":{"X-Private":"fictional-not-sent"}}}}
    ;
    // A deliberately nonfunctional I/O backend makes the archived negative
    // witness incapable of connecting, even if the admission gate regresses.
    const target: sdk.McpResourceTemplateProbe = .{ .configuration = data, .name = "owned", .port = 8034 };
    if (sdk.summarizeMcpResourceTemplates(a, std.Io.failing, target)) |_| {
        return error.UnexpectedTemplateAdmission;
    } else |err| {
        if (err != error.McpProbeNotPermitted) return err;
    }
}

fn validatePackage(a: std.mem.Allocator) !void {
    const fixture = "{\"name\":\"inert\",\"scripts\":{\"install\":\"NEVER-RUN\"},\"pi\":{\"prompts\":[]}}";
    var input = fixture.*;
    var report: sdk.PackageManifestSummary = try sdk.inspectPackageManifest(a, &input);
    defer report.deinit();
    @memset(&input, 0);
    if (!eq(u8, report.name orelse return error.NoPackageName, "inert") or report.scripts != 1 or
        !report.explicit_pi or report.declarations.prompts != @as(?usize, 0) or
        report.declarations.extensions != null) return error.PackageInspectionScope;
}

fn validatePassivePreflights(a: std.mem.Allocator) !void {
    var report = try sdk.inspectMcpMigration(a, .vscode_json,
        \\{"servers":{"fixture_name":{"type":"stdio","command":"never-execute-this"}}}
    , null);
    defer report.deinit();
    if (report.rows.len != 1 or report.rows[0].transport != .stdio or
        !eq(u8, report.rows[0].name, "fixture_name") or report.rows[0].collision != .none)
        return error.McpMigrationScope;
    const selection = try sdk.inspectPackageSelectors(a,
        \\{"pi":{"prompts":["prompts/*.md","prompts/**/*.md"],"skills":[]}}
    );
    const prompts = selection.prompts orelse return error.PackageSelectorBoundary;
    const skills = selection.skills orelse return error.PackageSelectorBoundary;
    if (!selection.explicit_pi or prompts.compatible != 1 or
        prompts.unsupported_pattern != 1 or skills.compatible != 0)
        return error.PackageSelectorBoundary;
}

const NativeSessionHook = struct {
    phase: u8 = 0,
    markers: usize = 0,

    fn lifecycle(ctx: ?*anyopaque, event: sdk.NativeLifecycleEvent) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        if (!eq(u8, event.extension_id, "archive.session-hook")) {
            self.phase = 99;
            return;
        }
        self.phase = switch (event.kind) {
            .session_start => if (self.phase == 0 and self.markers == 0) 1 else 99,
            .shutdown => if (self.phase == 1 and self.markers == 2) 2 else 99,
        };
    }

    fn changed(ctx: ?*anyopaque, kind: sdk.NativeSessionChange) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        const expected: []const sdk.NativeSessionChange = &.{ .renamed, .created };
        if (self.phase != 1 or self.markers >= expected.len or expected[self.markers] != kind) {
            self.phase = 99;
            return;
        }
        self.markers += 1;
    }

    fn noModel(_: *anyopaque, _: std.mem.Allocator, _: []const pi.ai.ChatMessage, _: []const u8) anyerror!pi.ai.ModelResponse {
        return error.UnexpectedModelCall;
    }

    fn verify(init: std.process.Init) !void {
        var hook: NativeSessionHook = .{};
        var session = try sdk.createAgentSession(init.gpa, init.io, .{
            .client = .{ .ptr = &hook, .completeFn = noModel },
            .native_extension = .{
                .id = "archive.session-hook",
                .manifest = "{\"id\":\"archive.session-hook\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-transitions\"]}",
                .context = &hook,
                .receive = lifecycle,
                .observe_session = changed,
            },
        });
        defer session.deinit();
        try session.setSessionName("Archive-only fixture");
        try session.setSessionName("Archive-only fixture");
        try session.newSession();
        if (hook.phase != 1 or hook.markers != 2 or !(try session.detachNativeExtension()))
            return error.NativeSessionNotificationScope;
        try session.newSession();
        if (hook.phase != 2 or hook.markers != 2) return error.NativeSessionNotificationAfterDetach;
    }
};

const NativeReadHook = struct {
    phase: enum { waiting, active, closed, invalid } = .waiting,
    marks: usize = 0,

    fn lifecycle(ctx: ?*anyopaque, value: sdk.NativeLifecycleEvent) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        if (!eq(u8, value.extension_id, "archive.read-hook")) {
            self.phase = .invalid;
            return;
        }
        self.phase = switch (value.kind) {
            .session_start => if (self.phase == .waiting) .active else .invalid,
            .shutdown => if (self.phase == .active) .closed else .invalid,
        };
    }

    fn execution(ctx: ?*anyopaque, _: sdk.NativeReadExecution) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.marks += 1;
    }

    fn verify(init: std.process.Init) !void {
        var hook: NativeReadHook = .{};
        var mock = try pi.ai.mock.MockModel.loadFromJson(init.gpa,
            \\[{"expect":{"tools":[]},"tool_calls":[{"id":"blocked","name":"read","arguments":{"path":"not-read.txt"}}]},
            \\ {"content":"denied","expect":{"tools":[],"last_is_error":true,"last_contains":"tool disabled: read"}}]
        );
        defer mock.deinit(init.gpa);
        {
            var session = try sdk.createAgentSession(init.gpa, init.io, .{
                .client = mock.client(),
                .native_extension = .{
                    .id = "archive.read-hook",
                    .manifest = "{\"id\":\"archive.read-hook\",\"version\":2,\"capabilities\":[\"lifecycle\",\"read-execution\"]}",
                    .context = &hook,
                    .receive = lifecycle,
                    .observe_read_execution = execution,
                },
            });
            defer session.deinit();
            var result = try session.prompt("Owned offline tool-denial fixture", null);
            defer result.deinit(init.gpa);
            if (!eq(u8, result.final_text, "denied") or hook.phase != .active or hook.marks != 0)
                return error.NativeReadObservationGrantedTool;
        }
        if (hook.phase != .closed or hook.marks != 0) return error.NativeReadObservationScope;
    }
};

fn fillArchiveUsageId(_: ?*anyopaque, bytes: []u8) std.Io.RandomSecureError!void {
    @memset(bytes, 0x42);
}

fn unexpectedArchiveUsageModel(ctx: *anyopaque, _: std.mem.Allocator, _: []const pi.ai.ChatMessage, _: []const u8) anyerror!pi.ai.ModelResponse {
    const called: *bool = @ptrCast(@alignCast(ctx));
    called.* = true;
    return error.UnexpectedArchiveUsageModel;
}

fn validateActiveUsage(a: std.mem.Allocator) !void {
    const archive =
        \\{"type":"header","id":"archive-usage-fixture","cwd":".","tipId":{"emptyRoot":true}}
        \\{"type":"message","id":"retained","parentId":null,"role":"assistant","content":"Synthetic usage receipt","usage":{"input":11,"output":3}}
    ;
    // Import needs a generated ID. Supply fixed test bytes for that operation
    // only; the fixture does not grant any file, network or process I/O.
    var vtable = std.Io.failing.vtable.*;
    vtable.randomSecure = fillArchiveUsageId;
    const io: std.Io = .{ .userdata = null, .vtable = &vtable };
    var model_called = false;
    var live = try sdk.createAgentSession(a, io, .{
        .client = .{ .ptr = &model_called, .completeFn = unexpectedArchiveUsageModel },
        .id = "archive-usage-empty",
    });
    defer live.deinit();
    try live.importJsonl(archive, .tree);

    const empty: sdk.SessionUsageEvidence = try live.activeUsageEvidence();
    const retained = try live.usageEvidence();
    const empty_state = live.state();
    if (empty_state.session_file != null or empty_state.active_leaf != null or
        empty.eligible_entries != 0 or empty.usage_entries != 0 or
        empty.input.subtotal.source != .unavailable or empty.input.subtotal.tokens != null)
        return error.ArchiveActiveUsageNotEmpty;
    if (retained.eligible_entries != 1 or retained.usage_entries != 1 or
        retained.input.subtotal.source != .observed or retained.input.subtotal.tokens != @as(?u64, 11) or
        retained.output.subtotal.tokens != @as(?u64, 3))
        return error.ArchiveRetainedUsageMismatch;

    try live.selectLeaf("retained");
    const selected = try live.activeUsageEvidence();
    const selected_state = live.state();
    if (!std.meta.eql(selected, retained) or
        !eq(u8, selected_state.active_leaf orelse return error.ArchiveSelectedUsageMismatch, "retained"))
        return error.ArchiveSelectedUsageMismatch;
    if (model_called or selected_state.session_file != null) return error.ArchiveUsageBoundary;
}

pub fn main(init: std.process.Init) !void {
    try validate(init.gpa);
    try validateMigration(init.gpa);
    try validateMcp(init.gpa);
    try validateMcpTemplateAdmission(init.gpa);
    try validatePassivePreflights(init.gpa);
    try validatePackage(init.gpa);
    try NativeHook.verify(init);
    try NativeSessionHook.verify(init);
    try NativeReadHook.verify(init);
    try validateActiveUsage(init.gpa);
    try std.Io.File.stdout().writeStreamingAll(init.io, "Independent archive SDK contract passed\n");
}
