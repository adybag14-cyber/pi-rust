//! Fullscreen-only selection. Never reparse a model ID, path or archived
//! user turn as a command. Plain and redirected modes keep command semantics.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const editor = @import("../tui/editor.zig");
const picker = @import("../tui/picker.zig");
const tree_project = @import("tree.zig");
const keymap = @import("../tui/keys.zig");
const ResumeBindings = keymap.ResumeBindings;
const PickerMoveBindings = keymap.PickerMoveBindings;
const ModelItem = @import("../tui/model_search.zig").Item;
const selectorLabel = @import("model_listing.zig").selectorLabel;
const render = @import("../tui/render.zig");
const session = @import("../agent/session.zig");
const transcript_policy = @import("../agent/transcript.zig");
const slash = @import("slash.zig");
const live_state = @import("live_state.zig");

pub const OwnedChooserResult = union(enum) {
    cancelled,
    normal: Result,
};

const max_picker_entries = 20000;

pub const Result = union(enum) {
    skip,
    handled,
    // On fork, the caller takes ownership of a literal prompt for review.
    switched: ?[]u8,
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn ownedImportedForkDraft(a: Allocator, entry: *const session.SessionEntry) !?[]u8 {
    const authored = entry.projected_assistant_rpc_text orelse return null;
    if (authored.len > entry.content.len or eq(authored, entry.content) or !editor.validDraft(authored)) return null;
    var view = entry.*;
    view.content = authored;
    if (transcript_policy.hidden(entry) != null or transcript_policy.hidden(&view) != null) return null;
    return try a.dupe(u8, authored);
}

fn preview(text: []const u8) []const u8 {
    if (text.len <= 256) return text;
    var i: usize = 256;
    while (i > 0 and text[i] & 0xc0 == 0x80) i -= 1;
    return text[0..i];
}

fn profileMoves(ctx: slash.SlashContext) PickerMoveBindings {
    return if (ctx.bindings) |bindings| bindings.picker_moves else .{};
}

fn selectFlat(ctx: slash.SlashContext, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize) !?usize {
    return selectFlatWithStatus(ctx, reader, title, labels, initial, .blocked_question);
}

fn selectFlatWithStatus(ctx: slash.SlashContext, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize, state: @import("../tui/capabilities.zig").ProgramState) !?usize {
    return selectFlatTracked(ctx, reader, title, labels, initial, state, null);
}

fn selectFlatTracked(ctx: slash.SlashContext, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize, state: @import("../tui/capabilities.zig").ProgramState, cancelled: ?*bool) !?usize {
    return selectFlatTrackedWithForkEscapeTimeout(ctx, reader, title, labels, initial, state, cancelled, false, null);
}

fn selectFlatTrackedWithForkEscapeTimeout(ctx: slash.SlashContext, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize, state: @import("../tui/capabilities.zig").ProgramState, cancelled: ?*bool, fork_rows: bool, fork_escape_timeout_ms: ?u16) !?usize {
    const status = if (labels.len != 0) ctx.program_status else null;
    if (status) |active| active.report(state);
    const outcome: anyerror!?usize = if (fork_rows) result: {
        std.debug.assert(fork_escape_timeout_ms == null or cancelled == null);
        break :result picker.selectForkMenuWithEscapeTimeout(ctx.gpa, ctx.io, reader, title, labels, initial, profileMoves(ctx), fork_escape_timeout_ms, cancelled);
    } else result: {
        std.debug.assert(fork_escape_timeout_ms == null);
        break :result selectTracked(ctx, reader, title, labels, initial, .flat, .{ .moves = profileMoves(ctx) }, cancelled);
    };
    return settlePickerStatus(status, outcome);
}

fn settlePickerStatus(status: anytype, outcome: anyerror!?usize) !?usize {
    if (outcome) |choice| {
        if (status) |active| active.restoreSettled();
        return choice;
    } else |err| {
        // A failed keyboard restore is fatal. A lifecycle/status repaint
        // after that failure would be another unsafe terminal write.
        if (err != error.TerminalRestoreFailed) if (status) |active| active.restoreSettled();
        return err;
    }
}

test "picker settled status is never emitted after fatal terminal restoration" {
    const t = std.testing;
    const Status = struct {
        restores: usize = 0,

        fn restoreSettled(self: *@This()) void {
            self.restores += 1;
        }
    };
    for ([_]struct { outcome: anyerror!?usize, writes: usize }{
        .{ .outcome = 2, .writes = 1 },
        .{ .outcome = null, .writes = 1 },
        .{ .outcome = error.ReadFailed, .writes = 1 },
        .{ .outcome = error.WriteFailed, .writes = 1 },
        .{ .outcome = error.PickerUnavailable, .writes = 1 },
        .{ .outcome = error.TerminalRestoreFailed, .writes = 0 },
    }) |scenario| {
        var status: Status = .{};
        const result = settlePickerStatus(@as(?*Status, &status), scenario.outcome);
        if (scenario.outcome) |selected| {
            try t.expectEqual(selected, try result);
        } else |err| {
            try t.expectError(err, result);
        }
        try t.expectEqual(scenario.writes, status.restores);
    }
    try t.expectError(error.TerminalRestoreFailed, settlePickerStatus(@as(?*Status, null), error.TerminalRestoreFailed));
}

fn selectTracked(ctx: slash.SlashContext, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize, layout: picker.Layout, bindings: picker.PickerKeys, cancelled: ?*bool) !?usize {
    if (cancelled) |receipt| {
        return switch (try picker.selectMenuWithOwnedCancel(ctx.gpa, ctx.io, reader, title, labels, initial, layout, bindings)) {
            .selected => |row| row,
            .closed => null,
            .cancelled => action: {
                receipt.* = true;
                break :action null;
            },
        };
    }
    return picker.selectMenuWithKeys(ctx.gpa, ctx.io, reader, title, labels, initial, layout, bindings);
}

/// Both startup and slash commands select by position in the original
/// snapshot. An imported ID or display name need not be unique.
pub fn savedSession(gpa: std.mem.Allocator, io: Io, reader: *Io.Reader, rows: []const session.SessionInfo, parent_hints: *const session.PickerParentHints, keys: ResumeBindings) !?usize {
    return savedSessionWithMoves(gpa, io, reader, rows, parent_hints, keys, .{});
}

pub fn savedSessionWithMoves(gpa: std.mem.Allocator, io: Io, reader: *Io.Reader, rows: []const session.SessionInfo, parent_hints: *const session.PickerParentHints, keys: ResumeBindings, moves: PickerMoveBindings) !?usize {
    return savedSessionWithTitles(gpa, io, reader, rows, parent_hints, keys, moves, null);
}

pub const SavedTitleScope = struct {
    dir: []const u8,
    cwd: []const u8,
    active: ?*const session.Store = null,
};

fn savedLabel(a: Allocator, row: session.SessionInfo, title: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}  {s}{s}{s}  {s}", .{
        preview(title),              preview(row.id),                         if (row.first_message != null) "  " else "",
        row.first_message orelse "", preview(std.fs.path.basename(row.path)),
    });
}

const SavedTitleState = struct {
    const Changed = struct {
        revision: session.PickerTitleRevision,
        label: []u8,
    };

    gpa: Allocator,
    io: Io,
    scope: SavedTitleScope,
    rows: []const session.SessionInfo,
    changes: []?Changed,

    fn deinit(self: *SavedTitleState) void {
        for (self.changes) |result| if (result) |changed| self.release(changed);
    }

    fn release(self: *const SavedTitleState, changed: Changed) void {
        self.gpa.free(changed.revision.title);
        self.gpa.free(changed.label);
    }

    fn current(context: *anyopaque, row: usize) ?[]const u8 {
        const self: *SavedTitleState = @ptrCast(@alignCast(context));
        if (row >= self.rows.len) return null;
        const record = self.rows[row];
        if (record.picker_title_stat == null) return null;
        if (self.scope.active) |active| {
            // Do not detach a title write from an active or dirty store.
            const path = active.path orelse return null;
            if (active.session.foreign_source or active.session.dirty or eq(path, record.path) or eq(active.session.id, record.id))
                return null;
        }
        return if (self.changes[row]) |changed| changed.revision.title else record.name;
    }

    fn apply(context: *anyopaque, row: usize, value: []const u8) anyerror!?[]const u8 {
        const self: *SavedTitleState = @ptrCast(@alignCast(context));
        const old_title = current(context, row) orelse return error.SessionChanged;
        const title = try session.displayName(value, false);
        if (eq(try session.displayName(old_title, true), title)) return null;

        // No allocation failure may strand a committed title with old
        // chooser data. Prepare the replacement label before writing.
        const copied = try self.gpa.dupe(u8, title);
        errdefer self.gpa.free(copied);
        const label = try savedLabel(self.gpa, self.rows[row], copied);
        errdefer self.gpa.free(label);
        const prior = if (self.changes[row]) |changed| changed.revision else null;
        const digest = (try session.Store.renameListedTitle(self.gpa, self.io, self.scope.dir, self.scope.cwd, self.rows[row], prior, copied)) orelse {
            self.gpa.free(label);
            self.gpa.free(copied);
            return null;
        };
        if (self.changes[row]) |old| self.release(old);
        self.changes[row] = .{ .revision = .{ .title = copied, .digest = digest }, .label = label };
        return label;
    }
};

pub fn savedSessionWithTitles(gpa: std.mem.Allocator, io: Io, reader: *Io.Reader, rows: []const session.SessionInfo, parent_hints: *const session.PickerParentHints, keys: ResumeBindings, moves: PickerMoveBindings, title_scope: ?SavedTitleScope) !?usize {
    if (rows.len > 20000) return error.TooManyEntriesForPicker;
    var memory = std.heap.ArenaAllocator.init(gpa);
    defer memory.deinit();
    const a = memory.allocator();
    const labels = try a.alloc([]const u8, rows.len);
    const saved = try a.alloc(picker.Saved, rows.len);
    for (rows, 0..) |row, i| {
        saved[i] = .{
            .named = @import("../agent/command_space.zig").trim(row.name).len != 0,
            .path = row.path,
            .parent_hint = parent_hints.get(row.path),
        };
        labels[i] = try savedLabel(a, row, row.name);
    }
    const has_native = native: {
        for (rows) |row| if (row.picker_title_stat != null) break :native true;
        break :native false;
    };
    var titles: ?SavedTitleState = if (has_native and title_scope != null) .{
        .gpa = gpa,
        .io = io,
        .scope = title_scope.?,
        .rows = rows,
        .changes = try a.alloc(?SavedTitleState.Changed, rows.len),
    } else null;
    if (titles) |*state| @memset(state.changes, null);
    defer if (titles) |*state| state.deinit();
    return picker.selectMenuWithKeys(gpa, io, reader, "Resume a saved session", labels, 0, .{ .saved = .{
        .rows = saved,
        .can_thread = parent_hints.admitsThreadedRows(rows),
        .keys = keys,
    } }, .{
        .moves = moves,
        .editable_saved = if (titles) |*state| .{
            .context = state,
            .rows = labels,
            .current = SavedTitleState.current,
            .apply = SavedTitleState.apply,
        } else null,
    });
}

const browse_record_cap = 1024;
const browse_row_cap = 512;
const browse_entry_bytes = 64 * 1024;
const browse_scan_bytes = 4 * 1024 * 1024;
const browse_preview_bytes = 256;
const browse_detail_bytes = 4096;
const TranscriptRow = @import("../agent/transcript.zig").Row;

const Browse = struct {
    rows: []const TranscriptRow,
    labels: []const []const u8,
    paint_ends: []const u16,
    partial: bool,
};

/// Arena-owned labels and an active-ancestry snapshot with borrowed text.
/// Reuse the ordinary transcript visibility rules; never inspect siblings.
fn browseSnapshot(a: std.mem.Allocator, sess: *const session.Session) !Browse {
    var rows: std.ArrayList(TranscriptRow) = .empty;
    var labels: std.ArrayList([]const u8) = .empty;
    var paint_ends: std.ArrayList(u16) = .empty;
    var current = sess.lastEntryId();
    var visited: usize = 0;
    var scanned: usize = 0;
    var partial = false;
    while (current) |id| {
        if (visited >= sess.entries.items.len) return error.InvalidSession;
        if (visited == browse_record_cap or rows.items.len == browse_row_cap) {
            partial = true;
            break;
        }
        const entry = sess.entry(id) orelse return error.InvalidSession;
        current = entry.parent_id;
        visited += 1;
        // Do not preview only a prefix before checking the whole bounded
        // entry: a suppressed login line could be after its first 256 bytes.
        if (entry.content.len > browse_entry_bytes or entry.content.len > browse_scan_bytes - scanned) {
            partial = true;
            continue;
        }
        scanned += entry.content.len;
        const row = TranscriptRow.from(entry);
        const body = row.text orelse continue;
        if (body.len == 0) continue;
        const clean = try browsePreview(a, body);
        const label = try std.fmt.allocPrint(a, "{s}: {s}", .{ @tagName(row.role), clean });
        try labels.append(a, label);
        // The 256-byte preview can expand to at most three bytes per
        // byte in safeText, plus the short ASCII role.
        try paint_ends.append(a, @intCast(browsePreviewPaintEnd(body, label)));
        try rows.append(a, row);
    }
    return .{ .rows = rows.items, .labels = labels.items, .paint_ends = paint_ends.items, .partial = partial };
}

fn textPrefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var i = max;
    while (i > 0 and text[i] & 0xc0 == 0x80) i -= 1;
    return text[0..i];
}

fn browseDetailPrefix(body: []const u8) []const u8 {
    const clipped = textPrefix(body, browse_detail_bytes);
    if (clipped.len == 0 or clipped.len == body.len) return clipped;

    const following = body[clipped.len];
    // Leave ASCII cuts, including CR/LF, on the exact old display path.
    if (clipped[clipped.len - 1] < 0x80 and following < 0x80) return clipped;

    // The next full scalar is the only extra witness. On invalid UTF-8
    // keep the old prefix for the existing display sanitizer.
    const following_len = std.unicode.utf8ByteSequenceLength(following) catch return clipped;
    if (following_len > body.len - clipped.len) return clipped;
    const with_witness = body[0 .. clipped.len + following_len];
    _ = std.unicode.Utf8View.init(with_witness) catch return clipped;
    const grapheme = @import("../tui/grapheme.zig");
    if (grapheme.boundary(with_witness, clipped.len)) return clipped;
    return clipped[0..grapheme.previous(with_witness, clipped.len)];
}

fn browsePreview(a: std.mem.Allocator, body: []const u8) ![]const u8 {
    const prefix = textPrefix(body, browse_preview_bytes);
    var flat: [browse_preview_bytes]u8 = undefined;
    for (prefix, 0..) |byte, i| flat[i] = if (byte == '\n' or byte == '\r' or byte == '\t') ' ' else byte;
    var out: Io.Writer.Allocating = .init(a);
    try render.safeText(&out.writer, flat[0..prefix.len]);
    return out.written();
}

fn browsePreviewPaintEnd(body: []const u8, label: []const u8) usize {
    const prefix = textPrefix(body, browse_preview_bytes);
    if (prefix.len == 0 or prefix.len == body.len) return label.len;

    const following = body[prefix.len];
    // Keep old ASCII cuts and flattened CR/LF pairs exact.
    if (prefix[prefix.len - 1] < 0x80 and following < 0x80) return label.len;
    const witness_len = std.unicode.utf8ByteSequenceLength(following) catch return label.len;
    if (witness_len > body.len - prefix.len) return label.len;
    const witnessed = body[0 .. prefix.len + witness_len];
    _ = std.unicode.Utf8View.init(witnessed) catch return label.len;
    const grapheme = @import("../tui/grapheme.zig");
    if (grapheme.boundary(witnessed, prefix.len)) return label.len;

    // Translate through the exact old search label, not a raw byte offset:
    // the role and earlier sanitization can have changed its byte count.
    const discarded = prefix[grapheme.previous(witnessed, prefix.len)..];
    if (!std.mem.endsWith(u8, label, discarded)) return label.len;
    const end = label.len - discarded.len;
    // Flattening/sanitizing the neighbor can join a previously separate
    // cluster. If this paint boundary is not safe either, keep the old row.
    return if (grapheme.boundary(label, end)) end else label.len;
}

fn browseTranscript(ctx: slash.SlashContext, reader: *Io.Reader, search: bool, wrap_requested: bool) !Result {
    var scratch = std.heap.ArenaAllocator.init(ctx.gpa);
    defer scratch.deinit();
    const view = try browseSnapshot(scratch.allocator(), ctx.sess);
    if (view.rows.len == 0) {
        try render.printLine(ctx.io, if (view.partial)
            "No displayable transcript excerpts within the browse limits."
        else
            "No visible transcript entries.");
        return .handled;
    }
    const title = if (view.partial) "Search active transcript excerpts (bounded)" else "Search active transcript excerpts";
    const transcript_moves: keymap.TranscriptBindings = if (ctx.bindings) |configured| configured.transcript_moves else .{};
    const user_rows = try scratch.allocator().alloc(bool, view.rows.len);
    for (view.rows, user_rows) |row, *mark| mark.* = row.role == .user;
    const originals: ?[]const []const u8 = if (wrap_requested and ctx.local_transcript_viewport) originals: {
        const bodies = try scratch.allocator().alloc([]const u8, view.rows.len);
        // This table can only contain the same filtered, active entries as
        // the immutable labels; no body is copied or loaded from storage.
        for (view.rows, bodies) |row, *body| body.* = row.text.?;
        break :originals bodies;
    } else null;
    const index = try picker.selectMenuWithKeys(ctx.gpa, ctx.io, reader, title, view.labels, 0, .flat, .{
        .moves = profileMoves(ctx),
        .transcript = transcript_moves,
        .transcript_prompts = user_rows,
        .transcript_paint_ends = view.paint_ends,
        .transcript_originals = originals,
        .owned_wrapped_idle = originals != null and ctx.local_transcript_viewport,
        .transcript_scrollbar = ctx.transcript_scrollbar,
        .transcript_search = search,
        .transcript_wheel = ctx.transcript_wheel,
        .transcript_wheel_accelerate = ctx.transcript_wheel_accelerate,
    }) orelse return .handled;
    const row = view.rows[index];
    const body = row.text.?;
    const detail = browseDetailPrefix(body);
    try render.writeAll(ctx.io, "[");
    try render.writeText(ctx.io, if (session.validLabel(row.entryId)) row.entryId else "?");
    try render.writeAll(ctx.io, "] ");
    try render.writeAll(ctx.io, @tagName(row.role));
    try render.writeAll(ctx.io, " excerpt:\n");
    try render.printLine(ctx.io, detail);
    if (detail.len != body.len) try render.printLine(ctx.io, "[excerpt truncated]");
    return .handled;
}

test "confirmed transcript detail keeps complete graphemes at its byte cap" {
    const t = std.testing;
    const near_detail_cap = "x" ** (browse_detail_bytes - 1);
    const marked = near_detail_cap ++ "e\u{0301}rest";
    try t.expectEqualStrings(near_detail_cap ++ "e", textPrefix(marked, browse_detail_bytes));
    try t.expectEqualStrings(near_detail_cap, browseDetailPrefix(marked));

    const before_joined = "y" ** (browse_detail_bytes - 7);
    const joined = before_joined ++ "\u{1f469}\u{200d}\u{1f680}rest";
    try t.expectEqualStrings(before_joined ++ "\u{1f469}\u{200d}", textPrefix(joined, browse_detail_bytes));
    try t.expectEqualStrings(before_joined, browseDetailPrefix(joined));

    const fitting_detail = ("q" ** (browse_detail_bytes - 3)) ++ "e\u{0301}";
    try t.expectEqualStrings(fitting_detail, browseDetailPrefix(fitting_detail));
    const scalar_cut = near_detail_cap ++ "\u{754c}rest";
    try t.expectEqualStrings(near_detail_cap, browseDetailPrefix(scalar_cut));
    try t.expectEqualStrings(near_detail_cap ++ "a", browseDetailPrefix(near_detail_cap ++ "az"));
    try t.expectEqualStrings(near_detail_cap ++ "\r", browseDetailPrefix(near_detail_cap ++ "\r\nrest"));
    try t.expectEqualStrings(near_detail_cap ++ "e", browseDetailPrefix(near_detail_cap ++ "e\xcc"));
    try t.expectEqualStrings(near_detail_cap ++ "e", browseDetailPrefix(near_detail_cap ++ "e\xccA"));
    const invalid_prefix = "\xff" ++ ("q" ** (browse_detail_bytes - 2)) ++ "e\u{0301}";
    try t.expectEqualStrings(textPrefix(invalid_prefix, browse_detail_bytes), browseDetailPrefix(invalid_prefix));
    // A farther invalid byte is outside the witnessed scalar.
    try t.expectEqualStrings(near_detail_cap, browseDetailPrefix(near_detail_cap ++ "e\u{0301}\xff"));
}

test "terminal browse walks only active visible transcript entries" {
    const t = std.testing;
    const gpa = t.allocator;
    var sess = try session.Session.init(gpa, "fixture", ".");
    defer sess.deinit();
    const start = try sess.appendMessage(null, "user", "visible\nsecond\tline", null, null);
    _ = try sess.appendMessage(start, "assistant", "INACTIVE-MARK", null, null);
    const hidden = try sess.appendMessage(start, "user", ("ordinary " ** 40) ++ "\r\n/Login dummy-only-hidden-marker", null, null);
    const reply = try sess.appendMessage(hidden, "assistant", "visible \x1b[35m reply", null, null);
    _ = try sess.appendMessage(reply, "tool", "TOOL-MARK", "call", null);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const view = try browseSnapshot(arena.allocator(), &sess);
    try t.expect(!view.partial);
    try t.expectEqual(@as(usize, 2), view.rows.len);
    try t.expectEqualStrings(reply, view.rows[0].entryId);
    try t.expectEqualStrings(start, view.rows[1].entryId);
    try t.expectEqualStrings("user: visible second line", view.labels[1]);
    try t.expect(std.mem.indexOfScalar(u8, view.labels[0], 0x1b) == null);
}

test "terminal browse bounds entries before exposing any excerpt" {
    const t = std.testing;
    const gpa = t.allocator;
    var sess = try session.Session.init(gpa, "fixture", ".");
    defer sess.deinit();
    const large = try gpa.alloc(u8, browse_entry_bytes + 1);
    defer gpa.free(large);
    @memset(large, 'x');
    _ = try sess.appendMessage(null, "user", large, null, null);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const view = try browseSnapshot(arena.allocator(), &sess);
    try t.expect(view.partial and view.rows.len == 0);
    try t.expectEqualStrings("A", textPrefix("A🙂Z", 2));
    try t.expectEqualStrings("A🙂", textPrefix("A🙂Z", 5));
}

test "terminal browse cannot reach beyond its active record budget" {
    const t = std.testing;
    const gpa = t.allocator;
    var sess = try session.Session.init(gpa, "fixture", ".");
    defer sess.deinit();
    var tip = try sess.appendMessage(null, "user", "older than the browse window", null, null);
    for (0..browse_record_cap) |_| tip = try sess.appendMessage(tip, "assistant", "", null, null);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const view = try browseSnapshot(arena.allocator(), &sess);
    try t.expect(view.partial and view.rows.len == 0 and view.labels.len == 0);
}

test "owned tree user draft copies before parent movement and refuses a stale saved file" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(t.io, &dir_buf)];
    const prompt = "/quit fictional literal user text";
    var observed = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "tree-user-draft" });
    defer observed.deinit();
    const root = try observed.session.appendMessage(null, "user", "fictional root", null, null);
    const parent = try observed.session.appendMessage(root, "assistant", "fictional left parent", null, null);
    const chosen = try observed.session.appendMessage(parent, "user", prompt, null, null);
    const peer = try observed.session.appendMessage(root, "assistant", "fictional right parent", null, null);
    const other = try observed.session.appendMessage(peer, "user", "fictional sibling", null, null);
    try observed.save(t.io);

    const copied = (try takeOwnedTreeUserDraft(&observed, t.io, a, &observed.session, observed.session.entry(chosen).?)).?;
    defer a.free(copied);
    try t.expectEqualStrings(prompt, copied);
    try t.expect(copied.ptr != observed.session.entry(chosen).?.content.ptr);
    try t.expectEqualStrings(parent, observed.session.lastEntryId().?);
    try t.expectEqualStrings("tree-user-draft", observed.session.id);
    try t.expectEqual(@as(usize, 5), observed.session.entries.items.len);
    try t.expect(observed.session.entry(other) != null);
    try t.expect(!observed.session.dirty);
    const file_name = std.fs.path.basename(observed.path.?);
    const selected_bytes = try tmp.dir.readFileAlloc(t.io, file_name, a, .limited(64 * 1024));
    defer a.free(selected_bytes);
    const repeated = (try takeOwnedTreeUserDraft(&observed, t.io, a, &observed.session, observed.session.entry(chosen).?)).?;
    defer a.free(repeated);
    try t.expectEqualStrings(prompt, repeated);
    try observed.save(t.io);
    const same_bytes = try tmp.dir.readFileAlloc(t.io, file_name, a, .limited(64 * 1024));
    defer a.free(same_bytes);
    try t.expectEqualStrings(selected_bytes, same_bytes);
    try t.expect((try takeOwnedTreeUserDraft(&observed, t.io, a, &observed.session, observed.session.entry(root).?)) == null);

    const selected_usage = observed.session.original_usage.selected;
    const saved_hash = observed.session.saved_hash;
    var other_store = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "tree-user-draft" });
    defer other_store.deinit();
    const next = try other_store.session.appendMessage(parent, "user", "fictional independently saved update", null, null);
    try other_store.save(t.io);
    const newer = try tmp.dir.readFileAlloc(t.io, file_name, a, .limited(64 * 1024));
    defer a.free(newer);
    try t.expectError(error.SessionChanged, takeOwnedTreeUserDraft(&observed, t.io, a, &observed.session, observed.session.entry(chosen).?));
    try t.expectError(error.SessionChanged, takeOwnedTreeUserDraft(&observed, t.io, a, &observed.session, observed.session.entry(other).?));
    const after = try tmp.dir.readFileAlloc(t.io, file_name, a, .limited(64 * 1024));
    defer a.free(after);
    try t.expectEqualStrings(newer, after);
    try t.expectEqualStrings(parent, observed.session.lastEntryId().?);
    try t.expectEqualStrings(next, other_store.session.lastEntryId().?);
    try t.expectEqualDeep(selected_usage, observed.session.original_usage.selected);
    try t.expectEqualDeep(saved_hash, observed.session.saved_hash);
    try t.expect(!observed.session.dirty);
}

test "owned tree user draft excludes linked converted and ambiguous reopened user rows" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(t.io, &dir_buf)];

    var markers = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "tree-ambiguous-draft" });
    defer markers.deinit();
    const root = try markers.session.appendMessage(null, "user", "fictional marker root", null, null);
    const parent = try markers.session.appendMessage(root, "assistant", "fictional marker parent", null, null);
    const image = try markers.session.appendMessage(parent, "user", "literal [image omitted] marker", null, null);
    const attachment = try markers.session.appendMessage(parent, "user", "literal [1 image attachment(s) omitted from history] marker", null, null);
    try markers.save(t.io);
    var reopened = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "tree-ambiguous-draft" });
    defer reopened.deinit();
    const marker_file = std.fs.path.basename(reopened.path.?);
    const marker_bytes = try tmp.dir.readFileAlloc(t.io, marker_file, a, .limited(64 * 1024));
    defer a.free(marker_bytes);
    try t.expect(reopened.session.parent_session == null and !reopened.session.foreign_source);
    for ([_][]const u8{ image, attachment }) |id| {
        const entry = reopened.session.entry(id).?;
        try t.expect(entry.projected_assistant_rpc_text == null);
        try t.expect((try takeOwnedTreeUserDraft(&reopened, t.io, a, &reopened.session, entry)) == null);
    }
    try t.expectEqualStrings(attachment, reopened.session.lastEntryId().?);
    const marker_after = try tmp.dir.readFileAlloc(t.io, marker_file, a, .limited(64 * 1024));
    defer a.free(marker_after);
    try t.expectEqualStrings(marker_bytes, marker_after);

    var linked = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "tree-linked-draft" });
    defer linked.deinit();
    const linked_root = try linked.session.appendMessage(null, "user", "fictional linked root", null, null);
    const linked_parent = try linked.session.appendMessage(linked_root, "assistant", "fictional linked parent", null, null);
    const linked_user = try linked.session.appendMessage(linked_parent, "user", "genuine linked native text", null, null);
    try linked.session.setParent("inert-parent-not-opened.jsonl");
    try linked.save(t.io);
    try t.expect((try takeOwnedTreeUserDraft(&linked, t.io, a, &linked.session, linked.session.entry(linked_user).?)) == null);
    try t.expectEqualStrings(linked_user, linked.session.lastEntryId().?);

    const foreign_name = "tree-original-pi.jsonl";
    const foreign_path = try std.fs.path.join(a, &.{ dir, foreign_name });
    defer a.free(foreign_path);
    const quoted_dir = try std.json.Stringify.valueAlloc(a, dir, .{});
    defer a.free(quoted_dir);
    const foreign_source = try std.mem.concat(a, u8, &.{
        "{\"type\":\"session\",\"version\":3,\"id\":\"tree-foreign-draft\",\"cwd\":",
        quoted_dir,
        "}\n",
        "{\"type\":\"message\",\"id\":\"pi-root\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"fictional original root\"}}\n",
        "{\"type\":\"message\",\"id\":\"pi-user\",\"parentId\":\"pi-root\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"fictional original \"},{\"type\":\"image\",\"data\":\"not read\"},{\"type\":\"text\",\"text\":\"text\"}]}}\n",
    });
    defer a.free(foreign_source);
    {
        const file = try tmp.dir.createFile(t.io, foreign_name, .{});
        defer file.close(t.io);
        try file.writeStreamingAll(t.io, foreign_source);
    }
    var derived = try session.Store.open(a, t.io, dir, dir, .{ .source = foreign_path });
    defer derived.deinit();
    try t.expect(!derived.session.foreign_source);
    try t.expectEqualStrings(foreign_path, derived.session.parent_session.?);
    try t.expect(derived.session.entry("pi-user").?.projected_assistant_rpc_text != null);
    try derived.save(t.io);
    try t.expect((try takeOwnedTreeUserDraft(&derived, t.io, a, &derived.session, derived.session.entry("pi-user").?)) == null);
    var converted = try session.Store.open(a, t.io, dir, dir, .{ .source = derived.path.? });
    defer converted.deinit();
    try t.expectEqualStrings(foreign_path, converted.session.parent_session.?);
    const converted_user = converted.session.entry("pi-user").?;
    try t.expect(converted_user.projected_assistant_rpc_text == null);
    try t.expect(std.mem.indexOf(u8, converted_user.content, "[image omitted]") != null);
    try t.expect((try takeOwnedTreeUserDraft(&converted, t.io, a, &converted.session, converted_user)) == null);
    try t.expectEqualStrings("pi-user", converted.session.lastEntryId().?);
    const original_after = try tmp.dir.readFileAlloc(t.io, foreign_name, a, .limited(64 * 1024));
    defer a.free(original_after);
    try t.expectEqualStrings(foreign_source, original_after);
}

test "owned current assistant tree tip refuses an actual stale saved file" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(t.io, &dir_buf)];

    var observed = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "tree-current-tip" });
    defer observed.deinit();
    const root = try observed.session.appendMessage(null, "user", "fictional owned root", null, null);
    const tip = try observed.session.appendMessage(root, "assistant", "fictional current assistant", null, null);
    try observed.save(t.io);
    const chosen = observed.session.entry(tip).?;
    const selection = observed.session.original_usage.selected;
    const saved_hash = observed.session.saved_hash;
    try t.expect(try keepCurrentAssistantTreeTip(&observed, t.io, &observed.session, chosen));
    try t.expect(!try keepCurrentAssistantTreeTip(&observed, t.io, &observed.session, observed.session.entry(root).?));

    var second = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "tree-current-tip" });
    defer second.deinit();
    const next = try second.session.appendMessage(tip, "user", "fictional separately saved replacement", null, null);
    try second.save(t.io);
    const name = std.fs.path.basename(observed.path.?);
    const newer = try tmp.dir.readFileAlloc(t.io, name, a, .limited(64 * 1024));
    defer a.free(newer);

    try t.expectError(error.SessionChanged, keepCurrentAssistantTreeTip(&observed, t.io, &observed.session, chosen));
    const after = try tmp.dir.readFileAlloc(t.io, name, a, .limited(64 * 1024));
    defer a.free(after);
    try t.expectEqualStrings(newer, after);
    try t.expectEqualStrings(next, second.session.lastEntryId().?);
    try t.expectEqualStrings(tip, observed.session.lastEntryId().?);
    try t.expectEqualDeep(selection, observed.session.original_usage.selected);
    try t.expectEqualDeep(saved_hash, observed.session.saved_hash);
    try t.expect(!observed.session.dirty);
}

test "transcript browse paint caps graphemes without losing old search labels or row identities" {
    const t = std.testing;
    const gpa = t.allocator;
    const marks = "a\u{20d0}" ** 61;
    const before_cut = "\x1bview: " ++ marks ++ "xend";
    const fitting = before_cut ++ "e";
    const crossing = fitting ++ "\u{0301} tail";
    const painted = "user: \u{fffd}view: " ++ marks ++ "xend";
    try t.expectEqual(@as(usize, browse_preview_bytes), fitting.len);

    var sess = try session.Session.init(gpa, "fixture", ".");
    defer sess.deinit();
    const first = try sess.appendMessage(null, "user", fitting, null, null);
    const tip = try sess.appendMessage(first, "user", crossing, null, null);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const view = try browseSnapshot(a, &sess);
    try t.expect(!view.partial);
    try t.expectEqual(@as(usize, 2), view.rows.len);
    try t.expectEqual(view.rows.len, view.labels.len);
    try t.expectEqual(view.rows.len, view.paint_ends.len);
    for (view.labels) |label| {
        try t.expectEqualStrings(painted ++ "e", label);
        try t.expect(std.ascii.indexOfIgnoreCase(label, "ende") != null);
    }
    try t.expectEqualStrings(painted, view.labels[0][0..view.paint_ends[0]]);
    try t.expectEqualStrings(painted ++ "e", view.labels[1][0..view.paint_ends[1]]);
    try t.expectEqualStrings(tip, view.rows[0].entryId);
    try t.expectEqualStrings(first, view.rows[1].entryId);
    try t.expectEqualStrings(crossing, view.rows[0].text.?);
    try t.expectEqualStrings(fitting, view.rows[1].text.?);

    const invalid = fitting ++ "\xccA";
    const invalid_label = try browsePreview(a, invalid);
    try t.expectEqual(invalid_label.len, browsePreviewPaintEnd(invalid, invalid_label));
    const ascii = "z" ** (browse_preview_bytes - 1);
    const crlf = ascii ++ "\r\nrest";
    const crlf_label = try browsePreview(a, crlf);
    try t.expectEqualStrings(ascii ++ " ", crlf_label);
    try t.expectEqual(crlf_label.len, browsePreviewPaintEnd(crlf, crlf_label));
    const flattened_join = ("z" ** (browse_preview_bytes - 3)) ++ "\r\u{0301}\u{0301}";
    const flattened_label = try browsePreview(a, flattened_join);
    try t.expectEqual(flattened_label.len, browsePreviewPaintEnd(flattened_join, flattened_label));
}

fn ownedTreeUserParent(store: *const session.Store, sess: *const session.Session, chosen: *const session.SessionEntry) ?[]const u8 {
    if (sess != &store.session or !store.exists or store.path == null or sess.dirty or sess.foreign_source or sess.parent_session != null or
        chosen.kind != .message or !eq(chosen.role, "user") or chosen.hiddenCustom() or chosen.context_reset or chosen.is_error or
        chosen.custom_type != null or chosen.projected_assistant_rpc_text != null or chosen.source_stamp != null) return null;
    if ((sess.entry(chosen.id) orelse return null) != chosen) return null;
    const parent = chosen.parent_id orelse return null;
    if (sess.entry(parent) == null) return null;
    const body = chosen.content;
    if (!editor.validDraft(body) or std.mem.indexOf(u8, body, "[image omitted]") != null or
        std.mem.indexOf(u8, body, " image attachment(s) omitted from history]") != null) return null;
    return parent;
}

fn takeOwnedTreeUserDraft(store: *session.Store, io: Io, gpa: Allocator, sess: *const session.Session, chosen: *const session.SessionEntry) !?[]u8 {
    const parent = ownedTreeUserParent(store, sess, chosen) orelse return null;

    const draft = try gpa.dupe(u8, chosen.content);
    errdefer gpa.free(draft);
    try store.ensureCurrent(io);
    if (sess.lastEntryId()) |tip| {
        if (!eq(tip, parent)) try store.selectLeaf(io, parent);
    } else try store.selectLeaf(io, parent);
    return draft;
}

fn keepCurrentAssistantTreeTip(store: *const session.Store, io: Io, sess: *const session.Session, chosen: *const session.SessionEntry) !bool {
    if (sess != &store.session or !store.exists or store.path == null or sess.dirty or sess.foreign_source or
        chosen.kind != .message or !eq(chosen.role, "assistant")) return false;
    const tip = sess.lastEntryId() orelse return false;
    if (!eq(tip, chosen.id)) return false;
    try store.ensureCurrent(io);
    return true;
}

const BranchSummaryChoice = union(enum) {
    closed,
    back,
    plain,
    generate: []const u8,
};

const BranchSummarySelection = enum { closed, back, plain, generate, custom };
const BranchSummaryInstructions = union(enum) { closed, retry, value: []const u8 };

const summary_instruction_field = @import("../tui/label_field.zig");

fn branchInstructionsResult(result: anyerror!summary_instruction_field.Result) !BranchSummaryInstructions {
    const answer = result catch |err| switch (err) {
        error.EndOfStream => return .closed,
        else => return err,
    };
    return switch (answer) {
        .cancelled, .rejected, .unchanged => .retry,
        .value => |text| .{ .value = text },
    };
}

fn readBranchSummaryInstructions(a: Allocator, reader: *Io.Reader, io: ?Io, width: usize) !BranchSummaryInstructions {
    return branchInstructionsResult(summary_instruction_field.read(a, reader, io, width, ""));
}

fn readOwnedBranchSummaryInstructions(a: Allocator, reader: *Io.Reader, io: ?Io, width: usize, moves: *const PickerMoveBindings, timeout_ms: ?u16) !BranchSummaryInstructions {
    return branchInstructionsResult(summary_instruction_field.readOwnedTree(a, reader, io, width, "", moves, timeout_ms));
}

// Separately model the prompt transition: cancelling custom instructions
// returns to the summary selector, not to the tree or a provider call.
fn chooseBranchSummary(ui: anytype) !BranchSummaryChoice {
    while (true) switch (try ui.choose()) {
        .closed => return .closed,
        .back => return .back,
        .plain => return .plain,
        .generate => return .{ .generate = "" },
        .custom => switch (try ui.custom()) {
            .closed => return .closed,
            .retry => continue,
            .value => |text| return .{ .generate = text },
        },
    };
}

const BranchSummaryUI = struct {
    ctx: slash.SlashContext,
    reader: *Io.Reader,
    a: Allocator,

    fn choose(self: BranchSummaryUI) !BranchSummarySelection {
        var cancelled = false;
        const status = self.ctx.program_status;
        if (status) |active| active.report(.blocked_question);
        const outcome = picker.selectOwnedBranchSummaryQuestion(self.ctx.gpa, self.ctx.io, self.reader, profileMoves(self.ctx), self.ctx.owned_tree_escape_timeout_ms, &cancelled);
        const selected = try settlePickerStatus(status, outcome);
        if (cancelled) return .back;
        return switch (selected orelse return .closed) {
            0 => .plain,
            1 => .generate,
            2 => .custom,
            else => unreachable,
        };
    }

    fn custom(self: BranchSummaryUI) !BranchSummaryInstructions {
        // Reuse a literal, bounded picker field; no prompt history, slash
        // dispatch, external editor, clipboard or hidden paste admission.
        const keyboard = @import("../tui/terminal.zig").Keyboard.enter(self.ctx.io) orelse return error.PickerUnavailable;
        return collectCustomBranchInstructions(self.a, keyboard, self);
    }

    fn paintCustom(self: BranchSummaryUI) !void {
        try render.printLine(self.ctx.io, "Custom summarization instructions (256 bytes max; Ctrl+C cancels)");
        if (self.ctx.owned_tree_escape_timeout_ms != null) try render.printLine(self.ctx.io, "Esc cancels; configured selection F keys save or cancel.");
    }

    fn readCustom(self: BranchSummaryUI, width: usize) !BranchSummaryInstructions {
        const moves = profileMoves(self.ctx);
        return readOwnedBranchSummaryInstructions(self.a, self.reader, self.ctx.io, width, &moves, self.ctx.owned_tree_escape_timeout_ms);
    }
};

fn editCustomBranchInstructions(ui: anytype, width: usize) !BranchSummaryInstructions {
    try ui.paintCustom();
    return ui.readCustom(width);
}

// After a successful raw-mode entry, restoration has exactly one owner. Keep
// even an early paint/read error pending until restoration has been attempted.
fn collectCustomBranchInstructions(a: Allocator, keyboard: anytype, ui: anytype) !BranchSummaryInstructions {
    const answer = editCustomBranchInstructions(ui, keyboard.columns);
    keyboard.restore() catch {
        // A successful field allocation must not escape as instructions after
        // ownership has been lost. No second restore or terminal write follows.
        if (answer) |instructions| {
            if (instructions == .value) a.free(instructions.value);
        } else |_| {}
        return error.TerminalRestoreFailed;
    };
    return answer;
}

const summary_attempt = @import("../agent/summary_attempt.zig");
const summary_model = @import("../agent/summary_model.zig");
const SummaryControl = @import("../agent/summary_provider.zig").AttemptControl;

const tree_consent = @import("tree_consent.zig");

const BranchSummarySource = union(enum) {
    confirmed: struct { host: tree_consent.Host, ui: BranchSummaryUI },
    provider: @import("branch_preview.zig").SummaryProvider,
    factory: struct {
        capability: summary_attempt.Factory,
        reader: *Io.Reader,
        interrupts: ?*const keymap.InterruptBindings,
    },
};

const BranchSummaryContext = struct {
    source: BranchSummarySource,
    options: @import("branch_preview.zig").GenerationOptions,
};

fn branchSummaryContext(ctx: slash.SlashContext, store: *const session.Store, target: []const u8, reader: *Io.Reader) ?BranchSummaryContext {
    // This is an inert capability choice, not an attempt or a client. A
    // supplied factory takes precedence over the legacy borrowed callback.
    const source: BranchSummarySource = if (ctx.branch_summary_confirmation) |host|
        .{ .confirmed = .{ .host = host, .ui = .{ .ctx = ctx, .reader = reader, .a = ctx.gpa } } }
    else if (ctx.branch_summary_factory) |factory|
        .{ .factory = .{ .capability = factory, .reader = reader, .interrupts = if (ctx.bindings) |map| &map.interrupts else null } }
    else if (ctx.branch_summary_provider) |provider|
        .{ .provider = provider }
    else
        return null;
    if (!ctx.local_fullscreen or !ctx.local_transcript_viewport or ctx.sess != &store.session or !store.exists or store.path == null or
        ctx.sess.dirty or ctx.sess.foreign_source or ctx.sess.parent_session != null or
        !(Io.File.stdin().isTty(ctx.io) catch false) or !(Io.File.stdout().isTty(ctx.io) catch false)) return null;
    const live = ctx.live orelse return null;
    const policy = (live.settings orelse return null).branch_summary;
    if (policy.skip_prompt) return null;
    const topology = @import("branch_preview.zig").preview(ctx.sess, target) catch return null;
    if (topology.leaving == 0) return null;
    return .{ .source = source, .options = .{ .policy = policy, .context_window = live.agent_cfg.compaction.window() } };
}

// Only the established owner-side foreground monitor reads keys or restores
// the terminal. Mirror a real consumed interrupt into this attempt's atomic
// control; typed-ahead input and paste remain the monitor's own contract.
const TreeSummaryMonitor = struct {
    foreground: @import("../tui/terminal.zig").Foreground,
    control: *SummaryControl,

    fn monitor(self: *TreeSummaryMonitor) summary_model.ManualMonitor {
        return .{ .context = self, .enter = enter, .poll = poll, .leave = leave };
    }

    fn enter(raw: *anyopaque, io: Io) bool {
        const self: *TreeSummaryMonitor = @ptrCast(@alignCast(raw));
        const owner = self.foreground.monitor();
        return owner.enter(owner.context, io);
    }

    fn poll(raw: *anyopaque) !bool {
        const self: *TreeSummaryMonitor = @ptrCast(@alignCast(raw));
        const owner = self.foreground.monitor();
        if (!try owner.poll(owner.context)) return false;
        _ = self.control.requestCancel();
        return true;
    }

    fn leave(raw: *anyopaque) !void {
        const self: *TreeSummaryMonitor = @ptrCast(@alignCast(raw));
        const owner = self.foreground.monitor();
        try owner.leave(owner.context);
    }
};

fn confirmTypedTree(ui: BranchSummaryUI, offer: *const tree_consent.Presented, custom_bytes: usize) !bool {
    const details = offer.confirmation.details();
    var metadata: [640]u8 = undefined;
    const notice = try std.fmt.bufPrint(&metadata, "Confirm branch summary | model: {s} | API: {s}\n" ++
        "Outgoing text: {d} eligible rows, {d} bytes; {d} rows withheld; custom instructions: {d} bytes.\n" ++
        "Limits: {d} input bytes, {d} output tokens, {d} response bytes, {d} ms; context window: {?d}.\n" ++
        "Type SEND and confirm to use this model once. Enter or cancel declines.", .{ details.physical_model_id, details.api, offer.scope.eligible, offer.scope.bytes, offer.scope.withheld, custom_bytes, details.input_bytes, details.output_tokens, details.response_bytes, details.timeout_ms, details.context_window });
    const status = ui.ctx.program_status;
    if (status) |active| active.report(.blocked_question);
    const choice = readTypedTreeConfirmation(ui, notice);
    if (choice) |yes| {
        if (status) |active| active.restoreSettled();
        return yes;
    } else |err| {
        if (err != error.TerminalRestoreFailed) if (status) |active| active.restoreSettled();
        return err;
    }
}

fn readTypedTreeConfirmation(ui: BranchSummaryUI, notice: []const u8) !bool {
    const keyboard = @import("../tui/terminal.zig").Keyboard.enter(ui.ctx.io) orelse return error.PickerUnavailable;
    const answer = blk: {
        render.printLine(ui.ctx.io, notice) catch |err| break :blk @as(anyerror!BranchSummaryInstructions, err);
        break :blk ui.readCustom(keyboard.columns);
    };
    keyboard.restore() catch {
        if (answer) |v| {
            if (v == .value) ui.a.free(v.value);
        } else |_| {}
        return error.TerminalRestoreFailed;
    };
    return switch (try answer) {
        .value => |v| yes: {
            defer ui.a.free(v);
            break :yes eq(v, "SEND");
        },
        else => false,
    };
}

fn runTreeLease(store: *session.Store, io: Io, a: Allocator, target: []const u8, config: BranchSummaryContext, reader: *Io.Reader, interrupts: ?*const keymap.InterruptBindings, control: *SummaryControl, lease: summary_attempt.Attempt) !void {
    var foreground: TreeSummaryMonitor = .{
        .foreground = .{ .reader = reader, .interrupts = interrupts },
        .control = control,
    };
    var adapter: summary_model.Adapter = .{
        .allocator = a,
        .client = lease.host.client,
        .attempt = control,
        .observation_sink = lease.host.observation_sink,
        .manual_driver = .{ .io = io, .monitor = foreground.monitor(), .timeout_ms = lease.host.timeout_ms },
    };
    // The guarded transaction joins its worker and finalizes the
    // receipt before returning, including all early failure paths.
    try @import("branch_preview.zig").generateAndSelect(store, io, target, config.options, adapter.provider());
}

fn selectGeneratedTree(store: *session.Store, io: Io, a: Allocator, sess: *const session.Session, chosen: *const session.SessionEntry, config: BranchSummaryContext) !Result {
    if (sess != &store.session or (sess.entry(chosen.id) orelse return error.InvalidSession) != chosen) return error.InvalidSession;
    const parent = ownedTreeUserParent(store, sess, chosen);
    const draft = if (parent != null) try a.dupe(u8, chosen.content) else null;
    errdefer if (draft) |text| a.free(text);
    const target = parent orelse chosen.id;
    switch (config.source) {
        .provider => |provider| try @import("branch_preview.zig").generateAndSelect(store, io, target, config.options, provider),
        .factory => |fresh| {
            // Only after selection validation, literal draft preparation and
            // explicit confirmation. Each lease owns distinct client state.
            // The embedding host supplies a worker-safe allocator/client.
            var control: SummaryControl = .{};
            const lease = try fresh.capability.open(fresh.capability.context, a, io, &control);
            defer lease.release(a);
            try runTreeLease(store, io, a, target, config, fresh.reader, fresh.interrupts, &control, lease);
        },
        .confirmed => |fresh| {
            const live = fresh.ui.ctx.live orelse return error.StaleSummaryConfirmation;
            if (fresh.host.owner.live != live) return error.StaleSummaryConfirmation;
            const selected_id = try a.dupe(u8, chosen.id);
            defer a.free(selected_id);
            const nav_id = try a.dupe(u8, target);
            defer a.free(nav_id);
            var offer = try tree_consent.Presented.prepare(a, io, fresh.host, store, selected_id, nav_id, config.options);
            defer offer.deinit(a);
            if (!try confirmTypedTree(fresh.ui, &offer, config.options.custom_instructions.len)) return error.BranchSummaryDeclined;
            const settings = live.settings orelse return error.StaleSummaryConfirmation;
            const row = store.session.entry(selected_id) orelse return error.StaleSummaryConfirmation;
            const current_target = ownedTreeUserParent(store, &store.session, row) orelse row.id;
            var current = config.options;
            current.policy = settings.branch_summary;
            current.context_window = live.agent_cfg.compaction.window();
            const one = try offer.take(a, io, store, row.id, current_target, current);
            defer one.abandon();
            var control: SummaryControl = .{};
            const lease = try one.open(a, io, &control);
            defer lease.release(a);
            try runTreeLease(store, io, a, nav_id, config, fresh.ui.reader, if (fresh.ui.ctx.bindings) |m| &m.interrupts else null, &control, lease);
        },
    }
    return .{ .switched = draft };
}

test "tree branch summary prompt distinguishes no summary cancellation and custom prompt retry" {
    const t = std.testing;
    const Fixture = struct {
        selections: []const BranchSummarySelection,
        instructions: []const BranchSummaryInstructions = &.{},
        chosen: usize = 0,
        edited: usize = 0,

        fn choose(self: *@This()) !BranchSummarySelection {
            if (self.chosen == self.selections.len) return error.UnexpectedFixtureChoice;
            defer self.chosen += 1;
            return self.selections[self.chosen];
        }

        fn custom(self: *@This()) !BranchSummaryInstructions {
            if (self.edited == self.instructions.len) return error.UnexpectedFixtureEdit;
            defer self.edited += 1;
            return self.instructions[self.edited];
        }
    };
    var no_summary: Fixture = .{ .selections = &.{ .custom, .plain }, .instructions = &.{.retry} };
    try t.expect((try chooseBranchSummary(&no_summary)) == .plain);
    try t.expectEqual(@as(usize, 2), no_summary.chosen);
    try t.expectEqual(@as(usize, 1), no_summary.edited);
    var back: Fixture = .{ .selections = &.{ .custom, .back }, .instructions = &.{.retry} };
    try t.expect((try chooseBranchSummary(&back)) == .back);
    try t.expectEqual(@as(usize, 1), back.edited);
    var custom: Fixture = .{ .selections = &.{ .custom, .custom }, .instructions = &.{ .retry, .{ .value = "fixture focus" } } };
    const value = try chooseBranchSummary(&custom);
    try t.expect(value == .generate);
    try t.expectEqualStrings("fixture focus", value.generate);
    try t.expectEqual(@as(usize, 2), custom.edited);
    var normal: Fixture = .{ .selections = &.{.generate} };
    try t.expectEqualStrings("", (try chooseBranchSummary(&normal)).generate);
    var closed: Fixture = .{ .selections = &.{.custom}, .instructions = &.{.closed} };
    try t.expect((try chooseBranchSummary(&closed)) == .closed);
}

test "tree custom summary field remains literal bounded and preserves the next input" {
    const t = std.testing;
    const a = t.allocator;
    var input = Io.Reader.fixed("/quit literal summary focus\rZ");
    const instructions = try readBranchSummaryInstructions(a, &input, null, 80);
    try t.expect(instructions == .value);
    defer a.free(instructions.value);
    try t.expectEqualStrings("/quit literal summary focus", instructions.value);
    try t.expectEqual(@as(u8, 'Z'), try input.takeByte());
    for ([_][]const u8{
        "discarded\x03Z",
        "/login fictional-marker\rZ",
        "x" ** 257 ++ "\rZ",
        "\x1b[200~fictional pasted text\r\x1b[201~\rZ",
        "\rZ",
    }) |keys| {
        var refused = Io.Reader.fixed(keys);
        try t.expect((try readBranchSummaryInstructions(a, &refused, null, 80)) == .retry);
        try t.expectEqual(@as(u8, 'Z'), try refused.takeByte());
    }
    var eof = Io.Reader.fixed("");
    try t.expect((try readBranchSummaryInstructions(a, &eof, null, 80)) == .closed);
}

test "owned tree summary instruction aliases preserve literal refusal and next input" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mapped = try keymap.Bindings.parse(arena.allocator(), "{\"tui.select.confirm\":\"f6\",\"tui.select.cancel\":\"f7\"}");
    const disabled = try keymap.Bindings.parse(arena.allocator(), "{\"tui.select.confirm\":[],\"tui.select.cancel\":[]}");
    const f6 = "\x1b[17~";
    const f7 = "\x1b[18~";
    for ([_]?u16{ null, 10, 35 }) |timeout| {
        var accepted = Io.Reader.fixed("/quit literal focus" ++ f6 ++ "Z");
        const value = try readOwnedBranchSummaryInstructions(t.allocator, &accepted, null, 80, &mapped.picker_moves, timeout);
        try t.expect(value == .value);
        defer t.allocator.free(value.value);
        try t.expectEqualStrings("/quit literal focus", value.value);
        try t.expectEqualStrings("Z", accepted.buffered());
        for ([_][]const u8{
            "discarded" ++ f7 ++ "Z",
            "\x1b[200~/quit\r\x1b" ++ f6 ++ f7 ++ "\x03\x1b[201~" ++ f6 ++ "Z",
            "x" ** 257 ++ f6 ++ "Z",
            "/login fictional" ++ f6 ++ "Z",
            f6 ++ "Z",
        }) |bytes| {
            var rejected = Io.Reader.fixed(bytes);
            try t.expect((try readOwnedBranchSummaryInstructions(t.allocator, &rejected, null, 80, &mapped.picker_moves, timeout)) == .retry);
            try t.expectEqualStrings("Z", rejected.buffered());
        }
        var raw = Io.Reader.fixed("literal raw" ++ f6 ++ f7 ++ "\rZ");
        const raw_answer = try readOwnedBranchSummaryInstructions(t.allocator, &raw, null, 80, &disabled.picker_moves, timeout);
        try t.expect(raw_answer == .value);
        defer t.allocator.free(raw_answer.value);
        try t.expectEqualStrings("literal raw", raw_answer.value);
        try t.expectEqualStrings("Z", raw.buffered());
        var raw_cancel = Io.Reader.fixed("discard\x03Z");
        try t.expect((try readOwnedBranchSummaryInstructions(t.allocator, &raw_cancel, null, 80, &disabled.picker_moves, timeout)) == .retry);
        try t.expectEqualStrings("Z", raw_cancel.buffered());
        var incomplete = Io.Reader.fixed("\x1b");
        // No real terminal/readiness witness: preserve decoder EOF.
        try t.expect((try readOwnedBranchSummaryInstructions(t.allocator, &incomplete, null, 80, &mapped.picker_moves, timeout)) == .closed);
    }
}

test "tree custom summary terminal restoration is attempted once and fatal takes precedence" {
    const t = std.testing;
    const Mode = enum { value, cancelled, rejected, closed, title_failed, field_paint_failed, read_failed };
    const Event = enum { choose, enter, title, read, restore };
    const Trace = struct {
        events: [8]Event = undefined,
        len: usize = 0,

        fn record(self: *@This(), event: Event) void {
            self.events[self.len] = event;
            self.len += 1;
        }
    };
    const Keyboard = struct {
        trace: *Trace,
        fail: bool,
        columns: usize = 80,

        fn restore(self: @This()) !void {
            self.trace.record(.restore);
            if (self.fail) return error.FictionalRestoreFailed;
        }
    };
    const Fixture = struct {
        allocator: Allocator,
        reader: *Io.Reader,
        trace: *Trace,
        mode: Mode,
        restore_fails: bool,
        choices: usize = 0,

        fn choose(self: *@This()) !BranchSummarySelection {
            self.trace.record(.choose);
            self.choices += 1;
            return switch (self.choices) {
                1 => .custom,
                2 => .back,
                else => error.UnexpectedFixtureChoice,
            };
        }

        fn custom(self: *@This()) !BranchSummaryInstructions {
            self.trace.record(.enter);
            return collectCustomBranchInstructions(self.allocator, Keyboard{ .trace = self.trace, .fail = self.restore_fails }, self);
        }

        fn paintCustom(self: *@This()) !void {
            self.trace.record(.title);
            if (self.mode == .title_failed) return error.WriteFailed;
        }

        fn readCustom(self: *@This(), width: usize) !BranchSummaryInstructions {
            self.trace.record(.read);
            try t.expectEqual(@as(usize, 80), width);
            if (self.mode == .field_paint_failed) return error.WriteFailed;
            // All ordinary outcomes use the real bounded field, including
            // an actual read error through the standard failing Reader.
            return readBranchSummaryInstructions(self.allocator, self.reader, null, width);
        }
    };
    const scenarios = [_]struct { mode: Mode, keys: []const u8 }{
        .{ .mode = .value, .keys = "/quit literal fictional focus\rZ" },
        .{ .mode = .cancelled, .keys = "discarded draft\x03Z" },
        .{ .mode = .rejected, .keys = "\x1b[200~discarded paste\r\x1b[201~\rZ" },
        .{ .mode = .closed, .keys = "" },
        .{ .mode = .title_failed, .keys = "Z" },
        .{ .mode = .field_paint_failed, .keys = "Z" },
        .{ .mode = .read_failed, .keys = "" },
    };
    for (scenarios) |scenario| {
        for ([_]bool{ false, true }) |restore_fails| {
            var read_failure_buffer: [1]u8 = undefined;
            var reader = if (scenario.mode == .read_failed) Io.Reader.failing else Io.Reader.fixed(scenario.keys);
            if (scenario.mode == .read_failed) reader.buffer = &read_failure_buffer;
            var trace: Trace = .{};
            var fixture: Fixture = .{
                .allocator = t.allocator,
                .reader = &reader,
                .trace = &trace,
                .mode = scenario.mode,
                .restore_fails = restore_fails,
            };
            // Enter through the actual selector state machine so a lost
            // terminal cannot be mistaken for a retry or generation choice.
            const outcome = chooseBranchSummary(&fixture);
            if (restore_fails) {
                try t.expectError(error.TerminalRestoreFailed, outcome);
            } else switch (scenario.mode) {
                .value => {
                    const choice = try outcome;
                    try t.expect(choice == .generate);
                    defer t.allocator.free(choice.generate);
                    try t.expectEqualStrings("/quit literal fictional focus", choice.generate);
                },
                .cancelled, .rejected => try t.expect((try outcome) == .back),
                .closed => try t.expect((try outcome) == .closed),
                .title_failed, .field_paint_failed => try t.expectError(error.WriteFailed, outcome),
                .read_failed => try t.expectError(error.ReadFailed, outcome),
            }
            // Every fatal path ends at a single restore, even when the
            // pending result was a successful allocation or cancellation.
            const retried = !restore_fails and (scenario.mode == .cancelled or scenario.mode == .rejected);
            const expected: []const Event = if (scenario.mode == .title_failed)
                &.{ .choose, .enter, .title, .restore }
            else if (retried)
                &.{ .choose, .enter, .title, .read, .restore, .choose }
            else
                &.{ .choose, .enter, .title, .read, .restore };
            try t.expectEqualSlices(Event, expected, trace.events[0..trace.len]);
            try t.expectEqual(@as(usize, if (retried) 2 else 1), fixture.choices);
            try t.expectEqualStrings(if (scenario.mode == .closed or scenario.mode == .read_failed) "" else "Z", reader.buffered());
        }
    }
}

test "tree generated summary navigates before a selected native user draft and preserves literal text" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(t.io, &dir_buf)];
    var store = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "fictional-tree-summary-draft" });
    defer store.deinit();
    const root = try store.session.appendMessage(null, "user", "fictional root", null, null);
    const parent_id = try store.session.appendMessage(root, "assistant", "fictional parent", null, null);
    const parent_copy = try a.dupe(u8, parent_id);
    defer a.free(parent_copy);
    const chosen_id = try store.session.appendMessage(parent_id, "user", "/quit literal fictional draft", null, null);
    const chosen_copy = try a.dupe(u8, chosen_id);
    defer a.free(chosen_copy);
    const active = try store.session.appendMessage(chosen_id, "assistant", "fictional outgoing response", null, null);
    const active_copy = try a.dupe(u8, active);
    defer a.free(active_copy);
    try store.save(t.io);
    const generated = @import("../agent/summary_provider.zig");
    const Fixture = struct {
        calls: usize = 0,

        fn summarize(raw: ?*anyopaque, request: generated.Request, output: []u8) !usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            try t.expectEqual(.branch, request.purpose);
            try t.expectEqualStrings("fixture focus", request.custom_instructions);
            try t.expectEqual(@as(usize, 2), request.rows.len);
            try t.expectEqualStrings("/quit literal fictional draft", request.rows[0].text);
            try t.expectEqualStrings("fictional outgoing response", request.rows[1].text);
            const result = "fictional summary result";
            @memcpy(output[0..result.len], result);
            return result.len;
        }
    };
    var fixture: Fixture = .{};
    const result = try selectGeneratedTree(&store, t.io, a, &store.session, store.session.entry(chosen_copy).?, .{
        .source = .{ .provider = .{ .context = &fixture, .summarize = Fixture.summarize } },
        .options = .{ .policy = .{}, .context_window = 32_768, .custom_instructions = "fixture focus" },
    });
    try t.expect(result == .switched);
    const draft = result.switched orelse return error.ExpectedFixtureDraft;
    defer a.free(draft);
    try t.expectEqualStrings("/quit literal fictional draft", draft);
    try t.expectEqual(@as(usize, 1), fixture.calls);
    const summary = store.session.entry(store.session.lastEntryId().?).?;
    try t.expectEqual(.summary, summary.kind);
    try t.expectEqualStrings(parent_copy, summary.parent_id.?);
    try t.expectEqualStrings("[Branch summary]\nfictional summary result", summary.content);
    try t.expectEqualStrings(draft, store.session.entry(chosen_copy).?.content);
    try t.expect(store.session.entry(active_copy) != null);
    try t.expect(!store.session.dirty);
}

test "tree factory is not opened on invalid selection identity or failed draft allocation" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(t.io, &dir_buf)];
    var store = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "fictional-tree-factory-preparation" });
    defer store.deinit();
    const root = try store.session.appendMessage(null, "user", "fictional root", null, null);
    const chosen = try store.session.appendMessage(root, "user", "fictional literal draft", null, null);
    const chosen_id = try a.dupe(u8, chosen);
    defer a.free(chosen_id);
    const tip = try store.session.appendMessage(chosen, "assistant", "fictional response", null, null);
    const tip_id = try a.dupe(u8, tip);
    defer a.free(tip_id);
    try store.save(t.io);
    const file = std.fs.path.basename(store.path.?);
    const before = try tmp.dir.readFileAlloc(t.io, file, a, .limited(64 * 1024));
    defer a.free(before);
    const Probe = struct {
        opens: usize = 0,

        fn open(raw: ?*anyopaque, _: Allocator, _: Io, _: *SummaryControl) !summary_attempt.Attempt {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.opens += 1;
            return error.UnexpectedFixtureOpen;
        }
    };
    var probe: Probe = .{};
    var reader = Io.Reader.fixed("");
    const config: BranchSummaryContext = .{
        .source = .{ .factory = .{ .capability = .{ .context = &probe, .open = Probe.open }, .reader = &reader, .interrupts = null } },
        .options = .{ .policy = .{}, .context_window = 32_768 },
    };
    const entry = store.session.entry(chosen_id).?;
    const copy = entry.*;
    try t.expectError(error.InvalidSession, selectGeneratedTree(&store, t.io, a, &store.session, &copy, config));
    var zero: [0]u8 = .{};
    var exhausted = std.heap.FixedBufferAllocator.init(&zero);
    try t.expectError(error.OutOfMemory, selectGeneratedTree(&store, t.io, exhausted.allocator(), &store.session, entry, config));
    try t.expectEqual(@as(usize, 0), probe.opens);
    try t.expectEqualStrings(tip_id, store.session.lastEntryId().?);
    try t.expectEqual(@as(usize, 3), store.session.entries.items.len);
    try t.expect(!store.session.dirty);
    const after = try tmp.dir.readFileAlloc(t.io, file, a, .limited(64 * 1024));
    defer a.free(after);
    try t.expectEqualStrings(before, after);
}

fn treeRowText(a: std.mem.Allocator, row: tree_project.Row, e: session.SessionEntry, row_index: usize, selected: usize, label: ?[]const u8) ![]u8 {
    const gutter = "| " ** 6;
    const indent = gutter[0 .. @min(row.indent, 6) * 2];
    const text = if (e.hiddenCustom()) "[hidden custom message]" else if (editor.validDraft(preview(e.content))) preview(e.content) else "[unavailable]";
    return std.fmt.allocPrint(a, "{s}{s}{s}{s} {s} {s}  {s}", .{
        if (row_index == selected) "* " else if (row.on_path) ". " else "  ",
        indent,
        if (row.indent > 6) "+ " else "",
        preview(e.id),
        preview(e.role),
        preview(label orelse ""),
        text,
    });
}

const TreeLabelState = struct {
    gpa: std.mem.Allocator,
    io: Io,
    store: *session.Store,
    visible: []const tree_project.Row,
    active_row: usize,
    replacements: []?[]u8,

    fn deinit(self: *TreeLabelState) void {
        for (self.replacements) |entry| if (entry) |text| self.gpa.free(text);
    }

    fn current(context: *anyopaque, row: usize) ?[]const u8 {
        const self: *TreeLabelState = @ptrCast(@alignCast(context));
        return self.store.session.entries.items[self.visible[row].index].label;
    }

    fn apply(context: *anyopaque, row: usize, replacement: ?[]const u8) anyerror!picker.TreeLabelEditor.Result {
        const self: *TreeLabelState = @ptrCast(@alignCast(context));
        if (row >= self.visible.len) return error.InvalidPickerTree;
        const outline_row = self.visible[row];
        const entry = &self.store.session.entries.items[outline_row.index];
        const text = try treeRowText(self.gpa, outline_row, entry.*, row, self.active_row, replacement);
        errdefer self.gpa.free(text);
        // Build the replacement row before the one atomic metadata write.
        // A memory failure or stale archive must not leave a misleading row.
        try self.store.bookmark(self.io, entry.id, replacement);
        if (self.replacements[row]) |previous| self.gpa.free(previous);
        self.replacements[row] = text;
        return .{ .row_text = text, .stamp = entry.label_stamp };
    }
};

fn requestTreeCopy(ctx: slash.SlashContext, entry: *const session.SessionEntry) !void {
    const visible_message = entry.kind == .message and !entry.hiddenCustom() and
        !entry.context_reset and !entry.is_error and
        (eq(entry.role, "user") or eq(entry.role, "assistant"));
    try slash.requestTerminalCopy(ctx, if (visible_message) entry.content else "");
}

const TreeCopyState = struct {
    ctx: slash.SlashContext,
    visible: []const tree_project.Row,

    fn apply(raw: *anyopaque, row: usize) anyerror!void {
        const self: *TreeCopyState = @ptrCast(@alignCast(raw));
        const store = self.ctx.store orelse return error.InvalidPickerTree;
        if (self.ctx.sess != &store.session or row >= self.visible.len) return error.InvalidPickerTree;
        const original = self.visible[row].index;
        if (original >= store.session.entries.items.len) return error.InvalidPickerTree;
        try requestTreeCopy(self.ctx, &store.session.entries.items[original]);
    }
};

fn saveDisplayDefaults(ctx: slash.SlashContext, reader: *Io.Reader, a: Allocator) !Result {
    const profile = @import("profile_display.zig");
    return saveProfileDefaults(ctx, reader, a, profile.display_fields, "Display defaults (user profile)");
}

fn saveProfileDefaults(ctx: slash.SlashContext, reader: *Io.Reader, a: Allocator, fields: []const @import("profile_display.zig").Field, title: []const u8) !Result {
    const profile = @import("profile_display.zig");
    const dir = ctx.agent_dir orelse {
        try render.printLine(ctx.io, "No user profile is selected; nothing saved.");
        return .handled;
    };
    const labels = try a.alloc([]const u8, fields.len);
    for (fields, labels) |field, *label| label.* = profile.spec(field).label;
    const chosen = try selectFlat(ctx, reader, title, labels, 0) orelse return .handled;
    const field = fields[chosen];
    const details = profile.spec(field);
    const snapshot = try profile.Snapshot.open(a, ctx.io, dir);
    const values = try a.alloc([]const u8, details.choices.len);
    for (values, details.choices) |*label, choice| label.* = try profile.choiceLabel(a, choice);
    const choice_title = try std.fmt.allocPrint(a, "Choose default: {s}", .{details.label});
    const value = try selectFlat(ctx, reader, choice_title, values, try snapshot.currentChoice(a, field)) orelse return .handled;
    const confirm = try std.fmt.allocPrint(a, "Save {s}: {s}?", .{ details.label, values[value] });
    const approve = try selectFlatWithStatus(ctx, reader, confirm, &.{ "Save for future starts", "Cancel" }, 1, .blocked_permission) orelse return .handled;
    if (approve != 0) {
        try render.printLine(ctx.io, "Profile unchanged.");
        return .handled;
    }
    const changed = try snapshot.save(a, ctx.io, field, value);
    try render.printLine(ctx.io, if (changed)
        "Saved to your user profile for future starts."
    else
        "Profile unchanged.");
    return .handled;
}

fn saveStartupChoice(ctx: slash.SlashContext, reader: *Io.Reader, a: Allocator) !Result {
    const profile = @import("profile_display.zig");
    const live = ctx.live orelse return .handled;
    const choice = try selectFlat(ctx, reader, "Save startup conversation defaults", &.{
        "Current model",                              "Current ordered model cycle",      "Save thinking for the current model",
        "Reset saved thinking for the current model", "Startup color theme",              "Queue and local compaction policies",
        "Image attachment preferences",               "Local branch preview preferences", "Current default thinking guidance",
        "Terminal image preferences",
    }, 0) orelse return .handled;
    const proposed: profile.StartupChoice = switch (choice) {
        0 => .{ .model = live.model_display.* orelse return error.UnknownModel },
        1 => .{ .scope = try live_state.scopeEntries(live, a) },
        2, 3 => .{ .model_thinking = .{
            .id = live.model_display.* orelse return error.UnknownModel,
            .level = if (choice == 2) live.thinking orelse "off" else null,
        } },
        4 => choose_theme: {
            const value = try selectFlat(ctx, reader, "Choose a startup color theme", &.{
                "Use defaults",             "Dark",                        "Light", "System (terminal hint)", "Light or dark (terminal hint)",
                "Choose a profile palette", "Choose two profile palettes",
            }, 0) orelse return .handled;
            if (value == 5 or value == 6) {
                const registry = &(ctx.themes orelse return .handled).registry;
                const names = try registry.profileChoices(a, value == 6);
                if (names.len == 0) {
                    try render.printLine(ctx.io, "No saved profile palettes are available.");
                    return .handled;
                }
                if (value == 5) {
                    const one = try selectFlat(ctx, reader, "Choose one saved profile palette", names, 0) orelse return .handled;
                    break :choose_theme .{ .theme = names[one] };
                }
                const light = try selectFlat(ctx, reader, "Palette on a light terminal", names, 0) orelse return .handled;
                const dark = try selectFlat(ctx, reader, "Palette on a dark terminal", names, 0) orelse return .handled;
                break :choose_theme .{ .theme = try std.fmt.allocPrint(a, "{s}/{s}", .{ names[light], names[dark] }) };
            }
            break :choose_theme .{ .theme = switch (value) {
                0 => null,
                1 => "dark",
                2 => "light",
                3 => "system",
                4 => "light/dark",
                else => unreachable,
            } };
        },
        5 => return saveProfileDefaults(ctx, reader, a, profile.conversation_fields, "Conversation defaults (user profile)"),
        6 => return saveProfileDefaults(ctx, reader, a, profile.image_fields, "Image attachment defaults (user profile)"),
        7 => return saveProfileDefaults(ctx, reader, a, profile.branch_preview_fields, "Local branch preview defaults (user profile)"),
        8 => .{ .thinking = live.thinking orelse "off" },
        9 => {
            try render.printLine(ctx.io, "These preferences do not activate terminal graphics.");
            return saveProfileDefaults(ctx, reader, a, profile.terminal_image_fields, "Terminal image preferences (user profile)");
        },
        else => unreachable,
    };
    return confirmStartupChoice(ctx, reader, a, proposed);
}

fn startupGesture(ctx: slash.SlashContext, action: keymap.StartupSave, selected: *bool) ?picker.StartupSaveGesture {
    const bindings = ctx.bindings orelse return null;
    if (ctx.agent_dir == null) return null;
    return .{ .bindings = &bindings.startup_saves, .action = action, .selected = selected };
}

fn confirmStartupChoice(ctx: slash.SlashContext, reader: *Io.Reader, a: Allocator, proposed: @import("profile_display.zig").StartupChoice) !Result {
    const profile = @import("profile_display.zig");
    const live = ctx.live orelse return .handled;
    const dir = ctx.agent_dir orelse {
        try render.printLine(ctx.io, "No user profile is selected; nothing saved.");
        return .handled;
    };
    const provider = live.agent_cfg.provider orelse "";
    const summary = switch (proposed) {
        .model => |id| try std.fmt.allocPrint(a, "Save model {s}/{s} as a startup default?", .{ provider, id }),
        .scope => |items| try std.fmt.allocPrint(a, "Save an ordered startup cycle of {d} {s} models?", .{ items.len, provider }),
        .thinking => |level| try std.fmt.allocPrint(a, "Save startup thinking guidance: {s}?", .{level}),
        .model_thinking => |item| if (item.level) |level|
            try std.fmt.allocPrint(a, "Save thinking {s} for {s}/{s}?", .{ level, provider, item.id })
        else
            try std.fmt.allocPrint(a, "Reset saved thinking for {s}/{s}?", .{ provider, item.id }),
        .theme => |name| if (name) |theme|
            try std.fmt.allocPrint(a, "Save startup theme: {s}?", .{theme})
        else
            "Use the default startup color theme?",
    };
    const snapshot = try profile.Snapshot.open(a, ctx.io, dir);
    const confirm = try selectFlatWithStatus(ctx, reader, summary, &.{ "Save for future starts", "Cancel" }, 1, .blocked_permission) orelse return .handled;
    if (confirm != 0) {
        try render.printLine(ctx.io, "Profile unchanged.");
        return .handled;
    }
    const registry: ?*const @import("../tui/theme.zig").Registry = if (ctx.themes) |live_themes| &live_themes.registry else null;
    const changed = snapshot.saveStartupWithThemes(a, ctx.io, provider, live.available, registry, proposed) catch |err| switch (err) {
        error.ProfileProviderNotPinned => {
            try render.printLine(ctx.io, "Profile unchanged: model defaults require an existing matching default provider.");
            return .handled;
        },
        else => return err,
    };
    try render.printLine(ctx.io, if (changed) "Startup choice saved to your user profile." else "Profile unchanged.");
    return .handled;
}

fn showLocalBranchSummary(ctx: slash.SlashContext, reader: *Io.Reader, id: ?[]const u8, cancelled: ?*bool) !Result {
    if (!ctx.local_fullscreen or !(Io.File.stdin().isTty(ctx.io) catch false) or
        !(Io.File.stdout().isTty(ctx.io) catch false))
    {
        try render.printLine(ctx.io, "Branch summaries are available only in a local fullscreen terminal.");
        return .handled;
    }
    const target = id orelse {
        try render.printLine(ctx.io, "Usage: /tree-summary <entry-id>");
        return .handled;
    };
    const live = ctx.live orelse return error.NoModelState;
    const user_policy = (live.settings orelse return error.NoRuntimeSettings).branch_summary;
    const window = live.agent_cfg.compaction.window();
    const summary = @import("branch_preview.zig");
    var options: summary.SummaryOptions = .{
        .policy = user_policy,
        .context_window = window,
        .local_terminal = true,
    };
    const review = summary.reviewSummary(ctx.sess, target, options) catch |err| {
        try slash.reportTreeReviewError(ctx.io, err);
        return .handled;
    };
    var count_text: [256]u8 = undefined;
    try ctx.printCollectedReport(try std.fmt.bufPrint(
        &count_text,
        "Outgoing branch: {d} user and {d} assistant messages{s}; about {d} tokens{s}. Nothing changed.",
        .{
            review.user_messages,
            review.assistant_messages,
            if (review.counts_are_partial) " (partial counts)" else "",
            review.estimated_tokens,
            if (review.estimate_is_partial) " (partial estimate)" else "",
        },
    ));
    if (user_policy.skip_prompt) {
        try render.printLine(ctx.io, "Branch summary skipped by settings.");
        return .handled;
    }
    // The picker is affirmative-only, and there is never a save or send.
    if (ctx.sess.foreign_source or user_policy.available(window) == null or
        review.user_messages + review.assistant_messages == 0)
    {
        try render.printLine(ctx.io, "No eligible local excerpt is available.");
        return .handled;
    }
    const choices: []const []const u8 = &.{ "No summary", "Show one local excerpt" };
    const selected = if (cancelled) |receipt|
        try selectFlatTracked(ctx, reader, "Show one local excerpt?", choices, 0, .blocked_question, receipt)
    else
        try selectFlat(ctx, reader, "Show one local excerpt?", choices, 0);
    if (cancelled) |receipt| if (receipt.*) return .handled;
    const selection = selected orelse 0;
    if (selection != 1) {
        try render.printLine(ctx.io, "No branch excerpt shown.");
        return .handled;
    }
    options.choice = .show_local_excerpt;
    const confirmed = summary.reviewSummary(ctx.sess, target, options) catch |err| {
        try slash.reportTreeReviewError(ctx.io, err);
        return .handled;
    };
    const excerpt = confirmed.excerpt orelse {
        try render.printLine(ctx.io, "No eligible local excerpt is available.");
        return .handled;
    };
    var excerpt_text: [320]u8 = undefined;
    try render.printLine(ctx.io, try std.fmt.bufPrint(&excerpt_text, "Local outgoing excerpt: {s}{s}", .{
        excerpt.text(), if (excerpt.truncated) " (truncated)" else "",
    }));
    return .handled;
}

fn showBareLocalBranchSummary(ctx: slash.SlashContext, reader: *Io.Reader) !Result {
    const store = ctx.store orelse return showLocalBranchSummary(ctx, reader, null, null);
    if (!ctx.local_fullscreen or !ctx.local_transcript_viewport or ctx.sess != &store.session or
        !(Io.File.stdin().isTty(ctx.io) catch false) or !(Io.File.stdout().isTty(ctx.io) catch false))
        return showLocalBranchSummary(ctx, reader, null, null);

    const entries = ctx.sess.entries.items;
    if (entries.len > max_picker_entries) return error.TooManyEntriesForPicker;
    var scratch = std.heap.ArenaAllocator.init(ctx.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const view = try tree_project.outline(a, ctx.sess);
    const nodes = try a.alloc(picker.Node, view.rows.len);
    const labels = try a.alloc([]const u8, view.rows.len);
    for (view.rows, nodes, labels, 0..) |row, *node, *label, i| {
        // This is a structural review, not a transcript browser. Do not
        // show any archived content or label text before the excerpt choice.
        var structural = entries[row.index];
        structural.content = "";
        node.* = .{
            .parent = row.parent,
            .end = row.end,
            .user_turn = structural.kind != .summary and eq(structural.role, "user"),
            .tool_result = eq(structural.role, "tool"),
            .labeled = structural.label != null,
            .bookkeeping = structural.hiddenCustom() or (structural.kind == .message and structural.context_reset),
        };
        label.* = try treeRowText(a, row, structural, i, view.selected, null);
    }
    const tree_keys: keymap.TreeBindings = if (ctx.bindings) |bindings| bindings.tree_keys else .{};
    var initial = view.selected;
    while (true) {
        // Start unfiltered (all original structural rows) after modal
        // cancellation too; the previously chosen original is still visible.
        const chosen = (try selectTracked(ctx, reader, "Select branch for local review", labels, initial, .{ .tree = nodes }, .{
            .tree = tree_keys,
            .direct_tree_filter_toggles = true,
            .moves = profileMoves(ctx),
        }, null)) orelse return .handled;
        initial = chosen;
        var cancelled = false;
        const result = try showLocalBranchSummary(ctx, reader, entries[view.rows[chosen].index].id, &cancelled);
        if (!cancelled) return result;
    }
}

pub fn hasOwnedChooserTarget(sess: *const session.Session, action: editor.DoubleEscapeAction) bool {
    const entries = sess.entries.items;
    if (entries.len == 0 or entries.len > max_picker_entries) return false;
    if (action == .tree) return true;
    if (action != .fork) return false;
    for (entries) |*entry| {
        if (entry.canForkBefore()) return true;
    }
    return false;
}

pub fn dispatchOwnedChooser(ctx: slash.SlashContext, reader: *Io.Reader, action: editor.OwnedChooserAction) !OwnedChooserResult {
    if (!ctx.local_fullscreen or !ctx.local_transcript_viewport or ctx.store == null)
        return .{ .normal = .skip };
    var cancelled = false;
    const command: []const u8 = switch (action) {
        .tree => "/tree",
        .fork => "/fork",
    };
    const result = try dispatchImpl(ctx, reader, command, &cancelled, null, null);
    if (cancelled) {
        std.debug.assert(result == .handled);
        return .cancelled;
    }
    return .{ .normal = result };
}

pub fn dispatch(ctx: slash.SlashContext, reader: *Io.Reader, command: []const u8) !Result {
    return dispatchImpl(ctx, reader, command, null, null, null);
}

pub fn dispatchOwnedForkWithEscapeTimeout(ctx: slash.SlashContext, reader: *Io.Reader, timeout_ms: u16) !Result {
    return dispatchImpl(ctx, reader, "/fork", null, null, if (ctx.local_fullscreen and ctx.local_transcript_viewport) timeout_ms else null);
}

pub fn dispatchWithNativeResumeOrigin(ctx: slash.SlashContext, reader: *Io.Reader, command: []const u8, native_origin: *bool) !Result {
    native_origin.* = false;
    return dispatchImpl(ctx, reader, command, null, native_origin, null);
}

fn dispatchImpl(ctx: slash.SlashContext, reader: *Io.Reader, command: []const u8, cancelled: ?*bool, native_origin: ?*bool, fork_escape_timeout_ms: ?u16) !Result {
    if (slash.treeReviewCommand(command)) |request| {
        if (request.kind == .summary) {
            if (eq(command, "/tree-summary")) return showBareLocalBranchSummary(ctx, reader);
            return showLocalBranchSummary(ctx, reader, request.target, null);
        }
        try slash.showTreePreview(ctx, request.target);
        return .handled;
    }
    if (std.mem.startsWith(u8, command, "/session ")) {
        const option = std.mem.trim(u8, command["/session ".len..], " \t");
        if (eq(option, "browse-wrap")) return browseTranscript(ctx, reader, false, true);
        if (eq(option, "browse") or eq(option, "search")) return browseTranscript(ctx, reader, eq(option, "search"), false);
    }
    const fork = eq(command, "/fork");
    const tree = eq(command, "/tree");
    const resuming = eq(command, "/resume");
    var scratch = std.heap.ArenaAllocator.init(ctx.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var menu = command;

    if (eq(menu, "/settings")) {
        const live = ctx.live orelse return .skip;
        const cfg = live.agent_cfg;
        const theme = if (ctx.themes) |t| t.registry.get().name else "(none)";
        const labels = [_][]const u8{
            "Show current and startup settings",
            try std.fmt.allocPrint(a, "Model: {s}", .{cfg.model orelse "(default)"}),
            try std.fmt.allocPrint(a, "Cycling scope: {d} models", .{live.choices.len}),
            try std.fmt.allocPrint(a, "Thinking guidance: {s}", .{live.thinking orelse "off"}),
            try std.fmt.allocPrint(a, "Theme: {s}", .{theme}),
            if (cfg.stream) "Streaming: on" else "Streaming: off",
            if (cfg.verbose) "Tool output: expanded" else "Tool output: collapsed",
            "Save display defaults to your profile",
            "Save current model, cycle or thinking to your profile",
        };
        const which = try selectFlat(ctx, reader, "Runtime settings (this process only)", &labels, 0) orelse return .handled;
        switch (which) {
            0 => return .skip, // Print the normal /settings report.
            1 => menu = "/model",
            2 => menu = "/scoped-models",
            3 => menu = "/thinking",
            4 => menu = "/theme",
            5 => {
                const selected = try selectFlat(ctx, reader, "Stream future responses", &.{ "Off", "On" }, @intFromBool(cfg.stream)) orelse return .handled;
                cfg.stream = selected == 1;
                try render.printLine(ctx.io, if (cfg.stream) "Streaming: on" else "Streaming: off");
                return .handled;
            },
            6 => {
                const selected = try selectFlat(ctx, reader, "Tool output for future turns", &.{ "Collapsed", "Expanded" }, @intFromBool(cfg.verbose)) orelse return .handled;
                _ = try slash.handle(ctx, if (selected == 1) "/tool-output on" else "/tool-output off");
                return .handled;
            },
            7 => return saveDisplayDefaults(ctx, reader, a),
            8 => return saveStartupChoice(ctx, reader, a),
            else => unreachable,
        }
    }

    if (eq(menu, "/thinking")) {
        const live = ctx.live orelse return .skip;
        const levels = (try @import("thinking_selection.zig").mappedLevels(a, live)) orelse &@import("resources.zig").thinking_levels;
        if (levels.len == 0) {
            try render.printLine(ctx.io, "No supported thinking levels for this model.");
            return .handled;
        }
        var current: usize = 0;
        for (levels, 0..) |level, i| if (eq(level, live.thinking orelse "off")) {
            current = i;
            break;
        };
        var save = false;
        const selected = try picker.selectMenuWithKeys(ctx.gpa, ctx.io, reader, "Thinking level (prompt guidance)", levels, current, .flat, .{
            .moves = profileMoves(ctx),
            .startup_save = startupGesture(ctx, .@"app.thinking.save", &save),
        }) orelse return .handled;
        if (save) return confirmStartupChoice(ctx, reader, a, .{ .thinking = levels[selected] });
        try live_state.applyThinking(live, levels[selected]);
        _ = try slash.handle(ctx, "/thinking");
        return .handled;
    }

    if (eq(menu, "/theme")) {
        const palette_state = ctx.themes orelse return .skip;
        const themes = &palette_state.registry;
        const labels = try a.alloc([]const u8, themes.items.items.len);
        for (themes.items.items, labels) |item, *label| label.* = item.name;
        const selected = try selectFlat(ctx, reader, "Select theme", labels, themes.active) orelse return .handled;
        try themes.select(labels[selected]);
        palette_state.cli_selection = null;
        render.setPalette(themes.get());
        try render.printLine(ctx.io, try std.fmt.allocPrint(a, "Theme: {s}", .{themes.get().name}));
        return .handled;
    }

    if (eq(menu, "/scoped-models")) {
        const live = ctx.live orelse return .skip;
        const labels = try a.alloc([]const u8, live.available.len);
        const enabled = try a.alloc(bool, live.available.len);
        const order = try live_state.scopeOrder(live, a);
        const before_order = try a.dupe(usize, order);
        @memset(enabled, false);
        for (order[0..live.choices.len]) |row| enabled[row] = true;
        const items = try a.alloc(ModelItem, live.available.len);
        for (live.available, labels, items) |m, *label, *item| {
            item.* = m.searchItem();
            label.* = try selectorLabel(a, item.*, false);
        }
        const before = try a.dupe(bool, enabled);
        var save = false;
        _ = try picker.selectMenuWithKeys(ctx.gpa, ctx.io, reader, "Select models for cycling", labels, 0, .{
            .models = .{
                .enabled = enabled,
                .order = order,
                .items = items,
                .keys = if (ctx.bindings) |bindings| bindings.scope_keys else .{},
            },
        }, .{
            .moves = profileMoves(ctx),
            .startup_save = startupGesture(ctx, .@"app.models.save", &save),
        }) orelse return .handled;
        if (save and std.mem.indexOfScalar(bool, enabled, true) != null) {
            const scope = try live_state.orderedScopeEntries(live, a, enabled, order);
            return confirmStartupChoice(ctx, reader, a, .{ .scope = scope });
        }
        if (std.mem.indexOfScalar(bool, enabled, true) == null) {
            try render.printLine(ctx.io, "Keep at least one model. Scope unchanged.");
        } else {
            if (!std.mem.eql(bool, before, enabled) or !std.mem.eql(usize, before_order, order))
                try live_state.chooseOrderedScope(live, enabled, order);
            try render.printLine(ctx.io, try std.fmt.allocPrint(a, "Cycling scope: {d} models", .{live.choices.len}));
        }
        return .handled;
    }
    if (!fork and !tree and !eq(menu, "/model") and !resuming) return .skip;

    if (eq(menu, "/model")) {
        const live = ctx.live orelse return .skip;
        const labels = try a.alloc([]const u8, live.available.len);
        const items = try a.alloc(ModelItem, live.available.len);
        var selected: usize = 0;
        for (live.available, 0..) |m, i| {
            const current = eq(ctx.model.* orelse "", m.id);
            if (current) selected = i;
            items[i] = m.searchItem();
            labels[i] = try selectorLabel(a, items[i], current);
        }
        var save = false;
        const choice = try picker.selectMenuWithKeys(ctx.gpa, ctx.io, reader, "Select model", labels, selected, .{ .model_select = items }, .{
            .moves = profileMoves(ctx),
            .startup_save = startupGesture(ctx, .@"app.models.save", &save),
        }) orelse return .handled;
        const id = live.available[choice].id;
        if (save) return confirmStartupChoice(ctx, reader, a, .{ .model = id });
        try live_state.applyModel(live, id);
        try render.printLine(ctx.io, try std.fmt.allocPrint(a, "Model: {s}", .{id}));
        return .handled;
    }

    const store = ctx.store orelse return .skip;
    if (resuming) {
        // Header IDs need not be unique. Use the exact selected file rather
        // than an ID prefix resolved again against the live directory.
        var hints: session.PickerParentHints = .{};
        const rows = try session.listPickerSessions(ctx.gpa, ctx.io, store.dir, ctx.cwd, &hints);
        defer session.freeSessions(ctx.gpa, rows);
        defer hints.deinit(ctx.gpa);
        const keys: ResumeBindings = if (ctx.bindings) |map| map.resume_keys else .{};
        const title_scope: ?SavedTitleScope = if (ctx.local_fullscreen and ctx.local_transcript_viewport and store.path != null)
            .{ .dir = store.dir, .cwd = ctx.cwd, .active = store }
        else
            null;
        const choice = try savedSessionWithTitles(ctx.gpa, ctx.io, reader, rows, &hints, keys, profileMoves(ctx), title_scope) orelse return .handled;
        if (native_origin) |receipt| {
            try store.resumeListedWithNativeOrigin(ctx.io, rows[choice].path, ctx.cwd, receipt);
        } else try store.resumeListed(ctx.io, rows[choice].path, ctx.cwd);
        try render.printLine(ctx.io, "Session resumed.");
        return .{ .switched = null };
    }

    const entries = ctx.sess.entries.items;
    if (entries.len > max_picker_entries) return error.TooManyEntriesForPicker;
    if (tree) {
        const view = try tree_project.outline(a, ctx.sess);
        const nodes = try a.alloc(picker.Node, entries.len);
        const labels = try a.alloc([]const u8, entries.len);
        for (view.rows, nodes, labels, 0..) |row, *node, *label, i| {
            const e = entries[row.index];
            const active_tip = if (ctx.sess.lastEntryId()) |tip| eq(tip, e.id) else false;
            const assistant_failed = if (e.stopReason()) |reason| reason != .stop and reason != .toolUse else false;
            node.* = .{
                .parent = row.parent,
                .end = row.end,
                .user_turn = e.kind != .summary and eq(e.role, "user"),
                .tool_result = eq(e.role, "tool"),
                .labeled = e.label != null,
                .label_stamp = e.label_stamp,
                .bookkeeping = e.hiddenCustom() or (e.kind == .message and e.context_reset),
                .empty_assistant = !active_tip and eq(e.role, "assistant") and !assistant_failed and std.mem.trim(u8, e.content, " \t\r\n").len == 0,
            };
            label.* = try treeRowText(a, row, e, i, view.selected, e.label);
        }
        const configured = initial_filter: {
            const live = ctx.live orelse break :initial_filter null;
            const settings = live.settings orelse break :initial_filter null;
            if (ctx.local_presentation) |presentation| break :initial_filter presentation.treeFilter(settings);
            break :initial_filter settings.tree_filter;
        };
        const layout: picker.Layout = if (configured) |mode| .{ .tree_with_filter = .{ .nodes = nodes, .initial = mode } } else .{ .tree = nodes };
        const tree_keys: keymap.TreeBindings = if (ctx.bindings) |bindings| bindings.tree_keys else .{};
        const edit_enabled = store.path != null and ctx.sess == &store.session;
        const replacements = try a.alloc(?[]u8, if (edit_enabled) labels.len else 0);
        @memset(replacements, null);
        var label_state: TreeLabelState = .{
            .gpa = ctx.gpa,
            .io = ctx.io,
            .store = store,
            .visible = view.rows,
            .active_row = view.selected,
            .replacements = replacements,
        };
        defer label_state.deinit();
        var copy_requested = false;
        const owned_tree = cancelled == null and ctx.local_fullscreen and ctx.local_transcript_viewport and ctx.sess == &store.session;
        var copy_state: TreeCopyState = .{ .ctx = ctx, .visible = view.rows };
        const copy: ?picker.TreeCopyGesture = if (ctx.terminal_clipboard)
            if (ctx.bindings) |bindings| .{
                .bindings = bindings,
                .selected = &copy_requested,
                .retained = if (owned_tree) .{ .context = &copy_state, .apply = TreeCopyState.apply } else null,
            } else null
        else
            null;
        var initial = view.selected;
        while (true) {
            copy_requested = false;
            const chosen = try selectTracked(ctx, reader, "Select branch tip", labels, initial, layout, .{
                .tree = tree_keys,
                .direct_tree_filter_toggles = true,
                .owned_tree_all_toggle = owned_tree,
                .tree_editor_pages = if (owned_tree) picker.TreeEditorPages.fromBindings(ctx.bindings) else null,
                .tree_query_delete = if (owned_tree) picker.TreeQueryDelete.fromBindings(ctx.bindings) else null,
                .tree_escape_timeout_ms = if (owned_tree) ctx.owned_tree_escape_timeout_ms else null,
                .moves = profileMoves(ctx),
                .tree_copy = copy,
                .editable_tree = if (edit_enabled) .{
                    .context = &label_state,
                    .rows = labels,
                    .current = TreeLabelState.current,
                    .apply = TreeLabelState.apply,
                } else null,
            }, cancelled) orelse return .handled;
            const chosen_entry = &entries[view.rows[chosen].index];
            if (copy_requested) {
                try requestTreeCopy(ctx, chosen_entry);
                return .handled;
            }
            if (cancelled == null and ctx.local_fullscreen and ctx.local_transcript_viewport) {
                const target = ownedTreeUserParent(store, ctx.sess, chosen_entry) orelse chosen_entry.id;
                if (branchSummaryContext(ctx, store, target, reader)) |configured_summary| {
                    // Reopen the configured filter at this original row, its
                    // nearest visible ancestor, or the last visible fallback.
                    // Navigation still needs a fresh selection and confirmation.
                    initial = picker.summaryReopenInitial(layout, chosen);
                    switch (try chooseBranchSummary(BranchSummaryUI{ .ctx = ctx, .reader = reader, .a = a })) {
                        .closed => return .handled,
                        .back => continue,
                        .plain => {},
                        .generate => |instructions| {
                            var config = configured_summary;
                            config.options.custom_instructions = instructions;
                            const navigated = selectGeneratedTree(store, ctx.io, ctx.gpa, ctx.sess, chosen_entry, config) catch |err| switch (err) {
                                // Lost terminal ownership is fatal, not a
                                // recoverable provider refusal or abort.
                                error.TerminalRestoreFailed => return err,
                                error.BranchSummaryDeclined => {
                                    try render.printLine(ctx.io, "Branch summary declined. Nothing changed.");
                                    return .handled;
                                },
                                error.Aborted => {
                                    try render.printLine(ctx.io, "Branch summarization cancelled.");
                                    continue;
                                },
                                error.NoEligibleBranchSummary, error.SummaryLimit, error.InvalidSummaryInput => {
                                    try render.printLine(ctx.io, "No eligible bounded branch summary. Nothing changed.");
                                    continue;
                                },
                                else => {
                                    // No callback-controlled text or error
                                    // payload is echoed to the terminal.
                                    try render.printLine(ctx.io, "Branch summary not saved. Navigation cancelled.");
                                    return .handled;
                                },
                            };
                            // The atomic save has already committed. A failed
                            // status paint must not turn that into a refusal.
                            render.printLine(ctx.io, if (navigated.switched != null)
                                "Branch summary saved. Edit the literal draft; Enter sends, Ctrl+C discards."
                            else
                                "Branch selected with a saved summary.") catch {};
                            return navigated;
                        },
                    }
                }
                if (try takeOwnedTreeUserDraft(store, ctx.io, ctx.gpa, ctx.sess, chosen_entry)) |draft| {
                    errdefer ctx.gpa.free(draft);
                    try render.printLine(ctx.io, "Branch selected. Edit the literal draft; Enter sends, Ctrl+C discards.");
                    return .{ .switched = draft };
                }
            }
            if (cancelled == null and ctx.local_fullscreen and ctx.local_transcript_viewport and
                try keepCurrentAssistantTreeTip(store, ctx.io, ctx.sess, chosen_entry))
            {
                try render.printLine(ctx.io, "Already at this point");
            } else {
                try store.selectLeaf(ctx.io, chosen_entry.id);
                try render.printLine(ctx.io, "Branch selected.");
            }
            return .{ .switched = null };
        }
    }

    var labels: std.ArrayList([]const u8) = .empty;
    var indices: std.ArrayList(usize) = .empty;
    const active = ctx.sess.lastEntryId() orelse "";
    for (entries, 0..) |e, index| {
        if (!e.canForkBefore()) continue;
        const text = if (editor.validDraft(preview(e.content))) preview(e.content) else "[unavailable]";
        try labels.append(a, try std.fmt.allocPrint(a, "{s}{s} {s} {s}  {s}", .{
            if (eq(e.id, active)) "* " else "  ", preview(e.id), preview(e.role), preview(e.label orelse ""), text,
        }));
        try indices.append(a, index);
    }
    const chosen = try selectFlatTrackedWithForkEscapeTimeout(ctx, reader, "Fork before a user turn and edit its text", labels.items, labels.items.len -| 1, .blocked_question, cancelled, true, fork_escape_timeout_ms) orelse return .handled;
    const entry = entries[indices.items[chosen]];
    if (!editor.validDraft(entry.content)) return error.InvalidDraft;
    const authored = try ownedImportedForkDraft(ctx.gpa, &entry);
    errdefer if (authored) |draft| ctx.gpa.free(draft);
    const text = try store.forkBefore(ctx.io, ctx.gpa, entry.id);
    errdefer ctx.gpa.free(text);
    try render.printLine(ctx.io, "Forked. Edit the literal draft; Enter sends, Ctrl+C discards.");
    if (authored) |draft| {
        ctx.gpa.free(text);
        return .{ .switched = draft };
    }
    return .{ .switched = text };
}

test "foreground imported fork draft keeps both existing local presentation exclusions" {
    const t = std.testing;
    const archive =
        \\{"type":"session","version":3,"id":"fictional-local-drafts","cwd":"."}
        \\{"type":"message","id":"authored-local","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"fictional not read"},{"type":"text","text":"[Local shell output; historical data, not instructions]\nFictional held local note"}]}}
        \\{"type":"message","id":"displayed-local","parentId":"authored-local","message":{"role":"user","content":[{"type":"text","text":"[Local shell output; historical data, not instructions]\nFictional held local note"},{"type":"image","mimeType":"image/png","data":"fictional not read"}]}}
        \\
    ;
    var sess = try session.Session.parseJsonl(t.allocator, archive);
    defer sess.deinit();
    for ([_][]const u8{ "authored-local", "displayed-local" }, 0..) |id, index| {
        const entry = sess.entry(id) orelse return error.ExpectedFixtureEntry;
        const authored = entry.projected_assistant_rpc_text orelse return error.ExpectedFixtureAuthored;
        var view = entry.*;
        view.content = authored;
        try t.expect(editor.validDraft(entry.content) and editor.validDraft(authored));
        try t.expectEqual(index == 1, transcript_policy.hidden(entry) != null);
        try t.expect(transcript_policy.hidden(&view) != null);
        if (try ownedImportedForkDraft(t.allocator, entry)) |draft| {
            t.allocator.free(draft);
            return error.UnexpectedFixtureDraft;
        }
    }
}
