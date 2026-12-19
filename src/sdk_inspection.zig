//! Explicit host-side readout helpers, not a resource loader or extension
//! runtime. All inputs are caller-provided and no operation performs I/O.
const std = @import("std");
const sdk = @import("sdk.zig");
const markdown = @import("coding_agent/markdown.zig");
const packages = @import("coding_agent/packages.zig");
const wire = @import("ai/wire.zig");

/// Counts and coarse changes over callers' explicit package bytes. These
/// aliases never resolve inventory paths, load or install package contents.
pub const PackageCategory = packages.Category;
pub const PackageFileSelectionMode = packages.FileSelectionMode;
pub const PackageFileSelectorDiagnostics = packages.FileSelectorDiagnostics;
pub const PackageFileInventoryReview = packages.FileInventoryReview;
pub const PackageManifestFieldChange = packages.ManifestFieldChange;
pub const PackageFileSelectorDelta = packages.FileSelectorDelta;
pub const PackageManifestChangeReview = packages.ManifestChangeReview;
pub const PackageResourceFilterCategory = packages.ResourceFilterCategory;
pub const PackageResourceFilterDiagnostics = packages.ResourceFilterDiagnostics;
pub const PackageResourceFilterTally = packages.ResourceFilterTally;
pub const PackageResourceFilterPreview = packages.ResourceFilterPreview;
pub const previewPackageResourceFilter = packages.previewResourceFilter;
pub const reviewPackageFileInventory = packages.reviewFileInventory;
pub const reviewPackageManifestChange = packages.reviewManifestChange;

/// Redacted capability-relative snapshot. The caller supplies a directory,
/// not a pathname; the SDK reads only that directory's literal package.json.
pub const PackageManifestSnapshotOptions = packages.ManifestSnapshotOptions;
pub const PackageManifestSnapshot = packages.ManifestSnapshot;
pub const reviewPackageManifestSnapshot = packages.reviewManifestSnapshot;

pub const Interest = enum {
    user_entry,
    assistant_entry,
    text_updated,
    retry_started,
    retry_finished,
    compaction_started,
    compaction_finished,
    turn_limit_reached,
    prompt_finished,
};

pub const EventInterestSet = std.enums.EnumSet(Interest);

/// Parse an explicit JSON array of exact known labels. Repeated, unknown,
/// empty and wildcard selections are not implicit authorization or defaults.
pub fn inspectEventInterests(gpa: std.mem.Allocator, raw: []const u8) !EventInterestSet {
    if (raw.len > 2048) return error.EventInterestListTooLarge;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    try wire.checkJson(a, raw);
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    if (value != .array or value.array.items.len == 0 or value.array.items.len > @typeInfo(Interest).@"enum".fields.len)
        return error.InvalidEventInterests;
    var result = EventInterestSet.initEmpty();
    for (value.array.items) |item| {
        if (item != .string) return error.InvalidEventInterests;
        const key = std.meta.stringToEnum(Interest, item.string) orelse return error.InvalidEventInterests;
        if (result.contains(key)) return error.DuplicateEventInterest;
        result.insert(key);
    }
    return result;
}

fn marker(kind: @FieldType(sdk.Event, "kind")) ?Interest {
    return switch (kind) {
        .user => .user_entry,
        .assistant => .assistant_entry,
        .text_delta => .text_updated,
        .auto_retry_start => .retry_started,
        .auto_retry_end => .retry_finished,
        .compaction_start => .compaction_started,
        .compaction_end => .compaction_finished,
        .turn_limit => .turn_limit_reached,
        .done => .prompt_finished,
        .tool_call, .tool_result => null,
    };
}

/// Adapter for the caller's existing programmatic SDK subscription. The
/// receiver can see only selected kinds, never the original Event, text,
/// identifier, timestamp, tool, provider, error or usage metadata. It
/// provides no past replay, tool authority, extension loading or sandbox.
pub const RedactedObserver = struct {
    selection: EventInterestSet,
    context: ?*anyopaque,
    receive: *const fn (?*anyopaque, Interest) void,

    pub fn init(selection: EventInterestSet, context: ?*anyopaque, receive: *const fn (?*anyopaque, Interest) void) !RedactedObserver {
        if (selection.count() == 0) return error.InvalidEventInterests;
        return .{ .selection = selection, .context = context, .receive = receive };
    }

    /// Subscribe with normal AgentSession.subscribe. Keep this adapter
    /// at its address and keep its receiver context alive until the caller
    /// unsubscribes or deinitializes the session.
    pub fn listener(self: *const RedactedObserver) sdk.Listener {
        return .{ .context = @constCast(self), .receive = dispatch };
    }

    fn dispatch(ctx: ?*anyopaque, event: sdk.Event) void {
        const self: *const RedactedObserver = @ptrCast(@alignCast(ctx.?));
        const kind = marker(event.kind) orelse return;
        if (self.selection.contains(kind)) self.receive(self.context, kind);
    }
};

pub const PromptHeader = enum { absent, closed, unterminated };
pub const PromptMetadata = struct {
    front_matter: PromptHeader,
    declared_name: bool,
    declared_description: bool,
    declared_argument_hint: bool,
    manual_only: bool,
    body_present: bool,
};

/// Summarize the existing native Markdown parse, from explicit bytes only.
/// The answer exposes flags, not front-matter values, body, substitutions
/// or a file location. Parser restrictions do not grant trust.
pub fn inspectPromptMetadata(raw: []const u8) !PromptMetadata {
    if (raw.len > 512 * 1024) return error.PromptMetadataTooLarge;
    if (!std.unicode.utf8ValidateSlice(raw) or std.mem.indexOfScalar(u8, raw, 0) != null)
        return error.InvalidPromptMarkdown;
    const text = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    const first = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    const doc = markdown.parse(raw);
    const starts_header = std.mem.eql(u8, std.mem.trimEnd(u8, first, " \r\t"), "---");
    return .{
        .front_matter = if (!starts_header) .absent else if (doc.body.len == text.len) .unterminated else .closed,
        .declared_name = doc.name != null,
        .declared_description = doc.has_description,
        .declared_argument_hint = doc.argument_hint != null,
        .manual_only = doc.manual_only,
        .body_present = std.mem.trim(u8, doc.body, " \t\r\n").len != 0,
    };
}

test "SDK inspection accepts finite declared redacted interests without tool events" {
    const t = std.testing;
    const a = t.allocator;
    const enabled = try inspectEventInterests(a, "[\"user_entry\",\"prompt_finished\"]");
    try t.expect(enabled.count() == 2 and enabled.contains(.user_entry) and enabled.contains(.prompt_finished));
    try t.expect(!enabled.contains(.assistant_entry));
    try t.expectError(error.InvalidEventInterests, inspectEventInterests(a, "[]"));
    try t.expectError(error.InvalidEventInterests, inspectEventInterests(a, "[\"tool_call\"]"));
    try t.expectError(error.InvalidEventInterests, inspectEventInterests(a, "[\"*\"]"));
    try t.expectError(error.DuplicateEventInterest, inspectEventInterests(a, "[\"user_entry\",\"user_entry\"]"));
    const big = [_]u8{' '} ** 2049;
    try t.expectError(error.EventInterestListTooLarge, inspectEventInterests(a, &big));
}

test "SDK inspection forwards enum-only events in order and ignores unselected raw fields" {
    const t = std.testing;
    const Probe = struct {
        seen: [2]Interest = undefined,
        count: usize = 0,
        unexpected: bool = false,

        fn receive(ctx: ?*anyopaque, interest: Interest) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.count >= self.seen.len) {
                self.unexpected = true;
                return;
            }
            self.seen[self.count] = interest;
            self.count += 1;
        }
    };
    var probe: Probe = .{};
    const flags = try inspectEventInterests(t.allocator, "[\"user_entry\",\"prompt_finished\"]");
    const adapter = try RedactedObserver.init(flags, &probe, Probe.receive);
    const listen = adapter.listener();
    var event: sdk.Event = .{
        .kind = .user,
        .request_timestamp_ms = 321,
        .duration_ms = 1.2,
        .text = "fictional private text",
        .entry_id = "fictional-id",
        .tool_name = "unused fixture tool",
        .tool_call_id = "fictional-call-id",
        .is_error = false,
        .usage = null,
        .compaction = null,
    };
    listen.receive(listen.context, event);
    event.kind = .assistant;
    listen.receive(listen.context, event);
    event.kind = .text_delta;
    listen.receive(listen.context, event);
    event.kind = .done;
    listen.receive(listen.context, event);
    try t.expect(!probe.unexpected and probe.count == 2);
    try t.expectEqualSlices(Interest, &.{ .user_entry, .prompt_finished }, probe.seen[0..probe.count]);
}

test "SDK inspection derives prompt metadata flags from native Markdown without values" {
    const t = std.testing;
    const known = try inspectPromptMetadata("\xef\xbb\xbf---\r\nname: private-label\r\ndescription: >\r\n  private description\r\nargument-hint: private args\r\ndisable-model-invocation: true\r\n---\r\nprivate body\r\n");
    try t.expectEqual(.closed, known.front_matter);
    try t.expect(known.declared_name and known.declared_description and known.declared_argument_hint and known.body_present and known.manual_only);
    const bytes = try std.json.Stringify.valueAlloc(t.allocator, known, .{});
    defer t.allocator.free(bytes);
    try t.expect(std.mem.indexOf(u8, bytes, "private") == null);
    const missing = try inspectPromptMetadata("ordinary in-memory prompt");
    try t.expectEqual(.absent, missing.front_matter);
    try t.expect(!missing.manual_only and !missing.declared_description and missing.body_present);
    const unfinished = try inspectPromptMetadata("---\nname: discarded");
    try t.expectEqual(.unterminated, unfinished.front_matter);
    try t.expect(unfinished.manual_only and !unfinished.declared_name);
    try t.expectError(error.InvalidPromptMarkdown, inspectPromptMetadata("invalid\x00bytes"));
}
