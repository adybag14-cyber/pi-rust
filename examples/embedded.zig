//! No environment inspection, saved sessions, tool access or network calls.
const std = @import("std");
const pi = @import("pi_zig");

const View = struct {
    session: *pi.sdk.AgentSession,
    chunks: usize = 0,
    count_busy: usize = 0,

    fn observe(context: ?*anyopaque, event: pi.sdk.Event) void {
        const view: *View = @ptrCast(@alignCast(context.?));
        if (event.kind != .text_delta) return;
        view.chunks += 1;
        _ = view.session.getMessageCount() catch |err| {
            if (err == error.AgentBusy) view.count_busy += 1;
            return;
        };
    }
};

const RedactedView = struct {
    text_updates: usize = 0,
    prompts_finished: usize = 0,
    unexpected: bool = false,

    fn observe(context: ?*anyopaque, interest: pi.sdk_inspection.Interest) void {
        const view: *@This() = @ptrCast(@alignCast(context.?));
        switch (interest) {
            .text_updated => view.text_updates += 1,
            .prompt_finished => view.prompts_finished += 1,
            else => view.unexpected = true,
        }
    }
};

// The executable archive proof creates one temporary child and removes only
// that literal fixture. The SDK call receives the child handle, not a path.
fn verifyPackageCapability(init: std.process.Init) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    var random: [12]u8 = undefined;
    io.random(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    var storage: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&storage, "pi-sdk-manifest-{s}", .{&hex});
    try cwd.createDir(io, name, .default_dir);
    var directory_exists = true;
    defer if (directory_exists) cwd.deleteDir(io, name) catch {};
    {
        const dir = try cwd.openDir(io, name, .{ .follow_symlinks = false });
        defer dir.close(io);
        const leaf = "package.json";
        {
            const file = try dir.createFile(io, leaf, .{ .exclusive = true });
            errdefer dir.deleteFile(io, leaf) catch {};
            defer file.close(io);
            try file.writeStreamingAll(io, "{\"name\":\"fixture\",\"pi\":{\"skills\":[\"skills/one.md\"]}}");
        }
        var leaf_exists = true;
        defer if (leaf_exists) dir.deleteFile(io, leaf) catch {};

        const reviewed = try pi.sdk_inspection.reviewPackageManifestSnapshot(init.gpa, io, dir, .{
            .category = .skills,
            .supplied = &.{"skills/one.md"},
            .proposed = "{\"name\":\"fixture\",\"pi\":{\"skills\":[]}}",
        });
        const changed = reviewed.proposed_change orelse return error.PackageSnapshotChangeMissing;
        if (reviewed.inventory.literal_hits != 1 or reviewed.inventory.literal_misses != 0 or
            changed.identity != .unchanged or changed.skills.after_mode != .explicit_empty or changed.skills.removed_literals != 1)
            return error.PackageSnapshotReviewMismatch;
        try dir.deleteFile(io, leaf);
        leaf_exists = false;
    }
    try cwd.deleteDir(io, name);
    directory_exists = false;
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    try verifyPackageCapability(init);
    const lexical_header = try pi.sdk_inspection.inspectPromptMetadata("---\ndescription: Fixture only\nargument-hint: literal argument\n---\nAn in-memory prompt fixture.");
    if (lexical_header.front_matter != .closed or !lexical_header.declared_description or
        !lexical_header.declared_argument_hint or lexical_header.manual_only)
        return error.PromptMetadataMismatch;
    const manifest_before =
        \\{"name":"local-fixture","scripts":{"prepare":"not-run"},
        \\ "pi":{"prompts":["prompts/one.md","prompts/old.md","prompts/*.md"]}}
    ;
    const manifest_after =
        \\{"name":"local-fixture","scripts":{"prepare":"also-not-run"},
        \\ "pi":{"prompts":["prompts/one.md","prompts/new.md"]}}
    ;
    const package_files = try pi.sdk_inspection.reviewPackageFileInventory(a, manifest_before, .prompts, &.{"prompts/one.md"});
    if (package_files.mode != .explicit_selectors or package_files.literal_hits != 1 or
        package_files.literal_misses != 1 or package_files.selectors.indeterminate != 1)
        return error.PackageInventoryReviewMismatch;
    const package_filter = try pi.sdk_inspection.previewPackageResourceFilter(a, manifest_before, .prompts,
        &.{ "prompts/one.md", "prompts/other.md", "out-of-package.md" },
        &.{ "!prompts/*.md", "+prompts/one.md", "+out-of-package.md" });
    const package_selection = package_filter.tally orelse return error.PackageFilterUnresolved;
    if (package_selection.manifest_matches != 2 or package_selection.manifest_admitted != 2 or
        package_selection.selected != 1) return error.PackageFilterPreviewMismatch;
    const package_change = try pi.sdk_inspection.reviewPackageManifestChange(a, manifest_before, manifest_after);
    if (package_change.identity != .unchanged or !package_change.scripts_changed or
        package_change.prompts.added_literals != 1 or package_change.prompts.removed_literals != 1)
        return error.PackageManifestReviewMismatch;
    // Search isolated metadata before creating a client or a session.
    const inventory = [_]pi.sdk.ModelSearchItem{
        .{ .provider = "mock", .id = "example-draft", .rank = 4 },
        .{ .provider = "mock", .id = "example" },
    };
    const selected = try pi.sdk.searchModels(a, &inventory, "exmpl/mock", .scope);
    defer a.free(selected);
    if (selected.len != 2 or selected[0].index != 1) return error.DiscoveryMismatch;

    var explanation = try pi.sdk.resolveModelReference(a, &inventory, .{ .text = "mock/example:low" });
    defer explanation.deinit();
    if (explanation.status != .resolved or explanation.model.? != selected[0].index or
        !std.mem.eql(u8, explanation.thinking_level.?, "low")) return error.ReferenceMismatch;

    var model = try pi.ai.mock.MockModel.loadFromJson(a,
        \\[{"chunks":["Hello"," Zig"],"expect":{"tools":[],"roles":["system","user"]}},
        \\ {"content":"Two turns","expect":{"roles":["system","user","assistant","user"]}}]
    );
    defer model.deinit(a);
    var session = try pi.sdk.createAgentSession(a, init.io, .{
        .client = model.client(),
        .provider = "mock",
        .model = inventory[selected[0].index].id,
    });
    defer session.deinit();
    const grants = try session.grantedToolSchemasJson(a);
    defer a.free(grants);
    if (!std.mem.eql(u8, grants, "[]")) return error.UnexpectedReadToolGrant;
    var pending = try session.takePendingQueue(a);
    defer pending.deinit();
    if (pending.steering.len != 0 or pending.follow_up.len != 0) return error.UnexpectedQueuedDraft;

    var view = View{ .session = &session };
    const subscription = try session.subscribe(.{ .receive = View.observe, .context = &view });
    const interests = try pi.sdk_inspection.inspectEventInterests(a, "[\"text_updated\",\"prompt_finished\"]");
    var redacted: RedactedView = .{};
    const bridge = try pi.sdk_inspection.RedactedObserver.init(interests, &redacted, RedactedView.observe);
    const redacted_subscription = try session.subscribe(bridge.listener());
    var first = try session.prompt("Say hello.", null);
    defer first.deinit(a);
    if (view.chunks != 2 or view.count_busy != 2 or !std.mem.eql(u8, first.final_text, "Hello Zig")) return error.StreamMismatch;
    // Pin the append cursor before the next prompt. Never keep a borrowed
    // state().active_leaf slice across a mutation.
    var cursor = (try session.getLeafEntry(a)) orelse return error.MissingEntry;
    defer cursor.deinit();
    var second = try session.prompt("How many turns?", null);
    defer second.deinit(a);
    if (!session.unsubscribe(subscription) or view.chunks != 3 or session.state().running) return error.SubscriptionMismatch;
    if (!session.unsubscribe(redacted_subscription) or redacted.unexpected or
        redacted.text_updates != 3 or redacted.prompts_finished != 2)
        return error.RedactedObservationMismatch;
    var added = try session.getEntriesSince(a, cursor.entry.id);
    defer added.deinit();
    if (added.entries.len != 2 or !std.mem.eql(u8, added.entries[1].content, second.final_text)) return error.CursorMismatch;
    const recorded_evidence = try session.usageEvidence();
    if (recorded_evidence.eligible_entries != 2 or recorded_evidence.usage_entries != 0 or
        recorded_evidence.input.subtotal.source != .unavailable or recorded_evidence.input.subtotal.tokens != null)
        return error.ExpectedUnavailableUsageEvidence;
    const planned_evidence = pi.sdk.projectContextUsageEvidence(try session.contextUsage());
    if (planned_evidence.observed_anchor.source != .unavailable or planned_evidence.planning_estimate.source != .estimated or
        (planned_evidence.planning_estimate.tokens orelse 0) == 0)
        return error.ExpectedLocalUsageEstimate;
    const stats = try session.stats();
    if (stats.totalMessages != 4 or stats.sessionFile != null) return error.SessionMismatch;

    // History owns its bytes independently of the active session. Forking
    // returns a draft to review; it never makes a third provider request.
    var transcript = try session.getMessages(a);
    defer transcript.deinit();
    if (try session.getMessageCount() != transcript.entries.len) return error.ContextCountMismatch;
    var choices = try session.getUserMessagesForForking(a);
    defer choices.deinit();
    if (choices.messages.len != 2) return error.ForkChoicesMismatch;
    const archive = try session.exportJsonl(a);
    defer a.free(archive);
    var header = try pi.sdk.inspectJsonlHeader(a, archive);
    defer header.deinit();
    if (header.format != .pi or (header.version orelse 0) != 3 or header.timestamp == null or
        !std.mem.eql(u8, header.id, session.state().session_id)) return error.HeaderMismatch;
    const draft = try session.forkBefore(a, choices.messages[1].entryId);
    defer a.free(draft);
    if (!std.mem.eql(u8, draft, "How many turns?") or (try session.stats()).totalMessages != 2) return error.ForkMismatch;
    try session.newSession();
    if (!std.mem.eql(u8, transcript.entries[3].content, "Two turns")) return error.SnapshotMismatch;

    // Inspect a caller-supplied transcript in memory before importing it.
    // Import gives the active branch a new ID and does not replay prompts.
    var branches = try pi.sdk.jsonlBranches(a, archive);
    defer branches.deinit();
    if (branches.entries.len != 1 or !branches.entries[0].active) return error.BranchMismatch;
    const usage = try pi.sdk.jsonlUsage(a, archive, branches.entries[0].entryId);
    if (usage.byKind.assistant != 2) return error.UsageMismatch;
    var preview = try pi.sdk.inspectJsonl(a, archive, .active);
    defer preview.deinit();
    if (preview.entries.len != 4) return error.ArchiveMismatch;
    try session.importJsonl(archive, .active);
    const restored = try session.stats();
    if (restored.totalMessages != 4 or std.mem.eql(u8, restored.sessionId, preview.session_id)) return error.ImportMismatch;
    const last = (try session.getLastAssistantText(a)) orelse return error.NoReply;
    defer a.free(last);
    if (!std.mem.eql(u8, last, second.final_text) or model.index != 2) return error.Replayed;

    // Index saved IDs without retaining message bodies. Use the live
    // snapshot separately: import may have projected the archived entries.
    var saved = try pi.sdk.jsonlTree(a, archive);
    defer saved.deinit();
    const roots = try saved.childIndices(null);
    if (roots.len != 1 or saved.entries.len < 4) return error.ArchiveTreeMismatch;
    var tree = try session.getTree(a);
    defer tree.deinit();
    const ancestry = try tree.branchIndices(a, null);
    defer a.free(ancestry);
    if (ancestry.len != 4 or !tree.entries[ancestry[3]].active) return error.SessionTreeMismatch;

    // Preview a rewind without changing the active turn. Selecting the first
    // question then starts from an empty root but retains all four records.
    const first_question = tree.entries[ancestry[0]].entryId;
    var plan = try session.previewTreeNavigation(a, first_question);
    defer plan.deinit();
    if (plan.leaving_ids.len != 4 or session.state().active_leaf == null) return error.NavigationPreviewMismatch;
    var move = try session.navigateTree(a, first_question);
    defer move.deinit();
    const editor = move.editor_text orelse return error.MissingDraft;
    if (!std.mem.eql(u8, editor, "Say hello.") or session.state().active_leaf != null or
        try session.getEntryCount() != 4 or try session.getMessageCount() != 0) return error.NavigationMismatch;

    // A range's text is separate from its human-readable notice.
    var page = try pi.sdk.previewRead(a, "first\r\nsecond", .{ .limit = 1 });
    defer page.deinit(a);
    if (page.nextOffset != 2 or !std.mem.eql(u8, page.text(), "first")) return error.RangeMismatch;

    // The in-memory edit planner grants no filesystem permissions.
    var dry = try pi.sdk.previewEdits(a, "ﬁle: one\n", &.{
        .{ .oldText = "file: one", .newText = "file: two" },
    }, .{ .fuzzy = true });
    defer dry.deinit(a);
    if (!std.mem.eql(u8, dry.content, "file: two\n") or dry.details.firstChangedLine != 1)
        return error.PreviewMismatch;

    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(init.io, first.final_text);
    try stdout.writeStreamingAll(init.io, "\n");
    try stdout.writeStreamingAll(init.io, second.final_text);
    try stdout.writeStreamingAll(init.io, "\n");
}
