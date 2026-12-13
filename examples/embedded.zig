//! No environment inspection, saved state, tool access or network calls.
const std = @import("std");
const pi = @import("pi_zig");

const View = struct {
    chunks: usize = 0,

    fn observe(context: ?*anyopaque, event: pi.sdk.Event) void {
        const view: *View = @ptrCast(@alignCast(context.?));
        if (event.kind == .text_delta) view.chunks += 1;
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    var model = try pi.ai.mock.MockModel.loadFromJson(a,
        \\[{"chunks":["Hello"," Zig"],"expect":{"tools":[],"roles":["system","user"]}},
        \\ {"content":"Two turns","expect":{"roles":["system","user","assistant","user"]}}]
    );
    defer model.deinit(a);
    var session = try pi.sdk.createAgentSession(a, init.io, .{
        .client = model.client(),
        .provider = "mock",
        .model = "example",
    });
    defer session.deinit();

    var view = View{};
    const subscription = try session.subscribe(.{ .receive = View.observe, .context = &view });
    var first = try session.prompt("Say hello.", null);
    defer first.deinit(a);
    if (view.chunks != 2 or !std.mem.eql(u8, first.final_text, "Hello Zig")) return error.StreamMismatch;
    var second = try session.prompt("How many turns?", null);
    defer second.deinit(a);
    if (!session.unsubscribe(subscription) or view.chunks != 3 or session.state().running) return error.SubscriptionMismatch;
    const stats = try session.stats();
    if (stats.totalMessages != 4 or stats.sessionFile != null) return error.SessionMismatch;

    // History owns its bytes independently of the active session. Forking
    // returns a draft to review; it never makes a third provider request.
    var transcript = try session.getMessages(a);
    defer transcript.deinit();
    var choices = try session.getUserMessagesForForking(a);
    defer choices.deinit();
    if (choices.messages.len != 2) return error.ForkChoicesMismatch;
    const archive = try session.exportJsonl(a);
    defer a.free(archive);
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

    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(init.io, first.final_text);
    try stdout.writeStreamingAll(init.io, "\n");
    try stdout.writeStreamingAll(init.io, second.final_text);
    try stdout.writeStreamingAll(init.io, "\n");
}
