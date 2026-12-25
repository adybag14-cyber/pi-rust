//! Small searchable VT selector. Selection returns the original index, not
//! a label interpreted as a slash command. Only used on a real fullscreen tty.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const session_threads = @import("session_threads.zig");
const session_literal = @import("../agent/session_literal.zig");
const tty = @import("terminal.zig");
const transcript_view = @import("transcript_viewport.zig");
const Keyboard = tty.Keyboard;
const render = @import("render.zig");
const model_search = @import("model_search.zig");
const editor = @import("editor.zig");
const label_field = @import("label_field.zig");
const keymap = @import("keys.zig");
const Key = keymap.Key;
const lower_words = @import("model_words.zig");
const command_space = @import("../agent/command_space.zig");

/// Preorder row numbers, with an exclusive end. Folding affects only this
/// menu instance, not the saved conversation or current session.
pub const Node = struct {
    parent: ?usize,
    end: usize,
    folded: bool = false,
    user_turn: bool = false,
    tool_result: bool = false,
    labeled: bool = false,
    label_stamp: ?[24]u8 = null,
    bookkeeping: bool = false,
    empty_assistant: bool = false,
};

pub const Filter = enum {
    all,
    default,
    no_tools,
    users,
    labeled,

    pub fn fromConfig(raw: []const u8) !Filter {
        const tags = .{ .{ "all", .all }, .{ "default", .default }, .{ "no-tools", .no_tools }, .{ "user-only", .users }, .{ "labeled-only", .labeled } };
        inline for (tags) |pair| if (std.mem.eql(u8, raw, pair[0])) return pair[1];
        return error.InvalidTreeFilterMode;
    }

    fn includes(self: Filter, node: Node, configured: bool) bool {
        if (configured and node.empty_assistant) return false;
        return switch (self) {
            .all => true,
            .default => !node.bookkeeping,
            .no_tools => !node.tool_result and (!configured or !node.bookkeeping),
            .users => node.user_turn,
            .labeled => node.labeled,
        };
    }

    fn next(self: Filter, configured: bool) Filter {
        return switch (self) {
            .all => if (configured) .default else .no_tools,
            .default => .no_tools,
            .no_tools => .users,
            .users => .labeled,
            .labeled => .all,
        };
    }

    fn previous(self: Filter, configured: bool) Filter {
        return switch (self) {
            .all => .labeled,
            .default => .all,
            .no_tools => if (configured) .default else .all,
            .users => .no_tools,
            .labeled => .users,
        };
    }
};

/// The caller supplies rows newest first. Sorting and filtering must only
/// ever change the index array, never the path-to-snapshot association.
pub const Saved = struct {
    named: bool,
    path: []const u8,
    parent_hint: ?[]const u8 = null,
    offset: usize = 0,

    fn earlier(rows: []const Saved, x: usize, y: usize) bool {
        const a = rows[x].offset;
        const b = rows[y].offset;
        return if (a == b) x < y else a < b;
    }
};

/// Upstream tree queries are lowercase whitespace-separated terms, all of
/// which must match. Search the existing row label, never extra payloads.
const TreeTerms = struct {
    const query_cap = 128;
    const label_cap = 2048; // Native outline clips each of four fields to 256.
    const Span = struct { from: usize, to: usize };
    text: [query_cap]u21 = undefined,
    ascii: [query_cap]u8 = undefined,
    spans: [query_cap / 2]Span = undefined,
    count: usize = 0,
    ascii_only: bool = true,

    fn init(query: []const u8) !TreeTerms {
        if (query.len > query_cap) return error.QueryTooLong;
        var out: TreeTerms = .{};
        const text = try lower_words.lower(&out.text, query);
        var i: usize = 0;
        while (i < text.len) {
            if (command_space.isSpace(text[i])) {
                i += 1;
                continue;
            }
            const from = i;
            while (i < text.len and !command_space.isSpace(text[i])) : (i += 1) {}
            if (out.count == out.spans.len) return error.TooManyQueryTerms;
            out.spans[out.count] = .{ .from = from, .to = i };
            out.count += 1;
            for (text[from..i], from..) |cp, j| {
                if (cp < 128) out.ascii[j] = @intCast(cp) else out.ascii_only = false;
            }
        }
        return out;
    }

    fn matches(self: *const TreeTerms, label: []const u8) bool {
        if (self.count == 0) return true;
        if (label.len > label_cap) return false;
        const ascii = for (label) |byte| {
            if (byte >= 128) break false;
        } else true;
        if (ascii) {
            if (!self.ascii_only) return false;
            for (self.spans[0..self.count]) |s| {
                if (std.ascii.indexOfIgnoreCase(label, self.ascii[s.from..s.to]) == null) return false;
            }
            return true;
        }
        var buf: [label_cap]u21 = undefined;
        const text = lower_words.lower(&buf, label) catch return false;
        for (self.spans[0..self.count]) |s| {
            if (std.mem.indexOf(u21, text, self.text[s.from..s.to]) == null) return false;
        }
        return true;
    }
};

test "tree case-folding matches all terms only in the visible label" {
    const t = std.testing;
    const q = try TreeTerms.init("CAfÉ\u{a0}ΛΉΨΗ");
    try t.expect(q.matches("team: Λήψη artifact, café"));
    try t.expect(!q.matches("team: lambda café"));
    try t.expect(!q.matches("team: Λήψη cafe"));
    try t.expect((try TreeTerms.init("ΟΔΟΣ")).matches("όχι, οδος"));
    try t.expect((try TreeTerms.init("i")).matches("İ"));
    try t.expect((try TreeTerms.init("\u{3000}\t")).matches("visible"));
    try t.expect((try TreeTerms.init("Old Work")).matches("Work, an OLD branch"));
    try t.expect(!(try TreeTerms.init("irrelevant")).matches("visible"));
}

const hidden_branch_index = std.math.maxInt(usize);
// The native /tree caller already bounds its admitted preorder at this size.
const projected_fold_cap = 20_000;

const VisibleBranch = struct {
    nearest: usize,
    parent: usize,
    first: usize = hidden_branch_index,
    children: usize = 0,
    position: usize,
};

/// A presentation preference for the bounded fullscreen transcript view.
pub const Scrollbar = enum { auto, always, hidden };

const ScrollThumb = struct {
    first: usize,
    last: usize,

    fn forPage(count: usize, page: usize, offset: usize) ScrollThumb {
        if (page == 0 or count == 0) return .{ .first = 0, .last = 0 };
        if (count <= page) return .{ .first = 0, .last = page };
        const span = @min(page, 1 + ((page * page - 1) / count));
        const available = count - page;
        const top = (@min(offset, available) * (page - span) + available / 2) / available;
        return .{ .first = top, .last = top + span };
    }
};

const Menu = struct {
    labels: []const []const u8,
    matches: []usize,
    tree: ?[]Node = null,
    branch_view: []VisibleBranch = &.{},
    // Modal-only flags keyed by original rows, not by match positions.
    projected_folds: []bool = &.{},
    saved: ?[]Saved = null,
    resume_keys: keymap.ResumeBindings = .{},
    editable_saved: ?SavedTitleEditor = null,
    tree_keys: keymap.TreeBindings = .{},
    editable_tree: ?TreeLabelEditor = null,
    model_scope_keys: keymap.ModelScopeBindings = .{},
    startup_save: ?StartupSaveGesture = null,
    owned_tree_all_toggle: bool = false,
    tree_editor_pages: ?TreeEditorPages = null,
    tree_query_delete: ?TreeQueryDelete = null,
    owned_cancelled: ?*bool = null,
    fork_newest_matching: bool = false,
    fork_escape_timeout_ms: ?u16 = null,
    tree_escape_timeout_ms: ?u16 = null,
    summary_question_escape_timeout_ms: ?u16 = null,
    tree_copy: ?TreeCopyGesture = null,
    picker_moves: keymap.PickerMoveBindings = .{},
    transcript_moves: ?keymap.TranscriptBindings = null,
    transcript_prompts: []const bool = &.{},
    transcript_paint_ends: ?[]const u16 = null,
    transcript_originals: ?[]const []const u8 = null,
    owned_wrapped_idle: bool = false,
    transcript_scroll: transcript_view.Scroll = .{},
    transcript_scrollbar: Scrollbar = .hidden,
    transcript_search: bool = false,
    transcript_wheel: ?@import("wheel.zig").Preference = null,
    transcript_wheel_accelerate: bool = true,
    wheel_state: @import("wheel.zig").Scroller = .{},
    terminal_rows: ?usize = null,
    can_thread: bool = false,
    initial_threaded: bool = false,
    threaded: bool = false,
    threads: ?[]session_threads.Row = null,
    threads_named: bool = false,
    named_only: bool = false,
    show_paths: bool = false,
    by_match: bool = false,
    mode: Filter = .all,
    initial_mode: Filter = .all,
    configured_tree: bool = false,
    direct_tree_filter_toggles: bool = false,
    direct_tree_filter_active: bool = false,
    tree_query_original: ?usize = null,
    // Only the ordinary owned tree retains its last original through a
    // temporarily empty filter/query; legacy and parked menus keep old rules.
    owned_tree_original: ?usize = null,
    show_label_times: bool = false,
    checked: ?[]bool = null,
    order: ?[]usize = null,
    model_items: ?[]const model_search.Item = null,
    model_scratch: []model_search.Hit = &.{},
    page: usize = 3,
    count: usize = 0,
    pos: usize = 0,
    query: [128]u8 = undefined,
    len: usize = 0,

    fn canFold(self: Menu) bool {
        return self.mode == .all or self.mode == .default;
    }

    fn activeProjectedFolds(self: Menu) ?[]bool {
        if (!self.direct_tree_filter_toggles or self.tree == null or
            (self.len == 0 and self.canFold()) or self.projected_folds.len != self.labels.len) return null;
        return self.projected_folds;
    }

    fn resetProjectedFolds(self: *Menu) void {
        @memset(self.projected_folds, false);
    }

    fn threadView(self: Menu) ?[]const session_threads.Row {
        if (!self.threaded or self.len != 0 or self.named_only != self.threads_named) return null;
        return self.threads;
    }

    fn namedThreadProjection(a: Allocator, rows: []const Saved) ![]session_threads.Row {
        var count: usize = 0;
        for (rows) |row| count += @intFromBool(row.named);
        if (count == 0) return a.alloc(session_threads.Row, 0);

        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const temp = scratch.allocator();
        const headers = try temp.alloc(session_threads.Header, count);
        const originals = try temp.alloc(usize, count);
        // The forest still validates every key. Bounding the preliminary
        // ambiguity check to its existing path limit avoids extra wide scans.
        const path_byte_cap = 4096;
        var named_paths: std.StringHashMapUnmanaged(bool) = .empty;
        try named_paths.ensureTotalCapacity(temp, @intCast(count));
        var slot: usize = 0;
        for (rows, 0..) |row, i| {
            if (!row.named) continue;
            headers[slot] = .{ .path = row.path, .parent_hint = row.parent_hint };
            originals[slot] = i;
            slot += 1;
            if (row.path.len == 0 or row.path.len > path_byte_cap) continue;
            const match = named_paths.getOrPutAssumeCapacity(row.path);
            match.value_ptr.* = match.found_existing;
        }
        // An excluded duplicate must not make an ambiguous path eligible.
        for (rows) |row| {
            if (row.named or row.path.len == 0 or row.path.len > path_byte_cap) continue;
            if (named_paths.getPtr(row.path)) |duplicate| duplicate.* = true;
        }
        for (headers) |*header| {
            const hint = header.parent_hint orelse continue;
            if (hint.len > path_byte_cap or (named_paths.get(hint) orelse true)) header.parent_hint = null;
        }

        const projection = try session_threads.order(a, headers);
        for (projection) |*row| row.index = originals[row.index];
        return projection;
    }

    fn prepareThreadProjection(self: *Menu, a: Allocator, rows: []const Saved, named: bool) !void {
        if (!named and self.threads != null and !self.threads_named) return;
        if (rows.len > session_threads.max_items) return error.TooManyEntriesForPicker;
        // A fresh named snapshot sees exactly the current admitted flags,
        // including a successful rename back in the all-sessions view.
        const projection = if (named) try namedThreadProjection(a, rows) else all: {
            const headers = try a.alloc(session_threads.Header, rows.len);
            defer a.free(headers);
            for (headers, rows) |*header, row| header.* = .{ .path = row.path, .parent_hint = row.parent_hint };
            break :all try session_threads.order(a, headers);
        };
        if (self.threads) |previous| a.free(previous);
        self.threads = projection;
        self.threads_named = named;
    }

    fn toggleThreads(self: *Menu, a: Allocator) !void {
        if (!self.can_thread or self.len != 0) return;
        const rows = self.saved orelse return;
        if (!self.threaded) try self.prepareThreadProjection(a, rows, self.named_only);
        const choice = if (self.count > 0) self.matches[self.pos] else null;
        self.threaded = !self.threaded;
        self.filter();
        if (choice) |row| self.pos = std.mem.indexOfScalar(usize, self.matches[0..self.count], row) orelse 0;
    }

    fn usesSavedMatchStyle(self: Menu) bool {
        // An admitted thread view stays selected while a query flattens it.
        // Use the existing literal-match order without changing that view.
        return self.by_match or (self.len != 0 and self.threaded and
            self.can_thread and self.threads != null and self.threads_named == self.named_only);
    }

    fn filter(self: *Menu) void {
        if (self.owned_tree_all_toggle and self.tree != null and self.pos < self.count)
            self.owned_tree_original = self.matches[self.pos];
        self.tree_query_original = null;
        self.pos = 0;
        self.count = 0;
        if (self.model_items) |items| {
            // Return only original indices, never a label or query. An
            // over-budget query must not select an unfiltered first row.
            const style: model_search.Style = if (self.order != null) .scope else .selector;
            const hits = model_search.rankInto(self.model_scratch, items, self.order, self.query[0..self.len], style) catch return;
            for (hits, 0..) |hit, n| self.matches[n] = hit.index;
            self.count = hits.len;
            return;
        }
        var hidden_until: usize = 0;
        var projected_until: usize = 0;
        const projected = self.activeProjectedFolds();
        const tree_terms: ?TreeTerms = if (self.tree != null and self.len > 0)
            TreeTerms.init(self.query[0..self.len]) catch return
        else
            null;
        const saved_query: ?session_literal.Query = if (self.saved != null and self.len != 0)
            session_literal.Query.init(self.query[0..self.len]) catch return
        else
            null;
        const threads = self.threadView();
        const slots = if (threads) |projection| projection.len else self.labels.len;
        for (0..slots) |slot| {
            const i = if (threads) |rows| rows[slot].index else if (self.order) |order| order[slot] else slot;
            const label = self.labels[i];
            if (i < hidden_until) continue;
            // Search the entire transcript, including collapsed branches.
            if (self.tree) |nodes| {
                const strict_rows = self.configured_tree or self.direct_tree_filter_active;
                if (!self.mode.includes(nodes[i], strict_rows)) continue;
                if (self.len == 0 and self.canFold() and nodes[i].folded) hidden_until = nodes[i].end;
            }
            if (self.saved) |rows| if (self.named_only and !rows[i].named) continue;
            if (tree_terms) |*terms| {
                if (!terms.matches(label)) continue;
            } else if (saved_query) |*query| {
                self.saved.?[i].offset = (query.first(label) catch continue) orelse continue;
            } else if (self.len > 0 and std.ascii.indexOfIgnoreCase(label, self.query[0..self.len]) == null) continue;
            // Only an already admitted folded row may hide later originals
            // in its validated preorder interval. Do not change matching.
            if (projected) |folds| {
                if (i < projected_until) continue;
                if (folds[i]) projected_until = self.tree.?[i].end;
            }
            self.matches[self.count] = i;
            self.count += 1;
        }
        if (self.saved) |rows| {
            if (self.usesSavedMatchStyle() and self.len != 0) std.mem.sortUnstable(usize, self.matches[0..self.count], @as([]const Saved, rows), Saved.earlier);
        }
        if (self.fork_newest_matching) self.pos = self.count -| 1;
    }

    fn reorderFiltered(self: *Menu, order: []usize, checked: []const bool, up: bool) void {
        const items = self.model_items orelse return;
        if (items.len > model_search.max_items or self.labels.len != items.len or
            order.len != items.len or checked.len != items.len or self.matches.len < items.len or
            self.model_scratch.len < items.len or self.len > self.query.len or
            self.count < 2 or self.count > items.len or self.pos >= self.count)
            return;
        if ((up and self.pos == 0) or (!up and self.pos + 1 == self.count)) return;

        const adjacent = if (up) self.pos - 1 else self.pos + 1;
        const selected = self.model_scratch[self.pos];
        const peer = self.model_scratch[adjacent];
        if (selected.index != self.matches[self.pos] or peer.index != self.matches[adjacent] or
            selected.index == peer.index or selected.index >= checked.len or peer.index >= checked.len or
            !checked[selected.index] or !checked[peer.index])
            return;

        const from = selected.order;
        const to = peer.order;
        if (from >= order.len or to >= order.len or order[from] != selected.index or order[to] != peer.index)
            return;
        if ((up and to >= from) or (!up and to <= from)) return;
        for (order[@min(from, to) + 1 .. @max(from, to)]) |item| {
            if (item >= checked.len or checked[item]) return;
        }

        // Rank the proposed pair swap before touching caller-owned order or
        // the current matches. Failure leaves the entire view unchanged.
        var staged_order: [model_search.max_items]usize = undefined;
        const staged = staged_order[0..order.len];
        @memcpy(staged, order);
        std.mem.swap(usize, &staged[from], &staged[to]);
        var staged_hits: [model_search.max_items]model_search.Hit = undefined;
        const hits = model_search.rankInto(&staged_hits, items, staged, self.query[0..self.len], .scope) catch return;
        if (hits.len != self.count) return;
        // A rank advantage can keep both rows stationary. Do not change
        // the applied order unless this key visibly exchanges the pair.
        for (hits, 0..) |hit, n| {
            const expected = if (n == self.pos) peer.index else if (n == adjacent) selected.index else self.matches[n];
            if (hit.index != expected) return;
        }

        std.mem.swap(usize, &order[from], &order[to]);
        @memcpy(self.model_scratch[0..hits.len], hits);
        for (hits, 0..) |hit, n| self.matches[n] = hit.index;
        self.pos = adjacent;
    }

    fn reorder(self: *Menu, up: bool) void {
        const order = self.order orelse return;
        const checked = self.checked orelse return;
        if (self.len != 0) {
            self.reorderFiltered(order, checked, up);
            return;
        }
        // Only swap adjacent enabled models in the full, visible order.
        if (self.count == 0 or !checked[order[self.pos]]) return;
        var target = self.pos;
        while (true) {
            if (up) {
                if (target == 0) return;
                target -= 1;
            } else {
                if (target + 1 >= self.count) return;
                target += 1;
            }
            if (checked[order[target]]) break;
        }
        std.mem.swap(usize, &order[self.pos], &order[target]);
        self.filter();
        self.pos = target;
    }

    fn pickerMoveShortcut(self: *Menu, key: Key) bool {
        const move = self.picker_moves.get(key) orelse return key.isPickerMovement();
        const previous = self.pos;
        switch (move) {
            .@"tui.select.up" => self.pos = if (self.pos == 0) self.count -| 1 else self.pos - 1,
            .@"tui.select.down" => self.pos = if (self.pos + 1 >= self.count) 0 else self.pos + 1,
            .@"tui.select.pageUp" => self.pos -|= self.page,
            .@"tui.select.pageDown" => self.pos = @min(self.pos + self.page, self.count -| 1),
            .@"tui.select.confirm", .@"tui.select.cancel" => unreachable,
        }
        self.rememberTreeQueryMove(previous);
        return true;
    }

    fn treeEditorPageShortcut(self: *Menu, key: Key) bool {
        const pages = self.tree_editor_pages orelse return false;
        if (self.tree == null or (key != .@"ctrl+b" and key != .@"ctrl+f")) return false;
        const previous = self.pos;
        if (pages.get(key)) |direction| switch (direction) {
            .up => self.pos -|= self.page,
            .down => self.pos = @min(self.pos +| self.page, self.count -| 1),
        };
        self.rememberTreeQueryMove(previous);
        // A displaced or explicitly unbound chord must not fall through.
        return true;
    }

    fn treeQueryDeleteShortcut(self: *Menu, key: Key) bool {
        const deletion = self.tree_query_delete orelse return false;
        if (self.tree == null) return false;
        if (deletion.matches(key)) {
            if (self.len != 0)
                self.changeQueryLength(@import("grapheme.zig").previous(self.query[0..self.len], self.len));
            return true;
        }
        // An explicitly displaced or removed physical Backspace must not
        // fall through to the legacy raw query-edit switch.
        return key == .backspace or key == .@"shift+backspace";
    }

    fn rememberTreeQueryMove(self: *Menu, previous: usize) void {
        if (self.direct_tree_filter_toggles and self.tree != null and self.len != 0 and self.pos != previous and self.pos < self.count)
            self.tree_query_original = self.matches[self.pos];
    }

    fn modelScopeShortcut(self: *Menu, key: Key) bool {
        if (self.order == null) return false;
        const action = self.model_scope_keys.get(key) orelse
            return keymap.ModelScopeBindings.ownsDefault(key);
        const flags = self.checked orelse return false;
        switch (action) {
            .@"app.models.enableAll", .@"app.models.clearAll" => {
                const enabled = action == .@"app.models.enableAll";
                for (self.matches[0..self.count]) |item| flags[item] = enabled;
            },
            .@"app.models.toggleProvider" => {
                // The current native list contains only this active
                // provider. Toggle its scratch scope, never the registry.
                @memset(flags, std.mem.indexOfScalar(bool, flags, false) != null);
            },
            .@"app.models.reorderUp", .@"app.models.reorderDown" => self.reorder(action == .@"app.models.reorderUp"),
        }
        return true;
    }

    fn toggleNamed(self: *Menu, a: Allocator) !void {
        const rows = self.saved orelse return;
        const named = !self.named_only;
        // Build the next scope before committing it. This also keeps the
        // correct tree ready if a currently flat query is later cleared.
        if (self.threaded) try self.prepareThreadProjection(a, rows, named);
        self.named_only = named;
        const anchor: ?usize = blk: {
            if (self.pos >= self.count) break :blk null;
            const selected = self.matches[self.pos];
            if (!self.named_only or rows[selected].named) break :blk selected;

            // Follow the old visible order (including its current ranking
            // or threading), not the numerical order of original indices.
            for (self.matches[self.pos + 1 .. self.count]) |row| {
                if (rows[row].named) break :blk row;
            }
            var before = self.pos;
            while (before > 0) {
                before -= 1;
                const row = self.matches[before];
                if (rows[row].named) break :blk row;
            }
            break :blk null;
        };
        self.filter();
        if (anchor) |row| self.pos = std.mem.indexOfScalar(usize, self.matches[0..self.count], row) orelse 0;
    }

    fn filterTree(self: *Menu, mode: Filter) void {
        self.applyTreeFilter(mode, false);
    }

    fn ownedTreeOriginal(self: *const Menu) ?usize {
        return if (self.pos < self.count) self.matches[self.pos] else self.owned_tree_original;
    }

    fn resetOwnedTreeFolds(self: *Menu) void {
        self.resetProjectedFolds();
        if (self.tree) |nodes| for (nodes) |*node| {
            node.folded = false;
        };
    }

    fn restoreOwnedTreeOriginal(self: *Menu, original: ?usize) void {
        const nodes = self.tree orelse return;
        self.owned_tree_original = original;
        if (self.count == 0) return;
        // Actual filtered original IDs are already in validated preorder.
        // Walk the parent chain and candidate prefix monotonically. A
        // missing visible ancestor falls back to the last visible entry.
        self.pos = self.count - 1;
        var current = original;
        var end = self.count;
        while (current) |row| {
            if (row >= nodes.len) break;
            while (end != 0 and self.matches[end - 1] > row) end -= 1;
            if (end == 0) break;
            if (self.matches[end - 1] == row) {
                self.pos = end - 1;
                break;
            }
            current = if (nodes[row].parent) |parent| if (parent < row) parent else null else null;
        }
        self.owned_tree_original = self.matches[self.pos];
    }

    fn applyTreeFilter(self: *Menu, mode: Filter, direct: bool) void {
        const nodes = self.tree orelse return;
        if (self.owned_tree_all_toggle) {
            const original = self.ownedTreeOriginal();
            self.resetOwnedTreeFolds();
            self.mode = mode;
            self.direct_tree_filter_active = direct;
            self.filter();
            self.restoreOwnedTreeOriginal(original);
            return;
        }
        const row = if (self.count > 0) self.matches[self.pos] else 0;
        const strict_before = self.configured_tree or self.direct_tree_filter_active;
        if (direct or self.mode != mode or strict_before != (self.configured_tree or direct)) self.resetProjectedFolds();
        if (direct) {
            // These two explicit tree toggles expand only the current view.
            for (nodes) |*node| node.folded = false;
        }
        self.mode = mode;
        self.direct_tree_filter_active = direct;
        self.refilterTreeAt(row);
    }

    fn refilterTreeAt(self: *Menu, row: usize) void {
        self.filter();
        // Keep the original row when possible, otherwise move to the
        // nearest remaining row at or after it (or the new last row).
        while (self.pos + 1 < self.count and self.matches[self.pos] < row) self.pos += 1;
    }

    fn branch(self: *Menu, right: bool) void {
        const tree = self.tree orelse return;
        if (self.count == 0) return;
        const row = self.matches[self.pos];
        const node = &tree[row];
        if (self.len == 0 and self.canFold() and row + 1 < node.end and right == node.folded) {
            const anchor = self.pos;
            node.folded = !node.folded;
            self.filter();
            self.pos = anchor;
            return;
        }
        if (right) {
            if (self.pos + 1 < self.count and self.matches[self.pos + 1] < node.end) self.pos += 1;
        } else {
            var prev = self.pos;
            const parent = node.parent orelse return;
            while (prev > 0) {
                prev -= 1;
                const i = self.matches[prev];
                if (i <= parent and tree[i].end > row) {
                    self.pos = prev;
                    break;
                }
            }
        }
    }

    /// Follow the projected branch structure, not neighboring preorder rows.
    /// Hidden nodes inherit their nearest visible parent. One forward pass
    /// suffices because every validated parent precedes its children.
    fn branchSegment(self: *Menu, forward: bool) void {
        const nodes = self.tree orelse return;
        if (self.count == 0 or self.branch_view.len < nodes.len) return;
        const visible = self.branch_view[0..nodes.len];
        const rows = self.matches[0..self.count];
        const hidden = hidden_branch_index;
        var position: usize = 0;
        for (nodes, 0..) |node, row| {
            const parent = if (node.parent) |p| visible[p].nearest else hidden;
            const shown = position < rows.len and rows[position] == row;
            visible[row] = .{ .nearest = if (shown) row else parent, .parent = parent, .position = if (shown) position else hidden };
            if (!shown) continue;
            position += 1;
            if (parent != hidden) {
                if (visible[parent].first == hidden) visible[parent].first = row;
                visible[parent].children += 1;
            }
        }
        if (position != rows.len) return;
        const start = self.pos;
        const row = rows[start];
        const item = &nodes[row];
        const can_fold = self.len == 0 and self.canFold();
        const parent = visible[row].parent;
        const is_segment = parent == hidden or visible[parent].children > 1;
        if (can_fold and ((forward and item.folded) or (!forward and !item.folded and is_segment and visible[row].children != 0))) {
            item.folded = !forward;
            self.filter();
            self.pos = @min(start, self.count -| 1);
            return;
        }
        if (self.activeProjectedFolds()) |folds| {
            if ((forward and folds[row]) or (!forward and !folds[row] and is_segment and visible[row].children != 0)) {
                folds[row] = !forward;
                self.refilterTreeAt(row);
                return;
            }
        }
        var current = row;
        if (forward) {
            while (visible[current].first != hidden) {
                const splits = visible[current].children > 1;
                current = visible[current].first;
                if (splits) break;
            }
        } else {
            while (visible[current].parent != hidden) {
                const above = visible[current].parent;
                if (visible[current].position < start and visible[above].children > 1) break;
                current = above;
            }
        }
        self.pos = visible[current].position;
        if (self.direct_tree_filter_toggles and self.len != 0 and self.pos != start and self.pos < self.count)
            self.tree_query_original = rows[self.pos];
    }

    fn draw(self: Menu, writer: *Io.Writer, width: usize) !void {
        var head: [200]u8 = undefined;
        var display: [40]u8 = undefined;
        const label: []const u8 = if (self.tree != null)
            try std.fmt.bufPrint(&display, "{s}{s}", .{ @tagName(self.mode), if (self.show_label_times) " +label time" else "" })
        else if (self.saved != null)
            try std.fmt.bufPrint(&display, "{s}{s}{s}", .{
                if (self.threaded) "threaded" else if (self.by_match) "match" else "recent",
                if (self.named_only) " named" else "",
                if (self.show_paths) " paths" else "",
            })
        else
            "";
        const query_label = if (self.transcript_search) "Search" else "Filter";
        const prefix = try std.fmt.bufPrint(&head, "[{d}/{d}] {s}{s}{s}: {s}", .{ if (self.count == 0) @as(usize, 0) else self.pos + 1, self.count, label, if (label.len > 0) " " else "", query_label, self.query[0..self.len] });
        try line(writer, prefix, width, false, "");
        const first = @min(self.pos -| (self.page / 2), self.count -| self.page);
        const show_scrollbar = self.transcript_moves != null and width >= 16 and switch (self.transcript_scrollbar) {
            .always => true,
            .auto => self.count > self.page,
            .hidden => false,
        };
        const thumb = if (show_scrollbar) ScrollThumb.forPage(self.count, self.page, first) else null;
        const projected = self.activeProjectedFolds();
        for (first..first + self.page) |i| {
            try writer.writeByte('\n');
            const index = if (i < self.count) self.matches[i] else null;
            var gutter: []const u8 = if (thumb) |range|
                if (i - first >= range.first and i - first < range.last) "# " else "| "
            else
                "";
            var stamp_buf: [32]u8 = undefined;
            if (index) |row| if (self.tree) |nodes| {
                const node = nodes[row];
                const locally_folded = if (projected) |folds| folds[row] else false;
                gutter = if (locally_folded) "+ " else if (node.end <= row + 1 or !self.canFold() or self.len != 0) "  " else if (node.folded) "+ " else "- ";
                if (self.show_label_times and node.labeled) {
                    if (node.label_stamp) |stamp| gutter = try labelTimeGutter(&stamp_buf, gutter, &stamp, width);
                }
            };
            if (index != null) if (self.threadView()) |threads| {
                const depth: usize = @min(threads[i].depth, 6);
                if (depth != 0) gutter = "          | "[(6 - depth) * 2 ..];
            };
            if (index) |row| if (self.checked) |checked| {
                gutter = if (checked[row]) "[x] " else "[ ] ";
            };
            const text = if (index) |row| paint: {
                const row_label = self.labels[row];
                break :paint if (self.transcript_paint_ends) |ends| row_label[0..ends[row]] else row_label;
            } else "";
            const active = i == self.pos and self.count > 0;
            if (self.show_paths) if (self.saved) |rows| if (index) |row| {
                try lineWithSavedPath(writer, text, rows[row].path, width, active, gutter);
                continue;
            };
            try line(writer, text, width, active, gutter);
        }
    }

    fn labelTimeGutter(buffer: *[32]u8, gutter: []const u8, stamp: *const [24]u8, width: usize) ![]const u8 {
        // Session parsing already validates the stored stamp. Keep raw
        // controls out of the low-level terminal gutter even for embedders.
        for (stamp) |byte| if (!std.ascii.isPrint(byte)) return gutter;
        if (width >= 64) return std.fmt.bufPrint(buffer, "{s}{s} ", .{ gutter, stamp });
        if (width >= 30) return std.fmt.bufPrint(buffer, "{s}{s}Z ", .{ gutter, stamp[11..16] });
        return gutter;
    }

    const LabelClip = union(enum) {
        legacy,
        clipped,
        fits: struct { bytes: usize, remaining: usize },
    };

    fn completeLabelCluster(text: []const u8, budget: usize) LabelClip {
        // Adjacent ASCII never joins except CRLF, which uses the old
        // separate scalar transformations. Let plain rows stay byte-exact.
        if (text.len == 0 or (text[0] < 0x80 and (text.len == 1 or text[1] < 0x80))) return .legacy;
        const grapheme = @import("grapheme.zig");
        var end: usize = 0;
        var remaining = budget;
        while (end < text.len) {
            const n = std.unicode.utf8ByteSequenceLength(text[end]) catch break;
            if (n > text.len - end) break;
            const next = end + n;
            const scalar = text[end..next];
            const cp = std.unicode.utf8Decode(scalar) catch break;
            // Check only with a complete lookahead scalar, never at a
            // fabricated end of a clipped run. An invalid suffix goes to
            // the old scalar path; it cannot extend a clean UTF-8 cluster.
            if (end != 0 and grapheme.boundary(text[0..next], end)) break;
            if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0) or
                (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069))
                return .legacy;
            // Each scalar takes at least one cell and no more than twice
            // its charged cell count in bytes. With the line's 240-cell
            // cap, this examines at most 480 bytes plus one scalar.
            remaining = grapheme.remainingCells(scalar, remaining) orelse return .clipped;
            end = next;
        }
        if (end == 0) return .legacy;
        return .{ .fits = .{ .bytes = end, .remaining = remaining } };
    }

    const row_cell_cap = 240;
    // The legacy malformed-scalar repair writes at most 12 bytes for a
    // high lead charged two cells. Other paths use no more bytes per cell.
    const row_clip_bytes = 6 * row_cell_cap;
    const ClippedRowText = struct { consumed: usize, remaining: usize };

    fn rowLead(w: *Io.Writer, width: usize, active: bool, gutter: []const u8) !?usize {
        try w.writeAll("\r\x1b[2K");
        if (width <= 4) return null;
        try w.writeAll(if (active) "> " else "  ");
        if (width <= 3 + gutter.len) return null;
        try w.writeAll(gutter);
        return @min(width - 3 - gutter.len, row_cell_cap);
    }

    // Imported labels still use the existing safe text writer. A bounded
    // clean grapheme either fits whole or is left out of the current row.
    fn line(w: *Io.Writer, label: []const u8, width: usize, active: bool, gutter: []const u8) !void {
        const budget = (try rowLead(w, width, active, gutter)) orelse return;
        _ = try clipRowText(w, label, budget);
    }

    fn clipRowText(w: *Io.Writer, label: []const u8, budget: usize) !ClippedRowText {
        var cells = budget;
        var i: usize = 0;
        while (i < label.len and cells > 0) {
            switch (completeLabelCluster(label[i..], cells)) {
                .clipped => break,
                .fits => |fit| {
                    try render.safeText(w, label[i..][0..fit.bytes]);
                    cells = fit.remaining;
                    i += fit.bytes;
                    continue;
                },
                .legacy => {},
            }
            const b = label[i];
            const n = std.unicode.utf8ByteSequenceLength(b) catch 1;
            if (n > label.len - i) break;
            const cost: usize = if (b >= 0x80 or b < 0x20 or b == 0x7f) 2 else 1;
            if (cost > cells) break;
            if (b <= 0x20) {
                try w.writeByte(' ');
            } else {
                const scalar = label[i..][0..n];
                if (std.mem.indexOfAny(u8, scalar, "\n\t") == null) {
                    try render.safeText(w, scalar);
                } else {
                    // Only a malformed nominal multibyte slice can put
                    // LF/TAB after this lead. Keep the same repairs and
                    // cost but flatten those retained bytes to this row.
                    var storage: [4 * "\u{fffd}".len]u8 = undefined;
                    var safe = Io.Writer.fixed(&storage);
                    try render.safeText(&safe, scalar);
                    for (safe.buffered()) |byte| try w.writeByte(if (byte == '\n' or byte == '\t') ' ' else byte);
                }
            }
            cells -= cost;
            i += n;
        }
        return .{ .consumed = i, .remaining = cells };
    }

    fn lineWithSavedPath(w: *Io.Writer, label: []const u8, path: []const u8, width: usize, active: bool, gutter: []const u8) !void {
        const budget = @min(width -| 3 -| gutter.len, row_cell_cap);
        const gap = 2;
        if (budget < 20 or label.len == 0 or path.len == 0) return line(w, label, width, active, gutter);

        // Preserve space for the title and ID first. Reuse the unchanged
        // clipper for both sides, including its malformed-input rules.
        const path_floor = @min(@as(usize, 24), (budget - gap) / 2);
        const label_limit = budget - gap - path_floor;
        var row_bytes: [row_clip_bytes]u8 = undefined;
        var body = Io.Writer.fixed(&row_bytes);
        const left = try clipRowText(&body, label, label_limit);
        const title_end = body.buffered().len;
        if (title_end == 0) return line(w, label, width, active, gutter);

        const path_limit = budget - gap - (label_limit - left.remaining);
        var path_bytes: [row_clip_bytes]u8 = undefined;
        var right = Io.Writer.fixed(&path_bytes);
        var fitted = try clipRowText(&right, path, path_limit);
        const clipped = fitted.consumed != path.len;
        const omission = "...";
        if (clipped) {
            right = Io.Writer.fixed(&path_bytes);
            fitted = try clipRowText(&right, path, path_limit - omission.len);
            if (right.buffered().len == 0) return line(w, label, width, active, gutter);
            try right.writeAll(omission);
        }
        if (right.buffered().len == 0) return line(w, label, width, active, gutter);
        const blanks = [_]u8{' '} ** row_cell_cap;
        try body.writeAll(blanks[0 .. gap + fitted.remaining]);
        const path_start = body.buffered().len;
        try body.writeAll(right.buffered());

        // A leading mark or trailing prepend must not join independent
        // columns or the ASCII omission cue. Check only this bounded row.
        const grapheme = @import("grapheme.zig");
        const ready = body.buffered();
        if (!grapheme.boundary(ready, title_end) or !grapheme.boundary(ready, path_start) or
            (clipped and !grapheme.boundary(ready, ready.len - omission.len)))
            return line(w, label, width, active, gutter);
        _ = try rowLead(w, width, active, gutter);
        try w.writeAll(ready);
    }

    fn cycleResumeSort(self: *Menu, a: Allocator) !void {
        if (self.can_thread and (self.threaded or self.by_match)) {
            const rows = self.saved orelse return;
            const entering_thread = !self.threaded;
            if (entering_thread) try self.prepareThreadProjection(a, rows, self.named_only);
            // Search flattens the rows, but does not change their logical
            // sort. Keep the visible original across either threaded edge.
            const choice = if (self.count != 0) self.matches[self.pos] else null;
            self.threaded = entering_thread;
            if (!entering_thread) self.by_match = false;
            self.filter();
            if (choice) |row| self.pos = std.mem.indexOfScalar(usize, self.matches[0..self.count], row) orelse 0;
            return;
        }
        // Keep the existing first-ranked focus on Recent -> Match, and
        // the two-mode behavior of lists without a complete projection.
        self.threaded = false;
        self.by_match = !self.by_match;
        self.filter();
    }

    fn resumeShortcut(self: *Menu, key: Key, a: Allocator) !bool {
        if (self.saved == null) return false;
        if (self.resume_keys.get(key)) |action| {
            switch (action) {
                .@"app.session.toggleNamedFilter" => try self.toggleNamed(a),
                .@"app.session.togglePath" => self.show_paths = !self.show_paths,
                .@"app.session.toggleSort" => try self.cycleResumeSort(a),
                .@"app.session.rename" => return false,
            }
            return true;
        }
        // Unbound defaults do not fall through to ordinary menu motion.
        return key == .@"ctrl+n" or key == .@"ctrl+p" or key == .@"ctrl+s" or key == .@"ctrl+r";
    }

    fn renameShortcut(self: *Menu, key: Key, a: Allocator, reader: *Io.Reader, io: ?Io, width: usize, first: *bool) !bool {
        const saved = self.saved orelse return false;
        if (self.resume_keys.get(key) != .@"app.session.rename") return false;
        const edit = self.editable_saved orelse return true;
        if (self.count == 0) return true;
        const row = self.matches[self.pos];
        first.* = true;
        const title = edit.current(edit.context, row) orelse {
            if (io) |channel| try hintLine(channel, width, "Session rename unavailable for this saved row.");
            return true;
        };
        if (io) |channel| try hintLine(channel, width, "Rename session | Enter save | Ctrl+U clear | Ctrl+C cancel");
        switch (try label_field.read(a, reader, io, width, title)) {
            .cancelled, .unchanged => {},
            .rejected => if (io) |channel| try hintLine(channel, width, "Session title not changed: invalid input."),
            .value => |value| {
                defer a.free(value);
                if (value.len == 0) {
                    if (io) |channel| try hintLine(channel, width, "Session title not changed: a title is required.");
                    return true;
                }
                const label = (edit.apply(edit.context, row, value) catch {
                    if (io) |channel| try hintLine(channel, width, "Session title not changed: saved row is unavailable or changed.");
                    return true;
                }) orelse return true;
                edit.rows[row] = label;
                saved[row].named = true;
                // The existing projection and its selection belong to this
                // chooser. Only an ordinary query/view update may reorder it.
                if (io) |channel| try hintLine(channel, width, "Session renamed.");
            },
        }
        return true;
    }

    fn clearTreeQueryForCancel(self: *Menu) bool {
        if (!self.direct_tree_filter_toggles or self.len == 0) return false;
        const nodes = self.tree orelse return false;
        if (self.owned_tree_all_toggle) {
            const original = self.ownedTreeOriginal();
            self.len = 0;
            self.resetOwnedTreeFolds();
            self.filter();
            self.restoreOwnedTreeOriginal(original);
            return true;
        }
        const row = if (self.count != 0) self.matches[self.pos] else 0;
        self.len = 0;
        self.resetProjectedFolds();
        for (nodes) |*node| node.folded = false;
        self.refilterTreeAt(row);
        return true;
    }

    fn treeShortcut(self: *Menu, key: Key) bool {
        if (self.tree == null or (key == .@"ctrl+d" and !self.direct_tree_filter_toggles)) return false;
        // Only the native toggle context separates User Only from clearing.
        if (key == .@"ctrl+u" and self.len != 0 and !self.direct_tree_filter_toggles) return false;
        if (self.tree_keys.get(key)) |action| {
            // Label editing needs the separate field; a direct control byte
            // never takes that path, even with a custom profile.
            if (action == .@"app.tree.editLabel") return false;
            // Branch navigation is a view-only gesture and never commits the
            // selected row or changes what query text can match.
            switch (action) {
                .@"app.tree.foldOrUp" => {
                    self.branchSegment(false);
                    return true;
                },
                .@"app.tree.unfoldOrDown" => {
                    self.branchSegment(true);
                    return true;
                },
                else => {},
            }
            if (self.direct_tree_filter_toggles) {
                const target: ?Filter = switch (action) {
                    .@"app.tree.filter.default" => .default,
                    .@"app.tree.filter.noTools" => .no_tools,
                    .@"app.tree.filter.userOnly" => .users,
                    .@"app.tree.filter.labeledOnly" => .labeled,
                    else => null,
                };
                if (target) |mode| {
                    self.applyTreeFilter(if (self.mode == mode) .default else mode, true);
                    return true;
                }
            }
            const mode: ?Filter = switch (action) {
                .@"app.tree.filter.default" => .default,
                .@"app.tree.filter.noTools" => .no_tools,
                .@"app.tree.filter.userOnly" => .users,
                .@"app.tree.filter.labeledOnly" => .labeled,
                .@"app.tree.filter.all" => if (self.owned_tree_all_toggle and self.mode == .all) .default else .all,
                .@"app.tree.filter.cycleForward" => self.mode.next(self.configured_tree),
                .@"app.tree.filter.cycleBackward" => self.mode.previous(self.configured_tree),
                .@"app.tree.toggleLabelTimestamp" => null,
                .@"app.tree.foldOrUp", .@"app.tree.unfoldOrDown", .@"app.tree.editLabel" => unreachable,
            };
            if (mode) |selected_mode| self.filterTree(selected_mode) else self.show_label_times = !self.show_label_times;
            return true;
        }
        return false;
    }

    fn editLabel(self: *Menu, a: Allocator, reader: *Io.Reader, io: ?Io, width: usize) !void {
        const edit = self.editable_tree orelse return;
        const nodes = self.tree orelse return;
        if (self.count == 0) return;
        const row = self.matches[self.pos];
        const existing = edit.current(edit.context, row) orelse "";
        if (io) |channel| try hintLine(channel, width, if (self.owned_tree_all_toggle and self.tree_escape_timeout_ms != null)
            "Edit row label | Enter save | Ctrl+U clear | Esc/Ctrl+C cancel"
        else
            "Edit row label | Enter save | Ctrl+U clear | Ctrl+C cancel");
        const answer = if (self.owned_tree_all_toggle)
            try label_field.readOwnedTree(a, reader, io, width, existing, &self.picker_moves, self.tree_escape_timeout_ms)
        else
            try label_field.read(a, reader, io, width, existing);
        switch (answer) {
            .cancelled, .unchanged => {},
            .rejected => if (io) |channel| try hintLine(channel, width, "Label not changed: invalid or unsupported input."),
            .value => |value| {
                defer a.free(value);
                const updated = edit.apply(edit.context, row, if (value.len == 0) null else value) catch {
                    if (io) |channel| try hintLine(channel, width, "Label not changed: the local session could not be saved.");
                    return;
                };
                edit.rows[row] = updated.row_text;
                nodes[row].labeled = value.len != 0;
                nodes[row].label_stamp = updated.stamp;
                self.refilterTreeAt(row);
                if (io) |channel| try hintLine(channel, width, if (value.len == 0) "Label cleared." else "Label saved.");
            },
        }
    }

    fn hintLine(io: Io, width: usize, hint: []const u8) !void {
        // These are fixed ASCII action/key names. Keep a packed map to one
        // terminal row even when most actions have multiple assignments.
        return render.printLine(io, hint[0..@min(hint.len, width -| 1)]);
    }

    fn printTreeKeys(self: *const Menu, a: Allocator, io: Io, width: usize) !void {
        if (self.tree_keys.isDefault())
            return hintLine(io, width, "Ctrl+A all | T no tools | U users | L labels | O cycle | Ctrl+Shift+O previous");
        var text: Io.Writer.Allocating = .init(a);
        defer text.deinit();
        try text.writer.writeAll("Tree shortcuts:");
        if (self.editable_tree != null) {
            for (std.meta.tags(Key)) |key| {
                if (self.tree_keys.get(key) == .@"app.tree.editLabel") try text.writer.print(" {s} edit label |", .{@tagName(key)});
            }
        }
        for (std.meta.tags(Key)) |key| {
            const action = self.tree_keys.get(key) orelse continue;
            if (action == .@"app.tree.editLabel") continue;
            try text.writer.print(" {s} {s} |", .{ @tagName(key), action.label() });
        }
        const hint = text.written();
        return hintLine(io, width, if (hint[hint.len - 1] == '|') hint[0 .. hint.len - 2] else "No tree shortcuts are bound.");
    }

    const CopyOutcome = union(enum) { ignored, selected: usize, retained };

    fn shortcutCopy(self: *const Menu, key: Key) !CopyOutcome {
        const copy = self.tree_copy orelse return .ignored;
        if (self.count == 0 or !copy.bindings.copiesMessage(key)) return .ignored;
        const original = self.matches[self.pos];
        if (self.owned_tree_all_toggle and self.tree != null) if (copy.retained) |action| {
            // Status and OSC 52 output do not re-filter, move focus or
            // relinquish this picker. The caller owns the same copy policy.
            try action.apply(action.context, original);
            return .retained;
        };
        copy.selected.* = true;
        return .{ .selected = original };
    }

    fn printTreeCopyKeys(self: *const Menu, a: Allocator, io: Io, width: usize) !void {
        const copy = self.tree_copy orelse return;
        var output: Io.Writer.Allocating = .init(a);
        defer output.deinit();
        for (std.meta.tags(Key)) |key| {
            if (!copy.bindings.copiesMessage(key)) continue;
            if (output.written().len > 0) try output.writer.writeAll(" / ");
            try output.writer.writeAll(@tagName(key));
        }
        if (output.written().len == 0) return;
        try output.writer.writeAll(" copy selected message");
        try hintLine(io, width, output.written());
    }

    fn shortcutSave(self: *const Menu, key: Key) ?usize {
        const save = self.startup_save orelse return null;
        if (self.count == 0 or !save.bindings.enabled(save.action, key)) return null;
        save.selected.* = true;
        return self.matches[self.pos];
    }

    fn printSaveKeys(self: *const Menu, a: Allocator, io: Io, width: usize) !void {
        const save = self.startup_save orelse return;
        var output: Io.Writer.Allocating = .init(a);
        defer output.deinit();
        for (std.meta.tags(Key)) |key| {
            if (!save.bindings.enabled(save.action, key)) continue;
            if (output.written().len > 0) try output.writer.writeAll(" / ");
            try output.writer.writeAll(@tagName(key));
        }
        if (output.written().len == 0) return;
        try output.writer.writeAll(" review startup save");
        return hintLine(io, width, output.written());
    }

    fn scopeControlSApplies(self: *const Menu) bool {
        const save = self.startup_save orelse return true;
        return !save.bindings.enabled(save.action, .@"ctrl+s");
    }

    fn printModelScopeKeys(self: *const Menu, a: Allocator, io: Io, width: usize) !void {
        if (self.model_scope_keys.isDefault())
            return hintLine(io, width, if (self.scopeControlSApplies())
                "Ctrl+A enable matches | Ctrl+X clear | Alt+Up/Down reorder | Ctrl+P provider | Ctrl+S apply"
            else
                "Ctrl+A enable matches | Ctrl+X clear | Alt+Up/Down reorder | Ctrl+P provider");
        var text: Io.Writer.Allocating = .init(a);
        defer text.deinit();
        try text.writer.writeAll("Scope keys:");
        for (std.meta.tags(Key)) |key| {
            const action = self.model_scope_keys.get(key) orelse continue;
            try text.writer.print(" {s} {s} |", .{ @tagName(key), action.label() });
        }
        if (self.scopeControlSApplies()) try text.writer.writeAll(" Ctrl+S apply");
        return hintLine(io, width, std.mem.trimEnd(u8, text.written(), " |"));
    }

    fn printResumeKeys(self: *const Menu, a: Allocator, io: Io, width: usize) !void {
        if (self.resume_keys.isDefault()) {
            const all: []const u8 = if (self.editable_saved != null) (if (self.can_thread)
                "Ctrl+N named | Ctrl+P path | Ctrl+S sort | Ctrl+T thread | Ctrl+R rename"
            else
                "Ctrl+N named | Ctrl+P paths | Ctrl+S recent / match | Ctrl+R rename") else if (self.can_thread)
                "Ctrl+N named | Ctrl+P path | Ctrl+S sort | Ctrl+T thread"
            else
                "Ctrl+N named | Ctrl+P paths | Ctrl+S recent / match";
            return hintLine(io, width, all);
        }
        var text: Io.Writer.Allocating = .init(a);
        defer text.deinit();
        try text.writer.writeAll("Resume keys:");
        for (std.meta.tags(Key)) |key| {
            const toggle = self.resume_keys.get(key) orelse continue;
            if (toggle == .@"app.session.rename" and self.editable_saved == null) continue;
            try text.writer.print(" {s} {s} |", .{ @tagName(key), toggle.label() });
        }
        if (self.can_thread) try text.writer.writeAll(" Ctrl+T thread |");
        const hint = text.written();
        return hintLine(io, width, if (hint[hint.len - 1] == '|') hint[0 .. hint.len - 2] else "No resume toggles are bound.");
    }

    fn hasExtraActionHint(self: *const Menu) bool {
        if (self.tree_copy) |copy| {
            for (std.meta.tags(Key)) |key| if (copy.bindings.copiesMessage(key)) return true;
        }
        if (self.startup_save) |save| {
            for (std.meta.tags(Key)) |key| if (save.bindings.enabled(save.action, key)) return true;
        }
        return false;
    }

    fn pageFor(self: *const Menu, rows: usize) usize {
        if (rows < 2) return 3;
        const overhead: usize = if (self.tree != null or self.saved != null or self.order != null) 5 else 4;
        const hints: usize = @intFromBool(self.hasExtraActionHint());
        return std.math.clamp(rows -| (overhead + hints), 1, 9);
    }

    fn transcriptPrompt(self: *const Menu, older: bool) usize {
        if (self.transcript_prompts.len == 0 or self.count == 0) return self.pos;
        var target = self.pos;
        while (true) {
            if (older) {
                if (target + 1 >= self.count) return self.pos;
                target += 1;
            } else {
                if (target == 0) return self.pos;
                target -= 1;
            }
            if (self.transcript_prompts[self.matches[target]]) return target;
        }
    }

    fn closeTranscriptSearch(self: *Menu) usize {
        self.transcript_search = false;
        if (self.len == 0) return self.pos;
        const row = if (self.count != 0) @as(?usize, self.matches[self.pos]) else null;
        self.len = 0;
        self.filter();
        return if (row) |selected| std.mem.indexOfScalar(usize, self.matches[0..self.count], selected) orelse 0 else 0;
    }

    fn transcriptMotion(self: *Menu, action: keymap.TranscriptMotion) void {
        const last = self.count -| 1;
        const half = @max(@as(usize, 1), self.page / 2);
        self.pos = switch (action) {
            .@"tui.altScreen.search" => search: {
                self.transcript_search = true;
                break :search self.pos;
            },
            .@"tui.altScreen.pageUp" => self.pos -| self.page,
            .@"tui.altScreen.pageDown" => @min(self.pos +| self.page, last),
            .@"tui.altScreen.halfPageUp" => self.pos -| half,
            .@"tui.altScreen.halfPageDown" => @min(self.pos +| half, last),
            .@"tui.altScreen.lineUp" => self.pos -| 1,
            .@"tui.altScreen.lineDown" => @min(self.pos +| 1, last),
            .@"tui.altScreen.top" => 0,
            .@"tui.altScreen.bottom" => last,
            .@"tui.altScreen.previousPrompt" => self.transcriptPrompt(true),
            .@"tui.altScreen.nextPrompt" => self.transcriptPrompt(false),
            .@"tui.altScreen.searchNext" => if (self.len == 0) self.pos else @min(self.pos +| 1, last),
            .@"tui.altScreen.searchPrevious" => if (self.len == 0) self.pos else self.pos -| 1,
            .@"tui.altScreen.searchClose" => self.closeTranscriptSearch(),
        };
    }

    fn selectedTranscript(self: *const Menu) ?usize {
        if (self.count == 0 or self.pos >= self.count) return null;
        return self.matches[self.pos];
    }

    fn editQuery(self: *Menu) void {
        const selected = if (self.transcript_originals != null) self.selectedTranscript() else null;
        self.filter();
        if (selected) |row| self.pos = std.mem.indexOfScalar(usize, self.matches[0..self.count], row) orelse self.pos;
    }

    fn rememberedTreeQueryOriginal(self: *const Menu) ?usize {
        const original = self.tree_query_original orelse return null;
        if (self.count == 0 or (self.pos < self.count and self.matches[self.pos] == original)) return original;
        return null;
    }

    fn restoreTreeQueryOriginal(self: *Menu, original: usize) void {
        const nodes = self.tree orelse return;
        if (self.count == 0) {
            if (self.len != 0) self.tree_query_original = original;
            return;
        }

        // Matches are already admitted preorder rows. Both the parent
        // chain and the end of the candidate prefix only move backwards.
        var row = original;
        var end = self.count;
        while (row < nodes.len) {
            while (end != 0 and self.matches[end - 1] > row) end -= 1;
            if (end == 0) return;
            if (self.matches[end - 1] == row) {
                self.pos = end - 1;
                if (self.len != 0) self.tree_query_original = row;
                return;
            }
            const parent = nodes[row].parent orelse return;
            if (parent >= row) return;
            row = parent;
        }
    }

    fn appendQuery(self: *Menu, bytes: []const u8) void {
        if (bytes.len > self.query.len - self.len) return;
        @memcpy(self.query[self.len..][0..bytes.len], bytes);
        self.changeQueryLength(self.len + bytes.len);
    }

    fn changeQueryLength(self: *Menu, next_len: usize) void {
        if (self.owned_tree_all_toggle and self.tree != null) {
            if (next_len == self.len) return;
            const original = self.ownedTreeOriginal();
            self.len = next_len;
            self.resetOwnedTreeFolds();
            self.filter();
            self.restoreOwnedTreeOriginal(original);
            return;
        }
        const tree_original = self.rememberedTreeQueryOriginal();
        var anchor: ?usize = null;
        if (next_len != self.len) {
            if (self.activeProjectedFolds()) |folds| {
                if (self.count != 0 and std.mem.indexOfScalar(bool, folds, true) != null)
                    anchor = self.matches[self.pos];
            }
            self.resetProjectedFolds();
        }
        self.len = next_len;
        self.editQuery();
        // Only the expiry of the new projected fold keeps a surviving
        // original through this edit. The normal query fallback is unchanged.
        if (anchor) |row| self.pos = std.mem.indexOfScalar(usize, self.matches[0..self.count], row) orelse self.pos;
        if (tree_original) |row| self.restoreTreeQueryOriginal(row);
    }

    fn selectedTranscriptText(self: *const Menu) ?transcript_view.Original {
        const originals = self.transcript_originals orelse return null;
        const row = self.selectedTranscript() orelse return null;
        return transcript_view.Original.bounded(originals[row]);
    }

    fn wrappedGeometry(io: Io) ?transcript_view.Geometry {
        return wrappedSize(tty.viewport(io) orelse return null);
    }

    fn wrappedSize(size: tty.Viewport) ?transcript_view.Geometry {
        if (size.columns < 5 or size.rows < 2) return null;
        return .{ .columns = size.columns, .rows = size.rows };
    }

    fn wrappedLayout(self: *const Menu, size: transcript_view.Geometry) transcript_view.Layout {
        return transcript_view.Layout.fit(size, self.pageFor(size.rows));
    }

    fn drawTranscriptPane(writer: *Io.Writer, lease: transcript_view.FrameLease) !void {
        const layout = lease.layout();
        if (layout.body == 0) return;
        const size = lease.size();
        const width = transcript_view.Layout.textWidth(size);
        const title: []const u8 = if (lease.excerpt) |excerpt|
            if (excerpt.page.above or excerpt.page.below or excerpt.original.capped) "Excerpt (partial)" else "Excerpt"
        else
            "No fitted excerpt";
        try writer.writeByte('\n');
        try line(writer, title, size.columns, false, "");
        // Every current body slot is present even if the selected excerpt is
        // shorter than the preceding one. None of those old cells are read.
        for (0..layout.body) |index| {
            try writer.writeAll("\n\r\x1b[2K  ");
            if (lease.excerpt) |excerpt| {
                if (index < excerpt.page.len) try transcript_view.writeRow(writer, excerpt.original, excerpt.page.rows[index], width);
            }
        }
    }

    fn wrappedPlan(self: *const Menu, size: transcript_view.Geometry, layout: transcript_view.Layout, footprint: transcript_view.Footprint) transcript_view.FramePlan {
        const originals = self.transcript_originals orelse return .withheld;
        return footprint.plan(size, layout, originals, self.selectedTranscript(), self.transcript_scroll, self.count, self.pos, self.transcript_search, self.query[0..self.len]);
    }

    fn formatWrapped(self: Menu, writer: *Io.Writer, lease: transcript_view.FrameLease) !void {
        if (self.page != lease.layout().list) return error.InvalidPickerSelection;
        if (lease.forward) try writer.writeAll("\r\n");
        try self.draw(writer, lease.size().columns);
        try drawTranscriptPane(writer, lease);
    }

    fn paintWrapped(self: Menu, channel: Io, size: transcript_view.Geometry, layout: transcript_view.Layout, footprint: *transcript_view.Footprint, fresh_line: bool) !bool {
        var lease = switch (self.wrappedPlan(size, layout, footprint.*)) {
            .unchanged => return true,
            .withheld => return false,
            .frame => |approved| approved,
        };
        // A resize may precede the very first accepted frame. Never reuse
        // the old cursor row or pretend a previous footprint was published.
        if (fresh_line) lease.forward = true;
        var storage: [8192]u8 = undefined;
        var writer = Io.Writer.fixed(&storage);
        try self.formatWrapped(&writer, lease);
        // Reuse the one existing pre-write geometry check. No readback of
        // terminal cells, physical origin claim or competing input reader.
        const ready = lease.verify(writer.buffered(), wrappedGeometry(channel)) orelse return false;
        try render.writeAll(channel, ready.bytes);
        footprint.record(ready);
        return true;
    }

    fn waitWrappedInput(self: *Menu, reader: *Io.Reader, channel: Io, columns: *usize, geometry: *?transcript_view.Geometry, footprint: *transcript_view.Footprint) !void {
        var last_sample = geometry.*;
        while (reader.bufferedLen() == 0) {
            const observed: ?transcript_view.Geometry = switch (tty.waitOwnedPickerViewport(reader, channel)) {
                .input, .use_original_read => return,
                .idle => null,
                .resized => |size| wrappedSize(size),
            };
            if (observed) |size| {
                if (last_sample) |previous| if (previous.equal(size)) continue;
            } else if (last_sample == null) continue;
            last_sample = observed;
            geometry.* = observed;
            footprint.invalidate();
            if (observed) |size| {
                const layout = self.wrappedLayout(size);
                self.page = layout.list;
                columns.* = size.columns;
                // A rejected frame never becomes a receipt. Do not keep
                // retrying the same sample while waiting for the next key.
                if (!try self.paintWrapped(channel, size, layout, footprint, true)) geometry.* = null;
            }
        }
    }

    fn wrappedExcerptMotion(self: *Menu, key: Key, geometry: ?transcript_view.Geometry) bool {
        if (self.transcript_originals == null or (key != .@"alt+up" and key != .@"alt+down")) return false;
        const size = geometry orelse return true;
        if (self.wrappedLayout(size).body == 0) return true;
        const source = self.selectedTranscriptText() orelse return true;
        self.transcript_scroll.step(source, transcript_view.Layout.textWidth(size), key == .@"alt+up");
        return true;
    }

    fn reportCancellation(self: *const Menu) ?usize {
        if (self.owned_cancelled) |receipt| receipt.* = true;
        return null;
    }

    fn choose(self: *Menu, a: Allocator, reader: *Io.Reader, io: ?Io, width: usize, initial: usize) !?usize {
        if (self.initial_threaded) {
            if (!self.can_thread) return error.InvalidPickerSelection;
            try self.prepareThreadProjection(a, self.saved orelse return error.InvalidPickerSelection, false);
        }
        self.len = 0;
        self.resetProjectedFolds();
        self.mode = self.initial_mode;
        self.direct_tree_filter_active = false;
        self.named_only = false;
        self.show_paths = false;
        self.show_label_times = false;
        self.by_match = false;
        self.threaded = self.initial_threaded;
        self.owned_tree_original = null;
        self.filter();
        if (self.owned_tree_all_toggle and self.tree != null) {
            // Ordinary owned tree initial is an original preorder row.
            // Keep it if visible, otherwise use the nearest visible ancestor
            // or last visible entry. An empty view retains the original for
            // its next filter/query change. A summary reopen already supplies
            // its own visible original and therefore retains its behavior.
            self.restoreOwnedTreeOriginal(initial);
        } else if (self.configured_tree) {
            // Legacy and parked menus retain their existing initial rule.
            while (self.pos + 1 < self.count and self.matches[self.pos] < initial) self.pos += 1;
        } else {
            self.pos = @min(initial, self.count -| 1);
        }
        var first = true;
        var columns = width;
        var wrapped_footprint: transcript_view.Footprint = .{};
        var wrapped_geometry: ?transcript_view.Geometry = null;
        var wrapped_started = false;
        while (true) {
            if (self.transcript_originals != null) {
                self.transcript_scroll.select(self.selectedTranscript());
                // Retain the only existing reader. Do not create another
                // wait/read or treat buffered continuations as resize events.
                if (!wrapped_started or reader.bufferedLen() == 0) if (io) |channel| {
                    if (!wrapped_started) wrapped_geometry = wrappedGeometry(channel);
                    wrapped_started = true;
                    if (wrapped_geometry) |size| {
                        const layout = self.wrappedLayout(size);
                        self.page = layout.list;
                        columns = size.columns;
                        if (!try self.paintWrapped(channel, size, layout, &wrapped_footprint, false)) {
                            wrapped_geometry = null;
                            wrapped_footprint.invalidate();
                        }
                    }
                };
            } else if (io) |channel| {
                var buf: [8192]u8 = undefined;
                var writer = Io.Writer.fixed(&buf);
                if (!first) try writer.print("\x1b[{d}A", .{self.page});
                try self.draw(&writer, columns);
                try render.writeAll(channel, writer.buffered());
                first = false;
            }
            if (comptime tty.idle_composer_resize) {
                // This loop owns no input. The original reader still gets
                // every byte, after a full previous key or paste atom.
                if (self.owned_wrapped_idle and reader.bufferedLen() == 0 and render.terminalWritesEnabled()) {
                    if (io) |channel| try self.waitWrappedInput(reader, channel, &columns, &wrapped_geometry, &wrapped_footprint);
                }
            }
            // Sample once at a key boundary, not per UTF-8/paste byte.
            // An actual resize leaves unknown scrollback reflow; start a
            // fresh relative block rather than erasing earlier output.
            const was_buffered = reader.bufferedLen() != 0;
            const b = try reader.takeByte();
            if (!was_buffered and self.transcript_originals != null) {
                if (io) |channel| {
                    const sampled = wrappedGeometry(channel);
                    if (sampled) |size| {
                        if (wrapped_geometry == null or !size.equal(wrapped_geometry.?)) wrapped_footprint.invalidate();
                        self.page = self.wrappedLayout(size).list;
                        columns = size.columns;
                    } else {
                        wrapped_footprint.invalidate();
                    }
                    wrapped_geometry = sampled;
                }
            } else if (!was_buffered) if (io) |channel| if (self.terminal_rows) |rows| {
                if (tty.viewport(channel)) |viewport| {
                    if (viewport.columns != columns or viewport.rows != rows) {
                        try render.writeAll(channel, "\r\n");
                        self.terminal_rows = viewport.rows;
                        self.page = self.pageFor(viewport.rows);
                        columns = viewport.columns;
                        first = true;
                    }
                }
            };
            if (self.transcript_moves) |bindings| {
                if (Key.editorControl(b)) |key| {
                    if (bindings.get(key)) |motion| {
                        self.transcriptMotion(motion);
                        continue;
                    }
                    if (keymap.TranscriptBindings.ownsDefault(key)) continue;
                }
            }
            if (b == 0x13) if (self.shortcutSave(.@"ctrl+s")) |choice| return choice;
            if (self.order != null) {
                if (b == 0x13) {
                    if (self.count > 0) return self.matches[self.pos];
                    continue;
                }
                const key = if (b == 0x01) @as(?Key, .@"ctrl+a") else Key.control(b);
                if (key) |gesture| if (self.modelScopeShortcut(gesture)) continue;
            }
            if (self.saved != null) {
                const direct: ?Key = if (b == 0x13) .@"ctrl+s" else Key.control(b);
                if (direct) |key| {
                    if (try self.renameShortcut(key, a, reader, io, columns, &first)) continue;
                    if (try self.resumeShortcut(key, a)) continue;
                }
                if (b == 0x14) {
                    if (!self.named_only) try self.toggleThreads(a);
                    continue;
                }
            }
            if (self.tree != null) {
                const direct: ?Key = switch (b) {
                    0x01 => .@"ctrl+a",
                    0x04 => if (self.direct_tree_filter_toggles) .@"ctrl+d" else null,
                    0x15 => .@"ctrl+u",
                    else => Key.control(b),
                };
                if (direct) |key| {
                    switch (try self.shortcutCopy(key)) {
                        .ignored => {},
                        .selected => |row| return row,
                        .retained => {
                            first = true;
                            continue;
                        },
                    }
                    if (self.treeShortcut(key)) continue;
                    if (self.treeQueryDeleteShortcut(key)) continue;
                    // Displaced tree filter chords do not fall through to
                    // EOF or query clearing in this scoped picker.
                    if (self.direct_tree_filter_toggles and (key == .@"ctrl+d" or key == .@"ctrl+u")) continue;
                }
                if (Key.editorControl(b)) |key| {
                    if (self.treeQueryDeleteShortcut(key)) continue;
                    if (self.treeEditorPageShortcut(key)) continue;
                }
            }
            switch (b) {
                3 => return self.reportCancellation(),
                4 => return null,
                '\r', '\n' => if (self.count > 0) return self.matches[self.pos],
                0x01, 0x18 => {
                    if (self.checked) |checked| @memset(checked, b == 0x01);
                },
                0x15 => self.changeQueryLength(0),
                8, 127 => self.changeQueryLength(@import("grapheme.zig").previous(self.query[0..self.len], self.len)),
                0x1b, '\t', 0x10, 0x0e => {
                    const escape_timeout = if (self.tree_escape_timeout_ms != null) self.tree_escape_timeout_ms else if (self.summary_question_escape_timeout_ms != null) self.summary_question_escape_timeout_ms else self.fork_escape_timeout_ms;
                    if (b == 0x1b) if (escape_timeout) |timeout_ms| {
                        if (io) |channel| switch (try tty.waitOwnedForkEscapeByte(reader, channel, timeout_ms)) {
                            .expired => {
                                if (self.tree_escape_timeout_ms != null and self.clearTreeQueryForCancel()) continue;
                                return self.reportCancellation();
                            },
                            // Keep buffered or readable sequences, and the old decoder's EOF/read error.
                            .readable, .closed_or_unavailable => {},
                        };
                    };
                    var shortcut: ?Key = null;
                    var tree_literal: ?u8 = null;
                    var motion: ?@import("wheel.zig").Motion = null;
                    const action: editor.Action = switch (b) {
                        0x1b => if (self.owned_tree_all_toggle and self.tree != null)
                            try editor.escapeOwnedTreeQuery(reader, &shortcut, &tree_literal)
                        else
                            try editor.escapeWithWheel(reader, &shortcut, if (self.transcript_wheel != null) &motion else null),
                        0x10 => .older,
                        else => .newer,
                    };
                    if (motion) |wheel| {
                        const now = if (io) |channel| @as(?i64, @intCast(Io.Timestamp.now(channel, .awake).toMilliseconds())) else null;
                        const n = self.wheel_state.lines(self.transcript_wheel.?, wheel, now, self.transcript_wheel_accelerate);
                        self.pos = if (wheel.direction == .up) self.pos -| n else @min(self.pos +| n, self.count -| 1);
                        continue;
                    }
                    if (shortcut) |key| {
                        if (self.shortcutSave(key)) |choice| return choice;
                        switch (try self.shortcutCopy(key)) {
                            .ignored => {},
                            .selected => |row| return row,
                            .retained => {
                                first = true;
                                continue;
                            },
                        }
                        if (self.transcript_moves) |bindings| {
                            if (bindings.get(key)) |movement| {
                                self.transcriptMotion(movement);
                                continue;
                            }
                            if (keymap.TranscriptBindings.ownsDefault(key)) continue;
                        }
                        if (self.editable_tree != null and self.tree_keys.get(key) == .@"app.tree.editLabel") {
                            if (self.count > 0) {
                                try self.editLabel(a, reader, io, columns);
                                first = true;
                            }
                            continue;
                        }
                        if (self.modelScopeShortcut(key)) continue;
                        if (try self.renameShortcut(key, a, reader, io, columns, &first)) continue;
                        if ((try self.resumeShortcut(key, a)) or self.treeShortcut(key)) continue;
                        if (self.picker_moves.get(key)) |move| switch (move) {
                            .@"tui.select.confirm" => {
                                if (self.count > 0) return self.matches[self.pos];
                                continue;
                            },
                            .@"tui.select.cancel" => {
                                if (self.clearTreeQueryForCancel()) continue;
                                return self.reportCancellation();
                            },
                            else => {},
                        };
                        if (self.pickerMoveShortcut(key)) continue;
                        if (self.treeQueryDeleteShortcut(key)) continue;
                        if (self.treeEditorPageShortcut(key)) continue;
                        if (self.wrappedExcerptMotion(key, wrapped_geometry)) continue;
                        // A removed modified chord does not fall back to the
                        // ordinary arrow behavior. Other surfaces stay unchanged.
                        if (self.tree != null and key.isTreeBranchChord()) continue;
                    }
                    if (tree_literal) |byte| {
                        self.appendQuery(&.{byte});
                        continue;
                    }
                    switch (action) {
                        .older => {
                            const previous = self.pos;
                            self.pos = if (self.pos == 0) self.count -| 1 else self.pos - 1;
                            if (b == 0x10) self.rememberTreeQueryMove(previous);
                        },
                        .newer => {
                            const previous = self.pos;
                            self.pos = if (self.pos + 1 >= self.count) 0 else self.pos + 1;
                            if (b == 0x0e) self.rememberTreeQueryMove(previous);
                        },
                        .home, .buffer_home => {
                            const previous = self.pos;
                            self.pos = 0;
                            self.rememberTreeQueryMove(previous);
                        },
                        .end, .buffer_end => {
                            const previous = self.pos;
                            self.pos = self.count -| 1;
                            self.rememberTreeQueryMove(previous);
                        },
                        .reorder_up, .reorder_down => self.reorder(action == .reorder_up),
                        .page_up => self.pos -|= self.page,
                        .page_down => self.pos = @min(self.pos + self.page, self.count -| 1),
                        .left, .right, .previous_word, .next_word => {
                            const previous = self.pos;
                            self.branch(action == .right or action == .next_word);
                            if (shortcut) |key| {
                                if ((action == .left and key == .left) or (action == .right and key == .right))
                                    self.rememberTreeQueryMove(previous);
                            }
                        },
                        .paste => {
                            // Consume the entire block. A pasted Enter must
                            // neither confirm a choice nor start a new task.
                            const discarded = try editor.pasted(reader, a, 8 * 1024 * 1024);
                            a.free(discarded);
                        },
                        else => {},
                    }
                },
                else => {
                    if (b == ' ') {
                        if (self.checked) |checked| {
                            if (self.count > 0) {
                                const row = self.matches[self.pos];
                                checked[row] = !checked[row];
                            }
                            continue;
                        }
                    }
                    if (b < 0x20) continue;
                    const n = std.unicode.utf8ByteSequenceLength(b) catch return error.InvalidInput;
                    var bytes: [4]u8 = undefined;
                    bytes[0] = b;
                    for (bytes[1..n]) |*v| v.* = try reader.takeByte();
                    if (!std.unicode.utf8ValidateSlice(bytes[0..n])) return error.InvalidInput;
                    self.appendQuery(bytes[0..n]);
                },
            }
        }
    }
};

pub fn select(a: Allocator, io: Io, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize) !?usize {
    return selectMenu(a, io, reader, title, labels, initial, .flat);
}

pub const Layout = union(enum) {
    flat,
    tree: []Node,
    tree_with_filter: struct { nodes: []Node, initial: Filter },
    saved: struct { rows: []Saved, can_thread: bool = false, keys: keymap.ResumeBindings = .{} },
    // Scratch flags. The caller commits only after a non-null result.
    checklist: []bool,
    model_select: []const model_search.Item,
    models: struct { enabled: []bool, order: []usize, items: ?[]const model_search.Item = null, keys: keymap.ModelScopeBindings = .{} },
};

/// Only a summary modal reopen uses this original-row anchor. The freshly
/// reopened tree has no query or folds, so use exactly its configured strict
/// visibility predicate, then walk parent-before-child links. An invisible
/// selection falls back to the last visible original if no ancestor survives.
/// Keep this reopen anchor distinct from live owned filter/query transitions.
pub fn summaryReopenInitial(layout: Layout, original: usize) usize {
    const view = switch (layout) {
        .tree_with_filter => |configured| configured,
        else => return original,
    };
    var current: ?usize = if (original < view.nodes.len) original else null;
    while (current) |row| {
        const node = view.nodes[row];
        if (view.initial.includes(node, true)) return row;
        // Validated preorder parents always decrease. Fail closed to the
        // ordinary last-visible fallback if given an invalid scratch link.
        current = if (node.parent) |parent| if (parent < row) parent else null else null;
    }
    var row = view.nodes.len;
    while (row != 0) {
        row -= 1;
        if (view.initial.includes(view.nodes[row], true)) return row;
    }
    // An empty filtered view has no selected row and still needs a new choice.
    return 0;
}

test "ordinary owned tree initial focus selects visible ancestor or last and retains empty original" {
    const t = std.testing;
    const labels = [_][]const u8{ "root", "parent", "tip", "other", "last" };
    for ([_]struct {
        owned: bool,
        initial: Filter,
        labeled: bool = true,
        keys: []const u8 = "\rZ",
        expected: usize,
    }{
        .{ .owned = true, .initial = .users, .expected = 1 },
        .{ .owned = true, .initial = .labeled, .expected = 4 },
        .{ .owned = true, .initial = .labeled, .labeled = false, .keys = "\x0c\rZ", .expected = 2 },
        .{ .owned = true, .initial = .labeled, .labeled = false, .keys = "\x15\rZ", .expected = 1 },
        .{ .owned = true, .initial = .all, .expected = 2 },
        // Legacy/parked geometry retains its previously admitted adjacent
        // original rather than silently adopting the new owned behavior.
        .{ .owned = false, .initial = .users, .expected = 3 },
        .{ .owned = false, .initial = .labeled, .expected = 3 },
    }) |scenario| {
        var nodes = [_]Node{
            .{ .parent = null, .end = 3, .user_turn = true },
            .{ .parent = 0, .end = 3, .user_turn = true },
            .{ .parent = 1, .end = 3 },
            .{ .parent = null, .end = 5, .user_turn = true, .labeled = scenario.labeled },
            .{ .parent = 3, .end = 5, .labeled = scenario.labeled },
        };
        var matches: [labels.len]usize = undefined;
        var reader = Io.Reader.fixed(scenario.keys);
        var menu: Menu = .{
            .labels = &labels,
            .matches = &matches,
            .tree = &nodes,
            .initial_mode = scenario.initial,
            .configured_tree = true,
            .direct_tree_filter_toggles = true,
            .owned_tree_all_toggle = scenario.owned,
        };
        try t.expectEqual(@as(?usize, scenario.expected), try menu.choose(t.allocator, &reader, null, 80, 2));
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());
    }
}

test "owned tree filter and query transitions retain original through empty and unfold" {
    const t = std.testing;
    const labels = [_][]const u8{ "common root", "common parent", "common @ child", "common ~ tip", "common peer", "common @ last" };
    var nodes = [_]Node{
        .{ .parent = null, .end = 4, .user_turn = true },
        .{ .parent = 0, .end = 4 },
        .{ .parent = 1, .end = 4, .user_turn = true, .labeled = true },
        .{ .parent = 2, .end = 4 },
        .{ .parent = null, .end = 6, .user_turn = true },
        .{ .parent = 4, .end = 6, .labeled = true },
    };
    var matches: [labels.len]usize = undefined;
    var projected: [labels.len]bool = @splat(false);
    var menu: Menu = .{
        .labels = &labels,
        .matches = &matches,
        .tree = &nodes,
        .projected_folds = &projected,
        .mode = .default,
        .configured_tree = true,
        .direct_tree_filter_toggles = true,
        .owned_tree_all_toggle = true,
    };
    menu.filter();
    menu.pos = 3; // actual tip, whose nearest user ancestor is original 2
    menu.query[0] = '~';
    menu.changeQueryLength(1);
    try t.expectEqualSlices(usize, &.{3}, menu.matches[0..menu.count]);
    try t.expect(menu.treeShortcut(.@"ctrl+u"));
    try t.expectEqual(@as(usize, 0), menu.count);
    try t.expectEqual(@as(?usize, 3), menu.owned_tree_original);
    menu.changeQueryLength(0);
    try t.expectEqualSlices(usize, &.{ 0, 2, 4 }, menu.matches[0..menu.count]);
    try t.expectEqual(@as(usize, 2), menu.matches[menu.pos]);
    try t.expect(menu.treeShortcut(.@"ctrl+d"));
    try t.expectEqual(@as(usize, 2), menu.matches[menu.pos]);

    menu.pos = 0; // hidden root has no labeled ancestor; use last visible
    try t.expect(menu.treeShortcut(.@"ctrl+l"));
    try t.expectEqualSlices(usize, &.{ 2, 5 }, menu.matches[0..menu.count]);
    try t.expectEqual(@as(usize, 5), menu.matches[menu.pos]);
    try t.expect(menu.treeShortcut(.@"ctrl+l"));
    try t.expectEqual(@as(usize, 5), menu.matches[menu.pos]);

    menu.pos = 0;
    menu.query[0] = '@';
    menu.changeQueryLength(1);
    try t.expectEqual(@as(usize, 5), menu.matches[menu.pos]);
    menu.query[1] = 'z';
    menu.changeQueryLength(2);
    try t.expectEqual(@as(usize, 0), menu.count);
    try t.expectEqual(@as(?usize, 5), menu.owned_tree_original);
    menu.changeQueryLength(1);
    try t.expectEqual(@as(usize, 5), menu.matches[menu.pos]);
    menu.changeQueryLength(0);
    try t.expectEqual(@as(usize, 5), menu.matches[menu.pos]);

    for ([_]Key{ .@"ctrl+a", .@"ctrl+o", .@"ctrl+shift+o" }) |key| {
        nodes[0].folded = true;
        menu.filter();
        menu.pos = 0;
        try t.expectEqualSlices(usize, &.{ 0, 4, 5 }, menu.matches[0..menu.count]);
        try t.expect(menu.treeShortcut(key));
        try t.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4, 5 }, menu.matches[0..menu.count]);
        try t.expectEqual(@as(usize, 0), menu.matches[menu.pos]);
        try t.expect(!nodes[0].folded);
    }
    nodes[0].folded = true;
    menu.filter();
    menu.pos = 0;
    @memcpy(menu.query[0..6], "common");
    menu.changeQueryLength(6);
    try t.expect(!nodes[0].folded);
    try t.expectEqual(@as(usize, 6), menu.count);
    projected[0] = true;
    menu.filter();
    try t.expectEqual(@as(usize, 3), menu.count);
    menu.query[6] = 'x';
    menu.changeQueryLength(7);
    try t.expectEqual(@as(usize, 0), menu.count);
    try t.expectEqual(@as(?usize, 0), menu.owned_tree_original);
    try t.expect(!projected[0]);
    try t.expect(menu.clearTreeQueryForCancel());
    try t.expectEqual(@as(usize, 6), menu.count);
    try t.expectEqual(@as(usize, 0), menu.matches[menu.pos]);
}

test "summary modal reopen anchors visible originals nearest ancestor or last visible fallback" {
    const t = std.testing;
    var nodes = [_]Node{
        .{ .parent = null, .end = 4, .user_turn = true },
        .{ .parent = 0, .end = 3, .bookkeeping = true },
        .{ .parent = 1, .end = 3 },
        .{ .parent = 0, .end = 4, .user_turn = true },
        .{ .parent = null, .end = 5, .user_turn = true, .labeled = true },
        .{ .parent = null, .end = 6, .user_turn = true, .labeled = true },
    };
    const users: Layout = .{ .tree_with_filter = .{ .nodes = &nodes, .initial = .users } };
    // Two hidden levels walk back to the visible root, not the later user.
    try t.expectEqual(@as(usize, 0), summaryReopenInitial(users, 2));
    try t.expectEqual(@as(usize, 3), summaryReopenInitial(users, 3));
    const labeled: Layout = .{ .tree_with_filter = .{ .nodes = &nodes, .initial = .labeled } };
    try t.expectEqual(@as(usize, 5), summaryReopenInitial(labeled, 2));
    try t.expectEqual(@as(usize, 4), summaryReopenInitial(labeled, 4));
    try t.expectEqual(@as(usize, 5), summaryReopenInitial(labeled, 5));
    try t.expectEqual(@as(usize, 2), summaryReopenInitial(.{ .tree = &nodes }, 2));
    const none: Layout = .{ .tree_with_filter = .{ .nodes = nodes[0..4], .initial = .labeled } };
    try t.expectEqual(@as(usize, 0), summaryReopenInitial(none, 2));
}

pub fn selectMenu(a: Allocator, io: Io, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize, layout: Layout) !?usize {
    return selectMenuWithTreeKeys(a, io, reader, title, labels, initial, layout, .{});
}

pub fn selectMenuWithTreeKeys(a: Allocator, io: Io, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize, layout: Layout, tree_keys: keymap.TreeBindings) !?usize {
    return selectMenuWithKeys(a, io, reader, title, labels, initial, layout, .{ .tree = tree_keys });
}

pub const TreeLabelEditor = struct {
    pub const Result = struct { row_text: []const u8, stamp: ?[24]u8 };
    context: *anyopaque,
    rows: [][]const u8,
    current: *const fn (*anyopaque, usize) ?[]const u8,
    apply: *const fn (*anyopaque, usize, ?[]const u8) anyerror!Result,
};

pub const StartupSaveGesture = struct {
    bindings: *const keymap.StartupSaveBindings,
    action: keymap.StartupSave,
    selected: *bool,
};

pub const TreeCopyGesture = struct {
    bindings: *const keymap.Bindings,
    selected: *bool,
    // The ordinary owned tree may retain the picker after the exact same
    // authorized copy action. Other routes retain the selected-row receipt.
    retained: ?struct {
        context: *anyopaque,
        apply: *const fn (*anyopaque, usize) anyerror!void,
    } = null,
};

pub const SavedTitleEditor = struct {
    context: *anyopaque,
    rows: [][]const u8,
    current: *const fn (*anyopaque, usize) ?[]const u8,
    apply: *const fn (*anyopaque, usize, []const u8) anyerror!?[]const u8,
};

pub const PickerKeys = struct {
    editable_saved: ?SavedTitleEditor = null,
    startup_save: ?StartupSaveGesture = null,
    tree_copy: ?TreeCopyGesture = null,
    tree: keymap.TreeBindings = .{},
    direct_tree_filter_toggles: bool = false,
    owned_tree_all_toggle: bool = false,
    tree_editor_pages: ?TreeEditorPages = null,
    tree_query_delete: ?TreeQueryDelete = null,
    tree_escape_timeout_ms: ?u16 = null,
    moves: keymap.PickerMoveBindings = .{},
    transcript: ?keymap.TranscriptBindings = null,
    transcript_prompts: []const bool = &.{},
    // Optional byte ends within the existing immutable transcript labels.
    // Indexed by original row and used only by the list painter.
    transcript_paint_ends: ?[]const u16 = null,
    transcript_originals: ?[]const []const u8 = null,
    // Only a direct caller holding the fullscreen screen/paste and the
    // original stdin reader may opt in. Merely supplying text is not enough.
    owned_wrapped_idle: bool = false,
    transcript_scrollbar: Scrollbar = .auto,
    transcript_search: bool = false,
    transcript_wheel: ?@import("wheel.zig").Preference = null,
    transcript_wheel_accelerate: bool = true,
    editable_tree: ?TreeLabelEditor = null,
};

/// The two ordinary owned tree control chords follow their effective
/// horizontal editor actions. Deliberately do not generalize this to arrows
/// (native hierarchy navigation) or arbitrary remapped editor shortcuts.
pub const TreeEditorPages = struct {
    const Direction = enum { up, down };
    backward: ?Direction,
    forward: ?Direction,

    pub fn fromBindings(bindings: ?*const keymap.Bindings) TreeEditorPages {
        return .{ .backward = resolve(bindings, .@"ctrl+b"), .forward = resolve(bindings, .@"ctrl+f") };
    }

    fn resolve(bindings: ?*const keymap.Bindings, key: Key) ?Direction {
        const normal = key.nativeEdit() orelse return null;
        const effective = if (bindings) |map| map.gesture(key) orelse unchanged: {
            // Match the existing editor's profile replacement and legacy
            // alias boundary; do not invent a page action for another binding.
            if (map.lookup(key) != null or map.replaces(normal)) return null;
            break :unchanged normal;
        } else normal;
        return switch (effective) {
            .@"tui.editor.cursorLeft" => .up,
            .@"tui.editor.cursorRight" => .down,
            else => null,
        };
    }

    fn get(self: TreeEditorPages, key: Key) ?Direction {
        return switch (key) {
            .@"ctrl+b" => self.backward,
            .@"ctrl+f" => self.forward,
            else => null,
        };
    }
};

/// Only the effective backward-delete action is admitted into an ordinary
/// owned tree's literal search field. Never install an editor command, a
/// macro, or a general editor gesture in a picker.
pub const TreeQueryDelete = struct {
    keys: std.enums.EnumSet(Key) = .initEmpty(),

    pub fn fromBindings(bindings: ?*const keymap.Bindings) TreeQueryDelete {
        var result: TreeQueryDelete = .{};
        for (std.meta.tags(Key)) |key| {
            const normal = key.nativeEdit();
            const effective: ?keymap.Edit = if (bindings) |map| mapped: {
                if (map.gesture(key)) |action| break :mapped action;
                if (map.lookup(key) != null) break :mapped null;
                if (normal) |action| if (map.replaces(action)) break :mapped null;
                break :mapped normal;
            } else normal;
            if (effective == .@"tui.editor.deleteCharBackward") result.keys.insert(key);
        }
        return result;
    }

    fn matches(self: TreeQueryDelete, key: Key) bool {
        return self.keys.contains(key);
    }
};

test "owned tree printable ASCII CSI-u changes only literal search and keeps original focus" {
    const t = std.testing;
    const a = t.allocator;
    const labels = [_][]const u8{ "root", "za~ child", "za~ target", "other" };
    const nodes_before = [_]Node{
        .{ .parent = null, .end = 3 },
        .{ .parent = 0, .end = 2 },
        .{ .parent = 0, .end = 3, .user_turn = true },
        .{ .parent = null, .end = 4 },
    };
    const query = "za~ target";
    const prefix = "\x1b[122u\x1b[97;1u\x1b[126;1:1u\x1b[32;1:2u";
    const ignored = "\x1b[31u\x1b[127u\x1b[159u\x1b[57344u\x1b[097u\x1b[97;0u\x1b[97;1:3u\x1b[97;9u\x1b[97:65;1u\x1b[97;1:01u\x1bO97u";
    const limit = "a" ** 128;
    for ([_]struct {
        keys: []const u8,
        expected: []const u8,
        owned: bool = true,
        flat: bool = false,
        folded: bool = false,
        folded_after: bool = false,
        count: usize = 1,
        row: ?usize = 2,
        mode: Filter = .default,
    }{
        .{ .keys = prefix ++ "target", .expected = query },
        .{ .keys = "\x1b[122u", .expected = "z", .folded = true, .count = 2 },
        .{ .keys = ignored, .expected = "", .folded = true, .folded_after = true, .count = 2, .row = 0 },
        .{ .keys = prefix ++ ignored ++ "target", .expected = query },
        .{ .keys = prefix ++ "target\x1b[33u\x7f", .expected = query },
        .{ .keys = prefix ++ "\x1b[200~/quit\nanother line\x1b[201~target", .expected = query },
        .{ .keys = "\x1b[122;1:2u\x1b[122;1:2u", .expected = "zz", .count = 0, .row = null },
        .{ .keys = "\x1b[117;5u\x1b[122u", .expected = "z", .mode = .users },
        .{ .keys = "a" ** 127 ++ "\x1b[97u\x1b[98u", .expected = limit, .count = 0, .row = null },
        .{ .keys = prefix ++ "raw", .expected = "raw", .owned = false, .count = 0, .row = null },
        .{ .keys = prefix ++ "raw", .expected = "raw", .owned = false, .flat = true, .count = 0, .row = null },
    }) |arm| {
        var nodes = nodes_before;
        nodes[0].folded = arm.folded;
        var indices: [labels.len]usize = undefined;
        var menu: Menu = .{
            .labels = &labels,
            .matches = &indices,
            .tree = if (arm.flat) null else &nodes,
            .initial_mode = .default,
            .configured_tree = !arm.flat,
            .direct_tree_filter_toggles = !arm.flat,
            .owned_tree_all_toggle = arm.owned,
        };
        const bytes = try std.mem.concat(a, u8, &.{ arm.keys, "\x03Z" });
        defer a.free(bytes);
        var input = Io.Reader.fixed(bytes);
        try t.expect((try menu.choose(a, &input, null, 80, 2)) == null);
        try t.expectEqualStrings(arm.expected, menu.query[0..menu.len]);
        try t.expectEqual(arm.mode, menu.mode);
        try t.expectEqual(arm.count, menu.count);
        try t.expectEqual(arm.row, if (menu.pos < menu.count) @as(?usize, menu.matches[menu.pos]) else null);
        try t.expectEqual(arm.folded_after, nodes[0].folded);
        try t.expectEqual(@as(u8, 'Z'), try input.takeByte());
    }
}

test "owned tree effective query delete removes only whole graphemes and preserves scoped bindings" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = "\"$schema\":\"https://pi.dev/schemas/keybindings.schema.json\",";
    const replacement = try keymap.Bindings.parse(a, "{" ++ schema ++ "\"tui.editor.deleteCharBackward\":[\"f6\",\"ctrl+r\",\"ctrl+b\"]}");
    const unbound = try keymap.Bindings.parse(a, "{" ++ schema ++ "\"tui.editor.deleteCharBackward\":[]}");
    const displaced = try keymap.Bindings.parse(a, "{" ++ schema ++ "\"tui.editor.cursorLeft\":\"backspace\"}");
    const additive = try keymap.Bindings.parse(a, "{\"tui.editor.deleteCharBackward\":\"f6\"}");
    const tree_priority = try keymap.Bindings.parse(a, "{" ++ schema ++ "\"tui.editor.deleteCharBackward\":\"ctrl+u\"}");
    const select_priority = try keymap.Bindings.parse(a, "{" ++ schema ++ "\"tui.editor.deleteCharBackward\":\"f7\",\"tui.select.cancel\":\"f7\"}");
    const cluster = "e\u{301}";
    const with_cluster = "base" ++ cluster;
    const shifted = "\x1b[127;2u";
    const f6 = "\x1b[17~";
    const labels = [_][]const u8{ "base", with_cluster };
    for ([_]struct {
        bindings: ?*const keymap.Bindings = null,
        owned: bool = true,
        keys: []const u8,
        expected: []const u8,
        mode: Filter = .default,
    }{
        .{ .keys = with_cluster ++ "\x7f", .expected = "base" },
        .{ .keys = with_cluster ++ "\x08", .expected = "base" },
        .{ .keys = with_cluster ++ shifted, .expected = "base" },
        .{ .keys = with_cluster ++ "\x1b[127;2:1u", .expected = "base" },
        .{ .keys = with_cluster ++ "\x1b[127;2:2u", .expected = "base" },
        .{ .keys = with_cluster ++ "\x1b[127;2:3u", .expected = with_cluster },
        .{ .keys = with_cluster ++ "\x1b[200~ignored\n/quit\x1b[201~" ++ shifted, .expected = "base" },
        .{ .bindings = &replacement, .keys = with_cluster ++ "\x7f\x08" ++ shifted ++ f6 ++ "x\x12y\x02", .expected = "base" },
        .{ .bindings = &unbound, .keys = with_cluster ++ "\x7f\x08" ++ shifted ++ f6 ++ "\x12", .expected = with_cluster },
        .{ .bindings = &displaced, .keys = with_cluster ++ "\x7f" ++ shifted, .expected = "base" },
        .{ .bindings = &additive, .keys = with_cluster ++ "\x7fx" ++ f6, .expected = "base" },
        .{ .bindings = &tree_priority, .keys = with_cluster ++ "\x15", .expected = with_cluster, .mode = .users },
        // The scoped selector cancel clears the whole query, not one grapheme.
        .{ .bindings = &select_priority, .keys = with_cluster ++ "\x1b[18~", .expected = "" },
        .{ .keys = "\x7f\x08" ++ shifted, .expected = "" },
        // Nonowned and parked pickers retain the old raw deletion path and
        // have no newly-encoded or editor-remapped delete gesture.
        .{ .owned = false, .bindings = &replacement, .keys = with_cluster ++ f6 ++ shifted, .expected = with_cluster },
        .{ .owned = false, .bindings = &unbound, .keys = with_cluster ++ "\x7f", .expected = "base" },
    }) |scenario| {
        var nodes = [_]Node{ .{ .parent = null, .end = 2, .user_turn = true }, .{ .parent = 0, .end = 2 } };
        var matches: [labels.len]usize = undefined;
        var input = Io.Reader.fixed(try std.mem.concat(a, u8, &.{ scenario.keys, "\x03Z" }));
        const stock: keymap.Bindings = .{};
        const bindings = scenario.bindings orelse &stock;
        var menu: Menu = .{
            .labels = &labels,
            .matches = &matches,
            .tree = &nodes,
            .initial_mode = .default,
            .configured_tree = true,
            .direct_tree_filter_toggles = true,
            .owned_tree_all_toggle = scenario.owned,
            .tree_editor_pages = if (scenario.owned) TreeEditorPages.fromBindings(bindings) else null,
            .tree_query_delete = if (scenario.owned) TreeQueryDelete.fromBindings(bindings) else null,
            .tree_keys = bindings.tree_keys,
            .picker_moves = bindings.picker_moves,
        };
        try t.expect((try menu.choose(a, &input, null, 80, 0)) == null);
        try t.expectEqualStrings(scenario.expected, menu.query[0..menu.len]);
        try t.expectEqual(scenario.mode, menu.mode);
        try t.expectEqual(@as(u8, 'Z'), try input.takeByte());
    }
}

test "owned tree Ctrl+B and Ctrl+F page using effective editor actions and retain query anchors" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = "\"$schema\":\"https://pi.dev/schemas/keybindings.schema.json\",";
    const swapped = try keymap.Bindings.parse(a, "{" ++ schema ++ "\"tui.editor.cursorLeft\":\"ctrl+f\",\"tui.editor.cursorRight\":\"ctrl+b\"}");
    const unbound = try keymap.Bindings.parse(a, "{" ++ schema ++ "\"tui.editor.cursorLeft\":[],\"tui.editor.cursorRight\":[]}");
    const displaced = try keymap.Bindings.parse(a, "{" ++ schema ++ "\"tui.editor.cursorLeft\":\"f2\",\"tui.editor.deleteWordBackward\":\"ctrl+f\"}");
    const legacy = try keymap.Bindings.parse(a, "{\"tui.editor.cursorLeft\":[]}");
    const labels = [_][]const u8{ "one", "two", "three", "four", "five", "six", "seven", "eight", "nine" };
    var independent: [labels.len]Node = undefined;
    for (&independent, 0..) |*node, i| node.* = .{ .parent = null, .end = i + 1 };
    for ([_]struct { pages: ?TreeEditorPages, keys: []const u8, selected: usize }{
        .{ .pages = TreeEditorPages.fromBindings(null), .keys = "\x02\rZ", .selected = 1 },
        .{ .pages = TreeEditorPages.fromBindings(null), .keys = "\x06\rZ", .selected = 7 },
        .{ .pages = TreeEditorPages.fromBindings(null), .keys = "\x1b[98;5u\rZ", .selected = 1 },
        .{ .pages = TreeEditorPages.fromBindings(null), .keys = "\x1b[102;5u\rZ", .selected = 7 },
        .{ .pages = TreeEditorPages.fromBindings(&swapped), .keys = "\x02\rZ", .selected = 7 },
        .{ .pages = TreeEditorPages.fromBindings(&swapped), .keys = "\x1b[102;5u\rZ", .selected = 1 },
        .{ .pages = TreeEditorPages.fromBindings(&unbound), .keys = "\x02\x06\x1b[98;5u\x1b[102;5u\rZ", .selected = 4 },
        .{ .pages = TreeEditorPages.fromBindings(&displaced), .keys = "\x02\x1b[102;5u\x1b[12~\rZ", .selected = 4 },
        .{ .pages = TreeEditorPages.fromBindings(&legacy), .keys = "\x02\rZ", .selected = 1 },
        .{ .pages = null, .keys = "\x02\x06\x1b[98;5u\x1b[102;5u\rZ", .selected = 4 },
    }) |scenario| {
        var nodes = independent;
        var rows: [labels.len]usize = undefined;
        var input = Io.Reader.fixed(scenario.keys);
        var menu: Menu = .{
            .labels = &labels,
            .matches = &rows,
            .tree = &nodes,
            .direct_tree_filter_toggles = true,
            .tree_editor_pages = scenario.pages,
        };
        try t.expectEqual(@as(?usize, scenario.selected), try menu.choose(a, &input, null, 80, 4));
        try t.expectEqual(@as(u8, 'Z'), try input.takeByte());
    }
    const query_labels = [_][]const u8{
        "needle one", "other two", "needle three", "other four", "needle five", "other six", "needle seven", "other eight", "needle nine",
    };
    var query_nodes = independent;
    var query_rows: [labels.len]usize = undefined;
    var query_input = Io.Reader.fixed("needle\x06" ++ "\x7f" ** 6 ++ "\rZ");
    var query_menu: Menu = .{
        .labels = &query_labels,
        .matches = &query_rows,
        .tree = &query_nodes,
        .direct_tree_filter_toggles = true,
        .tree_editor_pages = TreeEditorPages.fromBindings(null),
    };
    // Page within five matches, then erase the query; keep original row 6,
    // not the same filtered position or the previously active original.
    try t.expectEqual(@as(?usize, 6), try query_menu.choose(a, &query_input, null, 80, 0));
    try t.expectEqual(@as(u8, 'Z'), try query_input.takeByte());

    var chain: [labels.len]Node = undefined;
    for (&chain, 0..) |*node, i| node.* = .{ .parent = if (i == 0) null else i - 1, .end = chain.len };
    var arrow_rows: [labels.len]usize = undefined;
    var arrow_input = Io.Reader.fixed("\x1b[D\rZ");
    var arrow_menu: Menu = .{
        .labels = &labels,
        .matches = &arrow_rows,
        .tree = &chain,
        .direct_tree_filter_toggles = true,
        .tree_editor_pages = TreeEditorPages.fromBindings(null),
    };
    try t.expectEqual(@as(?usize, 4), try arrow_menu.choose(a, &arrow_input, null, 80, 4));
    try t.expectEqual(@as(usize, 5), arrow_menu.count);
    try t.expectEqual(@as(u8, 'Z'), try arrow_input.takeByte());
}

pub fn selectMenuWithKeys(a: Allocator, io: Io, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize, layout: Layout, bindings: PickerKeys) !?usize {
    return selectMenuImpl(a, io, reader, title, labels, initial, layout, bindings, null, false, null, null);
}

pub fn selectForkMenuWithEscapeTimeout(a: Allocator, io: Io, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize, moves: keymap.PickerMoveBindings, timeout_ms: ?u16, cancelled: ?*bool) !?usize {
    return selectMenuImpl(a, io, reader, title, labels, initial, .flat, .{ .moves = moves }, cancelled, true, timeout_ms, null);
}

pub const OwnedPickerExit = union(enum) {
    closed,
    cancelled,
    selected: usize,
};

/// This owned tree or fork caller distinguishes cancel from EOF and a
/// refused or empty view. The result follows the usual raw lease restore.
pub fn selectMenuWithOwnedCancel(a: Allocator, io: Io, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize, layout: Layout, bindings: PickerKeys) !OwnedPickerExit {
    switch (layout) {
        .flat, .tree, .tree_with_filter => {},
        else => return error.InvalidPickerSelection,
    }
    if (bindings.transcript != null or bindings.startup_save != null or bindings.editable_saved != null)
        return error.InvalidPickerSelection;
    var cancelled = false;
    if (try selectMenuImpl(a, io, reader, title, labels, initial, layout, bindings, &cancelled, false, null, null)) |choice|
        return .{ .selected = choice };
    return if (cancelled) .cancelled else .closed;
}

/// The ordinary owned tree's internal summary question is the only flat
/// picker with this standalone-Escape cancellation path. Other flat menus,
/// parked pickers and the existing fork route keep their previous semantics.
pub fn selectOwnedBranchSummaryQuestion(a: Allocator, io: Io, reader: *Io.Reader, moves: keymap.PickerMoveBindings, timeout_ms: ?u16, cancelled: *bool) !?usize {
    cancelled.* = false;
    return selectMenuImpl(a, io, reader, "Summarize branch? (configured callback)", &.{
        "No summary", "Summarize", "Summarize with custom prompt",
    }, 0, .flat, .{ .moves = moves }, cancelled, false, null, timeout_ms);
}

fn selectMenuImpl(a: Allocator, io: Io, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize, layout: Layout, bindings: PickerKeys, cancelled: ?*bool, fork_newest_matching: bool, fork_escape_timeout_ms: ?u16, summary_question_escape_timeout_ms: ?u16) !?usize {
    if (bindings.startup_save) |save| {
        const expected: keymap.StartupSave = switch (layout) {
            .model_select, .models => .@"app.models.save",
            .flat => .@"app.thinking.save",
            else => return error.InvalidPickerSelection,
        };
        if (bindings.transcript != null or save.action != expected) return error.InvalidPickerSelection;
        save.selected.* = false;
    }
    if (bindings.transcript != null and layout != .flat) return error.InvalidPickerSelection;
    if ((bindings.transcript_search or bindings.transcript_wheel != null) and bindings.transcript == null)
        return error.InvalidPickerSelection;
    if (bindings.transcript_prompts.len != 0 and (bindings.transcript == null or bindings.transcript_prompts.len != labels.len))
        return error.InvalidPickerSelection;
    if (bindings.transcript_paint_ends) |ends| {
        if (bindings.transcript == null or ends.len != labels.len or ends.len > 512)
            return error.InvalidPickerSelection;
        for (labels, ends) |label, end| {
            if (end > label.len or (end < label.len and label[end] & 0xc0 == 0x80))
                return error.InvalidPickerSelection;
        }
    }
    if (bindings.transcript_originals) |bodies| {
        if (bindings.transcript == null or bodies.len != labels.len or bodies.len > 512)
            return error.InvalidPickerSelection;
    }
    const tree = switch (layout) {
        .tree => |nodes| nodes,
        .tree_with_filter => |selection| selection.nodes,
        else => null,
    };
    if (bindings.direct_tree_filter_toggles and tree == null) return error.InvalidPickerSelection;
    if (bindings.tree_copy) |copy| {
        if (tree == null) return error.InvalidPickerSelection;
        copy.selected.* = false;
    }
    if (bindings.editable_tree) |edit| {
        if (tree == null or edit.rows.len != labels.len or @intFromPtr(edit.rows.ptr) != @intFromPtr(labels.ptr)) return error.InvalidPickerTree;
    }
    const configured_tree = layout == .tree_with_filter;
    const saved = if (layout == .saved) layout.saved.rows else null;
    if (saved) |rows| if (rows.len != labels.len) return error.InvalidPickerSelection;
    if (bindings.editable_saved) |edit| {
        if (saved == null or edit.rows.len != labels.len or @intFromPtr(edit.rows.ptr) != @intFromPtr(labels.ptr))
            return error.InvalidPickerSelection;
    }
    const checked = switch (layout) {
        .checklist => layout.checklist,
        .models => layout.models.enabled,
        else => null,
    };
    const order = if (layout == .models) layout.models.order else null;
    if (order) |rows| {
        if (rows.len != labels.len) return error.InvalidPickerSelection;
        const seen = try a.alloc(bool, rows.len);
        defer a.free(seen);
        @memset(seen, false);
        for (rows) |i| {
            if (i >= seen.len or seen[i]) return error.InvalidPickerSelection;
            seen[i] = true;
        }
    }
    if (checked) |marks| if (marks.len != labels.len) return error.InvalidPickerSelection;
    if (tree) |nodes| {
        if (nodes.len != labels.len) return error.InvalidPickerTree;
        for (nodes, 0..) |*node, i| {
            if (node.end <= i or node.end > nodes.len) return error.InvalidPickerTree;
            if (node.parent) |p| if (p >= i or nodes[p].end < node.end) return error.InvalidPickerTree;
            node.folded = false;
        }
    }
    if (labels.len == 0) {
        try render.printLine(io, "No matching entries.");
        return null;
    }
    const matches = try a.alloc(usize, labels.len);
    defer a.free(matches);
    const branch_view = try a.alloc(VisibleBranch, if (tree != null) labels.len else 0);
    defer a.free(branch_view);
    const projected_folds: []bool = if (bindings.direct_tree_filter_toggles and labels.len <= projected_fold_cap)
        try a.alloc(bool, labels.len)
    else
        &.{};
    defer if (projected_folds.len != 0) a.free(projected_folds);
    const model_items = switch (layout) {
        .model_select => layout.model_select,
        .models => layout.models.items,
        else => null,
    };
    if (model_items) |items| {
        if (items.len != labels.len or items.len > model_search.max_items) return error.InvalidPickerSelection;
    }
    const scratch = try a.alloc(model_search.Hit, if (model_items != null) labels.len else 0);
    defer a.free(scratch);
    var menu = Menu{
        .labels = labels,
        .matches = matches,
        .tree = tree,
        .branch_view = branch_view,
        .projected_folds = projected_folds,
        .initial_mode = if (configured_tree) layout.tree_with_filter.initial else .all,
        .configured_tree = configured_tree,
        .checked = checked,
        .saved = saved,
        .resume_keys = if (layout == .saved) layout.saved.keys else .{},
        .editable_saved = bindings.editable_saved,
        .tree_keys = bindings.tree,
        .direct_tree_filter_toggles = bindings.direct_tree_filter_toggles,
        .owned_tree_all_toggle = bindings.owned_tree_all_toggle and bindings.direct_tree_filter_toggles and cancelled == null,
        .tree_editor_pages = if (bindings.owned_tree_all_toggle and bindings.direct_tree_filter_toggles and cancelled == null) bindings.tree_editor_pages else null,
        .tree_query_delete = if (bindings.owned_tree_all_toggle and bindings.direct_tree_filter_toggles and cancelled == null) bindings.tree_query_delete else null,
        .editable_tree = bindings.editable_tree,
        .picker_moves = bindings.moves,
        .transcript_moves = bindings.transcript,
        .transcript_prompts = bindings.transcript_prompts,
        .transcript_paint_ends = bindings.transcript_paint_ends,
        .transcript_originals = bindings.transcript_originals,
        .transcript_scrollbar = bindings.transcript_scrollbar,
        .transcript_search = bindings.transcript_search,
        .transcript_wheel = bindings.transcript_wheel,
        .transcript_wheel_accelerate = bindings.transcript_wheel_accelerate,
        .model_scope_keys = if (layout == .models) layout.models.keys else .{},
        .startup_save = bindings.startup_save,
        .owned_cancelled = cancelled,
        .fork_newest_matching = fork_newest_matching,
        .fork_escape_timeout_ms = fork_escape_timeout_ms,
        .tree_escape_timeout_ms = if (tree != null and bindings.owned_tree_all_toggle and cancelled == null) bindings.tree_escape_timeout_ms else null,
        .summary_question_escape_timeout_ms = summary_question_escape_timeout_ms,
        .tree_copy = bindings.tree_copy,
        .can_thread = layout == .saved and layout.saved.can_thread,
        .initial_threaded = layout == .saved and layout.saved.can_thread,
        .order = order,
        .model_items = model_items,
        .model_scratch = scratch,
    };
    defer if (menu.threads) |rows| a.free(rows);
    const keyboard = Keyboard.enter(io) orelse return error.PickerUnavailable;
    menu.owned_wrapped_idle = tty.idle_composer_resize and bindings.owned_wrapped_idle and menu.transcript_originals != null;
    menu.terminal_rows = keyboard.rows;
    menu.page = menu.pageFor(keyboard.rows);
    return runPickerTerminal(keyboard, PickerTerminalUI{
        .a = a,
        .io = io,
        .reader = reader,
        .title = title,
        .initial = initial,
        .width = keyboard.columns,
        .menu = &menu,
    }, menu.transcript_wheel != null);
}

const PickerTerminalUI = struct {
    a: Allocator,
    io: Io,
    reader: *Io.Reader,
    title: []const u8,
    initial: usize,
    width: usize,
    menu: *Menu,

    fn paint(self: PickerTerminalUI) !void {
        const menu = self.menu;
        try render.printLine(self.io, self.title);
        if (menu.order != null) try menu.printModelScopeKeys(self.a, self.io, self.width);
        if (menu.saved != null) try menu.printResumeKeys(self.a, self.io, self.width);
        if (menu.tree != null) {
            try render.printLine(self.io, "Left fold/parent | Right expand/child | * active tip");
            try menu.printTreeKeys(self.a, self.io, self.width);
            try menu.printTreeCopyKeys(self.a, self.io, self.width);
        }
        try menu.printSaveKeys(self.a, self.io, self.width);
        const footer = if (menu.order != null)
            (if (menu.scopeControlSApplies()) "Type to filter | Space toggle | Enter/Ctrl+S apply | Ctrl+C cancel" else "Type to filter | Space toggle | Enter apply | Ctrl+C cancel")
        else if (menu.checked != null)
            "Filter | Space toggle | Ctrl+A all | Ctrl+X none | Enter apply | Ctrl+C cancel"
        else if (menu.editable_tree != null and menu.tree_keys.isDefault())
            "Filter | Shift+L (encoded) edit label | Enter select | Ctrl+C cancel"
        else if (menu.picker_moves.isDefault())
            "Type to filter | Up/Down | Enter select | Ctrl+C cancel"
        else
            "Type to filter | Configured picker keys | Enter select | Ctrl+C cancel";
        try Menu.hintLine(self.io, self.width, footer);
    }

    fn enableMouse(self: PickerTerminalUI) !void {
        try render.writeAll(self.io, "\x1b[?1000h\x1b[?1006h");
    }

    fn disableMouse(self: PickerTerminalUI) !void {
        try render.writeAll(self.io, "\x1b[?1006l\x1b[?1000l");
    }

    fn choose(self: PickerTerminalUI) !?usize {
        return self.menu.choose(self.a, self.reader, self.io, self.width, self.initial);
    }

    fn finish(self: PickerTerminalUI) !void {
        try render.writeAll(self.io, "\n");
    }
};

fn pickerTerminalBody(ui: anytype, wants_mouse: bool, mouse_attempted: *bool) !?usize {
    try ui.paint();
    if (wants_mouse) {
        // A failed enable might have partially written the control sequence.
        // From the first enable attempt onward, cleanup owns one disable.
        mouse_attempted.* = true;
        try ui.enableMouse();
    }
    return ui.choose();
}

// The acquired keyboard belongs to this single exit boundary. Capture all
// body errors, clean up admitted mouse mode before restoring the keyboard,
// and never perform another terminal operation after restoration fails.
fn runPickerTerminal(keyboard: anytype, ui: anytype, wants_mouse: bool) !?usize {
    var mouse_attempted = false;
    const answer = pickerTerminalBody(ui, wants_mouse, &mouse_attempted);
    const mouse_cleanup: anyerror!void = if (mouse_attempted) ui.disableMouse() else {};
    keyboard.restore() catch return error.TerminalRestoreFailed;
    const choice = try answer;
    try mouse_cleanup;
    try ui.finish();
    return choice;
}

test "shared picker restores once after body and mouse failures with fatal precedence" {
    const t = std.testing;
    const Event = enum { paint, enable_mouse, choose, disable_mouse, restore, finish };
    const Mode = enum { normal, paint_failed, enable_failed, read_failed, nested_fatal };
    const Trace = struct {
        events: [8]Event = undefined,
        len: usize = 0,

        fn record(self: *@This(), event: Event) void {
            self.events[self.len] = event;
            self.len += 1;
        }
    };
    const FakeKeyboard = struct {
        trace: *Trace,
        fails: bool,

        fn restore(self: @This()) !void {
            self.trace.record(.restore);
            if (self.fails) return error.FictionalTerminalRestoreFailed;
        }
    };
    const Fixture = struct {
        trace: *Trace,
        mode: Mode,
        selected: ?usize,
        cleanup_fails: bool,
        finish_fails: bool,

        fn paint(self: *@This()) !void {
            self.trace.record(.paint);
            if (self.mode == .paint_failed) return error.WriteFailed;
        }

        fn enableMouse(self: *@This()) !void {
            self.trace.record(.enable_mouse);
            if (self.mode == .enable_failed) return error.WriteFailed;
        }

        fn choose(self: *@This()) !?usize {
            self.trace.record(.choose);
            if (self.mode == .read_failed) return error.ReadFailed;
            if (self.mode == .nested_fatal) return error.TerminalRestoreFailed;
            return self.selected;
        }

        fn disableMouse(self: *@This()) !void {
            self.trace.record(.disable_mouse);
            if (self.cleanup_fails) return error.WriteFailed;
        }

        fn finish(self: *@This()) !void {
            self.trace.record(.finish);
            if (self.finish_fails) return error.WriteFailed;
        }
    };
    const Case = struct {
        mouse: bool = false,
        mode: Mode = .normal,
        selected: ?usize = 2,
        cleanup_fails: bool = false,
        finish_fails: bool = false,
        prefix: []const Event,
        expects_finish: bool = false,
        expected_error: ?anyerror = null,
    };
    for ([_]Case{
        .{ .prefix = &.{ .paint, .choose }, .expects_finish = true },
        .{ .selected = null, .prefix = &.{ .paint, .choose }, .expects_finish = true },
        .{ .mode = .paint_failed, .prefix = &.{.paint}, .expected_error = error.WriteFailed },
        .{ .mode = .read_failed, .prefix = &.{ .paint, .choose }, .expected_error = error.ReadFailed },
        .{ .mode = .nested_fatal, .prefix = &.{ .paint, .choose }, .expected_error = error.TerminalRestoreFailed },
        .{ .mouse = true, .prefix = &.{ .paint, .enable_mouse, .choose, .disable_mouse }, .expects_finish = true },
        .{ .mouse = true, .selected = null, .prefix = &.{ .paint, .enable_mouse, .choose, .disable_mouse }, .expects_finish = true },
        .{ .mouse = true, .mode = .paint_failed, .prefix = &.{.paint}, .expected_error = error.WriteFailed },
        .{ .mouse = true, .mode = .enable_failed, .prefix = &.{ .paint, .enable_mouse, .disable_mouse }, .expected_error = error.WriteFailed },
        .{ .mouse = true, .mode = .enable_failed, .cleanup_fails = true, .prefix = &.{ .paint, .enable_mouse, .disable_mouse }, .expected_error = error.WriteFailed },
        .{ .mouse = true, .mode = .read_failed, .prefix = &.{ .paint, .enable_mouse, .choose, .disable_mouse }, .expected_error = error.ReadFailed },
        .{ .mouse = true, .mode = .read_failed, .cleanup_fails = true, .prefix = &.{ .paint, .enable_mouse, .choose, .disable_mouse }, .expected_error = error.ReadFailed },
        .{ .mouse = true, .cleanup_fails = true, .prefix = &.{ .paint, .enable_mouse, .choose, .disable_mouse }, .expected_error = error.WriteFailed },
        .{ .mouse = true, .mode = .nested_fatal, .cleanup_fails = true, .prefix = &.{ .paint, .enable_mouse, .choose, .disable_mouse }, .expected_error = error.TerminalRestoreFailed },
        .{ .mouse = true, .finish_fails = true, .prefix = &.{ .paint, .enable_mouse, .choose, .disable_mouse }, .expects_finish = true, .expected_error = error.WriteFailed },
    }) |scenario| {
        for ([_]bool{ false, true }) |restore_fails| {
            var trace: Trace = .{};
            var fixture: Fixture = .{
                .trace = &trace,
                .mode = scenario.mode,
                .selected = scenario.selected,
                .cleanup_fails = scenario.cleanup_fails,
                .finish_fails = scenario.finish_fails,
            };
            const outcome = runPickerTerminal(FakeKeyboard{ .trace = &trace, .fails = restore_fails }, &fixture, scenario.mouse);
            if (restore_fails) {
                try t.expectError(error.TerminalRestoreFailed, outcome);
            } else if (scenario.expected_error) |err| {
                try t.expectError(err, outcome);
            } else {
                try t.expectEqual(scenario.selected, try outcome);
            }
            const finishes = !restore_fails and scenario.expects_finish;
            try t.expectEqual(scenario.prefix.len + 1 + @as(usize, @intFromBool(finishes)), trace.len);
            try t.expectEqualSlices(Event, scenario.prefix, trace.events[0..scenario.prefix.len]);
            try t.expectEqual(Event.restore, trace.events[scenario.prefix.len]);
            if (finishes) try t.expectEqual(Event.finish, trace.events[scenario.prefix.len + 1]);
        }
    }
}

test "owned picker receipt distinguishes cancel from copy selection and raw close" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = try keymap.Bindings.parse(a, "{\"tui.select.cancel\":\"f9\",\"app.message.copy\":\"f6\"}");
    const cancel = "\x1b[20~";
    const copy = "\x1b[17~";
    for ([_]struct {
        keys: []const u8,
        row: ?usize = null,
        tree: bool = true,
        cancelled: bool = false,
        copied: bool = false,
    }{
        .{ .keys = "root" ++ cancel ++ "\rZ", .row = 0 },
        .{ .keys = "root" ++ cancel ++ cancel ++ "Z", .cancelled = true },
        .{ .keys = copy ++ "Z", .row = 0, .copied = true },
        .{ .keys = "\rZ", .row = 0 },
        .{ .keys = "\x03Z", .cancelled = true },
        .{ .keys = "\x04Z", .tree = false },
    }) |case| {
        var nodes = [_]Node{.{ .parent = null, .end = 1 }};
        var matches: [1]usize = undefined;
        var did_cancel = false;
        var did_copy = false;
        var menu: Menu = .{
            .labels = &.{"root"},
            .matches = &matches,
            .tree = if (case.tree) &nodes else null,
            .picker_moves = map.picker_moves,
            .tree_copy = if (case.tree) .{ .bindings = &map, .selected = &did_copy } else null,
            .direct_tree_filter_toggles = case.tree,
            .owned_cancelled = &did_cancel,
        };
        var input = Io.Reader.fixed(case.keys);
        try t.expectEqual(case.row, try menu.choose(a, &input, null, 80, 0));
        try t.expectEqual(case.cancelled, did_cancel);
        try t.expectEqual(case.copied, did_copy);
        try t.expectEqual(@as(u8, 'Z'), try input.takeByte());
    }
}

test "wrapped transcript uses only the selected original and clears every current body slot" {
    const t = std.testing;
    const labels = [_][]const u8{ "case A", "case B" };
    const bodies = [_][]const u8{ "A-current-once\nA-old-second\nA-old-third", "B-only E\u{301}  " };
    var matches: [2]usize = undefined;
    var menu: Menu = .{ .labels = &labels, .matches = &matches, .transcript_originals = &bodies };
    menu.filter();
    const size: transcript_view.Geometry = .{ .columns = 40, .rows = 12 };
    const layout = menu.wrappedLayout(size);
    try t.expectEqual(@as(usize, 3), layout.body);
    var old_buffer: [1024]u8 = undefined;
    var old = Io.Writer.fixed(&old_buffer);
    menu.transcript_scroll.select(menu.selectedTranscript());
    const before = menu.wrappedPlan(size, layout, .{}).frame;
    try Menu.drawTranscriptPane(&old, before);
    try t.expect(std.mem.indexOf(u8, old.buffered(), "A-old-third") != null);

    menu.pos = 1;
    @memcpy(menu.query[0..4], "case");
    menu.len = 4;
    menu.editQuery();
    try t.expectEqual(@as(?usize, 1), menu.selectedTranscript());
    menu.transcript_scroll.select(menu.selectedTranscript());
    var current_buffer: [1024]u8 = undefined;
    var current = Io.Writer.fixed(&current_buffer);
    const now = menu.wrappedPlan(size, layout, .{}).frame;
    try Menu.drawTranscriptPane(&current, now);
    try t.expectEqualStrings(
        "\n\r\x1b[2K  Excerpt\n\r\x1b[2K  B-only E\u{301}  \n\r\x1b[2K  \n\r\x1b[2K  ",
        current.buffered(),
    );
    // Prior allowed cells remain historical evidence only. Each unoccupied
    // row in the new frame is cleared, not mistaken for A's wrapped tail.
    try t.expect(std.mem.indexOf(u8, old.buffered(), "A-old-third") != null);
    try t.expect(std.mem.indexOf(u8, current.buffered(), "A-") == null);
    // Exercise the same typed formatter as the live picker. The bad
    // verification is deliberately a different rectangle, not an old row
    // substring taken from an earlier, wider display.
    var ledger: transcript_view.Footprint = .{};
    menu.page = layout.list;
    var composed_storage: [8192]u8 = undefined;
    var composed = Io.Writer.fixed(&composed_storage);
    const bound = menu.wrappedPlan(size, layout, ledger).frame;
    try menu.formatWrapped(&composed, bound);
    try t.expect(bound.verify(composed.buffered(), .{ .columns = size.columns - 1, .rows = size.rows }) == null);
    ledger.record(bound.verify(composed.buffered(), size).?);
    try t.expect(menu.wrappedPlan(size, layout, ledger) == .unchanged);
    ledger.invalidate(); // No surviving physical origin from a wait/loss.
    composed.end = 0;
    const recovered = menu.wrappedPlan(size, layout, ledger).frame;
    try menu.formatWrapped(&composed, recovered);
    try t.expect(std.mem.startsWith(u8, composed.buffered(), "\r\n\r\x1b[2K"));
    try t.expect(recovered.verify(composed.buffered(), size) != null);
    menu.query[0] = 'z';
    menu.len = 1;
    menu.editQuery();
    menu.transcript_scroll.select(menu.selectedTranscript());
    current.end = 0;
    const none = menu.wrappedPlan(size, layout, .{}).frame;
    try Menu.drawTranscriptPane(&current, none);
    try t.expect(std.mem.indexOf(u8, current.buffered(), "No fitted excerpt") != null);
    try t.expect(std.mem.indexOf(u8, current.buffered(), "B-only") == null);
}

test "native direct tree filters reset folds toggle to default and keep original rows" {
    const t = std.testing;
    const labels = [_][]const u8{ "root", "tool", "labeled", "metadata", "empty", "user", "active" };
    const original = [_]Node{
        .{ .parent = null, .end = 6, .folded = true, .user_turn = true },
        .{ .parent = 0, .end = 2, .tool_result = true },
        .{ .parent = 0, .end = 3, .labeled = true },
        .{ .parent = 0, .end = 4, .bookkeeping = true },
        .{ .parent = 0, .end = 5, .labeled = true, .empty_assistant = true },
        .{ .parent = 0, .end = 6, .user_turn = true },
        .{ .parent = null, .end = 7 },
    };
    var nodes = original;
    var matches: [labels.len]usize = undefined;
    var menu: Menu = .{ .labels = &labels, .matches = &matches, .tree = &nodes, .direct_tree_filter_toggles = true };
    menu.filter();
    try t.expectEqualSlices(usize, &.{ 0, 6 }, menu.matches[0..menu.count]);

    try t.expect(menu.treeShortcut(.@"ctrl+t"));
    try t.expectEqual(Filter.no_tools, menu.mode);
    try t.expectEqualSlices(usize, &.{ 0, 2, 5, 6 }, menu.matches[0..menu.count]);
    menu.pos = 1; // The original labeled row, not its filtered index.
    try t.expect(menu.treeShortcut(.@"ctrl+t"));
    try t.expectEqual(Filter.default, menu.mode);
    try t.expectEqualSlices(usize, &.{ 0, 1, 2, 5, 6 }, menu.matches[0..menu.count]);
    try t.expectEqual(@as(usize, 2), menu.matches[menu.pos]);

    nodes[0].folded = true;
    try t.expect(menu.treeShortcut(.@"ctrl+l"));
    try t.expectEqual(Filter.labeled, menu.mode);
    try t.expectEqualSlices(usize, &.{2}, menu.matches[0..menu.count]);
    try t.expect(menu.treeShortcut(.@"ctrl+l"));
    try t.expectEqual(Filter.default, menu.mode);
    try t.expectEqualSlices(usize, &.{ 0, 1, 2, 5, 6 }, menu.matches[0..menu.count]);
    try t.expectEqual(@as(usize, 2), menu.matches[menu.pos]);
    for (nodes, original) |row, prior| {
        var expected = prior;
        expected.folded = false;
        try t.expectEqualDeep(expected, row);
    }

    try t.expect(menu.treeShortcut(.@"ctrl+u"));
    try t.expectEqual(Filter.users, menu.mode);
    try t.expect(menu.direct_tree_filter_active);
    try t.expect(menu.treeShortcut(.@"ctrl+u"));
    try t.expectEqual(Filter.default, menu.mode);

    var legacy_nodes = original;
    var legacy_matches: [labels.len]usize = undefined;
    var legacy: Menu = .{ .labels = &labels, .matches = &legacy_matches, .tree = &legacy_nodes };
    legacy.filter();
    try t.expect(legacy.treeShortcut(.@"ctrl+l"));
    try t.expect(legacy.treeShortcut(.@"ctrl+l"));
    try t.expectEqual(Filter.labeled, legacy.mode);
    try t.expect(legacy_nodes[0].folded);

    var flat: Menu = .{ .labels = &labels, .matches = &legacy_matches };
    try t.expect(!flat.treeShortcut(.@"ctrl+t"));
    try t.expect(!flat.treeShortcut(.@"ctrl+l"));
}

test "native tree Default and User Only preserve search and selected original while cancel owns clearing" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const labels: []const []const u8 = &.{ "needle root", "needle assistant", "needle user", "active tail", "needle bookkeeping" };
    const original = [_]Node{
        .{ .parent = null, .end = 5, .user_turn = true, .folded = true },
        .{ .parent = 0, .end = 5 },
        .{ .parent = 1, .end = 3, .user_turn = true },
        .{ .parent = 1, .end = 4 },
        .{ .parent = 1, .end = 5, .bookkeeping = true },
    };
    const selected_query = "needle\x1b[B\x1b[B";
    const aliases = "{\"app.tree.filter.userOnly\":[\"f2\",\"f3\"],\"app.tree.filter.default\":[\"f5\",\"f6\"],\"tui.select.cancel\":\"f8\"}";
    const disabled = "{\"app.tree.filter.userOnly\":[],\"app.tree.filter.default\":[]}";
    for ([_]struct {
        keys: []const u8,
        config: []const u8 = "{}",
        query: []const u8 = "needle",
        wanted: ?usize = 2,
        mode: Filter = .default,
        count: usize = 3,
        expanded: bool = true,
        strict: bool = true,
        compatible: bool = true,
    }{
        .{ .keys = selected_query ++ "\x04\r" },
        .{ .keys = selected_query ++ "\x15\r", .mode = .users, .count = 2 },
        .{ .keys = selected_query ++ "\x15\x15\r" },
        .{ .keys = selected_query ++ "\x1b[117;5u\x1b[117;5u\r" },
        .{ .keys = selected_query ++ "\x04\x15\x1b[12~\x1b[13~\r", .config = aliases },
        .{ .keys = selected_query ++ "\x1b[12~\x1b[15~\r", .config = aliases },
        .{ .keys = selected_query ++ "\x04\x15\x1b[12~\x1b[15~\r", .config = disabled, .mode = .all, .count = 4, .expanded = false, .strict = false },
        .{ .keys = selected_query ++ "\x1b[19~\r", .config = aliases, .query = "", .mode = .all, .count = 5, .strict = false },
        .{ .keys = selected_query ++ "\x1b[12~\x1b[19~\r", .config = aliases, .query = "", .mode = .users, .count = 2 },
        .{ .keys = selected_query ++ "\x1b[19~\x1b[19~Z", .config = aliases, .query = "", .mode = .all, .count = 5, .strict = false, .wanted = null },
        .{ .keys = selected_query ++ "\x03Z", .mode = .all, .count = 4, .expanded = false, .strict = false, .wanted = null },
        .{ .keys = selected_query ++ "\x04Z", .mode = .all, .count = 4, .expanded = false, .strict = false, .wanted = null, .compatible = false },
        .{ .keys = selected_query ++ "\x15\r", .query = "", .mode = .all, .count = 1, .expanded = false, .strict = false, .wanted = 0, .compatible = false },
    }) |scenario| {
        const bindings = try keymap.Bindings.parse(a, scenario.config);
        var nodes = original;
        var matches: [labels.len]usize = undefined;
        var menu: Menu = .{
            .labels = labels,
            .matches = &matches,
            .tree = &nodes,
            .tree_keys = bindings.tree_keys,
            .picker_moves = bindings.picker_moves,
            .direct_tree_filter_toggles = scenario.compatible,
        };
        var input = Io.Reader.fixed(scenario.keys);
        try t.expectEqual(scenario.wanted, try menu.choose(a, &input, null, 80, 0));
        try t.expectEqual(scenario.mode, menu.mode);
        try t.expectEqual(scenario.count, menu.count);
        try t.expectEqualStrings(scenario.query, menu.query[0..menu.len]);
        try t.expectEqual(!scenario.expanded, nodes[0].folded);
        try t.expectEqual(scenario.strict, menu.direct_tree_filter_active);
        if (scenario.wanted == null) {
            try t.expectEqual(@as(u8, 'Z'), try input.takeByte());
        }
    }
}

test "tree label edits retain the original or choose the next surviving preorder row" {
    const t = std.testing;
    const old_stamp = "2026-12-19T00:00:00.000Z".*;
    const labels_before = [_][]const u8{ "root tagged", "folded branch", "hidden child", "middle tagged sole-needle", "between unrelated", "last tagged" };
    const nodes_before = [_]Node{
        .{ .parent = null, .end = 5, .labeled = true, .label_stamp = old_stamp },
        .{ .parent = 0, .end = 3, .folded = true },
        .{ .parent = 1, .end = 3 },
        .{ .parent = 0, .end = 4, .labeled = true, .label_stamp = old_stamp },
        .{ .parent = 0, .end = 5 },
        .{ .parent = null, .end = 6, .labeled = true, .label_stamp = old_stamp },
    };
    const Fixture = struct {
        const stamp = "2026-12-20T00:00:00.000Z".*;
        expected_value: ?[]const u8,
        replacement: []const u8,
        refuse: bool,
        asked: ?usize = null,
        applied: ?usize = null,
        calls: usize = 0,
        matches_value: bool = false,
        committed: bool = false,

        fn current(context: *anyopaque, row: usize) ?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.asked = row;
            return "owned label";
        }

        fn apply(context: *anyopaque, row: usize, value: ?[]const u8) anyerror!TreeLabelEditor.Result {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.applied = row;
            self.calls += 1;
            self.matches_value = if (self.expected_value) |expected|
                if (value) |received| std.mem.eql(u8, expected, received) else false
            else
                value == null;
            if (!self.matches_value or self.refuse) return error.FixtureRefusal;
            self.committed = true;
            return .{ .row_text = self.replacement, .stamp = if (value != null) stamp else null };
        }
    };
    const Outcome = enum { accepted, refused, cancelled, unchanged, rejected };
    const scenarios = [_]struct {
        row: usize = 3,
        mode: Filter = .labeled,
        query: []const u8 = "",
        keys: []const u8 = "\x15\rZ",
        value: ?[]const u8 = null,
        replacement: []const u8 = "renamed excerpt",
        outcome: Outcome = .accepted,
        visible: []const usize,
        focus: ?usize,
    }{
        .{ .visible = &.{ 0, 5 }, .focus = 5 },
        .{ .row = 5, .visible = &.{ 0, 3 }, .focus = 3 },
        .{ .mode = .all, .query = "tagged", .keys = "\x15new label\rZ", .value = "new label", .visible = &.{ 0, 5 }, .focus = 5 },
        .{ .mode = .all, .query = "sole-needle", .keys = "\x15new label\rZ", .value = "new label", .visible = &.{}, .focus = null },
        .{ .mode = .all, .query = "tagged", .keys = "\x15new label\rZ", .value = "new label", .replacement = "middle tagged revision", .visible = &.{ 0, 3, 5 }, .focus = 3 },
        .{ .mode = .default, .visible = &.{ 0, 1, 3, 4, 5 }, .focus = 3 },
        .{ .outcome = .refused, .visible = &.{ 0, 3, 5 }, .focus = 3 },
        .{ .keys = "\x15new label\x03Z", .outcome = .cancelled, .visible = &.{ 0, 3, 5 }, .focus = 3 },
        .{ .keys = "\rZ", .outcome = .unchanged, .visible = &.{ 0, 3, 5 }, .focus = 3 },
        .{ .keys = "\x0b\rZ", .outcome = .rejected, .visible = &.{ 0, 3, 5 }, .focus = 3 },
    };
    for (scenarios) |scenario| {
        var labels = labels_before;
        var nodes = nodes_before;
        var indices: [labels_before.len]usize = undefined;
        var fixture: Fixture = .{
            .expected_value = scenario.value,
            .replacement = scenario.replacement,
            .refuse = scenario.outcome == .refused,
        };
        const direct = scenario.mode == .labeled;
        var menu: Menu = .{
            .labels = &labels,
            .matches = &indices,
            .tree = &nodes,
            .editable_tree = .{ .context = &fixture, .rows = &labels, .current = Fixture.current, .apply = Fixture.apply },
            .mode = scenario.mode,
            .initial_mode = .default,
            .configured_tree = true,
            .direct_tree_filter_toggles = true,
            .direct_tree_filter_active = direct,
            .show_label_times = true,
        };
        @memcpy(menu.query[0..scenario.query.len], scenario.query);
        menu.len = scenario.query.len;
        menu.filter();
        menu.pos = std.mem.indexOfScalar(usize, menu.matches[0..menu.count], scenario.row) orelse return error.MissingFixture;
        var reader = Io.Reader.fixed(scenario.keys);
        try menu.editLabel(t.allocator, &reader, null, 80);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());

        const accept = scenario.outcome == .accepted;
        const attempt = accept or scenario.outcome == .refused;
        try t.expectEqual(@as(?usize, scenario.row), fixture.asked);
        try t.expectEqual(@as(usize, @intFromBool(attempt)), fixture.calls);
        try t.expectEqual(if (attempt) @as(?usize, scenario.row) else null, fixture.applied);
        try t.expectEqual(attempt, fixture.matches_value);
        try t.expectEqual(accept, fixture.committed);
        try t.expectEqualSlices(usize, scenario.visible, menu.matches[0..menu.count]);
        try t.expectEqual(scenario.focus, if (menu.count != 0) menu.matches[menu.pos] else null);
        if (menu.count == 0) try t.expectEqual(@as(usize, 0), menu.pos);

        try t.expectEqual(scenario.mode, menu.mode);
        try t.expectEqual(Filter.default, menu.initial_mode);
        try t.expect(menu.configured_tree and menu.direct_tree_filter_toggles and menu.show_label_times);
        try t.expectEqual(direct, menu.direct_tree_filter_active);
        try t.expectEqualStrings(scenario.query, menu.query[0..menu.len]);
        for (nodes, nodes_before, labels, labels_before, 0..) |node, prior, label, prior_label, row| {
            var expected = prior;
            if (accept and row == scenario.row) {
                expected.labeled = scenario.value != null;
                expected.label_stamp = if (scenario.value != null) Fixture.stamp else null;
            }
            try t.expectEqualDeep(expected, node);
            try t.expectEqualStrings(if (accept and row == scenario.row) scenario.replacement else prior_label, label);
        }
    }
}

test "label timestamps use validated display-only UTC text and fit narrow views" {
    const t = std.testing;
    var scratch: [32]u8 = undefined;
    const stamp = "2026-01-02T13:00:10.123Z";
    try t.expectEqualStrings("- 2026-01-02T13:00:10.123Z ", try Menu.labelTimeGutter(&scratch, "- ", stamp, 80));
    try t.expectEqualStrings("- 13:00Z ", try Menu.labelTimeGutter(&scratch, "- ", stamp, 44));
    try t.expectEqualStrings("- ", try Menu.labelTimeGutter(&scratch, "- ", stamp, 24));
    var invalid = stamp.*;
    invalid[0] = 0x1b;
    try t.expectEqualStrings("- ", try Menu.labelTimeGutter(&scratch, "- ", &invalid, 80));
}

test "picker movement remapping consumes removed physical arrows and leaves cancel unchanged" {
    const t = std.testing;
    var indices: [5]usize = undefined;
    var map: keymap.PickerMoveBindings = .{};
    map.values[@intFromEnum(Key.up)] = null;
    map.values[@intFromEnum(Key.f3)] = .@"tui.select.up";
    map.values[@intFromEnum(Key.f4)] = .@"tui.select.pageUp";
    var menu: Menu = .{
        .labels = &.{ "first", "second", "third", "fourth", "last" },
        .matches = &indices,
        .picker_moves = map,
    };
    var pick = Io.Reader.fixed("\x1b[A\x1b[13~\r");
    try t.expectEqual(@as(?usize, 3), try menu.choose(t.allocator, &pick, null, 80, 4));
    var page = Io.Reader.fixed("\x1b[14~\r");
    try t.expectEqual(@as(?usize, 1), try menu.choose(t.allocator, &page, null, 80, 4));
    var cancel = Io.Reader.fixed("\x1b[13~\x03");
    try t.expectEqual(@as(?usize, null), try menu.choose(t.allocator, &cancel, null, 80, 4));
}

test "scoped model keys act only on scratch matching rows and the explicit provider" {
    const t = std.testing;
    var flags = [_]bool{ true, true, false, true };
    var order = [_]usize{ 0, 1, 2, 3 };
    var matches: [flags.len]usize = undefined;
    var menu: Menu = .{
        .labels = &.{ "alpha discover", "keep other", "alpha beta", "keep last" },
        .matches = &matches,
        .checked = &flags,
        .order = &order,
    };
    @memcpy(menu.query[0..5], "alpha");
    menu.len = 5;
    menu.filter();
    try t.expectEqualSlices(usize, &.{ 0, 2 }, menu.matches[0..menu.count]);
    try t.expect(menu.modelScopeShortcut(.@"ctrl+x"));
    try t.expectEqualSlices(bool, &.{ false, true, false, true }, &flags);
    try t.expect(menu.modelScopeShortcut(.@"ctrl+a"));
    try t.expectEqualSlices(bool, &.{ true, true, true, true }, &flags);
    try t.expect(menu.modelScopeShortcut(.@"alt+down"));
    try t.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, &order);
    menu.len = 0;
    menu.filter();
    menu.pos = 2;
    try t.expect(menu.modelScopeShortcut(.@"alt+up"));
    try t.expectEqualSlices(usize, &.{ 0, 2, 1, 3 }, &order);
    try t.expect(menu.modelScopeShortcut(.@"ctrl+p"));
    try t.expectEqualSlices(bool, &.{ false, false, false, false }, &flags);
    try t.expect(menu.modelScopeShortcut(.@"ctrl+p"));
    try t.expectEqualSlices(bool, &.{ true, true, true, true }, &flags);
    menu.model_scope_keys.values[@intFromEnum(Key.@"ctrl+x")] = null;
    try t.expect(menu.modelScopeShortcut(.@"ctrl+x"));
    try t.expectEqualSlices(bool, &.{ true, true, true, true }, &flags);
    menu.order = null;
    try t.expect(!menu.modelScopeShortcut(.@"ctrl+p"));
}

test "owned tree branch keys fold only admitted search rows and preserve the selected original" {
    const t = std.testing;
    var settings_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer settings_arena.deinit();
    const bindings = try keymap.Bindings.parse(settings_arena.allocator(),
        \\{"app.tree.foldOrUp":"f7","app.tree.unfoldOrDown":"f8","tui.select.cancel":"f9"}
    );
    const disabled = try keymap.Bindings.parse(settings_arena.allocator(),
        \\{"app.tree.foldOrUp":[],"app.tree.unfoldOrDown":[]}
    );
    const labels = [_][]const u8{ "unmatched root", "probepeer", "probe segment", "unmatched bridge", "probe child" };
    const original = [_]Node{
        .{ .parent = null, .end = 5, .user_turn = true },
        .{ .parent = 0, .end = 2, .user_turn = true },
        .{ .parent = 0, .end = 5, .user_turn = true },
        .{ .parent = 2, .end = 5, .tool_result = true },
        .{ .parent = 3, .end = 5, .user_turn = true },
    };
    const focus = "probe\x1b[B";
    const fold_key = "\x1b[18~";
    const expand_key = "\x1b[19~";
    const hits: []const usize = &.{ 1, 2, 4 };
    const folded_hits: []const usize = &.{ 1, 2 };
    const arms = [_]struct {
        input: []const u8,
        visible: []const usize = hits,
        selected: usize = 2,
        query: []const u8 = "probe",
        mode: Filter = .all,
        initial_mode: Filter = .all,
        initial: usize = 0,
        projected: bool = false,
        owned: bool = true,
        unbound: bool = false,
    }{
        .{ .input = focus ++ fold_key, .visible = folded_hits, .projected = true },
        .{ .input = focus ++ fold_key ++ expand_key },
        .{ .input = focus ++ fold_key ++ "\x1b[C", .visible = folded_hits, .projected = true },
        .{ .input = focus ++ "\x1b[C", .selected = 4 },
        .{ .input = focus ++ fold_key ++ "\x7f", .query = "prob" },
        .{ .input = focus ++ fold_key ++ "p", .visible = &.{1}, .selected = 1, .query = "probep" },
        .{ .input = focus ++ fold_key ++ "\x14", .mode = .no_tools },
        .{ .input = focus ++ fold_key ++ "\x01", .visible = folded_hits, .projected = true },
        .{ .input = focus ++ fold_key ++ "\x1b[20~", .visible = &.{ 0, 1, 2, 3, 4 }, .query = "" },
        .{ .input = fold_key, .visible = &.{ 0, 1, 2 }, .query = "", .mode = .users, .initial_mode = .users, .initial = 2, .projected = true },
        .{ .input = fold_key ++ "\x7f", .visible = &.{ 0, 1, 2 }, .selected = 0, .query = "", .mode = .users, .initial_mode = .users, .initial = 2, .projected = true },
        .{ .input = focus ++ fold_key ++ "\x1b[1;5D" ++ expand_key ++ "\x1b[B", .selected = 4, .unbound = true },
        .{ .input = focus ++ fold_key, .owned = false },
        .{ .input = "\x04" ++ focus ++ fold_key, .visible = folded_hits, .mode = .default, .projected = true },
        .{ .input = "\x04" ++ focus ++ fold_key ++ "\x04", .mode = .default },
    };
    for (arms) |arm| {
        var nodes = original;
        var matches: [labels.len]usize = undefined;
        var view: [labels.len]VisibleBranch = undefined;
        var flags: [labels.len]bool = undefined;
        const keys = if (arm.unbound) disabled else bindings;
        var menu: Menu = .{
            .labels = &labels,
            .matches = &matches,
            .tree = &nodes,
            .branch_view = &view,
            .projected_folds = &flags,
            .tree_keys = keys.tree_keys,
            .picker_moves = keys.picker_moves,
            .initial_mode = arm.initial_mode,
            .direct_tree_filter_toggles = arm.owned,
        };
        const payload = try std.mem.concat(t.allocator, u8, &.{ arm.input, "\rZ" });
        defer t.allocator.free(payload);
        var reader = Io.Reader.fixed(payload);
        try t.expectEqual(@as(?usize, arm.selected), try menu.choose(t.allocator, &reader, null, 80, arm.initial));
        try t.expectEqualSlices(usize, arm.visible, menu.matches[0..menu.count]);
        try t.expectEqual(arm.mode, menu.mode);
        if (arm.mode == .default) try t.expect(menu.direct_tree_filter_active);
        try t.expectEqualStrings(arm.query, menu.query[0..menu.len]);
        for (flags, nodes, 0..) |flag, node, i| {
            try t.expectEqual(arm.projected and i == 2, flag);
            try t.expect(!node.folded);
        }
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());
    }
}

test "owned tree query keeps an explicitly moved original and never chooses hidden results" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = try keymap.Bindings.parse(a,
        \\{"app.message.copy":"f9","tui.select.cancel":"f8"}
    );
    const rebound = try keymap.Bindings.parse(a,
        \\{"app.message.copy":"f9","tui.select.down":"f6"}
    );
    const disabled = try keymap.Bindings.parse(a,
        \\{"app.message.copy":"f9","tui.select.down":[]}
    );
    const labels = [_][]const u8{
        "scan shared target loose",
        "scan shared ancient",
        "scan shared branch target",
        "scan shared mid",
        "scan shared leaf",
        "scan shared elsewhere near",
        "scan shared elsewhere far",
    };
    const original = [_]Node{
        .{ .parent = null, .end = 1 },
        .{ .parent = null, .end = 5, .user_turn = true },
        .{ .parent = 1, .end = 5 },
        .{ .parent = 2, .end = 5, .tool_result = true },
        .{ .parent = 3, .end = 5, .user_turn = true },
        .{ .parent = null, .end = 6 },
        .{ .parent = null, .end = 7 },
    };
    const all: []const usize = &.{ 0, 1, 2, 3, 4, 5, 6 };
    const focus = "scan" ++ ("\x1b[B" ** 4);
    const copy_key = "\x1b[20~";
    const cancel_key = "\x1b[19~";
    for ([_]struct {
        keys: []const u8,
        query: []const u8,
        picked: ?usize,
        hits: []const usize = all,
        bindings: ?*const keymap.Bindings = null,
        initial: usize = 0,
        owned: bool = true,
        copied: bool = false,
    }{
        .{ .keys = focus ++ " shared\r", .query = "scan shared", .picked = 4 },
        .{ .keys = focus ++ "!" ++ copy_key ++ "\r\x7f\r", .query = "scan", .picked = 4 },
        .{ .keys = focus ++ "!" ++ copy_key ++ "\r\x03", .query = "scan!", .picked = null, .hits = &.{} },
        .{ .keys = focus ++ " target\r", .query = "scan target", .picked = 2, .hits = &.{ 0, 2 } },
        .{ .keys = focus ++ " elsewhere\r", .query = "scan elsewhere", .picked = 5, .hits = &.{ 5, 6 } },
        .{ .keys = focus ++ "\x01 shared\r", .query = "scan shared", .picked = 0 },
        .{ .keys = focus ++ "!" ++ cancel_key ++ "\r", .query = "", .picked = 0 },
        .{ .keys = "scan\r", .query = "scan", .picked = 0, .initial = 4 },
        .{ .keys = "leaf\x1b[5~\x7f\x7f\x7f\r", .query = "l", .picked = 0, .hits = &.{ 0, 4, 5, 6 } },
        .{ .keys = "scan" ++ ("\x1b[17~" ** 4) ++ " shared\r", .query = "scan shared", .picked = 4, .bindings = &rebound },
        .{ .keys = focus ++ " shared\r", .query = "scan shared", .picked = 0, .bindings = &disabled },
        .{ .keys = focus ++ " shared\r", .query = "scan shared", .picked = 0, .owned = false },
        .{ .keys = focus ++ " shared" ++ copy_key, .query = "scan shared", .picked = 4, .copied = true },
    }) |scenario| {
        const bindings = scenario.bindings orelse &defaults;
        var rows = original;
        var matches: [labels.len]usize = undefined;
        var copied = false;
        var menu: Menu = .{
            .labels = &labels,
            .matches = &matches,
            .tree = &rows,
            .picker_moves = bindings.picker_moves,
            .tree_copy = .{ .bindings = bindings, .selected = &copied },
            .direct_tree_filter_toggles = scenario.owned,
        };
        const payload = try std.mem.concat(a, u8, &.{ scenario.keys, "Z" });
        var reader = Io.Reader.fixed(payload);
        try t.expectEqual(scenario.picked, try menu.choose(a, &reader, null, 80, scenario.initial));
        try t.expectEqual(scenario.copied, copied);
        try t.expectEqualStrings(scenario.query, menu.query[0..menu.len]);
        try t.expectEqualSlices(usize, scenario.hits, menu.matches[0..menu.count]);
        try t.expectEqualDeep(original, rows);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());

        var output: [512]u8 = undefined;
        var writer = Io.Writer.fixed(&output);
        try menu.draw(&writer, 80);
        if (scenario.picked) |row| {
            var focus_line: [80]u8 = undefined;
            const visible = try std.fmt.bufPrint(&focus_line, "\r\x1b[2K>   {s}", .{labels[row]});
            try t.expect(std.mem.indexOf(u8, writer.buffered(), visible) != null);
        } else {
            try t.expect(std.mem.indexOf(u8, writer.buffered(), "[0/0] all Filter: scan!") != null);
            try t.expect(std.mem.indexOf(u8, writer.buffered(), "\r\x1b[2K> ") == null);
        }
    }
}

test "owned tree authorized copy callback retains exact query filter folds and original focus" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bindings = try keymap.Bindings.parse(a, "{\"app.message.copy\":[\"f6\",\"ctrl+x\"]}");
    const Probe = struct {
        rows: [4]usize = undefined,
        count: usize = 0,

        fn apply(raw: *anyopaque, row: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.count >= self.rows.len) return error.UnexpectedFixtureCopy;
            self.rows[self.count] = row;
            self.count += 1;
            // A refused eligible-copy request has the same no-navigation
            // result as a successful request. Product eligibility is tested
            // separately with genuinely captured, fictional OSC 52 output.
        }
    };
    const labels = [_][]const u8{ "needle root", "needle child", "needle tool", "needle peer", "needle refusal" };
    const initial = [_]Node{
        .{ .parent = null, .end = 3, .user_turn = true },
        .{ .parent = 0, .end = 2 },
        .{ .parent = 0, .end = 3, .tool_result = true },
        .{ .parent = null, .end = 4 },
        .{ .parent = null, .end = 5 },
    };
    var nodes = initial;
    var matches: [labels.len]usize = undefined;
    var branch_view: [labels.len]VisibleBranch = undefined;
    var projected: [labels.len]bool = @splat(false);
    var copied = false;
    var probe: Probe = .{};
    var menu: Menu = .{
        .labels = &labels,
        .matches = &matches,
        .tree = &nodes,
        .branch_view = &branch_view,
        .projected_folds = &projected,
        .initial_mode = .all,
        .configured_tree = true,
        .direct_tree_filter_toggles = true,
        .owned_tree_all_toggle = true,
        .tree_copy = .{ .bindings = &bindings, .selected = &copied, .retained = .{ .context = &probe, .apply = Probe.apply } },
    };
    var reader = Io.Reader.fixed("needle\x1b[1;5D\x1b[17~\x18\x1b[B\x1b[17~\x1b[B\x1b[17~\x03Z");
    try t.expect((try menu.choose(a, &reader, null, 80, 0)) == null);
    try t.expectEqual(@as(usize, 4), probe.count);
    try t.expectEqualSlices(usize, &.{ 0, 0, 3, 4 }, &probe.rows);
    try t.expect(!copied);
    try t.expectEqual(.all, menu.mode);
    try t.expectEqualStrings("needle", menu.query[0..menu.len]);
    try t.expectEqualSlices(usize, &.{ 0, 3, 4 }, menu.matches[0..menu.count]);
    try t.expectEqual(@as(usize, 4), menu.matches[menu.pos]);
    try t.expect(projected[0]);
    try t.expectEqualDeep(initial, nodes);
    try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());

    // A nonowned/parked picker must continue to use its original selection
    // receipt even if a test supplies a retained callback.
    nodes = initial;
    var legacy: Menu = .{
        .labels = &labels,
        .matches = &matches,
        .tree = &nodes,
        .initial_mode = .all,
        .tree_copy = .{ .bindings = &bindings, .selected = &copied, .retained = .{ .context = &probe, .apply = Probe.apply } },
    };
    var legacy_reader = Io.Reader.fixed("\x1b[17~Z");
    try t.expectEqual(@as(?usize, 2), try legacy.choose(a, &legacy_reader, null, 80, 2));
    try t.expect(copied);
    try t.expectEqual(@as(usize, 4), probe.count);
    try t.expectEqual(@as(u8, 'Z'), try legacy_reader.takeByte());
}

test "tree segment projection skips hidden parents without folding search hits" {
    const t = std.testing;
    var nodes = [_]Node{
        .{ .parent = null, .end = 5 },
        .{ .parent = 0, .end = 2 },
        .{ .parent = 0, .end = 5 },
        .{ .parent = 2, .end = 5 },
        .{ .parent = 3, .end = 5 },
    };
    var matches: [nodes.len]usize = undefined;
    var scratch: [nodes.len]VisibleBranch = undefined;
    var menu = Menu{
        .labels = &.{ "root", "sibling", "needle segment", "interior", "needle active" },
        .tree = &nodes,
        .matches = &matches,
        .branch_view = &scratch,
    };
    menu.filter();
    menu.pos = 4;
    menu.branchSegment(false);
    try t.expectEqual(@as(usize, 2), menu.pos);
    menu.branchSegment(false);
    try t.expect(nodes[2].folded);
    try t.expectEqual(@as(usize, 3), menu.count);
    menu.branchSegment(true);
    try t.expect(!nodes[2].folded);
    try t.expectEqual(@as(usize, 5), menu.count);
    menu.branchSegment(true);
    try t.expectEqual(@as(usize, 4), menu.pos);

    @memcpy(menu.query[0..6], "needle");
    menu.len = 6;
    menu.filter();
    try t.expectEqualSlices(usize, &.{ 2, 4 }, menu.matches[0..menu.count]);
    menu.pos = 1;
    menu.branchSegment(false);
    try t.expectEqual(@as(usize, 0), menu.pos);
    menu.branchSegment(false);
    try t.expect(!nodes[2].folded);
    try t.expectEqual(@as(usize, 2), menu.count);
}

test "named tree branch motion arms query retention only on changed focus" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bound = try keymap.Bindings.parse(a,
        \\{"app.tree.foldOrUp":"f5","app.tree.unfoldOrDown":"f6"}
    );
    const disabled = try keymap.Bindings.parse(a,
        \\{"app.tree.foldOrUp":[],"app.tree.unfoldOrDown":[]}
    );
    const original = [_]Node{
        .{ .parent = null, .end = 1 },
        .{ .parent = null, .end = 4 },
        .{ .parent = 1, .end = 3 },
        .{ .parent = 1, .end = 4 },
    };
    const labels = [_][]const u8{ "needle shared earlier", "needle shared parent", "needle shared leaf", "needle shared sibling" };
    const parent = "needle\x1b[B";
    const child = parent ++ "\x1b[B";
    const branch_up = "\x1b[15~";
    const branch_down = "\x1b[17~";
    const query_edit = " shared!\r\x7f";
    for ([_]struct {
        keys: []const u8,
        focused: usize,
        remembered: ?usize,
        query: []const u8 = "needle shared",
        owned: bool = true,
        unbound: bool = false,
        cancelled: bool = false,
        folded: bool = false,
    }{
        .{ .keys = parent ++ branch_down ++ query_edit ++ "\r", .focused = 2, .remembered = 2 },
        .{ .keys = child ++ branch_up ++ query_edit ++ "\r", .focused = 1, .remembered = 1 },
        .{ .keys = child ++ branch_up ++ query_edit ++ "\x03", .focused = 1, .remembered = 1, .cancelled = true },
        .{ .keys = parent ++ branch_down ++ query_edit ++ "\r", .focused = 0, .remembered = null, .owned = false },
        .{ .keys = parent ++ "\x1b[1;5C" ++ query_edit ++ "\r", .focused = 1, .remembered = 1, .unbound = true },
        .{ .keys = "leaf" ++ branch_down ++ "\x7f\x7f\x7f\r", .focused = 0, .remembered = null, .query = "l" },
        .{ .keys = parent ++ branch_up ++ "\r", .focused = 1, .remembered = null, .query = "needle", .folded = true },
    }) |scenario| {
        const bindings = if (scenario.unbound) disabled else bound;
        var nodes = original;
        var indices: [labels.len]usize = undefined;
        var branch_view: [labels.len]VisibleBranch = undefined;
        var projected: [labels.len]bool = undefined;
        var cancelled = false;
        var menu: Menu = .{
            .labels = &labels,
            .tree = &nodes,
            .matches = &indices,
            .branch_view = &branch_view,
            .projected_folds = &projected,
            .tree_keys = bindings.tree_keys,
            .picker_moves = bindings.picker_moves,
            .direct_tree_filter_toggles = scenario.owned,
            .owned_cancelled = &cancelled,
        };
        const bytes = try std.mem.concat(a, u8, &.{ scenario.keys, "Z" });
        var reader = Io.Reader.fixed(bytes);
        const picked: ?usize = if (scenario.cancelled) null else scenario.focused;
        try t.expectEqual(picked, try menu.choose(a, &reader, null, 80, 0));
        try t.expectEqual(scenario.cancelled, cancelled);
        try t.expectEqualStrings(scenario.query, menu.query[0..menu.len]);
        try t.expectEqual(scenario.remembered, menu.tree_query_original);
        try t.expectEqual(@as(usize, if (scenario.folded) 2 else labels.len), menu.count);
        try t.expectEqual(scenario.focused, menu.matches[menu.pos]);
        try t.expectEqualDeep(original, nodes);
        try t.expectEqualSlices(bool, &.{ false, scenario.folded, false, false }, &projected);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());

        var line_buf: [80]u8 = undefined;
        const expected = try std.fmt.bufPrint(&line_buf, "\r\x1b[2K> {s}{s}", .{
            if (scenario.folded) "+ " else "  ",
            labels[scenario.focused],
        });
        var output: [512]u8 = undefined;
        var writer = Io.Writer.fixed(&output);
        try menu.draw(&writer, 80);
        try t.expect(std.mem.indexOf(u8, writer.buffered(), expected) != null);
    }
}

test "owned tree raw Ctrl+N and Ctrl+P retain only an actual search move" {
    const t = std.testing;
    const a = t.allocator;
    const labels = [_][]const u8{ "needle shared earlier", "needle shared x near", "needle shared x final q" };
    const original = [_]Node{
        .{ .parent = null, .end = 1 },
        .{ .parent = null, .end = 2 },
        .{ .parent = null, .end = 3 },
    };
    const down = "\x0e";
    const up = "\x10";
    const edit_through_empty = " shared!\r\x7f";
    for ([_]struct {
        keys: []const u8,
        selected: usize,
        remembered: ?usize = null,
        query: []const u8 = "needle shared",
        owned: bool = true,
        cancelled: bool = false,
    }{
        .{ .keys = "needle" ++ down ++ edit_through_empty ++ "\r", .selected = 1, .remembered = 1 },
        .{ .keys = "needle" ++ up ++ edit_through_empty ++ "\r", .selected = 2, .remembered = 2 },
        .{ .keys = "needle" ++ down ++ down ++ up ++ edit_through_empty ++ "\r", .selected = 1, .remembered = 1 },
        .{ .keys = "needle x" ++ up ++ down ++ "\x7f\r", .selected = 1, .remembered = 1, .query = "needle " },
        .{ .keys = "needle q" ++ down ++ "\x7f\r", .selected = 0, .query = "needle " },
        .{ .keys = "needle q" ++ up ++ "\x7f\r", .selected = 0, .query = "needle " },
        .{ .keys = "needle!" ++ up ++ down ++ "\x7f\r", .selected = 0, .query = "needle" },
        .{ .keys = down ++ "needle\r", .selected = 0, .query = "needle" },
        .{ .keys = "needle\t\r", .selected = 1, .query = "needle" },
        .{ .keys = "needle\t shared\r", .selected = 0 },
        .{ .keys = "needle" ++ up ++ edit_through_empty ++ "\r", .selected = 0, .owned = false },
        .{ .keys = "needle" ++ down ++ edit_through_empty ++ "\x03", .selected = 1, .remembered = 1, .cancelled = true },
    }) |scenario| {
        var nodes = original;
        var indices: [labels.len]usize = undefined;
        var cancelled = false;
        var menu: Menu = .{
            .labels = &labels,
            .tree = &nodes,
            .matches = &indices,
            .direct_tree_filter_toggles = scenario.owned,
            .owned_cancelled = &cancelled,
        };
        const bytes = try std.mem.concat(a, u8, &.{ scenario.keys, "Z" });
        defer a.free(bytes);
        var reader = Io.Reader.fixed(bytes);
        const selected: ?usize = if (scenario.cancelled) null else scenario.selected;
        try t.expectEqual(selected, try menu.choose(a, &reader, null, 80, 0));
        try t.expectEqual(scenario.cancelled, cancelled);
        try t.expectEqualStrings(scenario.query, menu.query[0..menu.len]);
        try t.expectEqual(scenario.remembered, menu.tree_query_original);
        try t.expectEqual(@as(usize, labels.len), menu.count);
        try t.expectEqual(scenario.selected, menu.matches[menu.pos]);
        try t.expectEqualDeep(original, nodes);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());

        var line_buf: [80]u8 = undefined;
        const expected = try std.fmt.bufPrint(&line_buf, "\r\x1b[2K>   {s}", .{labels[scenario.selected]});
        var output: [512]u8 = undefined;
        var writer = Io.Writer.fixed(&output);
        try menu.draw(&writer, 80);
        try t.expect(std.mem.indexOf(u8, writer.buffered(), expected) != null);
    }
}

test "owned tree Home and End retain only an actual search endpoint move" {
    const t = std.testing;
    const a = t.allocator;
    var map_arena = std.heap.ArenaAllocator.init(a);
    defer map_arena.deinit();
    const map = try keymap.Bindings.parse(map_arena.allocator(),
        \\{"tui.select.down":"f3","tui.select.confirm":"f6","tui.select.cancel":"f7"}
    );
    const labels = [_][]const u8{ "needle shared earlier", "needle shared x near", "needle shared x final q" };
    const original = [_]Node{
        .{ .parent = null, .end = 1 },
        .{ .parent = null, .end = 2 },
        .{ .parent = null, .end = 3 },
    };
    const down = "\x1b[B";
    const home = "\x1b[H";
    const end = "\x1b[F";
    const ctrl_home = "\x1b[1;5H";
    const ctrl_end = "\x1b[1;5F";
    const mapped_down = "\x1b[13~";
    const confirm = "\x1b[17~";
    const cancel = "\x1b[18~";
    const edit_through_empty = " shared!\r\x7f";
    for ([_]struct {
        keys: []const u8,
        selected: usize,
        remembered: ?usize = null,
        query: []const u8 = "needle shared",
        owned: bool = true,
        remapped: bool = false,
        cancelled: bool = false,
    }{
        .{ .keys = "needle" ++ end ++ edit_through_empty ++ "\r", .selected = 2, .remembered = 2 },
        .{ .keys = "needle" ++ ctrl_end ++ edit_through_empty ++ "\r", .selected = 2, .remembered = 2 },
        .{ .keys = "needle" ++ down ++ home ++ edit_through_empty ++ "\r", .selected = 0, .remembered = 0 },
        .{ .keys = "needle" ++ down ++ ctrl_home ++ edit_through_empty ++ "\r", .selected = 0, .remembered = 0 },
        .{ .keys = "needle" ++ end ++ ctrl_end ++ edit_through_empty ++ "\r", .selected = 2, .remembered = 2 },
        .{ .keys = "needle q" ++ end ++ ctrl_home ++ "\x7f\r", .selected = 0, .query = "needle " },
        .{ .keys = "needle!" ++ home ++ ctrl_end ++ "\x7f\r", .selected = 0, .query = "needle" },
        .{ .keys = end ++ "needle\r", .selected = 0, .query = "needle" },
        .{ .keys = "needle" ++ end ++ edit_through_empty ++ "\r", .selected = 0, .owned = false },
        .{ .keys = "needle" ++ end ++ edit_through_empty ++ "\x03", .selected = 2, .remembered = 2, .cancelled = true },
        .{ .keys = "needle" ++ mapped_down ++ home ++ edit_through_empty ++ confirm, .selected = 0, .remembered = 0, .remapped = true },
        .{ .keys = "needle" ++ down ++ home ++ edit_through_empty ++ confirm, .selected = 0, .remapped = true },
        .{ .keys = "needle" ++ end ++ edit_through_empty ++ confirm, .selected = 2, .remembered = 2, .remapped = true },
        .{ .keys = "needle" ++ end ++ cancel ++ cancel, .selected = 2, .query = "", .remapped = true, .cancelled = true },
    }) |scenario| {
        var nodes = original;
        var indices: [labels.len]usize = undefined;
        var cancelled = false;
        var menu: Menu = .{
            .labels = &labels,
            .tree = &nodes,
            .matches = &indices,
            .picker_moves = if (scenario.remapped) map.picker_moves else .{},
            .direct_tree_filter_toggles = scenario.owned,
            .owned_cancelled = &cancelled,
        };
        const payload = try std.mem.concat(a, u8, &.{ scenario.keys, "Z" });
        defer a.free(payload);
        var reader = Io.Reader.fixed(payload);
        const picked: ?usize = if (scenario.cancelled) null else scenario.selected;
        try t.expectEqual(picked, try menu.choose(a, &reader, null, 80, 0));
        try t.expectEqual(scenario.cancelled, cancelled);
        try t.expectEqualStrings(scenario.query, menu.query[0..menu.len]);
        try t.expectEqual(scenario.remembered, menu.tree_query_original);
        try t.expectEqual(@as(usize, labels.len), menu.count);
        try t.expectEqual(scenario.selected, menu.matches[menu.pos]);
        try t.expectEqualDeep(original, nodes);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());

        var line_buf: [80]u8 = undefined;
        const expected = try std.fmt.bufPrint(&line_buf, "\r\x1b[2K>   {s}", .{labels[scenario.selected]});
        var output: [512]u8 = undefined;
        var writer = Io.Writer.fixed(&output);
        try menu.draw(&writer, 80);
        try t.expect(std.mem.indexOf(u8, writer.buffered(), expected) != null);
    }
}

test "picker searches by original index, handles Unicode edits and ignores pasted keys" {
    var indices: [4]usize = undefined;
    var menu = Menu{ .labels = &.{ "alpha", "two - bravo", "two - charlie", "delta" }, .matches = &indices };
    var r = Io.Reader.fixed("TwO\u{03bb}\x7f\x1b[B\x1b[200~\r/quit\x1b[201~\r");
    try std.testing.expectEqual(@as(?usize, 2), try menu.choose(std.testing.allocator, &r, null, 80, 0));
    var q = Io.Reader.fixed("\x15\x1b[A\r");
    try std.testing.expectEqual(@as(?usize, 3), try menu.choose(std.testing.allocator, &q, null, 80, 0));
    var cancel = Io.Reader.fixed("zz\r\x03");
    try std.testing.expectEqual(@as(?usize, null), try menu.choose(std.testing.allocator, &cancel, null, 80, 1));
}

test "picker line clips whole combining and joined clusters at the existing cell reserve" {
    const t = std.testing;
    const prefix = "\r\x1b[2K> ";
    const accent = "e\u{0301}";
    const joined = "\u{1f469}\u{200d}\u{1f4bb}";
    const exact = "\u{00e9}" ++ "\u{0301}" ** 119;
    const giant = exact ++ "\u{0301}" ** 2048 ++ "tail";
    const cases = [_]struct { label: []const u8, width: usize, expected: []const u8 }{
        .{ .label = accent ++ "X", .width = 5, .expected = prefix },
        .{ .label = accent ++ "X", .width = 6, .expected = prefix ++ accent },
        .{ .label = accent ++ "X", .width = 7, .expected = prefix ++ accent ++ "X" },
        .{ .label = joined ++ "X", .width = 8, .expected = prefix },
        .{ .label = joined ++ "X", .width = 9, .expected = prefix ++ joined },
        .{ .label = joined ++ "X", .width = 10, .expected = prefix ++ joined ++ "X" },
        .{ .label = exact ++ "X", .width = 500, .expected = prefix ++ exact },
        .{ .label = giant, .width = 500, .expected = prefix },
    };
    for (cases) |case| {
        var storage: [1024]u8 = undefined;
        var writer = Io.Writer.fixed(&storage);
        try Menu.line(&writer, case.label, case.width, true, "");
        try t.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "picker line keeps ASCII gutters and legacy scalar repairs without embedded line breaks" {
    const t = std.testing;
    const prefix = "\r\x1b[2K> ";
    const cases = [_]struct { label: []const u8, width: usize, active: bool = true, gutter: []const u8 = "", expected: []const u8 }{
        .{ .label = "abcd", .width = 4, .expected = "\r\x1b[2K" },
        .{ .label = "abcd", .width = 7, .gutter = "[x] ", .expected = prefix },
        .{ .label = "abcd", .width = 9, .active = false, .gutter = "[x] ", .expected = "\r\x1b[2K  [x] ab" },
        .{ .label = "a" ** 260, .width = 500, .expected = prefix ++ "a" ** 240 },
        .{ .label = "A\n\t\r\x7f\x1b\u{0085}\u{202e}\u{2066}Z", .width = 80, .expected = prefix ++ "A   \u{fffd} \u{fffd}\u{fffd}\u{fffd}Z" },
        .{ .label = "A\xf0\x9f", .width = 80, .expected = prefix ++ "A" },
        .{ .label = "\xc2\nA\xe2\r\nB\xc2\tC\xffD", .width = 80, .expected = prefix ++ "\u{fffd} A\u{fffd} B\u{fffd} C\u{fffd}D" },
        .{ .label = "\xc2\nX", .width = 5, .expected = prefix ++ "\u{fffd} " },
        .{ .label = "\xc2\nX", .width = 6, .expected = prefix ++ "\u{fffd} X" },
    };
    for (cases) |case| {
        var storage: [1024]u8 = undefined;
        var writer = Io.Writer.fixed(&storage);
        try Menu.line(&writer, case.label, case.width, case.active, case.gutter);
        try t.expectEqualStrings(case.expected, writer.buffered());
        try t.expect(std.mem.indexOfAny(u8, writer.buffered(), "\n\t") == null);
    }
}

test "saved picker path mode keeps the title and right path on one owned row" {
    const t = std.testing;
    const title = "Example  own-id";
    const path = "/owned/sessions/local.jsonl";
    const prefix = "\r\x1b[2K> ";
    var saved = [_]Saved{.{ .path = path, .named = true }};
    var indices: [1]usize = undefined;
    var menu = Menu{ .labels = &.{title}, .matches = &indices, .saved = &saved, .page = 1 };
    var storage: [512]u8 = undefined;
    var writer = Io.Writer.fixed(&storage);
    menu.filter();
    try menu.draw(&writer, 80);
    try t.expectEqualStrings("\r\x1b[2K  [1/1] recent Filter: \n" ++ prefix ++ title, writer.buffered());

    menu.show_paths = true;
    writer = Io.Writer.fixed(&storage);
    try menu.draw(&writer, 80);
    const gap = " " ** (80 - 3 - title.len - path.len);
    try t.expectEqualStrings("\r\x1b[2K  [1/1] recent paths Filter: \n" ++ prefix ++ title ++ gap ++ path, writer.buffered());

    // The already admitted thread gutter still reserves its own cells.
    writer = Io.Writer.fixed(&storage);
    try Menu.lineWithSavedPath(&writer, title, path, 80, false, "| ");
    const thread_gap = " " ** (80 - 3 - "| ".len - title.len - path.len);
    try t.expectEqualStrings("\r\x1b[2K  | " ++ title ++ thread_gap ++ path, writer.buffered());
}

test "saved title and path clipping keeps clusters, separators and the cell cap" {
    const t = std.testing;
    const prefix = "\r\x1b[2K> ";
    const accent = "e\u{0301}";
    const joined = "\u{1f469}\u{200d}\u{1f4bb}";
    const cases = [_]struct { label: []const u8, path: []const u8, width: usize, expected: []const u8 }{
        .{ .label = "local title", .path = "/owned/leaf", .width = 18, .expected = "local title" },
        .{ .label = "abcdefghijklm" ++ accent, .path = "/tmp/a", .width = 32, .expected = "abcdefghijklm" ++ " " ** 10 ++ "/tmp/a" },
        .{ .label = "title:id", .path = "/owned/sessions" ++ joined ++ "/bar", .width = 32, .expected = "title:id   /owned/sessions..." },
        .{ .label = accent ++ " Unit", .path = "/x/" ++ joined ++ "a", .width = 80, .expected = accent ++ " Unit" ++ " " ** 59 ++ "/x/" ++ joined ++ "a" },
        .{ .label = "left", .path = "\u{0301}/owned", .width = 80, .expected = "left" },
        .{ .label = "left\u{0600}", .path = "/owned", .width = 80, .expected = "left\u{0600}" },
        .{ .label = "A" ** 280, .path = "/" ++ "p" ** 300, .width = 500, .expected = "A" ** 214 ++ "  /" ++ "p" ** 20 ++ "..." },
    };
    inline for (cases) |example| {
        var storage: [512]u8 = undefined;
        var writer = Io.Writer.fixed(&storage);
        try Menu.lineWithSavedPath(&writer, example.label, example.path, example.width, true, "");
        try t.expectEqualStrings(prefix ++ example.expected, writer.buffered());
    }

    var storage: [512]u8 = undefined;
    var writer = Io.Writer.fixed(&storage);
    try Menu.lineWithSavedPath(&writer, "title:id", "/owned/\xc2\nX\t\x1b[2J", 80, true, "");
    const actual = writer.buffered();
    try t.expect(std.mem.startsWith(u8, actual, prefix ++ "title:id  "));
    try t.expect(std.mem.indexOf(u8, actual, "/owned/") != null);
    try t.expect(std.mem.indexOfAny(u8, actual, "\n\t") == null);
    try t.expect(std.mem.indexOf(u8, actual, "\x1b[2J") == null);
}

test "picker renders only owned frame controls, clips labels and contains line breaks" {
    const bad = "a\nb\tc\x1b[2J\u{202e} hidden";
    var indices: [1]usize = undefined;
    var menu = Menu{ .labels = &.{bad}, .matches = &indices };
    menu.filter();
    var buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try menu.draw(&w, 60);
    const text = w.buffered();
    try std.testing.expectEqual(@as(usize, 3), std.mem.countScalar(u8, text, '\n'));
    try std.testing.expect(std.mem.indexOf(u8, text, "a b c") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\u{202e}") == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
}

test "owned tree plain Left and Right retain only actual query parent and child moves" {
    const t = std.testing;
    const a = t.allocator;
    var map_arena = std.heap.ArenaAllocator.init(a);
    defer map_arena.deinit();
    const disabled = try keymap.Bindings.parse(map_arena.allocator(),
        \\{"app.tree.unfoldOrDown":[]}
    );
    const labels = [_][]const u8{ "needle shared parent", "needle shared child a", "needle shared child b", "needle shared separate q" };
    const original = [_]Node{
        .{ .parent = null, .end = 3 },
        .{ .parent = 0, .end = 2 },
        .{ .parent = 0, .end = 3 },
        .{ .parent = null, .end = 4 },
    };
    const down = "\x1b[B";
    const left = "\x1b[D";
    const right = "\x1b[C";
    const named_right = "\x1b[1;5C";
    const word_forward = "\x1bf";
    const word_backward = "\x1bb";
    const edit_through_empty = " shared!\r\x7f";
    for ([_]struct {
        keys: []const u8,
        selected: usize,
        remembered: ?usize = null,
        query: []const u8 = "needle shared",
        matches: usize = labels.len,
        owned: bool = true,
        named_disabled: bool = false,
        cancelled: bool = false,
    }{
        .{ .keys = "needle" ++ right ++ edit_through_empty ++ "\r", .selected = 1, .remembered = 1 },
        .{ .keys = "needle" ++ down ++ down ++ left ++ edit_through_empty ++ "\r", .selected = 0, .remembered = 0 },
        .{ .keys = "needle" ++ right ++ right ++ edit_through_empty ++ "\r", .selected = 1, .remembered = 1 },
        .{ .keys = "needle" ++ left ++ edit_through_empty ++ "\r", .selected = 0 },
        .{ .keys = "needle!" ++ left ++ right ++ "\x7f\r", .selected = 0, .query = "needle" },
        .{ .keys = "needle q" ++ left ++ right ++ "\x7f\r", .selected = 0, .query = "needle " },
        .{ .keys = "needle child" ++ left ++ "\r", .selected = 1, .query = "needle child", .matches = 2 },
        .{ .keys = left ++ right ++ "needle\r", .selected = 0, .query = "needle" },
        .{ .keys = "needle" ++ word_forward ++ "\r", .selected = 1, .query = "needle" },
        .{ .keys = "needle" ++ word_forward ++ edit_through_empty ++ "\r", .selected = 0 },
        .{ .keys = "needle" ++ down ++ word_backward ++ "\r", .selected = 0, .remembered = 1, .query = "needle" },
        .{ .keys = "needle" ++ named_right ++ edit_through_empty ++ "\r", .selected = 0, .named_disabled = true },
        .{ .keys = "needle" ++ named_right ++ right ++ edit_through_empty ++ "\r", .selected = 1, .remembered = 1, .named_disabled = true },
        .{ .keys = "needle" ++ right ++ edit_through_empty ++ "\r", .selected = 0, .owned = false },
        .{ .keys = "needle" ++ right ++ edit_through_empty ++ "\x03", .selected = 1, .remembered = 1, .cancelled = true },
    }) |scenario| {
        var nodes = original;
        var indices: [labels.len]usize = undefined;
        var cancelled = false;
        var menu: Menu = .{
            .labels = &labels,
            .tree = &nodes,
            .matches = &indices,
            .tree_keys = if (scenario.named_disabled) disabled.tree_keys else .{},
            .direct_tree_filter_toggles = scenario.owned,
            .owned_cancelled = &cancelled,
        };
        const payload = try std.mem.concat(a, u8, &.{ scenario.keys, "Z" });
        defer a.free(payload);
        var reader = Io.Reader.fixed(payload);
        const picked: ?usize = if (scenario.cancelled) null else scenario.selected;
        try t.expectEqual(picked, try menu.choose(a, &reader, null, 80, 0));
        try t.expectEqual(scenario.cancelled, cancelled);
        try t.expectEqualStrings(scenario.query, menu.query[0..menu.len]);
        try t.expectEqual(scenario.remembered, menu.tree_query_original);
        try t.expectEqual(scenario.matches, menu.count);
        try t.expectEqual(scenario.selected, menu.matches[menu.pos]);
        try t.expectEqualDeep(original, nodes);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());

        var line_buf: [80]u8 = undefined;
        const expected = try std.fmt.bufPrint(&line_buf, "\r\x1b[2K>   {s}", .{labels[scenario.selected]});
        var output: [512]u8 = undefined;
        var writer = Io.Writer.fixed(&output);
        try menu.draw(&writer, 80);
        try t.expect(std.mem.indexOf(u8, writer.buffered(), expected) != null);
    }
}

test "folded tree selection maps to saved rows and search ignores folds" {
    var indices: [6]usize = undefined;
    var tree = [_]Node{
        .{ .parent = null, .end = 5 },
        .{ .parent = 0, .end = 3 },
        .{ .parent = 1, .end = 3 },
        .{ .parent = 0, .end = 5 },
        .{ .parent = 3, .end = 5 },
        .{ .parent = null, .end = 6 },
    };
    var menu = Menu{ .labels = &.{ "first", "left", "hidden", "right", "visible", "second" }, .matches = &indices, .tree = &tree };
    var nav = Io.Reader.fixed("\x1b[D\x1b[D\x1b[B\x1b[C\r");
    try std.testing.expectEqual(@as(?usize, 4), try menu.choose(std.testing.allocator, &nav, null, 80, 2));
    try std.testing.expect(tree[1].folded);
    var search = Io.Reader.fixed("hidden\r");
    try std.testing.expectEqual(@as(?usize, 2), try menu.choose(std.testing.allocator, &search, null, 80, 0));
    var unfold = Io.Reader.fixed("\x1b[C\x1b[C\r");
    try std.testing.expectEqual(@as(?usize, 2), try menu.choose(std.testing.allocator, &unfold, null, 80, 1));
    try std.testing.expect(!tree[1].folded);
    var paged = Io.Reader.fixed("\x1b[6~\x1b[6~\x1b[5~\r");
    try std.testing.expectEqual(@as(?usize, 2), try menu.choose(std.testing.allocator, &paged, null, 80, 0));
}

test "checklist toggles only filtered rows and ignores pasted toggle or submit" {
    var indices: [3]usize = undefined;
    var flags = [_]bool{ true, true, false };
    var menu = Menu{ .labels = &.{ "alpha", "beta", "gamma" }, .matches = &indices, .checked = &flags };
    var keys = Io.Reader.fixed("ta \x15ga\x1b[200~ \r\x1b[201~ \r");
    try std.testing.expectEqual(@as(?usize, 2), try menu.choose(std.testing.allocator, &keys, null, 80, 0));
    try std.testing.expectEqualSlices(bool, &.{ true, false, true }, &flags);
}

test "tree filters use typed metadata, reveal folded branches and return original IDs" {
    var indices: [5]usize = undefined;
    var tree = [_]Node{
        .{ .parent = null, .end = 5, .user_turn = true, .folded = true },
        .{ .parent = 0, .end = 5 },
        .{ .parent = 1, .end = 5, .tool_result = true },
        .{ .parent = 2, .end = 5, .user_turn = true, .labeled = true },
        .{ .parent = 3, .end = 5 },
    };
    var menu = Menu{ .labels = &.{ "root", "user labeled impostor", "tool", "middle", "last" }, .matches = &indices, .tree = &tree };
    for ([_]struct { []const u8, usize }{
        .{ "\x0c\r", 3 }, // labeled only
        .{ "\x15\x1b[B\r", 3 }, // users
        .{ "\x14\x1b[B\x1b[B\r", 3 }, // no tool results
        .{ "\x0f\x0f\x0f\r", 3 }, // cycle
        .{ "\x0c\x01\r", 0 }, // reset; original fold retained
        .{ "mid\x0c\r", 3 }, // query and filter combined
    }) |case| {
        var keys = Io.Reader.fixed(case[0]);
        try std.testing.expectEqual(case[1], (try menu.choose(std.testing.allocator, &keys, null, 80, 0)).?);
    }
    try std.testing.expect(tree[0].folded);
}

test "model checklist supports transient all and none shortcuts" {
    var indices: [3]usize = undefined;
    var flags = [_]bool{ true, false, false };
    var menu = Menu{ .labels = &.{ "alpha", "beta", "gamma" }, .matches = &indices, .checked = &flags };
    var keys = Io.Reader.fixed("\x01\r");
    _ = try menu.choose(std.testing.allocator, &keys, null, 80, 0);
    try std.testing.expectEqualSlices(bool, &.{ true, true, true }, &flags);
    keys = Io.Reader.fixed("\x18beta \r");
    _ = try menu.choose(std.testing.allocator, &keys, null, 80, 0);
    try std.testing.expectEqualSlices(bool, &.{ false, true, false }, &flags);
}

test "saved session toggles preserve identity, rank literal matches and never search paths" {
    const t = std.testing;
    var labels = [_][]const u8{ "unnamed   pin", "repin", "pin-older", "pin-oldest" };
    var rows = [_]Saved{
        .{ .named = false, .path = "unique/file" },
        .{ .named = true, .path = "two" },
        .{ .named = true, .path = "three\x1b[2J" },
        .{ .named = true, .path = "four" },
    };
    var indices: [4]usize = undefined;
    var menu = Menu{ .labels = &labels, .matches = &indices, .saved = &rows };
    for ([_]struct { []const u8, ?usize }{
        .{ "PIN\r", 0 },
        .{ "\x0epin\r", 1 },
        .{ "pin\x13\r", 2 },
        .{ "\x13pin\x1b[B\x0e\r", 3 },
        .{ "pin\x13\x13\r", 0 },
        .{ "\x10unique\r\x03", null },
        .{ "pin\x13\x10\r", 2 },
    }) |case| {
        var r = Io.Reader.fixed(case[0]);
        try t.expectEqual(case[1], try menu.choose(t.allocator, &r, null, 80, 0));
    }
    var buf: [512]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try menu.draw(&w, 80);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "match paths") != null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "three") != null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "\x1b[2J") == null);
}

test "named resume filter keeps identity or chooses the adjacent visible original" {
    const t = std.testing;
    const labels: []const []const u8 = &.{
        "needle duplicate", "pre-needle", "a-needle", "needle duplicate", "tail needle", "unnamed preview",
    };
    var rows = [_]Saved{
        .{ .named = true, .path = "owned-0" },
        .{ .named = false, .path = "owned-1" },
        .{ .named = true, .path = "owned-2" },
        .{ .named = true, .path = "owned-3" },
        .{ .named = true, .path = "owned-4" },
        .{ .named = false, .path = "owned-5" },
    };
    var indices: [rows.len]usize = undefined;
    var menu = Menu{ .labels = labels, .matches = &indices, .saved = &rows };
    for ([_]struct { initial: usize, keys: []const u8, expected: usize }{
        .{ .initial = 1, .keys = "\x0e\r", .expected = 2 },
        .{ .initial = 5, .keys = "\x0e\r", .expected = 4 },
        .{ .initial = 3, .keys = "\x0e\r", .expected = 3 },
        .{ .initial = 3, .keys = "\x0e\x0e\r", .expected = 3 },
    }) |case| {
        var input = Io.Reader.fixed(case.keys);
        try t.expectEqual(@as(?usize, case.expected), try menu.choose(t.allocator, &input, null, 80, case.initial));
    }

    // The current rank is 0, 3, 2, 1, 4. After removing original 1 its
    // successor is 4, not numerical successor 2 or first match 0.
    var ranked = Io.Reader.fixed("\x13needle\x1b[B\x1b[B\x1b[B\x0e\r");
    try t.expectEqual(@as(?usize, 4), try menu.choose(t.allocator, &ranked, null, 80, 0));
    try t.expect(menu.by_match and menu.named_only);
    try t.expectEqualStrings("needle", menu.query[0..menu.len]);
    try t.expectEqualSlices(usize, &.{ 0, 3, 2, 4 }, indices[0..menu.count]);

    for (&rows) |*row| row.named = false;
    var empty = Io.Reader.fixed("\x0e\r\x03");
    try t.expectEqual(@as(?usize, null), try menu.choose(t.allocator, &empty, null, 80, 1));
    try t.expectEqual(@as(usize, 0), menu.count);
}

test "threaded saved search uses flat literal rank and restores the owned tree on clear" {
    const t = std.testing;
    const root = if (@import("builtin").os.tag == .windows) "C:\\synthetic\\" else "/synthetic/";
    const labels: []const []const u8 = &.{ "late needle child", "needle unrelated", "needle parent" };
    var rows = [_]Saved{
        .{ .named = true, .path = root ++ "c", .parent_hint = root ++ "p" },
        .{ .named = false, .path = root ++ "u" },
        .{ .named = true, .path = root ++ "p" },
    };
    const thread = "\x14";
    const clear = "\x15";
    const head = "\r\x1b[2K  ";
    for ([_]struct {
        keys: []const u8,
        selected: usize,
        visible: []const usize,
        heading: []const u8,
        can_thread: bool = true,
        threaded: bool = false,
        explicit_match: bool = false,
        indent: bool = false,
        named_projection: bool = false,
    }{
        .{
            .keys = "needle\r",
            .selected = 0,
            .visible = &.{ 0, 1, 2 },
            .heading = head ++ "[1/3] recent Filter: needle",
        },
        .{
            .keys = thread ++ "needle\x1b[B\r",
            .selected = 2,
            .visible = &.{ 1, 2, 0 },
            .heading = head ++ "[2/3] threaded Filter: needle",
            .threaded = true,
        },
        .{
            .keys = thread ++ "needle" ++ clear ++ "\r",
            .selected = 2,
            .visible = &.{ 2, 0, 1 },
            .heading = head ++ "[1/3] threaded Filter: ",
            .threaded = true,
            .indent = true,
        },
        .{
            .keys = thread ++ "\x0eneedle\r",
            .selected = 2,
            .visible = &.{ 2, 0 },
            .heading = head ++ "[1/2] threaded named Filter: needle",
            .threaded = true,
            .named_projection = true,
        },
        .{
            .keys = thread ++ "needle\r",
            .selected = 0,
            .visible = &.{ 0, 1, 2 },
            .heading = head ++ "[1/3] recent Filter: needle",
            .can_thread = false,
        },
        .{
            .keys = "\x13needle\r",
            .selected = 1,
            .visible = &.{ 1, 2, 0 },
            .heading = head ++ "[1/3] match Filter: needle",
            .explicit_match = true,
        },
    }) |case| {
        var indices: [rows.len]usize = undefined;
        var menu = Menu{ .labels = labels, .matches = &indices, .saved = &rows, .can_thread = case.can_thread };
        defer if (menu.threads) |view| t.allocator.free(view);
        var input = Io.Reader.fixed(case.keys);
        try t.expectEqual(@as(?usize, case.selected), try menu.choose(t.allocator, &input, null, 80, 0));
        try t.expectEqualSlices(usize, case.visible, indices[0..menu.count]);
        try t.expectEqual(case.threaded, menu.threaded);
        try t.expectEqual(case.threaded, menu.threads != null);
        try t.expectEqual(case.explicit_match, menu.by_match);
        try t.expectEqual(case.indent, menu.threadView() != null);
        if (menu.threads) |view| {
            const originals: []const usize = if (case.named_projection) &.{ 2, 0 } else &.{ 2, 0, 1 };
            try t.expectEqual(case.named_projection, menu.threads_named);
            try t.expectEqual(originals.len, view.len);
            for (view, originals) |row, original| try t.expectEqual(original, row.index);
        }
        try t.expectEqual(@as(usize, 0), input.bufferedLen());

        var frame: [512]u8 = undefined;
        var writer = Io.Writer.fixed(&frame);
        try menu.draw(&writer, 80);
        const drawn = writer.buffered();
        const newline = std.mem.indexOfScalar(u8, drawn, '\n') orelse return error.MissingPickerHeading;
        try t.expectEqualStrings(case.heading, drawn[0..newline]);
        try t.expectEqual(case.indent, std.mem.indexOf(u8, drawn, "| late needle child") != null);
    }
}

test "threading is opt-in, shows only the unfiltered snapshot and preserves original selection" {
    const t = std.testing;
    const root = if (@import("builtin").os.tag == .windows) "C:\\synthetic\\" else "/synthetic/";
    const labels: []const []const u8 = &.{ "child recent", "unrelated recent", "parent older" };
    var rows = [_]Saved{
        .{ .named = true, .path = root ++ "c", .parent_hint = root ++ "p" },
        .{ .named = false, .path = root ++ "u" },
        .{ .named = true, .path = root ++ "p" },
    };
    var indices: [3]usize = undefined;
    var menu = Menu{ .labels = labels, .matches = &indices, .saved = &rows, .can_thread = true };
    defer if (menu.threads) |views| t.allocator.free(views);
    var default = Io.Reader.fixed("\r");
    try t.expectEqual(@as(?usize, 0), try menu.choose(t.allocator, &default, null, 80, 0));
    try t.expect(menu.threads == null);
    var threaded = Io.Reader.fixed("\x14\x1b[A\r");
    try t.expectEqual(@as(?usize, 2), try menu.choose(t.allocator, &threaded, null, 80, 0));
    try t.expectEqualSlices(usize, &.{ 2, 0, 1 }, indices[0..menu.count]);
    // Exercise real frame drawing as well as key selection. The indent's
    // byte offset can exceed the type of a narrowly inferred depth.
    var frame: [1024]u8 = undefined;
    var writer = Io.Writer.fixed(&frame);
    try menu.draw(&writer, 80);
    try t.expect(std.mem.indexOf(u8, writer.buffered(), "| child recent") != null);
    const rows_by_thread = menu.threads.?;
    rows_by_thread[1].depth = 80;
    writer = Io.Writer.fixed(&frame);
    try menu.draw(&writer, 80);
    try t.expect(std.mem.indexOf(u8, writer.buffered(), "          | child recent") != null);
    rows_by_thread[1].depth = 1;
    var named_only = Io.Reader.fixed("\x14\x0e\r");
    try t.expectEqual(@as(?usize, 0), try menu.choose(t.allocator, &named_only, null, 80, 0));
    try t.expect(menu.threadView() != null and menu.threads_named);
    try t.expectEqualSlices(usize, &.{ 2, 0 }, indices[0..menu.count]);
    var search = Io.Reader.fixed("\x14unrelated\r");
    try t.expectEqual(@as(?usize, 1), try menu.choose(t.allocator, &search, null, 80, 0));
    try t.expect(menu.threadView() == null);
    var flat = Io.Reader.fixed("\x14\x13\r");
    try t.expectEqual(@as(?usize, 0), try menu.choose(t.allocator, &flat, null, 80, 0));
    try t.expect(menu.threadView() == null);
}

test "saved session sort cycles admitted views and keeps filtered fallback" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stock = (try keymap.Bindings.parse(a, "{}")).resume_keys;
    const aliases = (try keymap.Bindings.parse(a, "{\"app.session.toggleSort\":[\"f5\",\"f6\"]}")).resume_keys;
    const disabled = (try keymap.Bindings.parse(a, "{\"app.session.toggleSort\":[]}")).resume_keys;
    const action = keymap.ResumeAction.@"app.session.toggleSort";
    try t.expectEqual(@as(?keymap.ResumeAction, action), stock.get(.@"ctrl+s"));
    try t.expectEqual(@as(?keymap.ResumeAction, action), aliases.get(.f5));
    try t.expectEqual(@as(?keymap.ResumeAction, action), aliases.get(.f6));
    try t.expect(aliases.get(.@"ctrl+s") == null and disabled.get(.@"ctrl+s") == null);

    const root = if (@import("builtin").os.tag == .windows) "C:\\synthetic\\" else "/synthetic/";
    const labels: []const []const u8 = &.{ "late needle", "needle duplicate", "needle duplicate" };
    var rows = [_]Saved{
        .{ .named = true, .path = root ++ "c", .parent_hint = root ++ "p" },
        .{ .named = false, .path = root ++ "u" },
        .{ .named = true, .path = root ++ "p" },
    };
    const sort = "\x13";
    const down = "\x1b[B";
    const f5 = "\x1b[15~";
    const f6 = "\x1b[17~";
    const Mode = enum { recent, match, threaded };
    for ([_]struct {
        keys: []const u8,
        mode: Mode = .recent,
        selected: ?usize = 0,
        can_thread: bool = true,
        cached: bool = false,
        profile: ?*const keymap.ResumeBindings = null,
        visible: []const usize = &.{ 0, 1, 2 },
        named_only: bool = false,
        query: []const u8 = "",
    }{
        .{ .keys = "\r", .selected = 1 },
        .{ .keys = sort ++ "\r", .mode = .match },
        .{ .keys = sort ++ down ++ sort ++ "\r", .mode = .threaded, .selected = 1, .cached = true, .visible = &.{ 2, 0, 1 } },
        .{ .keys = sort ++ down ++ sort ++ sort ++ "\r", .selected = 1, .cached = true },
        .{ .keys = f5 ++ down ++ sort ++ f6 ++ "\r", .mode = .threaded, .selected = 1, .cached = true, .profile = &aliases, .visible = &.{ 2, 0, 1 } },
        .{ .keys = f5 ++ down ++ f6 ++ f5 ++ "\r", .selected = 1, .cached = true, .profile = &aliases },
        .{ .keys = sort ++ f5 ++ f6 ++ "\r", .selected = 1, .profile = &disabled },
        .{ .keys = "\x14\x03", .mode = .threaded, .selected = null, .cached = true, .profile = &disabled, .visible = &.{ 2, 0, 1 } },
        .{ .keys = sort ++ down ++ "\x14\x14\r", .mode = .match, .selected = 1, .cached = true },
        .{ .keys = sort ++ sort ++ "\r", .can_thread = false },
        .{ .keys = "needle" ++ sort ++ "\r", .mode = .match, .selected = 1, .visible = &.{ 1, 2, 0 }, .query = "needle" },
        .{ .keys = "needle" ++ sort ++ sort ++ "\r", .mode = .threaded, .selected = 1, .cached = true, .visible = &.{ 1, 2, 0 }, .query = "needle" },
        .{ .keys = sort ++ sort ++ "needle\r", .mode = .threaded, .selected = 1, .cached = true, .visible = &.{ 1, 2, 0 }, .query = "needle" },
        .{ .keys = "\x0e" ++ sort ++ sort ++ "\r", .mode = .threaded, .cached = true, .visible = &.{ 2, 0 }, .named_only = true },
        .{ .keys = sort ++ down ++ sort ++ "\x0e\r", .mode = .threaded, .cached = true, .visible = &.{ 2, 0 }, .named_only = true },
        .{ .keys = "no-hit" ++ sort ++ sort ++ "\r\x03", .mode = .threaded, .selected = null, .cached = true, .visible = &.{}, .query = "no-hit" },
    }) |case| {
        var indices: [rows.len]usize = undefined;
        var menu = Menu{
            .labels = labels,
            .matches = &indices,
            .saved = &rows,
            .can_thread = case.can_thread,
            .resume_keys = (case.profile orelse &stock).*,
        };
        defer if (menu.threads) |view| t.allocator.free(view);
        var input = Io.Reader.fixed(case.keys);
        try t.expectEqual(case.selected, try menu.choose(t.allocator, &input, null, 80, 1));
        const actual: Mode = if (menu.threaded) .threaded else if (menu.by_match) .match else .recent;
        try t.expectEqual(case.mode, actual);
        try t.expectEqual(case.cached, menu.threads != null);
        try t.expectEqual(case.named_only, menu.named_only);
        try t.expectEqualSlices(usize, case.visible, indices[0..menu.count]);
        try t.expectEqualStrings(case.query, menu.query[0..menu.len]);
    }
}

test "owned saved resume starts threaded and cycles all sorts through an active query" {
    const t = std.testing;
    const a = t.allocator;
    var sort_binding_memory = std.heap.ArenaAllocator.init(a);
    defer sort_binding_memory.deinit();
    const profile = try keymap.Bindings.parse(sort_binding_memory.allocator(),
        \\{"app.session.toggleSort":["f5","f6"]}
    );
    const disabled = try keymap.Bindings.parse(sort_binding_memory.allocator(),
        \\{"app.session.toggleSort":[]}
    );
    const root = if (@import("builtin").os.tag == .windows) "C:\\synthetic\\" else "/synthetic/";
    const labels: []const []const u8 = &.{ "late needle child", "needle other", "needle parent" };
    var rows = [_]Saved{
        .{ .path = root ++ "child", .named = true, .parent_hint = root ++ "parent" },
        .{ .path = root ++ "other", .named = true },
        .{ .path = root ++ "parent", .named = true },
    };
    const sort_a = "\x1b[15~";
    const sort_b = "\x1b[17~";
    const down = "\x1b[B";
    const tree_order: []const usize = &.{ 2, 0, 1 };
    const ranked: []const usize = &.{ 1, 2, 0 };
    const recent: []const usize = &.{ 0, 1, 2 };
    for ([_]struct {
        keys: []const u8,
        heading: []const u8,
        visible: []const usize,
        selected: ?usize,
        projection: bool = false,
        unbound: bool = false,
    }{
        .{ .keys = "\r", .heading = "[1/3] threaded Filter: ", .visible = tree_order, .selected = 2, .projection = true },
        .{ .keys = "needle" ++ sort_a ++ "\r", .heading = "[2/3] recent Filter: needle", .visible = recent, .selected = 1 },
        .{ .keys = "needle" ++ sort_a ++ sort_b ++ "\r", .heading = "[1/3] match Filter: needle", .visible = ranked, .selected = 1 },
        .{
            .keys = "needle" ++ sort_a ++ sort_b ++ down ++ sort_a ++ "\r",
            .heading = "[2/3] threaded Filter: needle",
            .visible = ranked,
            .selected = 2,
        },
        .{
            .keys = "needle" ++ sort_a ++ sort_b ++ down ++ sort_a ++ "\x15\r",
            .heading = "[1/3] threaded Filter: ",
            .visible = tree_order,
            .selected = 2,
            .projection = true,
        },
        .{
            .keys = "no-hit" ++ sort_a ++ sort_b ++ sort_a ++ "\r\x03",
            .heading = "[0/0] threaded Filter: no-hit",
            .visible = &.{},
            .selected = null,
        },
        .{
            .keys = "\x13" ++ sort_a ++ sort_b ++ "needle\r",
            .heading = "[1/3] threaded Filter: needle",
            .visible = ranked,
            .selected = 1,
            .unbound = true,
        },
    }) |example| {
        var indices: [rows.len]usize = undefined;
        var menu = Menu{
            .labels = labels,
            .matches = &indices,
            .saved = &rows,
            .can_thread = true,
            .initial_threaded = true,
            .resume_keys = if (example.unbound) disabled.resume_keys else profile.resume_keys,
        };
        defer if (menu.threads) |view| a.free(view);
        var typed = Io.Reader.fixed(example.keys);
        try t.expectEqual(example.selected, try menu.choose(a, &typed, null, 80, 0));
        try t.expectEqualSlices(usize, example.visible, menu.matches[0..menu.count]);
        try t.expectEqual(example.projection, menu.threadView() != null);
        var storage: [1024]u8 = undefined;
        var writer = Io.Writer.fixed(&storage);
        try menu.draw(&writer, 80);
        try t.expect(std.mem.indexOf(u8, writer.buffered(), example.heading) != null);
        const child_prefix = "| late needle child";
        try t.expectEqual(example.projection, std.mem.indexOf(u8, writer.buffered(), child_prefix) != null);
    }

    rows[0].parent_hint = null;
    var roots: [rows.len]usize = undefined;
    var all_roots = Menu{
        .labels = labels,
        .matches = &roots,
        .saved = &rows,
        .can_thread = true,
        .initial_threaded = true,
    };
    defer if (all_roots.threads) |view| a.free(view);
    var confirm_root = Io.Reader.fixed("\r");
    try t.expectEqual(@as(?usize, 0), try all_roots.choose(a, &confirm_root, null, 80, 0));
    try t.expectEqualSlices(usize, recent, all_roots.matches[0..all_roots.count]);
    for (all_roots.threadView().?) |row| try t.expectEqual(@as(usize, 0), row.depth);
}

test "named threaded resume projects admitted originals and keeps exact duplicate identity" {
    const t = std.testing;
    const a = t.allocator;
    const root = if (@import("builtin").os.tag == .windows) "C:\\synthetic\\" else "/synthetic/";
    const labels: []const []const u8 = &.{
        "same title",   "same title",       "title peer",        "UNDRAWN ANCESTOR",
        "named parent", "ambiguous parent", "UNDRAWN DUPLICATE", "ambiguous child root",
    };
    var rows = [_]Saved{
        .{ .named = true, .path = root ++ "orphan", .parent_hint = root ++ "excluded-parent" },
        .{ .named = true, .path = root ++ "child", .parent_hint = root ++ "parent" },
        .{ .named = true, .path = root ++ "peer" },
        .{ .named = false, .path = root ++ "excluded-parent", .parent_hint = root ++ "parent" },
        .{ .named = true, .path = root ++ "parent" },
        .{ .named = true, .path = root ++ "same-path" },
        .{ .named = false, .path = root ++ "same-path" },
        .{ .named = true, .path = root ++ "ambiguous-child", .parent_hint = root ++ "same-path" },
    };
    const expected: []const session_threads.Row = &.{
        .{ .index = 0, .depth = 0 }, .{ .index = 4, .depth = 0 }, .{ .index = 1, .depth = 1 },
        .{ .index = 2, .depth = 0 }, .{ .index = 5, .depth = 0 }, .{ .index = 7, .depth = 0 },
    };
    var binding_arena = std.heap.ArenaAllocator.init(a);
    defer binding_arena.deinit();
    const aliases = try keymap.Bindings.parse(binding_arena.allocator(), "{\"app.session.toggleNamedFilter\":\"f2\",\"app.session.toggleSort\":[\"f5\",\"f6\"]}");
    const disabled = try keymap.Bindings.parse(binding_arena.allocator(), "{\"app.session.toggleNamedFilter\":\"f2\",\"app.session.toggleSort\":[]}");
    const named = "\x1b[12~";
    const f5 = "\x1b[15~";
    const f6 = "\x1b[17~";
    const down = "\x1b[B";
    const thread = "\x14";
    const clear = "\x15";
    const row = "\r\x1b[2K";
    var indices: [rows.len]usize = undefined;
    var menu = Menu{ .labels = labels, .matches = &indices, .saved = &rows, .can_thread = true, .resume_keys = aliases.resume_keys, .page = 9 };
    defer if (menu.threads) |view| a.free(view);

    for ([_][]const u8{ named ++ f5 ++ down ++ f6 ++ "\r", thread ++ down ++ named ++ "\r" }) |keys| {
        var input = Io.Reader.fixed(keys);
        try t.expectEqual(@as(?usize, 1), try menu.choose(a, &input, null, 80, 0));
        try t.expect(menu.named_only and menu.threaded and menu.threads_named);
        try t.expectEqualDeep(expected, menu.threadView().?);
        try t.expectEqualSlices(usize, &.{ 0, 4, 1, 2, 5, 7 }, indices[0..menu.count]);
        var storage: [1024]u8 = undefined;
        var out = Io.Writer.fixed(&storage);
        try menu.draw(&out, 80);
        const frame = out.buffered();
        try t.expect(std.mem.indexOf(u8, frame, row ++ "  [3/6] threaded named Filter: ") != null);
        try t.expect(std.mem.indexOf(u8, frame, row ++ "  same title") != null);
        try t.expect(std.mem.indexOf(u8, frame, row ++ "> | same title") != null);
        try t.expect(std.mem.indexOf(u8, frame, row ++ "  ambiguous child root") != null);
        try t.expect(std.mem.indexOf(u8, frame, "UNDRAWN") == null);
        try t.expect(std.mem.indexOf(u8, frame, root) == null);
    }

    var cycle = Io.Reader.fixed(named ++ f5 ++ down ++ f6 ++ f5 ++ "\r");
    try t.expectEqual(@as(?usize, 1), try menu.choose(a, &cycle, null, 80, 0));
    try t.expect(menu.named_only and !menu.threaded and !menu.by_match);
    try t.expectEqualSlices(usize, &.{ 0, 1, 2, 4, 5, 7 }, indices[0..menu.count]);

    var removed = Io.Reader.fixed(thread ++ named ++ "\r");
    try t.expectEqual(@as(?usize, 0), try menu.choose(a, &removed, null, 80, 3));
    try t.expectEqualDeep(expected, menu.threadView().?);

    var all_again = Io.Reader.fixed(thread ++ down ++ named ++ named ++ "\r");
    try t.expectEqual(@as(?usize, 1), try menu.choose(a, &all_again, null, 80, 0));
    try t.expect(!menu.named_only and !menu.threads_named and menu.threadView() != null);
    try t.expectEqualSlices(usize, &.{ 4, 3, 0, 1, 2, 5, 6, 7 }, indices[0..menu.count]);

    var query = Io.Reader.fixed(thread ++ named ++ "title\r");
    try t.expectEqual(@as(?usize, 2), try menu.choose(a, &query, null, 80, 0));
    try t.expect(menu.usesSavedMatchStyle() and menu.threadView() == null);
    try t.expectEqualStrings("title", menu.query[0..menu.len]);
    try t.expectEqualSlices(usize, &.{ 2, 0, 1 }, indices[0..menu.count]);
    var cleared = Io.Reader.fixed(thread ++ named ++ "title" ++ clear ++ "\r");
    try t.expectEqual(@as(?usize, 0), try menu.choose(a, &cleared, null, 80, 0));
    try t.expectEqualDeep(expected, menu.threadView().?);

    menu.resume_keys = disabled.resume_keys;
    var no_sort = Io.Reader.fixed(named ++ thread ++ "\x13" ++ f5 ++ f6 ++ "\r");
    try t.expectEqual(@as(?usize, 0), try menu.choose(a, &no_sort, null, 80, 0));
    try t.expect(menu.named_only and !menu.threaded and menu.threadView() == null);
    try t.expectEqualSlices(usize, &.{ 0, 1, 2, 4, 5, 7 }, indices[0..menu.count]);

    menu.resume_keys = aliases.resume_keys;
    for (&rows) |*saved| saved.named = false;
    var no_results = Io.Reader.fixed(thread ++ named ++ "\r\x03");
    try t.expectEqual(@as(?usize, null), try menu.choose(a, &no_results, null, 80, 0));
    try t.expect(menu.named_only and menu.threaded and menu.threads_named);
    try t.expectEqual(@as(usize, 0), menu.count);
    try t.expectEqual(@as(usize, 0), menu.threadView().?.len);
}

test "named thread projection allocation failure leaves the existing view and focus unchanged" {
    const Exercise = struct {
        fn run(a: Allocator) !void {
            const t = std.testing;
            const root = if (@import("builtin").os.tag == .windows) "C:\\synthetic\\" else "/synthetic/";
            const labels: []const []const u8 = &.{ "named child", "unnamed peer", "named parent" };
            var rows = [_]Saved{
                .{ .named = true, .path = root ++ "child", .parent_hint = root ++ "parent" },
                .{ .named = false, .path = root ++ "peer" },
                .{ .named = true, .path = root ++ "parent" },
            };
            var indices: [3]usize = undefined;
            var menu = Menu{ .labels = labels, .matches = &indices, .saved = &rows, .can_thread = true };
            defer if (menu.threads) |view| a.free(view);
            menu.filter();
            try menu.toggleThreads(a);
            const full = menu.threadView().?;
            const full_focus = menu.pos;
            menu.toggleNamed(a) catch |err| {
                try t.expect(menu.threaded and !menu.named_only and !menu.threads_named and !menu.by_match);
                try t.expect(menu.threadView().?.ptr == full.ptr);
                try t.expectEqual(full_focus, menu.pos);
                try t.expectEqualSlices(usize, &.{ 2, 0, 1 }, indices[0..menu.count]);
                return err;
            };
            try t.expect(menu.threaded and menu.named_only and menu.threads_named);
            try t.expectEqual(@as(usize, 0), menu.matches[menu.pos]);

            try menu.cycleResumeSort(a);
            try menu.cycleResumeSort(a);
            const previous = menu.threads.?;
            const previous_focus = menu.pos;
            menu.cycleResumeSort(a) catch |err| {
                try t.expect(!menu.threaded and menu.named_only and menu.threads_named and menu.by_match);
                try t.expect(menu.threads.?.ptr == previous.ptr);
                try t.expectEqual(previous_focus, menu.pos);
                try t.expectEqualSlices(usize, &.{ 0, 2 }, indices[0..menu.count]);
                return err;
            };
            try t.expect(menu.threaded and menu.named_only and menu.threads_named);
            try t.expectEqual(@as(usize, 0), menu.matches[menu.pos]);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Exercise.run, .{});
}

test "saved named filter honors scoped aliases and explicit unbinding" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const single = (try keymap.Bindings.parse(a, "{\"app.session.toggleNamedFilter\":\"f5\"}")).resume_keys;
    const aliases = (try keymap.Bindings.parse(a, "{\"app.session.toggleNamedFilter\":[\"f5\",\"f6\"]}")).resume_keys;
    const disabled = (try keymap.Bindings.parse(a, "{\"app.session.toggleNamedFilter\":[]}")).resume_keys;
    const action = keymap.ResumeAction.@"app.session.toggleNamedFilter";
    try t.expectEqual(@as(?keymap.ResumeAction, action), single.get(.f5));
    try t.expect(single.get(.f6) == null);
    try t.expectEqual(@as(?keymap.ResumeAction, action), aliases.get(.f5));
    try t.expectEqual(@as(?keymap.ResumeAction, action), aliases.get(.f6));
    for ([_]keymap.ResumeBindings{ single, aliases, disabled }) |map|
        try t.expect(map.get(.@"ctrl+n") == null);
    try t.expect(disabled.get(.f5) == null and disabled.get(.f6) == null);

    var rows = [_]Saved{
        .{ .named = true, .path = "owned-a" },
        .{ .named = false, .path = "owned-b" },
        .{ .named = true, .path = "owned-c" },
        .{ .named = true, .path = "owned-d" },
        .{ .named = false, .path = "owned-e" },
    };
    var indices: [rows.len]usize = undefined;
    var menu = Menu{
        .labels = &.{ "duplicate", "untitled middle", "named neighbor", "duplicate", "untitled last" },
        .matches = &indices,
        .saved = &rows,
    };
    for ([_]struct {
        profile: *const keymap.ResumeBindings,
        keys: []const u8,
        initial: usize,
        selected: usize,
        filtered: bool = false,
    }{
        .{ .profile = &single, .keys = "\x1b[15~\r", .initial = 1, .selected = 2, .filtered = true },
        .{ .profile = &single, .keys = "\x0e\r", .initial = 1, .selected = 1 },
        .{ .profile = &single, .keys = "\x1b[17~\r", .initial = 1, .selected = 1 },
        .{ .profile = &aliases, .keys = "\x1b[17~\r", .initial = 4, .selected = 3, .filtered = true },
        .{ .profile = &aliases, .keys = "\x1b[15~\r", .initial = 3, .selected = 3, .filtered = true },
        .{ .profile = &aliases, .keys = "\x1b[15~\x1b[17~\r", .initial = 1, .selected = 2 },
        .{ .profile = &disabled, .keys = "\x0e\x1b[15~\x1b[17~\r", .initial = 1, .selected = 1 },
    }) |case| {
        menu.resume_keys = case.profile.*;
        var input = Io.Reader.fixed(case.keys);
        try t.expectEqual(@as(?usize, case.selected), try menu.choose(t.allocator, &input, null, 80, case.initial));
        try t.expectEqual(case.filtered, menu.named_only);
        const visible: []const usize = if (case.filtered) &.{ 0, 2, 3 } else &.{ 0, 1, 2, 3, 4 };
        try t.expectEqualSlices(usize, visible, indices[0..menu.count]);
        try t.expect(menu.len == 0 and !menu.show_paths and !menu.by_match);
    }

    for (&rows) |*row| row.named = false;
    menu.resume_keys = aliases;
    var empty = Io.Reader.fixed("\x1b[17~\r\x03");
    try t.expectEqual(@as(?usize, null), try menu.choose(t.allocator, &empty, null, 80, 1));
    try t.expect(menu.named_only and menu.count == 0 and empty.bufferedLen() == 0);
}

test "model order skips disabled choices, cannot reorder hidden rows and rejects pasted controls" {
    const t = std.testing;
    var indices: [4]usize = undefined;
    var flags = [_]bool{ true, false, true, true };
    var order = [_]usize{ 2, 1, 0, 3 };
    var menu = Menu{ .labels = &.{ "a", "b", "c", "d" }, .matches = &indices, .checked = &flags, .order = &order };
    var keys = Io.Reader.fixed("\x1b[1;3B\x13");
    try t.expectEqual(@as(?usize, 2), try menu.choose(t.allocator, &keys, null, 80, 0));
    try t.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, &order);
    keys = Io.Reader.fixed("\x1b[200~\x10\x13\x1b[201~\r");
    try t.expectError(error.InvalidPaste, menu.choose(t.allocator, &keys, null, 80, 0));
    keys = Io.Reader.fixed("d\x1b[1;3A\x1b[200~ \r\x1b[201~\r");
    try t.expectEqual(@as(?usize, 3), try menu.choose(t.allocator, &keys, null, 80, 0));
    try t.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, &order);
    try t.expect(!flags[1]);
    keys = Io.Reader.fixed("\x10\x10\r");
    _ = try menu.choose(t.allocator, &keys, null, 80, 0);
    try t.expectEqualSlices(bool, &.{ false, false, false, false }, &flags);
}

test "model relevance returns original positions and leaves hidden rows alone" {
    const t = std.testing;
    const items = [_]model_search.Item{
        .{ .provider = "radius", .id = "alpha" },
        .{ .provider = "radius", .id = "solo" },
        .{ .provider = "radius", .id = "radius-astra" },
    };
    var order = [_]usize{ 1, 2, 0 };
    var enabled = [_]bool{ true, false, true };
    var matches: [3]usize = undefined;
    var scratch: [3]model_search.Hit = undefined;
    var menu = Menu{
        .labels = &.{ "a", "b", "c" },
        .matches = &matches,
        .order = &order,
        .checked = &enabled,
        .model_items = &items,
        .model_scratch = &scratch,
    };
    menu.filter();
    try t.expectEqualSlices(usize, &order, matches[0..menu.count]);
    @memcpy(menu.query[0..5], "astra");
    menu.len = 5;
    menu.filter();
    try t.expectEqualSlices(usize, &.{2}, matches[0..menu.count]);
    menu.reorder(false);
    try t.expectEqualSlices(usize, &.{ 1, 2, 0 }, &order);
    @memcpy(menu.query[0..34], "a " ** 17);
    menu.len = 34;
    menu.filter();
    try t.expectEqual(@as(usize, 0), menu.count);
    try t.expectEqualSlices(bool, &.{ true, false, true }, &enabled);
}

test "typed filtered model reorder swaps only adjacent enabled order slots and keeps the selected model" {
    const t = std.testing;
    var items = [_]model_search.Item{
        .{ .provider = "mesa", .id = "zq-amber", .label = "duo" },
        .{ .provider = "tide", .id = "muted" },
        .{ .provider = "tide", .id = "zq-brass", .label = "duo" },
        .{ .provider = "mesa", .id = "orbit" },
        .{ .provider = "mesa", .id = "zq-coral" },
        .{ .provider = "tide", .id = "zq-dune" },
        .{ .provider = "tide", .id = "zq-ember" },
    };
    const enabled_before = [_]bool{ true, false, true, true, true, false, true };
    var enabled = enabled_before;
    const first_order = [_]usize{ 2, 1, 0, 3, 4, 5, 6 };
    const swapped_order = [_]usize{ 0, 1, 2, 3, 4, 5, 6 };
    var order = first_order;
    var matches: [items.len]usize = undefined;
    var scratch: [items.len]model_search.Hit = undefined;
    var menu: Menu = .{
        .labels = &.{ "one", "two", "three", "four", "five", "six", "seven" },
        .matches = &matches,
        .checked = &enabled,
        .order = &order,
        .model_items = &items,
        .model_scratch = &scratch,
    };
    @memcpy(menu.query[0..2], "zq");
    menu.len = 2;
    menu.filter();
    try t.expectEqualSlices(usize, &.{ 2, 0, 4, 5, 6 }, matches[0..menu.count]);
    try t.expect(menu.modelScopeShortcut(.@"alt+down"));
    try t.expectEqualSlices(usize, &swapped_order, &order);
    try t.expectEqualSlices(usize, &.{ 0, 2, 4, 5, 6 }, matches[0..menu.count]);
    try t.expectEqual(@as(usize, 1), menu.pos);
    try t.expectEqual(@as(usize, 2), matches[menu.pos]);

    // A hidden enabled slot blocks the next swap even though its neighbors match.
    try t.expect(menu.modelScopeShortcut(.@"alt+down"));
    try t.expectEqualSlices(usize, &swapped_order, &order);
    try t.expectEqual(@as(usize, 2), matches[menu.pos]);
    try t.expect(menu.modelScopeShortcut(.@"alt+up"));
    try t.expectEqualSlices(usize, &first_order, &order);
    try t.expectEqual(@as(usize, 0), menu.pos);
    try t.expectEqual(@as(usize, 2), matches[menu.pos]);

    // Neither skip an immediately visible disabled peer nor move a disabled row.
    menu.pos = 2;
    try t.expect(menu.modelScopeShortcut(.@"alt+down"));
    try t.expectEqual(@as(usize, 4), matches[menu.pos]);
    menu.pos = 3;
    try t.expect(menu.modelScopeShortcut(.@"alt+up"));
    try t.expectEqual(@as(usize, 5), matches[menu.pos]);
    try t.expectEqualSlices(usize, &first_order, &order);

    // Strict relevance blocks a silent swap even when the full order
    // agrees with the ranked direction. Check opposed full order too.
    items[0].rank = 1;
    @memcpy(menu.query[0..6], "zq duo");
    menu.len = 6;
    for ([_][items.len]usize{ first_order, swapped_order }) |expected_order| {
        order = expected_order;
        menu.filter();
        try t.expectEqualSlices(usize, &.{ 2, 0 }, matches[0..menu.count]);
        try t.expect(scratch[0].score_tenths < scratch[1].score_tenths);
        const strict_hits = [2]model_search.Hit{ scratch[0], scratch[1] };
        for ([_]Key{ .@"alt+down", .@"alt+up" }, 0..) |key, pos| {
            menu.pos = pos;
            try t.expect(menu.modelScopeShortcut(key));
            try t.expectEqual(pos, menu.pos);
            try t.expectEqualSlices(usize, &expected_order, &order);
            try t.expectEqualSlices(usize, &.{ 2, 0 }, matches[0..menu.count]);
            for (strict_hits, scratch[0..2]) |before, after| {
                try t.expectEqual(before.index, after.index);
                try t.expectEqual(before.order, after.order);
                try t.expectEqual(before.score_tenths, after.score_tenths);
            }
        }
    }

    @memcpy(menu.query[0..3], "xxx");
    menu.len = 3;
    menu.filter();
    try t.expectEqual(@as(usize, 0), menu.count);
    try t.expect(menu.modelScopeShortcut(.@"alt+up"));
    try t.expectEqualSlices(usize, &swapped_order, &order);

    // Restore a real tied, eligible pair before testing invalid staging.
    items[0].rank = 0;
    order = first_order;
    @memcpy(menu.query[0..6], "zq duo");
    menu.len = 6;
    menu.filter();
    try t.expectEqualSlices(usize, &.{ 2, 0 }, matches[0..menu.count]);
    try t.expectEqual(scratch[0].score_tenths, scratch[1].score_tenths);
    try t.expect(menu.modelScopeShortcut(.@"alt+down"));
    try t.expectEqualSlices(usize, &swapped_order, &order);
    try t.expectEqualSlices(usize, &.{ 0, 2 }, matches[0..menu.count]);
    try t.expectEqual(@as(usize, 1), menu.pos);
    try t.expect(menu.modelScopeShortcut(.@"alt+up"));
    try t.expectEqualSlices(usize, &first_order, &order);
    try t.expectEqualSlices(usize, &.{ 2, 0 }, matches[0..menu.count]);
    try t.expectEqual(@as(usize, 0), menu.pos);

    // A corrupt unrelated slot or descriptor must not touch live state.
    const before_hits = [2]model_search.Hit{ scratch[0], scratch[1] };
    order[6] = order[5];
    try t.expect(menu.modelScopeShortcut(.@"alt+down"));
    try t.expectEqualSlices(usize, &.{ 2, 1, 0, 3, 4, 5, 5 }, &order);
    order = first_order;
    items[6].id = "";
    try t.expect(menu.modelScopeShortcut(.@"alt+down"));
    try t.expectEqualSlices(usize, &first_order, &order);
    try t.expectEqualSlices(usize, &.{ 2, 0 }, matches[0..menu.count]);
    try t.expectEqual(@as(usize, 0), menu.pos);
    try t.expectEqualStrings("zq duo", menu.query[0..menu.len]);
    for (before_hits, scratch[0..2]) |before, after| {
        try t.expectEqual(before.index, after.index);
        try t.expectEqual(before.order, after.order);
        try t.expectEqual(before.score_tenths, after.score_tenths);
    }
    try t.expectEqualSlices(bool, &enabled_before, &enabled);
}

test "configured tree modes filter metadata without replacing the underlying entry indices" {
    var indices: [6]usize = undefined;
    var nodes = [_]Node{
        .{ .parent = null, .end = 6, .user_turn = true },
        .{ .parent = 0, .end = 2, .tool_result = true },
        .{ .parent = 0, .end = 3, .bookkeeping = true },
        .{ .parent = 0, .end = 4, .empty_assistant = true },
        .{ .parent = 0, .end = 5, .labeled = true },
        .{ .parent = 0, .end = 6 },
    };
    var menu: Menu = .{ .labels = &.{ "root", "tool", "metadata", "empty", "labeled", "active" }, .matches = &indices, .tree = &nodes, .mode = .default, .configured_tree = true };
    menu.filter();
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 4, 5 }, menu.matches[0..menu.count]);
    menu.filterTree(.no_tools);
    try std.testing.expectEqualSlices(usize, &.{ 0, 4, 5 }, menu.matches[0..menu.count]);
    menu.filterTree(.labeled);
    try std.testing.expectEqualSlices(usize, &.{4}, menu.matches[0..menu.count]);
    menu.filterTree(.all);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 4, 5 }, menu.matches[0..menu.count]);
    menu.configured_tree = false;
    menu.filterTree(.all);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4, 5 }, menu.matches[0..menu.count]);
    try std.testing.expectEqual(Filter.default, Filter.all.next(true));
    try std.testing.expectEqual(Filter.no_tools, Filter.all.next(false));
    try std.testing.expectEqual(Filter.users, try Filter.fromConfig("user-only"));
    try std.testing.expectError(error.InvalidTreeFilterMode, Filter.fromConfig("tool-only"));
    menu.configured_tree = true;
    nodes[0].labeled = true;
    nodes[5].labeled = true;
    menu.initial_mode = .labeled;
    var input = Io.Reader.fixed("\r");
    try std.testing.expectEqual(@as(?usize, 4), try menu.choose(std.testing.allocator, &input, null, 80, 4));
}

test "saved picker uses original Unicode title offsets without searching paths" {
    const t = std.testing;
    const titles: []const []const u8 = &.{ "🧪 KÉLVIN current", "KÉLVIN older", "ordinary unrelated" };
    var saved = [_]Saved{
        .{ .named = true, .path = "work/new" },
        .{ .named = true, .path = "work/old" },
        .{ .named = true, .path = "work/café-unsearchable-token" },
    };
    var indices: [3]usize = undefined;
    var menu = Menu{ .labels = titles, .matches = &indices, .saved = &saved };
    var natural = Io.Reader.fixed("kélvin\r");
    try t.expectEqual(@as(?usize, 0), try menu.choose(t.allocator, &natural, null, 80, 0));
    try t.expectEqual(@as(usize, "🧪 ".len), saved[0].offset);
    try t.expectEqual(@as(usize, 0), saved[1].offset);
    var ranked = Io.Reader.fixed("kélvin\x13\r");
    try t.expectEqual(@as(?usize, 1), try menu.choose(t.allocator, &ranked, null, 80, 0));
    var path_only = Io.Reader.fixed("\x10CAFÉ-unsearchable-token\r\x03");
    try t.expectEqual(@as(?usize, null), try menu.choose(t.allocator, &path_only, null, 80, 0));
}

test "transcript motion is clamped with narrow pages and no visible rows" {
    const t = std.testing;
    var menu: Menu = .{ .labels = &.{}, .matches = &.{}, .page = 1 };
    for (std.meta.tags(keymap.TranscriptMotion)) |action| {
        menu.transcriptMotion(action);
        try t.expectEqual(@as(usize, 0), menu.pos);
    }
    menu.count = 3;
    menu.transcriptMotion(.@"tui.altScreen.halfPageDown");
    try t.expectEqual(@as(usize, 1), menu.pos);
    menu.transcriptMotion(.@"tui.altScreen.bottom");
    menu.transcriptMotion(.@"tui.altScreen.lineDown");
    try t.expectEqual(@as(usize, 2), menu.pos);
    menu.transcriptMotion(.@"tui.altScreen.top");
    menu.transcriptMotion(.@"tui.altScreen.lineUp");
    try t.expectEqual(@as(usize, 0), menu.pos);
}

test "scrollbar thumb spans a fitting list and moves between scrollable endpoints" {
    const t = std.testing;
    try t.expectEqual(ScrollThumb{ .first = 0, .last = 0 }, ScrollThumb.forPage(0, 8, 0));
    try t.expectEqual(ScrollThumb{ .first = 0, .last = 8 }, ScrollThumb.forPage(6, 8, 0));
    try t.expectEqual(ScrollThumb{ .first = 0, .last = 4 }, ScrollThumb.forPage(16, 8, 0));
    try t.expectEqual(ScrollThumb{ .first = 2, .last = 6 }, ScrollThumb.forPage(16, 8, 4));
    try t.expectEqual(ScrollThumb{ .first = 4, .last = 8 }, ScrollThumb.forPage(16, 8, 8));
}

test "transcript prompt motion follows only matched rows and closing search retains selection" {
    const t = std.testing;
    const text = [_][]const u8{ "new user", "new reply", "past user", "past reply", "old user" };
    const user = [_]bool{ true, false, true, false, true };
    var matched: [text.len]usize = undefined;
    var menu: Menu = .{ .labels = &text, .matches = &matched, .transcript_prompts = &user };
    menu.filter();
    menu.transcriptMotion(.@"tui.altScreen.previousPrompt");
    try t.expectEqual(@as(usize, 2), menu.pos);
    menu.transcriptMotion(.@"tui.altScreen.nextPrompt");
    try t.expectEqual(@as(usize, 0), menu.pos);
    @memcpy(menu.query[0..4], "past");
    menu.len = 4;
    menu.filter();
    menu.transcriptMotion(.@"tui.altScreen.searchNext");
    try t.expectEqual(@as(usize, 3), menu.matches[menu.pos]);
    menu.transcriptMotion(.@"tui.altScreen.searchClose");
    try t.expectEqual(@as(usize, 0), menu.len);
    try t.expectEqual(@as(usize, 3), menu.matches[menu.pos]);
}
