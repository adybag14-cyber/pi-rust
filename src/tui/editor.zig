//! Bounded VT keyboard editor. Terminal mode changes are kept in terminal.zig.
//! Cursor offsets land at UTF-8 extended grapheme boundaries.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const render = @import("render.zig");
const input = @import("input.zig");
const keys = @import("keys.zig");

pub const History = struct {
    entries: [40][]u8 = undefined,
    len: usize = 0,

    pub fn clear(self: *History, a: Allocator) void {
        for (self.entries[0..self.len]) |entry| a.free(entry);
        self.len = 0;
    }

    pub fn remember(self: *History, a: Allocator, message: input.Message) !void {
        const text = std.mem.trim(u8, message.text, " \t\r\n");
        // Never recall local commands (notably /login), clipboard contents
        // or multiline text. History is memory-only and session-scoped.
        if (message.literal or text.len == 0 or text.len > 4096 or text[0] == '/' or std.mem.indexOfAny(u8, text, "\r\n\x1b") != null) return;
        for (self.entries[0..self.len], 0..) |entry, i| {
            if (!eq(entry, text)) continue;
            // Reusing a prompt moves its original allocation to the end.
            std.mem.copyForwards([]u8, self.entries[i .. self.len - 1], self.entries[i + 1 .. self.len]);
            self.entries[self.len - 1] = entry;
            return;
        }
        const copy = try a.dupe(u8, text);
        if (self.len == self.entries.len) {
            a.free(self.entries[0]);
            std.mem.copyForwards([]u8, self.entries[0 .. self.len - 1], self.entries[1..self.len]);
            self.len -= 1;
        }
        self.entries[self.len] = copy;
        self.len += 1;
    }
};

// Preserve a twelve-column editing area and use at most a three-cell margin.
test "fullscreen editor margins keep the content area bounded" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 0), horizontalPadding(7, 3));
    try t.expectEqual(@as(usize, 0), horizontalPadding(12, 3));
    try t.expectEqual(@as(usize, 1), horizontalPadding(14, 3));
    try t.expectEqual(@as(usize, 3), horizontalPadding(20, 999));
    var storage: [160]u8 = undefined;
    var writer = Io.Writer.fixed(&storage);
    try Buffer.drawRowPadded(&writer, "wide界", 7, 20, "> ", false, 3);
    try t.expect(std.mem.indexOf(u8, writer.buffered(), "   > wide界") != null);
}

pub fn horizontalPadding(columns: usize, requested: usize) usize {
    return @min(@min(requested, 3), (columns -| 12) / 2);
}

pub const DoubleEscapeAction = enum {
    none,
    tree,
    fork,

    fn command(self: DoubleEscapeAction) ?[]const u8 {
        return switch (self) {
            .none => null,
            .tree => "/tree",
            .fork => "/fork",
        };
    }
};

// The raw editor may identify only its own complete seeded review frame.
pub const SeededReviewFrame = struct {
    wire: []const u8,
    body_len: usize,
};

pub const Options = struct {
    history: *const History,
    commands: []const []const u8,
    columns: usize = 80,
    rows: usize = 1,
    bindings: keys.Bindings = .{},
    initial_literal: ?[]const u8 = null,
    seeded_review_frame: ?*?SeededReviewFrame = null,
    autocomplete_max_visible: usize = 4,
    editor_padding_x: usize = 0,
    live_viewport: bool = false,
    double_escape: DoubleEscapeAction = .none,
    software_caret: bool = false,
    clear_on_shrink: bool = false,
    escape_timeout_ms: ?u16 = null,
    draft_clipboard: bool = false,
    draft_copy_on_select: bool = false,
    composer_job: ?*const input.ComposerJob = null,
    external_editor: ?input.ExternalEditor = null,
    intent: ?*input.Intent = null,

    fn suggestionCapacity(self: Options) usize {
        if (self.rows < 8 or self.columns < 12) return 0;
        // Leave space for the surrounding status and editable prompt.
        return @min(@min(self.autocomplete_max_visible, 20), self.rows -| 4);
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const clusters = @import("grapheme.zig");
const visual_rows = @import("visual_rows.zig");
const ascii_words = @import("word_ascii.zig");
const unicode_words = @import("word_navigate.zig");
const previous = clusters.previous;
const next = clusters.next;

const word_space = @import("../agent/command_space.zig");

fn beforeScalar(text: []const u8, cursor: usize) usize {
    var at = cursor - 1;
    while (at > 0 and text[at] & 0xc0 == 0x80) at -= 1;
    return at;
}

fn previousWord(text: []const u8, pos: usize) usize {
    if (ascii_words.step(text, pos, false)) |target| return target;
    if (unicode_words.step(text, pos, false)) |target|
        return if (clusters.boundary(text, target)) target else previous(text, target);
    var i = pos;
    while (i > 0) {
        const at = beforeScalar(text, i);
        if (word_space.width(text[at..i]) == 0) break;
        i = at;
    }
    while (i > 0) {
        const at = beforeScalar(text, i);
        if (word_space.width(text[at..i]) != 0) break;
        i = at;
    }
    return if (clusters.boundary(text, i)) i else previous(text, i);
}

fn nextWord(text: []const u8, pos: usize) usize {
    if (ascii_words.step(text, pos, true)) |target| return target;
    if (unicode_words.step(text, pos, true)) |target| return clusters.ceil(text, target);
    var i = pos;
    while (i < text.len) {
        const width = word_space.width(text[i..]);
        if (width == 0) break;
        i += width;
    }
    while (i < text.len and word_space.width(text[i..]) == 0) {
        const width = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        i = @min(i + width, text.len);
    }
    return clusters.ceil(text, i);
}

fn lineStart(text: []const u8, at: usize) usize {
    const i = std.mem.lastIndexOfScalar(u8, text[0..at], '\n') orelse return 0;
    return i + 1;
}

fn lineEnd(text: []const u8, at: usize) usize {
    return std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
}

/// Imported drafts can contain CRLF. The editor treats the pair as one
/// cluster and must never leave the caret between the two bytes.
fn contentEnd(text: []const u8, at: usize) usize {
    const lf = lineEnd(text, at);
    if (lf < text.len and lf > at and text[lf - 1] == '\r') return lf - 1;
    return lf;
}

fn login(text: []const u8) bool {
    const t = std.mem.trimStart(u8, text, " \t\r\n");
    return t.len > 6 and eq(t[0..6], "/login") and std.ascii.isWhitespace(t[6]);
}

const Jump = enum { forward, backward };
const Selection = struct { from: usize, to: usize };

const Buffer = struct {
    bytes: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    selection_anchor: ?usize = null,
    preferred_column: ?usize = null,
    literal: bool = false,
    masked: bool = false,
    draft: ?[]u8 = null,
    draft_cursor: usize = 0,
    recalled: usize = 0,
    // Borrow only the already validated command tokens from Options.
    suggestions: std.ArrayList([]const u8) = .empty,
    selected: usize = 0,

    fn deinit(self: *Buffer, a: Allocator) void {
        self.suggestions.deinit(a);
        self.bytes.deinit(a);
        if (self.draft) |d| a.free(d);
    }

    fn selection(self: *const Buffer) ?Selection {
        if (self.literal or self.masked) return null;
        const anchor = self.selection_anchor orelse return null;
        if (anchor == self.cursor) return null;
        return .{ .from = @min(anchor, self.cursor), .to = @max(anchor, self.cursor) };
    }

    fn extendSelection(self: *Buffer, target: usize) void {
        if (self.literal or self.masked) return;
        const anchor = self.selection_anchor orelse self.cursor;
        self.cursor = target;
        self.selection_anchor = if (anchor == target) null else anchor;
    }

    fn insert(self: *Buffer, a: Allocator, text: []const u8, budget: usize) !void {
        if (text.len > budget - self.bytes.items.len) return error.LineTooLong;
        try self.bytes.insertSlice(a, self.cursor, text);
        self.selection_anchor = null;
        self.cursor += text.len;
        // Once secret entry starts, deleting or moving over the prefix
        // must not make key material visible to the terminal.
        self.checkLogin(self.cursor - text.len);
    }

    fn checkLogin(self: *Buffer, from: usize) void {
        if (self.masked) return;
        // Include each *changed* line, including a prefix newly formed by
        // joining two lines. Never unmask on a later edit.
        const text = self.bytes.items;
        const start = if (self.literal) lineStart(text, from) else 0;
        const end = lineEnd(text, self.cursor);
        self.masked = input.containsLogin(text[start..end]);
    }

    fn cut(self: *Buffer, from: usize, to: usize) void {
        self.bytes.replaceRangeAssumeCapacity(from, to - from, "");
        self.selection_anchor = null;
        self.cursor = from;
        self.checkLogin(from);
    }

    fn vertical(self: *Buffer, up: bool) void {
        const text = self.bytes.items;
        const start = lineStart(text, self.cursor);
        if (self.preferred_column == null) {
            self.preferred_column = clusters.count(text[start..self.cursor]);
        }
        if (up) {
            if (start == 0) return;
            self.cursor = lineStart(text, start - 1);
        } else {
            const end = lineEnd(text, self.cursor);
            if (end == text.len) return;
            self.cursor = end + 1;
        }
        const limit = contentEnd(text, self.cursor);
        for (0..self.preferred_column.?) |_| {
            if (self.cursor >= limit) break;
            self.cursor = next(text, self.cursor);
        }
    }

    fn jump(self: *Buffer, needle: []const u8, direction: Jump) void {
        if (self.masked) return;
        const text = self.bytes.items;
        switch (direction) {
            .forward => {
                var start = self.cursor + 1;
                while (start < text.len) {
                    const offset = std.mem.indexOf(u8, text[start..], needle) orelse return;
                    const at = start + offset;
                    if (clusters.boundary(text, at)) {
                        self.cursor = at;
                        return;
                    }
                    start = at + needle.len;
                }
            },
            .backward => {
                var end = self.cursor;
                while (std.mem.lastIndexOf(u8, text[0..end], needle)) |at| {
                    if (clusters.boundary(text, at)) {
                        self.cursor = at;
                        return;
                    }
                    end = at;
                }
            },
        }
    }

    fn visualWidth(self: *const Buffer, opts: Options) ?usize {
        if (!self.literal or self.masked or opts.rows < 8 or opts.columns < 12 or self.bytes.items.len > 65536) return null;
        const columns = opts.columns - 2 * horizontalPadding(opts.columns, opts.editor_padding_x);
        if (columns < 8) return null;
        return @min(columns - 5, 320);
    }

    fn stepVisualRows(self: *Buffer, up: bool, opts: Options, distance: usize) bool {
        const width = self.visualWidth(opts) orelse return false;
        const text = self.bytes.items;
        const moved = visual_rows.vertical(text, width, self.cursor, up, distance) orelse return false;
        if (moved.origin.begin == moved.target.begin) return true;
        // A short row may have clamped the old goal at its last legal slot.
        // If reflow puts that caret inside this row, use its actual column.
        const last_origin_caret = if (moved.origin.logical_end)
            moved.origin.end
        else
            moved.origin.begin + previous(text[moved.origin.begin..moved.origin.end], moved.origin.end - moved.origin.begin);
        if (self.preferred_column == null or self.cursor < last_origin_caret) {
            self.preferred_column = clusters.count(text[moved.origin.begin..self.cursor]);
        }
        var dest = moved.target.begin;
        for (0..self.preferred_column.?) |_| {
            if (dest >= moved.target.end) break;
            dest = next(text, dest);
        }
        // A shared wrap boundary belongs to the following row. When a
        // preferred column overruns a soft row, keep the caret in it.
        if (!moved.target.logical_end and dest == moved.target.end) {
            dest = moved.target.begin + previous(text[moved.target.begin..moved.target.end], dest - moved.target.begin);
        }
        self.cursor = dest;
        return true;
    }

    fn stepPage(self: *Buffer, up: bool, opts: Options) void {
        if (!self.literal or self.masked) return;
        const lines = @max(5, @min(opts.rows, 4096) * 3 / 10);
        if (self.stepVisualRows(up, opts, lines)) return;
        for (0..lines) |_| {
            const before = self.cursor;
            self.vertical(up);
            if (self.cursor == before) break;
        }
    }

    fn recall(self: *Buffer, a: Allocator, history: *const History, older: bool, budget: usize) !void {
        if (self.literal or self.masked) return;
        if (older) {
            if (self.recalled == history.len) return;
            if (self.recalled == 0) {
                const draft = try a.dupe(u8, self.bytes.items);
                if (self.draft) |last| a.free(last);
                self.draft = draft;
                self.draft_cursor = self.cursor;
            }
            self.recalled += 1;
        } else {
            if (self.recalled == 0) return;
            self.recalled -= 1;
        }
        const line = if (self.recalled == 0) self.draft.? else history.entries[history.len - self.recalled];
        self.cut(0, self.bytes.items.len);
        try self.insert(a, line, budget);
        if (self.recalled == 0) {
            self.cursor = self.draft_cursor;
            a.free(line);
            self.draft = null;
            self.draft_cursor = 0;
        }
    }

    fn commandWordEnd(self: *const Buffer) usize {
        return std.mem.indexOfAny(u8, self.bytes.items, " \t") orelse self.bytes.items.len;
    }

    fn complete(self: *Buffer, a: Allocator, opts: Options, budget: usize) !void {
        return self.completeWithUndo(a, opts, budget, null);
    }

    fn completeWithUndo(self: *Buffer, a: Allocator, opts: Options, budget: usize, undo: ?*Edits) !void {
        const show = opts.suggestionCapacity() != 0;
        self.suggestions.clearRetainingCapacity();
        self.selected = 0;
        const text = self.bytes.items;
        const word_end = self.commandWordEnd();
        if (self.literal or self.masked or self.cursor != word_end or word_end < @as(usize, if (show) 1 else 2) or text[0] != '/') return;
        const has_arguments = word_end < text.len;
        const prefix = text[1..word_end];
        var common: ?[]const u8 = null;
        var matches: usize = 0;
        for (opts.commands) |name| {
            if (name.len == 0 or name.len > 256 or !std.mem.startsWith(u8, name, prefix)) continue;
            // Do not reinterpret existing arguments as authentication data.
            if (has_arguments and (eq(name, "login") or eq(name, "logout"))) continue;
            for (name) |b| {
                if (b < 33 or b > 126) break;
            } else {
                matches += 1;
                if (show) try self.suggestions.append(a, name);
                if (common) |last| {
                    var n: usize = prefix.len;
                    while (n < last.len and n < name.len and last[n] == name[n]) n += 1;
                    common = last[0..n];
                } else common = name;
            }
        }
        if (common) |found| {
            const new_bytes = found.len - prefix.len + @as(usize, @intFromBool(matches == 1 and !has_arguments));
            if (new_bytes > budget -| text.len) return error.LineTooLong;
            // A menu opening alone does not edit text or move the caret.
            if (undo) |edits| {
                if (new_bytes != 0 or (matches == 1 and has_arguments)) try edits.save(a, self);
            }
            try self.insert(a, found[prefix.len..], budget);
            if (matches == 1) {
                self.suggestions.clearRetainingCapacity();
                if (has_arguments) self.cursor = next(self.bytes.items, self.cursor) else try self.insert(a, " ", budget);
            }
        }
    }

    fn accept(self: *Buffer, a: Allocator, budget: usize) !void {
        // Only edit the visible command token; an explicit subsequent Enter
        // is required to execute it. Never rewrite its original arguments.
        const name = self.suggestions.items[self.selected];
        self.suggestions.clearRetainingCapacity();
        const word_end = self.commandWordEnd();
        if (self.cursor != word_end or word_end == 0 or self.bytes.items[0] != '/' or self.literal or self.masked) return;
        const has_arguments = word_end < self.bytes.items.len;
        if (has_arguments and (eq(name, "login") or eq(name, "logout"))) return;
        const preserved = 1 + self.bytes.items.len - word_end;
        const new_bytes = name.len + @as(usize, @intFromBool(!has_arguments));
        if (new_bytes > budget -| preserved) return error.LineTooLong;
        self.cut(1, word_end);
        try self.insert(a, name, budget);
        if (has_arguments) self.cursor = next(self.bytes.items, self.cursor) else try self.insert(a, " ", budget);
    }

    fn moveSuggestion(self: *Buffer, action: Action, page: usize) bool {
        const count = self.suggestions.items.len;
        if (count == 0) return false;
        switch (action) {
            .older => self.selected = if (self.selected == 0) count - 1 else self.selected - 1,
            .newer => self.selected = (self.selected + 1) % count,
            .page_up => self.selected -|= @max(1, page),
            .page_down => self.selected = @min(count - 1, self.selected + @max(1, page)),
            else => return false,
        }
        return true;
    }

    fn submit(self: *Buffer, a: Allocator) ![]u8 {
        if (self.masked and !login(self.bytes.items)) return error.CredentialsInPaste;
        if (self.literal) return std.mem.concat(a, u8, &.{ input.start, self.bytes.items, input.end });
        return self.bytes.toOwnedSlice(a);
    }

    // Reserve a conservative two cells per non-ASCII scalar. Saving the
    // actual cursor avoids trying to infer grapheme widths for repositioning.
    fn draw(self: *const Buffer, writer: *Io.Writer, columns: usize, block: bool) !void {
        return self.drawPadded(writer, columns, block, 0);
    }

    fn drawPadded(self: *const Buffer, writer: *Io.Writer, columns: usize, block: bool, padding: usize) !void {
        return drawRowPadded(writer, self.bytes.items, self.cursor, columns, if (self.literal or block) "| " else "> ", self.masked, padding);
    }

    fn drawRow(writer: *Io.Writer, text: []const u8, at: ?usize, columns: usize, prefix: []const u8, masked: bool) !void {
        return drawRowPadded(writer, text, at, columns, prefix, masked, 0);
    }

    fn drawRowPadded(writer: *Io.Writer, text: []const u8, at: ?usize, raw_columns: usize, prefix: []const u8, masked: bool, requested_padding: usize) !void {
        return drawRowCaret(writer, text, at, raw_columns, prefix, masked, requested_padding, false);
    }

    fn drawRowCaret(writer: *Io.Writer, text: []const u8, at: ?usize, raw_columns: usize, prefix: []const u8, masked: bool, requested_padding: usize, soft: bool) !void {
        return drawRowSelection(writer, text, at, raw_columns, prefix, masked, requested_padding, soft, null);
    }

    fn drawRowSelection(writer: *Io.Writer, text: []const u8, at: ?usize, raw_columns: usize, prefix: []const u8, masked: bool, requested_padding: usize, soft: bool, selected_range: ?Selection) !void {
        try writer.writeAll("\r\x1b[2K");
        const padding = horizontalPadding(raw_columns, requested_padding);
        const columns = raw_columns - 2 * padding;
        if (columns < 8) return;
        try writer.writeAll("   "[0..padding]);
        try writer.writeAll(prefix);
        if (masked) {
            const hidden = "/login [hidden]";
            return writer.writeAll(hidden[0..@min(hidden.len, columns - 3)]);
        }
        const cursor = at orelse 0;
        const width: usize = @min(columns - 5, 320);
        var left = cursor;
        if (cursor > text.len) return error.InvalidDisplayBoundary;
        var remaining: usize = width;
        const start = clusters.window(text, cursor, width * 4);
        while (left > start) {
            const prev = start + previous(text[start..], left - start);
            if (prev < start or prev >= left) return error.InvalidDisplayBoundary;
            remaining = clusters.remainingCells(text[prev..left], remaining) orelse break;
            left = prev;
        }
        if (left != 0) try writer.writeByte('<');
        try writeSelected(writer, text, left, cursor, selected_range);
        if (cursor == text.len) {
            if (soft and at != null) try writer.writeAll("\x1b7\x1b[7m \x1b[27m\x1b8");
            return;
        }
        if (at != null) try writer.writeAll("\x1b7");
        var right = cursor;
        while (right < text.len) {
            const end = next(text, right);
            if (end <= right or end > text.len) return error.InvalidDisplayBoundary;
            remaining = clusters.remainingCells(text[right..end], remaining) orelse break;
            right = end;
        }
        if (soft and at != null) {
            try writer.writeAll("\x1b[7m");
            if (right == cursor) {
                try writer.writeByte('>');
                try writer.writeAll("\x1b[27m\x1b8");
                return;
            }
            const after = next(text, cursor);
            try writeSelected(writer, text, cursor, after, selected_range);
            try writer.writeAll("\x1b[27m");
            try writeSelected(writer, text, after, right, selected_range);
        } else try writeSelected(writer, text, cursor, right, selected_range);
        if (right < text.len) try writer.writeByte('>');
        if (at != null) try writer.writeAll("\x1b8");
    }

    fn writeSelected(writer: *Io.Writer, text: []const u8, from: usize, to: usize, selected_range: ?Selection) !void {
        const range = selected_range orelse return writeSegment(writer, text[from..to]);
        const start = @max(from, range.from);
        const end = @min(to, range.to);
        if (end <= start) return writeSegment(writer, text[from..to]);
        try writeSegment(writer, text[from..start]);
        try writer.writeAll("\x1b[4m");
        try writeSegment(writer, text[start..end]);
        try writer.writeAll("\x1b[24m");
        try writeSegment(writer, text[end..to]);
    }

    fn writeSegment(writer: *Io.Writer, text: []const u8) !void {
        var from: usize = 0;
        for (text, 0..) |c, i| {
            if (c != '\t' and c != '\n') continue;
            try render.safeText(writer, text[from..i]);
            try writer.writeByte(if (c == '\t') ' ' else '|');
            from = i + 1;
        }
        try render.safeText(writer, text[from..]);
    }
};

/// All editing memory belongs to one draft. Never put cuts, snapshots,
/// clipboard text or secret material in the cross-prompt History. Undo
/// restores bytes and cursor only: literal/masked are one-way safety flags.
const Edits = struct {
    const limit = 64 * 1024;
    const State = struct { text: []u8, pos: usize };
    const Cut = struct {
        storage: []u8,
        lo: usize,
        hi: usize,

        fn init(a: Allocator, fragment: []const u8) !Cut {
            return .{ .storage = try a.dupe(u8, fragment), .lo = 0, .hi = fragment.len };
        }

        fn text(self: Cut) []const u8 {
            return self.storage[self.lo..self.hi];
        }

        fn join(self: *Cut, a: Allocator, fragment: []const u8, prepend: bool) !void {
            if (prepend and self.lo >= fragment.len) {
                self.lo -= fragment.len;
                @memcpy(self.storage[self.lo..][0..fragment.len], fragment);
            } else if (!prepend and self.storage.len - self.hi >= fragment.len) {
                @memcpy(self.storage[self.hi..][0..fragment.len], fragment);
                self.hi += fragment.len;
            } else {
                const previous_text = self.text();
                const length = previous_text.len + fragment.len;
                // Recenter geometric spare capacity so alternating directions
                // do not copy the whole cut for each keypress.
                const capacity = @min(limit, 2 * @max(length, self.storage.len));
                const replacement = try a.alloc(u8, capacity);
                const begin = (capacity - length) / 2;
                const first = if (prepend) fragment else previous_text;
                const second = if (prepend) previous_text else fragment;
                @memcpy(replacement[begin..][0..first.len], first);
                @memcpy(replacement[begin + first.len ..][0..second.len], second);
                a.free(self.storage);
                self.* = .{ .storage = replacement, .lo = begin, .hi = begin + length };
            }
        }
    };
    undo: [32]State = undefined,
    len: usize = 0,
    cuts: [8]Cut = undefined,
    count: usize = 0,
    typed: usize = 0,
    yanked: ?usize = null,
    killing: bool = false,

    fn clear(self: *Edits, a: Allocator) void {
        for (self.undo[0..self.len]) |snapshot| a.free(snapshot.text);
        for (self.cuts[0..self.count]) |entry| a.free(entry.storage);
        self.len = 0;
        self.count = 0;
        self.yanked = null;
        self.typed = 0;
        self.killing = false;
    }

    fn save(self: *Edits, a: Allocator, buf: *const Buffer) !void {
        if (buf.masked or buf.bytes.items.len > limit) {
            self.clear(a);
            return;
        }
        if (self.len == self.undo.len) {
            a.free(self.undo[0].text);
            std.mem.copyForwards(State, self.undo[0 .. self.len - 1], self.undo[1..]);
            self.len -= 1;
        }
        self.undo[self.len] = .{ .text = try a.dupe(u8, buf.bytes.items), .pos = buf.cursor };
        self.len += 1;
    }

    fn restore(self: *Edits, a: Allocator, buf: *Buffer) void {
        if (buf.masked or self.len == 0) return;
        self.len -= 1;
        const state = self.undo[self.len];
        defer a.free(state.text);
        buf.bytes.clearRetainingCapacity();
        buf.bytes.appendSliceAssumeCapacity(state.text);
        buf.cursor = state.pos;
        buf.recalled = 0;
        buf.checkLogin(0);
    }

    fn kill(self: *Edits, a: Allocator, buf: *Buffer, from: usize, to: usize, prepend: bool, accumulate: bool) !void {
        if (from == to) {
            // A no-op cut at either edge leaves the current group intact.
            self.killing = accumulate;
            return;
        }
        try self.save(a, buf);
        if (!buf.masked and buf.bytes.items.len <= limit) {
            const fragment = buf.bytes.items[from..to];
            if (accumulate and self.count > 0 and self.cuts[self.count - 1].text().len <= limit - fragment.len) {
                try self.cuts[self.count - 1].join(a, fragment, prepend);
            } else {
                const entry = try Cut.init(a, fragment);
                if (self.count == self.cuts.len) {
                    a.free(self.cuts[0].storage);
                    std.mem.copyForwards(Cut, self.cuts[0 .. self.count - 1], self.cuts[1..]);
                    self.count -= 1;
                }
                self.cuts[self.count] = entry;
                self.count += 1;
            }
            self.killing = true;
        }
        buf.cut(from, to);
    }

    fn killWord(self: *Edits, a: Allocator, buf: *Buffer, forward: bool, accumulate: bool) !void {
        const text = buf.bytes.items;
        const cursor = buf.cursor;
        const start = lineStart(text, cursor);
        const end = contentEnd(text, cursor);
        const line = text[start..end];
        // At a line edge delete only the separator. Within a line, do
        // not remove an adjacent line's word while skipping whitespace.
        if (forward) {
            const to = if (cursor == end) next(text, end) else start + nextWord(line, cursor - start);
            try self.kill(a, buf, cursor, to, false, accumulate);
        } else {
            const from = if (cursor == start) previous(text, start) else start + previousWord(line, cursor - start);
            try self.kill(a, buf, from, cursor, true, accumulate);
        }
    }

    fn yank(self: *Edits, a: Allocator, buf: *Buffer, budget: usize, cycle: bool) !void {
        if (buf.masked or buf.bytes.items.len > limit or self.count == 0 or (cycle and self.count == 1)) return;
        const last = if (cycle) self.yanked orelse return else null;
        const top = self.count - 1;
        const index = if (cycle) top - 1 else top;
        const start = if (last) |i| buf.cursor - self.cuts[i].text().len else buf.cursor;
        const text = self.cuts[index].text();
        if (text.len > budget - (buf.bytes.items.len - (buf.cursor - start))) return;
        try self.save(a, buf);
        buf.cut(start, buf.cursor);
        try buf.insert(a, text, budget);
        if (cycle) {
            // Rotate the existing owners so an ordinary Yank also sees the chosen cut.
            const newest = self.cuts[top];
            var i = top;
            while (i != 0) : (i -= 1) self.cuts[i] = self.cuts[i - 1];
            self.cuts[0] = newest;
        }
        self.yanked = top;
    }
};

/// Keep a small, relative viewport. No absolute terminal coordinates, no
/// scrollback scraping, and no escape sequences from the draft itself.
const Frame = struct {
    height: usize = 1,
    above: usize = 0,

    fn drawVisual(self: *Frame, writer: *Io.Writer, buf: *const Buffer, opts: Options, view: visual_rows.View) !void {
        const text = buf.bytes.items;
        const clear_tail = opts.clear_on_shrink and view.len < self.height;
        const count = if (clear_tail) view.len + 1 else @max(view.len, self.height);
        for (0..count) |index| {
            if (index != 0) try writer.writeAll("\r\n");
            if (index >= view.len) {
                try writer.writeAll(if (clear_tail) "\r\x1b[J" else "\r\x1b[2K");
                continue;
            }
            if (index == view.selected) continue;
            const row = view.rows[index];
            const prefix: []const u8 = if (index == 0 and view.above) "^ " else if (index + 1 == view.len and view.below) "v " else ": ";
            try Buffer.drawRowPadded(writer, text[row.begin..row.end], null, opts.columns, prefix, false, opts.editor_padding_x);
        }
        if (count - 1 > view.selected) try writer.print("\x1b[{d}A", .{count - 1 - view.selected});
        const active = view.rows[view.selected];
        try Buffer.drawRowCaret(writer, text[active.begin..active.end], buf.cursor - active.begin, opts.columns, "| ", false, opts.editor_padding_x, opts.software_caret);
        self.* = .{ .height = view.len, .above = view.selected };
    }

    fn draw(self: *Frame, writer: *Io.Writer, buf: *const Buffer, opts: Options, block: bool) !void {
        if (self.above > 0) try writer.print("\x1b[{d}A", .{self.above});
        if (buf.visualWidth(opts)) |width| {
            if (visual_rows.viewport(buf.bytes.items, width, buf.cursor)) |view| {
                return self.drawVisual(writer, buf, opts, view);
            }
        }
        const slots = opts.suggestionCapacity();
        const matches = if (!block and !buf.literal and !buf.masked and slots != 0) buf.suggestions.items.len else 0;
        const visible = @min(matches, slots);
        const first_match = if (visible == 0) 0 else @min(buf.selected -| 1, matches -| visible);
        const height = 1 + visible;
        const clear_tail = opts.clear_on_shrink and height < self.height;
        const total = if (clear_tail) height + 1 else @max(height, self.height);
        for (1..total) |index| {
            try writer.writeAll("\r\n");
            if (index >= height) {
                try writer.writeAll(if (clear_tail) "\r\x1b[J" else "\r\x1b[2K");
                continue;
            }
            const match = first_match + index - 1;
            try Buffer.drawRowPadded(writer, buf.suggestions.items[match], null, opts.columns, if (match == buf.selected) ">/" else " /", false, opts.editor_padding_x);
        }
        if (total > 1) try writer.print("\x1b[{d}A", .{total - 1});
        try Buffer.drawRowSelection(writer, buf.bytes.items, buf.cursor, opts.columns, if (buf.literal or block) "| " else "> ", buf.masked, opts.editor_padding_x, opts.software_caret, if (block) null else buf.selection());
        self.* = .{ .height = height, .above = 0 };
    }

    fn paint(self: *Frame, io: ?Io, buf: *const Buffer, opts: Options, block: bool, finish: bool) !void {
        const channel = io orelse return;
        var storage: [8192]u8 = undefined;
        var writer = Io.Writer.fixed(&storage);
        var display = opts;
        if (finish) display.software_caret = false;
        try self.draw(&writer, buf, display, block);
        if (finish) {
            const below = self.height - 1 - self.above;
            if (below > 0) try writer.print("\x1b[{d}B", .{below});
            try writer.writeAll("\r\n");
        }
        try render.writeAll(channel, writer.buffered());
    }

    const IdlePaint = struct { frame: Frame, len: usize };

    fn prepareIdleResize(storage: *[8192]u8, buf: *const Buffer, opts: Options) !?IdlePaint {
        if (opts.columns < 8 or opts.rows < 2) return null;
        var fresh: Frame = .{};
        var writer = Io.Writer.fixed(storage);
        try writer.writeAll("\r\n");
        try fresh.draw(&writer, buf, opts, false);
        if (fresh.height > opts.rows) return null;
        return .{ .frame = fresh, .len = writer.buffered().len };
    }

    /// Drop the old physical row accounting after a resize. CRLF establishes
    /// column one on a fresh relative line of the owned alternate screen;
    /// zero prior rows means draw can move only within this new frame.
    fn paintAtIdleResize(self: *Frame, io: Io, buf: *const Buffer, opts: Options) !bool {
        var storage: [8192]u8 = undefined;
        const prepared = (try prepareIdleResize(&storage, buf, opts)) orelse return false;
        // Check again after composing, before writing with these dimensions.
        const measured = @import("terminal.zig").viewport(io) orelse return false;
        if (measured.columns != opts.columns or measured.rows != opts.rows) return false;
        try render.writeAll(io, storage[0..prepared.len]);
        self.* = prepared.frame;
        return true;
    }

    fn cancel(self: Frame, io: Io) !void {
        var storage: [128]u8 = undefined;
        var writer = Io.Writer.fixed(&storage);
        if (self.above > 0) try writer.print("\x1b[{d}A", .{self.above});
        for (1..self.height) |_| try writer.writeAll("\r\x1b[2K\r\n");
        try writer.writeAll("\r\x1b[2K^C\r\n");
        try render.writeAll(io, writer.buffered());
    }
};

pub const Action = enum { left, right, home, end, buffer_home, buffer_end, page_up, page_down, ctrl_page_up, ctrl_page_down, reorder_up, reorder_down, older, newer, previous_word, next_word, delete, backspace, delete_word_backward, delete_word_forward, delete_to_start, delete_to_end, history_previous, history_next, undo, yank, yank_pop, literal_newline, paste, jump_forward, jump_backward, select_left, select_right, select_home, select_end, copy_selection, ignore };

fn fromBinding(gesture: keys.Edit) Action {
    return switch (gesture) {
        .@"tui.editor.cursorUp" => .older,
        .@"tui.editor.cursorDown" => .newer,
        .@"tui.editor.historyPrevious" => .history_previous,
        .@"tui.editor.historyNext" => .history_next,
        .@"tui.editor.cursorLeft" => .left,
        .@"tui.editor.cursorRight" => .right,
        .@"tui.editor.cursorWordLeft" => .previous_word,
        .@"tui.editor.cursorWordRight" => .next_word,
        .@"tui.editor.cursorLineStart" => .home,
        .@"tui.editor.cursorLineEnd" => .end,
        .@"tui.editor.jumpForward" => .jump_forward,
        .@"tui.editor.jumpBackward" => .jump_backward,
        .@"tui.editor.pageUp" => .page_up,
        .@"tui.editor.pageDown" => .page_down,
        .@"tui.editor.deleteCharBackward" => .backspace,
        .@"tui.editor.deleteCharForward" => .delete,
        .@"tui.editor.deleteWordBackward" => .delete_word_backward,
        .@"tui.editor.deleteWordForward" => .delete_word_forward,
        .@"tui.editor.deleteToLineStart" => .delete_to_start,
        .@"tui.editor.deleteToLineEnd" => .delete_to_end,
        .@"tui.editor.yank" => .yank,
        .@"tui.editor.yankPop" => .yank_pop,
        .@"tui.editor.undo" => .undo,
        .@"tui.input.newLine" => .literal_newline,
        .@"tui.input.copy" => .copy_selection,
        .@"tui.input.tab",
        .@"tui.input.submit",
        .@"app.clear",
        .@"app.exit",
        .@"app.message.followUp",
        .@"app.message.dequeue",
        .@"app.clipboard.pasteImage",
        .@"app.suspend",
        .@"app.editor.external",
        => .ignore, // Routed through physical key paths only when in scope.
    };
}

fn csiEditorKey(key: []const u8, comptime prefix: []const u8) bool {
    return eq(key, prefix ++ "u") or eq(key, prefix ++ ":1u") or eq(key, prefix ++ ":2u");
}

pub fn escape(reader: *Io.Reader, shortcut: *?keys.Key) !Action {
    return escapeWithWheel(reader, shortcut, null);
}

pub fn escapeWithWheel(reader: *Io.Reader, shortcut: *?keys.Key, motion: ?*?@import("wheel.zig").Motion) !Action {
    return decodeEscape(reader, shortcut, motion, null, null);
}

pub fn escapeOwnedTreeQuery(reader: *Io.Reader, shortcut: *?keys.Key, literal: *?u8) !Action {
    return decodeEscape(reader, shortcut, null, null, literal);
}

fn treeQueryAscii(sequence: []const u8) ?u8 {
    var n: usize = 0;
    while (n < sequence.len and std.ascii.isDigit(sequence[n])) n += 1;
    if (n < 2 or n > 3 or sequence[0] == '0') return null;
    const suffix = sequence[n..];
    if (!eq(suffix, "u") and !eq(suffix, ";1u") and !eq(suffix, ";1:1u") and !eq(suffix, ";1:2u")) return null;
    const byte = std.fmt.parseInt(u8, sequence[0..n], 10) catch return null;
    return if (byte >= ' ' and byte <= '~') byte else null;
}

fn decodeEscape(
    reader: *Io.Reader,
    shortcut: *?keys.Key,
    motion: ?*?@import("wheel.zig").Motion,
    backward_released: ?*bool,
    tree_literal: ?*?u8,
) !Action {
    const initial = try reader.takeByte();
    switch (initial) {
        '\r', '\n' => {
            shortcut.* = .@"alt+enter";
            return .literal_newline;
        },
        'p' => {
            shortcut.* = .@"alt+p";
            return .ignore;
        },
        'q' => {
            shortcut.* = .@"alt+q";
            return .ignore;
        },
        'v' => {
            shortcut.* = .@"alt+v";
            return .ignore;
        },
        'y' => {
            shortcut.* = .@"alt+y";
            return .yank_pop;
        },
        'd' => {
            shortcut.* = .@"alt+d";
            return .delete_word_forward;
        },
        0x08, 0x7f => {
            shortcut.* = .@"alt+backspace";
            return .delete_word_backward;
        },
        'b' => {
            shortcut.* = .@"alt+b";
            return .previous_word;
        },
        'f' => {
            shortcut.* = .@"alt+f";
            return .next_word;
        },
        'z' => {
            shortcut.* = .@"alt+z";
            return .ignore;
        },
        0x1d => {
            shortcut.* = .@"ctrl+alt+]";
            return .jump_backward;
        },
        'O', '[' => {},
        else => return .ignore,
    }
    var sequence: [24]u8 = undefined;
    for (&sequence, 0..) |*byte, i| {
        byte.* = try reader.takeByte();
        if (byte.* < 0x20 or byte.* > 0x7e) return error.InvalidInput;
        if (byte.* < 0x40) continue;
        const key = sequence[0 .. i + 1];
        if (initial == '[' and key[0] == '<') {
            if (motion) |wheel| wheel.* = @import("wheel.zig").parse(key);
            return .ignore;
        }
        shortcut.* = keys.Key.editorSequence(key, initial == '[');
        if (eq(key, "A")) return .older;
        if (eq(key, "B")) return .newer;
        if (eq(key, "C")) return .right;
        if (eq(key, "D")) return .left;
        if (eq(key, "H") or eq(key, "1~") or eq(key, "7~")) return .home;
        if (eq(key, "F") or eq(key, "4~") or eq(key, "8~")) return .end;
        if (initial == '[') {
            if (eq(key, "1;2D")) return .select_left;
            if (eq(key, "1;2C")) return .select_right;
            if (eq(key, "1;2H") or eq(key, "1;2~")) return .select_home;
            if (eq(key, "1;2F") or eq(key, "4;2~")) return .select_end;
        }
        if (eq(key, "1;5H") or eq(key, "1;5~")) return .buffer_home;
        if (eq(key, "1;5F") or eq(key, "4;5~")) return .buffer_end;
        if (eq(key, "1;3A")) return .reorder_up;
        if (eq(key, "1;3B")) return .reorder_down;
        if (eq(key, "5~")) return .page_up;
        if (eq(key, "6~")) return .page_down;
        if (initial == '[' and (eq(key, "5;5~") or eq(key, "5^"))) return .ctrl_page_up;
        if (initial == '[' and (eq(key, "6;5~") or eq(key, "6^"))) return .ctrl_page_down;
        if (eq(key, "3~")) return .delete;
        if (initial == '[' and eq(key, "3;2~")) return .delete;
        if (initial == '[' and (eq(key, "3;3~") or eq(key, "100;3u"))) return .delete_word_forward;
        if (initial == '[' and eq(key, "127;3u")) return .delete_word_backward;
        if (eq(key, "1;5D") or eq(key, "1;3D")) return .previous_word;
        if (eq(key, "1;5C") or eq(key, "1;3C")) return .next_word;
        if (eq(key, "45;5u")) return .undo;
        if (initial == '[' and eq(key, "93;5u")) return .jump_forward;
        if (initial == '[' and csiEditorKey(key, "93;7")) return .jump_backward;
        if (initial == '[' and eq(key, "93;7:3u")) {
            if (backward_released) |released| released.* = true;
            return .ignore;
        }
        if (eq(key, "13;2u")) return .literal_newline;
        // Match only these encoded actions on press or repeat. Do not reinterpret release,
        // mouse or arbitrary extended keyboard packets as editing commands.
        if (initial == '[') {
            if (csiEditorKey(key, "106;5")) return .literal_newline; // Ctrl+J, distinct from Enter
            if (csiEditorKey(key, "119;5")) return .delete_word_backward; // Ctrl+W
            if (csiEditorKey(key, "127;2")) return .backspace; // Shift+Backspace
        }
        if (eq(key, "200~") and initial == '[') return .paste;
        if (eq(key, "201~")) return error.InvalidPaste;
        if (initial == '[' and shortcut.* == null) {
            if (tree_literal) |literal| literal.* = treeQueryAscii(key);
        }
        return .ignore;
    }
    return error.InvalidInput;
}

pub fn pasted(reader: *Io.Reader, a: Allocator, budget: usize) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    var cr = false;
    while (true) {
        const b = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return error.UnterminatedPaste,
            else => return err,
        };
        if (b == 0x1b) {
            for (input.end[1..]) |expected| {
                if ((reader.takeByte() catch return error.UnterminatedPaste) != expected) return error.InvalidPaste;
            }
            break;
        }
        if (b == '\n' and cr) {
            cr = false;
            continue;
        }
        cr = b == '\r';
        if (result.items.len == budget) return error.LineTooLong;
        if (b < 0x20 and b != '\r' and b != '\n' and b != '\t') return error.InvalidPaste;
        try result.append(a, if (cr) '\n' else b);
    }
    if (!std.unicode.utf8ValidateSlice(result.items)) return error.InvalidInput;
    return result.toOwnedSlice(a);
}

pub fn validDraft(text: []const u8) bool {
    return text.len <= 65536 and std.mem.indexOfAny(u8, text, "\x00\x1b") == null and
        std.unicode.utf8ValidateSlice(text) and !input.containsLogin(text);
}

pub const OwnedChooserAction = enum { tree, fork };

/// One foreground owner may park an ordinary draft for its existing picker.
/// No reader, terminal lease, frame, or borrowed options are retained.
pub const OwnedChooser = struct {
    const Draft = struct {
        action: OwnedChooserAction,
        buffer: Buffer,
        edits: Edits,
    };

    phase: enum { idle, in_input, released, restore_next } = .idle,
    draft: ?Draft = null,

    fn park(self: *OwnedChooser, a: Allocator, action: OwnedChooserAction, buffer: *Buffer, edits: *Edits) void {
        std.debug.assert(self.phase == .idle and self.draft == null);
        std.debug.assert(buffer.suggestions.items.len == 0);
        buffer.suggestions.deinit(a);
        buffer.suggestions = .empty;
        self.draft = .{ .action = action, .buffer = buffer.*, .edits = edits.* };
        self.phase = .in_input;
        buffer.* = .{};
        edits.* = .{};
    }

    /// Call only after the existing raw input lease was successfully restored.
    pub fn releaseInput(self: *OwnedChooser) ?OwnedChooserAction {
        if (self.phase != .in_input) return null;
        const action = if (self.draft) |*draft| draft.action else return null;
        self.phase = .released;
        return action;
    }

    pub fn inputPending(self: *const OwnedChooser) bool {
        return self.phase == .in_input;
    }

    /// Caller has verified an actual cancellation in the same owner and tip.
    pub fn restoreAfterCancel(self: *OwnedChooser) bool {
        if (self.phase != .released or self.draft == null) return false;
        self.phase = .restore_next;
        return true;
    }

    pub fn willRestore(self: *const OwnedChooser) bool {
        return self.phase == .restore_next and self.draft != null;
    }

    fn take(self: *OwnedChooser) ?Draft {
        if (!self.willRestore()) return null;
        const draft = self.draft;
        self.* = .{};
        return draft;
    }

    pub fn discard(self: *OwnedChooser, a: Allocator) void {
        if (self.draft) |*draft| {
            draft.buffer.deinit(a);
            draft.edits.clear(a);
        }
        self.* = .{};
    }
};

/// Match the whitespace-only result of Pi's String.trim without changing it.
fn piChooserWhitespace(text: []const u8) bool {
    return @import("../agent/command_space.zig").trim(text).len == 0;
}

const ResolvedEscapePair = struct {
    at: ?i128 = null,

    fn clear(self: *ResolvedEscapePair) void {
        self.at = null;
    }

    fn resolve(self: *ResolvedEscapePair, at: i128) bool {
        const previous_resolved_at = self.at;
        self.at = if (at > 0) at else null;
        const now = self.at orelse return false;
        const first = previous_resolved_at orelse return false;
        const elapsed = std.math.sub(i128, now, first) catch {
            self.clear();
            return false;
        };
        if (elapsed < 0) {
            self.clear();
            return false;
        }
        if (elapsed >= 500 * std.time.ns_per_ms) return false;
        self.clear();
        return true;
    }
};

test "resolved standalone Escape pairs use a strict awake half-second window and clear stale evidence" {
    const t = std.testing;
    const start: i128 = 10 * std.time.ns_per_s;
    var pair: ResolvedEscapePair = .{};
    try t.expect(!pair.resolve(start));
    try t.expect(pair.resolve(start + 499_999_999));
    try t.expect(pair.at == null);

    try t.expect(!pair.resolve(start));
    try t.expect(!pair.resolve(start + 500_000_000));
    try t.expect(pair.resolve(start + 500_000_001));
    try t.expect(!pair.resolve(start + 1));
    try t.expect(!pair.resolve(start));
    try t.expect(pair.at == null);
    try t.expect(!pair.resolve(0));

    try t.expect(!pair.resolve(start));
    pair.clear();
    try t.expect(!pair.resolve(start + 1));
    try t.expect(!pair.resolve(0));
    try t.expect(!pair.resolve(start + 2));
}

test "owned chooser parks only Pi whitespace and moves ordinary draft ownership once" {
    const t = std.testing;
    const a = t.allocator;
    try t.expect(piChooserWhitespace(" \t\u{a0}\u{1680}\u{2003}\u{2028}\u{202f}\u{3000}\u{feff}"));
    try t.expect(!piChooserWhitespace(" \u{85}"));
    try t.expect(!piChooserWhitespace(" \u{200b}"));
    try t.expect(!piChooserWhitespace(" \u{180e}"));
    try t.expect(!piChooserWhitespace(" \x80"));
    try t.expect(!piChooserWhitespace(" a "));

    var buffer: Buffer = .{};
    defer buffer.deinit(a);
    var edits: Edits = .{};
    defer edits.clear(a);
    var parked: OwnedChooser = .{};
    defer parked.discard(a);
    try buffer.insert(a, " \u{a0}κ", 32);
    const before_cut = " \u{a0}".len;
    buffer.cursor = before_cut;
    try edits.kill(a, &buffer, buffer.cursor, buffer.bytes.items.len, false, false);
    buffer.cursor = 1;
    buffer.selection_anchor = 0;
    buffer.draft = try a.dupe(u8, "fictional history scratch");
    buffer.draft_cursor = 2;
    const original = buffer.bytes.items.ptr;
    parked.park(a, .tree, &buffer, &edits);
    try t.expect(buffer.bytes.items.len == 0 and edits.count == 0 and edits.len == 0);
    try t.expect(parked.inputPending());
    try t.expect(parked.take() == null);
    try t.expect(!parked.restoreAfterCancel());
    try t.expectEqual(@as(?OwnedChooserAction, .tree), parked.releaseInput());
    try t.expect(parked.releaseInput() == null);
    try t.expect(parked.restoreAfterCancel());
    try t.expect(!parked.restoreAfterCancel());
    const restored = parked.take() orelse return error.MissingOwnedChooserDraft;
    buffer = restored.buffer;
    edits = restored.edits;
    try t.expect(parked.take() == null);
    try t.expect(buffer.bytes.items.ptr == original);
    try t.expectEqualStrings(" \u{a0}", buffer.bytes.items);
    try t.expectEqual(@as(usize, 1), buffer.cursor);
    try t.expectEqual(@as(?usize, 0), buffer.selection_anchor);
    try t.expectEqualStrings("fictional history scratch", buffer.draft.?);
    try t.expectEqual(@as(usize, 2), buffer.draft_cursor);
    try t.expectEqualStrings("κ", edits.cuts[0].text());
    try t.expectEqual(@as(usize, 1), edits.len);
    try t.expectEqualStrings(" \u{a0}κ", edits.undo[0].text);

    parked.park(a, .fork, &buffer, &edits);
    try t.expectEqual(@as(?OwnedChooserAction, .fork), parked.releaseInput());
    parked.discard(a);
    try t.expect(!parked.restoreAfterCancel());
    try t.expect(parked.take() == null);
}

/// Work against a reader, not individual OS events. File-reader buffering
/// allows adjacent commands and split escape/UTF-8 sequences on one tty.
pub fn edit(reader: *Io.Reader, a: Allocator, io: ?Io, initial_options: Options, budget: usize, block: bool) ![]u8 {
    return editWithOwnedChooser(reader, a, io, initial_options, budget, block, null);
}

pub fn editWithOwnedChooser(reader: *Io.Reader, a: Allocator, io: ?Io, initial_options: Options, budget: usize, block: bool, chooser: ?*OwnedChooser) ![]u8 {
    var opts = initial_options;
    if (opts.seeded_review_frame) |receipt| receipt.* = null;
    var buf: Buffer = .{};
    defer buf.deinit(a);
    var installed_seed = false;
    if (!block) if (opts.initial_literal) |initial| {
        if (!validDraft(initial)) return error.InvalidDraft;
        try buf.insert(a, initial, budget);
        buf.literal = true;
        installed_seed = true;
    };
    var edits: Edits = .{};
    defer edits.clear(a);
    var frame: Frame = .{};
    var pending_jump: ?Jump = null;
    var escape_pair: ResolvedEscapePair = .{};
    const terminal = @import("terminal.zig");
    var restored = false;
    if (chooser) |owned| if (owned.willRestore()) {
        if (!terminal.idle_composer_resize or block or installed_seed or io == null or !opts.live_viewport)
            return error.TerminalForegroundLost;
        const job = opts.composer_job orelse return error.TerminalForegroundLost;
        if (!job.ownsIdleResize()) return error.TerminalForegroundLost;
        const parked = owned.take() orelse return error.TerminalForegroundLost;
        buf = parked.buffer;
        edits = parked.edits;
        restored = true;
    };
    if (block or buf.literal or opts.software_caret or restored) try frame.paint(io, &buf, opts, block, false);
    var windows_idle: terminal.WindowsComposerRead = .{};
    defer if (comptime terminal.windows_idle_composer) windows_idle.close();
    while (true) {
        const was_buffered = reader.bufferedLen() != 0;
        if (comptime terminal.windows_idle_composer) {
            if (opts.live_viewport and io != null and !was_buffered and !block and !buf.masked and render.terminalWritesEnabled())
                if (opts.composer_job) |job| {
                    if (job.ownsIdleResize() and windows_idle.begin(reader)) {
                        var paint_error: ?anyerror = null;
                        while (windows_idle.pending()) {
                            windows_idle.wait();
                            if (paint_error != null) continue;
                            const geometry = windows_idle.viewport() orelse continue;
                            if (geometry.columns == opts.columns and geometry.rows == opts.rows) continue;
                            var resized = opts;
                            resized.columns = geometry.columns;
                            resized.rows = geometry.rows;
                            var storage: [8192]u8 = undefined;
                            const paint = (Frame.prepareIdleResize(&storage, &buf, resized) catch null) orelse continue;
                            if (windows_idle.present(geometry, storage[0..paint.len]) catch |err| {
                                paint_error = err;
                                continue;
                            }) {
                                frame = paint.frame;
                                opts = resized;
                                buf.preferred_column = null;
                            }
                        }
                        // Even a failing paint cannot return, restore the tty,
                        // consume a key or lend the reader before true completion.
                        try windows_idle.finish();
                        if (paint_error) |err| return err;
                    }
                };
        }
        if (terminal.idle_composer_resize and opts.live_viewport and !was_buffered and !block and !buf.masked)
            if (io) |channel| if (opts.composer_job) |job| {
                while (job.ownsIdleResize()) {
                    switch (terminal.waitOwnedComposer(reader, channel, .{ .columns = opts.columns, .rows = opts.rows })) {
                        .input, .use_original_read => break,
                        .idle => {},
                        .resized => |geometry| {
                            var resized = opts;
                            resized.columns = geometry.columns;
                            resized.rows = geometry.rows;
                            if (try frame.paintAtIdleResize(channel, &buf, resized)) {
                                opts = resized;
                                buf.preferred_column = null;
                            }
                        },
                    }
                }
            };
        const raw = try reader.takeByte();
        if (opts.live_viewport and !was_buffered) if (io) |channel| {
            if (terminal.viewport(channel)) |size| {
                if (size.columns != opts.columns or size.rows != opts.rows) {
                    // Native terminals can reflow the old physical rows;
                    // anchor the next draft draw instead of clearing using
                    // stale coordinates. Logical text and caret stay intact.
                    try render.writeAll(channel, "\r\n");
                    frame = .{};
                    opts.columns = size.columns;
                    opts.rows = size.rows;
                    buf.preferred_column = null;
                }
            }
        };
        const jump = pending_jump;
        pending_jump = null;
        const prior_typed = edits.typed;
        const prior_kill = edits.killing;
        edits.typed = 0;
        edits.killing = false;
        const escape_channel = if (raw == 0x1b and opts.escape_timeout_ms != null) io else null;
        if (escape_channel) |channel| {
            const timed_command: ?[]const u8 = timed: {
                if (comptime !terminal.idle_composer_resize) break :timed null;
                if (!opts.live_viewport or block or buf.literal or buf.masked or jump != null)
                    break :timed null;
                if (buf.bytes.items.len != 0) {
                    const owned = chooser orelse break :timed null;
                    if (owned.phase != .idle or buf.suggestions.items.len != 0 or !piChooserWhitespace(buf.bytes.items))
                        break :timed null;
                }
                const job = opts.composer_job orelse break :timed null;
                if (!job.ownsIdleResize()) break :timed null;
                break :timed opts.double_escape.command();
            };
            const readable = if (timed_command) |command|
                switch (try terminal.waitPosixEscapeByte(reader, channel, opts.escape_timeout_ms.?)) {
                    .readable => ready: {
                        escape_pair.clear();
                        break :ready true;
                    },
                    .expired => elapsed: {
                        const now = Io.Timestamp.now(channel, .awake);
                        if (escape_pair.resolve(now.nanoseconds)) {
                            if (buf.bytes.items.len != 0) {
                                const action: OwnedChooserAction = switch (opts.double_escape) {
                                    .none => unreachable,
                                    .tree => .tree,
                                    .fork => .fork,
                                };
                                try frame.paint(channel, &buf, opts, block, true);
                                chooser.?.park(a, action, &buf, &edits);
                                return error.OwnedChooserReady;
                            }
                            try render.printLine(channel, command);
                            return a.dupe(u8, command);
                        }
                        break :elapsed false;
                    },
                    .closed_or_unavailable => unavailable: {
                        escape_pair.clear();
                        break :unavailable false;
                    },
                }
            else legacy: {
                escape_pair.clear();
                break :legacy try terminal.waitEscapeByte(reader, channel, opts.escape_timeout_ms.?);
            };
            if (!readable) {
                try frame.paint(io, &buf, opts, block, false);
                continue;
            }
            // A reserved abort/EOF still belongs to the composer, even if
            // the byte immediately follows an unpaired Escape.
            const next_key = try reader.peekByte();
            if (next_key == 3 or next_key == 4) continue;
        } else {
            escape_pair.clear();
        }
        // Only a standalone double Escape in an empty normal composer
        // opens a picker. Never consume a real CSI/SS3 prefix, or interpret
        // paste, masked input, a literal draft, or a pending jump as commands.
        if (raw == 0x1b and !block and !buf.literal and !buf.masked and jump == null and buf.bytes.items.len == 0) {
            if (opts.double_escape.command()) |command| {
                if (try reader.peekByte() == 0x1b) {
                    reader.toss(1);
                    if (escape_channel) |channel| {
                        const readable = readiness: {
                            if (comptime terminal.idle_composer_resize) {
                                if (opts.live_viewport) if (opts.composer_job) |job| {
                                    if (job.ownsIdleResize()) {
                                        switch (try terminal.waitPosixEscapeByte(reader, channel, opts.escape_timeout_ms.?)) {
                                            .readable => break :readiness true,
                                            .expired => break :readiness false,
                                            .closed_or_unavailable => continue,
                                        }
                                    }
                                };
                            }
                            break :readiness try terminal.waitEscapeByte(reader, channel, opts.escape_timeout_ms.?);
                        };
                        if (!readable) {
                            try render.printLine(channel, command);
                            return a.dupe(u8, command);
                        }
                        // The second Escape starts a buffered or genuinely
                        // arriving terminal sequence. Let the normal parser
                        // consume its suffix rather than opening a picker.
                        const next_key = try reader.peekByte();
                        if (next_key == 3 or next_key == 4) continue;
                    } else {
                        if (reader.bufferedLen() == 0) {
                            if (io) |channel| try render.printLine(channel, command);
                            return a.dupe(u8, command);
                        }
                        continue;
                    }
                }
            }
        }
        var shortcut = keys.Key.editorControl(raw);
        var backward_released = false;
        const escaped: ?Action = if (raw == 0x1b) try decodeEscape(reader, &shortcut, null, &backward_released, null) else null;
        if (backward_released and jump != null and jump.? == .backward) {
            pending_jump = jump;
            edits.typed = prior_typed;
            edits.killing = prior_kill;
            continue;
        }
        if (!block and !buf.masked and jump == null) if (shortcut) |key| {
            if (opts.bindings.opensExternalEditor(key) and reader.bufferedLen() == 0) if (opts.external_editor) |choice| {
                if (opts.composer_job) |control| if (io) |channel| {
                    if (comptime terminal.windows_idle_composer) windows_idle.close();
                    if (try control.external(a, channel, choice, buf.bytes.items, opts.software_caret)) |edited| {
                        if (edited.len <= budget and validDraft(edited)) {
                            buf.bytes.deinit(a);
                            buf.bytes = .fromOwnedSlice(edited);
                            buf.literal = true;
                            buf.cursor = edited.len;
                            buf.selection_anchor = null;
                            buf.preferred_column = null;
                            buf.recalled = 0;
                            buf.selected = 0;
                            buf.suggestions.clearRetainingCapacity();
                            edits.clear(a);
                        } else {
                            a.free(edited);
                            try render.printLine(channel, "External draft did not fit here; original kept.");
                        }
                    }
                    frame = .{};
                    if (terminal.viewport(channel)) |size| {
                        opts.columns = size.columns;
                        opts.rows = size.rows;
                    }
                    try frame.paint(io, &buf, opts, block, false);
                    continue;
                };
            };
            if (opts.bindings.suspends(key)) if (opts.composer_job) |control| if (io) |channel| {
                // Retain the exact buffer, selection, and caret in memory.
                if (comptime terminal.windows_idle_composer) windows_idle.close();
                try control.pause(channel, opts.software_caret);
                frame = .{};
                if (terminal.viewport(channel)) |size| {
                    opts.columns = size.columns;
                    opts.rows = size.rows;
                }
                try frame.paint(io, &buf, opts, block, false);
                continue;
            };
        };
        // Explicit aliases reuse existing physical commands only in the
        // normal editor. Bracketed paste, literal, masked and block drafts
        // retain their existing controls and never activate these aliases.
        const b: u8 = logical: {
            if ((escaped != null or raw == 0x11) and !block and !buf.literal and !buf.masked) {
                if (shortcut) |key| {
                    const gesture = opts.bindings.gesture(key);
                    if (gesture == .@"tui.input.tab") break :logical '\t';
                    if (gesture == .@"tui.input.submit" and jump == null and buf.bytes.items.len != 0) break :logical '\r';
                    if (gesture == .@"app.clear" and jump == null and buf.bytes.items.len != 0) break :logical 0x03;
                    if (gesture == .@"app.exit" and jump == null and buf.bytes.items.len == 0) break :logical 0x04;
                    if (opts.intent) |received| {
                        const preserves_completion = (gesture == .@"app.message.followUp" or gesture == .@"app.message.dequeue") and
                            buf.suggestions.items.len != 0 and opts.suggestionCapacity() != 0;
                        const blocked_dequeue = gesture == .@"app.message.dequeue" and jump == null and
                            buf.bytes.items.len != 0 and buf.suggestions.items.len == 0;
                        if (preserves_completion or blocked_dequeue) {
                            // An unavailable queue gesture must not dismiss a
                            // completion or split the current edit's undo/yank state.
                            pending_jump = jump;
                            edits.typed = prior_typed;
                            edits.killing = prior_kill;
                            if (reader.bufferedLen() == 0) try frame.paint(io, &buf, opts, block, false);
                            continue;
                        }
                        if (jump == null and buf.suggestions.items.len == 0) {
                            if (gesture == .@"app.message.followUp" and buf.bytes.items.len != 0 and
                                std.mem.trim(u8, buf.bytes.items, " \t\r\n").len != 0 and validDraft(buf.bytes.items))
                            {
                                received.* = .hold_follow_up;
                                break :logical '\r';
                            }
                            if (gesture == .@"app.clipboard.pasteImage" and validDraft(buf.bytes.items)) {
                                received.* = .stage_clipboard_image;
                                break :logical '\r';
                            }
                            if (gesture == .@"app.message.dequeue" and buf.bytes.items.len == 0) {
                                received.* = .restore_follow_up;
                                break :logical '\r';
                            }
                        }
                    }
                }
            }
            break :logical raw;
        };
        const had_suggestions = buf.suggestions.items.len > 0;
        if (had_suggestions and (b == '\r' or b == '\n' or b == '\t')) {
            try edits.save(a, &buf);
            try buf.accept(a, budget);
            edits.yanked = null;
            if (buf.masked) edits.clear(a);
            if (reader.bufferedLen() == 0) try frame.paint(io, &buf, opts, block, false);
            continue;
        }
        const physical: Action = switch (b) {
            0x1b => switch (escaped.?) {
                .ctrl_page_up => .page_up,
                .ctrl_page_down => .page_down,
                else => escaped.?,
            },
            '\r', '\n' => {
                buf.selection_anchor = null;
                try frame.paint(io, &buf, opts, block, true);
                const text = try buf.submit(a);
                const is_submit = if (opts.intent) |received| received.* == .submit else true;
                if (installed_seed and buf.literal and is_submit and (raw == '\r' or raw == '\n')) {
                    // submit constructed this envelope; input bytes cannot supply a receipt.
                    if (opts.seeded_review_frame) |receipt|
                        receipt.* = .{ .wire = text, .body_len = buf.bytes.items.len };
                }
                return text;
            },
            0x03 => {
                if (io) |channel| try frame.cancel(channel);
                return a.dupe(u8, if (block) "/cancel" else "");
            },
            0x01 => .home, // Ctrl+A
            0x02 => .left,
            0x05 => .end,
            0x06 => .right,
            0x04 => if (buf.bytes.items.len == 0) return error.EndOfStream else .delete,
            0x08, 0x7f => .backspace,
            0x1f => .undo,
            0x19 => .yank,
            0x1d => .jump_forward,
            0x0b => .delete_to_end, // Ctrl+K
            0x15 => .delete_to_start, // Ctrl+U
            0x17 => .delete_word_backward, // Ctrl+W
            '\t' => blk: {
                if (!block) try buf.completeWithUndo(a, opts, budget, &edits);
                break :blk .ignore;
            },
            else => blk: {
                if (b < 0x20) break :blk .ignore;
                const n = std.unicode.utf8ByteSequenceLength(b) catch return error.InvalidInput;
                var bytes: [4]u8 = undefined;
                bytes[0] = b;
                for (bytes[1..n]) |*byte| byte.* = try reader.takeByte();
                if (!std.unicode.utf8ValidateSlice(bytes[0..n])) return error.InvalidInput;
                if (jump) |direction| {
                    // A printable scalar is consumed as a target, never inserted.
                    buf.selection_anchor = null;
                    buf.jump(bytes[0..n], direction);
                    break :blk .ignore;
                }
                // Coalesce consecutive typing, with a new checkpoint per
                // word or every 64 scalars for a long unbroken sequence.
                const replacing = buf.selection();
                if (replacing != null or prior_typed == 0 or prior_typed == 64 or word_space.width(bytes[0..n]) != 0) {
                    try edits.save(a, &buf);
                    edits.typed = 1;
                } else edits.typed = prior_typed + 1;
                if (replacing) |range| {
                    if (n > budget - (buf.bytes.items.len - (range.to - range.from))) return error.LineTooLong;
                    buf.cut(range.from, range.to);
                }
                try buf.insert(a, bytes[0..n], budget);
                break :blk .ignore;
            },
        };
        // Resolve the editing gesture before doing any cut or motion.
        // Masked prompts, block input and paste payloads remain independent
        // of configurable shortcuts.
        const action = resolve: {
            if (!block and !buf.masked) {
                if (shortcut) |key| {
                    if (opts.bindings.gesture(key)) |gesture| break :resolve fromBinding(gesture);
                    if (opts.bindings.stableDefault(key)) |gesture| {
                        if (opts.bindings.replaces(gesture)) break :resolve .ignore;
                        // Also recognize the equivalent CSI-u press/repeat for
                        // defaults that old terminals send as single bytes.
                        if (physical == .ignore) break :resolve fromBinding(gesture);
                    }
                }
            }
            break :resolve physical;
        };
        if (had_suggestions) {
            const page = opts.suggestionCapacity();
            var movement = action;
            var keep_selection = false;
            if (page != 0 and !block and !buf.literal and !buf.masked) {
                if (shortcut) |key| {
                    const bound = opts.bindings.gesture(key);
                    const picker = opts.bindings.picker_moves.get(key);
                    // A remap that belongs only to the editor must not move a suggestion.
                    keep_selection = picker == null and switch (action) {
                        .page_up => physical != .page_up and bound == .@"tui.editor.pageUp",
                        .page_down => physical != .page_down and bound == .@"tui.editor.pageDown",
                        else => false,
                    };
                    // Replacing the editor action does not replace the list's physical default.
                    if (key == .pageUp and action == .ignore and bound == null and
                        picker == .@"tui.select.pageUp" and opts.bindings.replaces(.@"tui.editor.pageUp"))
                    {
                        movement = .page_up;
                    }
                    if (key == .pageDown and action == .ignore and bound == null and
                        picker == .@"tui.select.pageDown" and opts.bindings.replaces(.@"tui.editor.pageDown"))
                    {
                        movement = .page_down;
                    }
                }
            }
            if (keep_selection or buf.moveSuggestion(movement, page)) {
                if (reader.bufferedLen() == 0) try frame.paint(io, &buf, opts, block, false);
                continue;
            }
            buf.suggestions.clearRetainingCapacity();
        }
        if (shortcut) |key| {
            if (!block and !buf.literal and !buf.masked and buf.bytes.items.len == 0) {
                if (opts.bindings.lookup(key)) |command| {
                    if (io) |channel| try render.printLine(channel, command);
                    return a.dupe(u8, command);
                }
                if (jump == null and opts.bindings.gesture(key) == null and
                    opts.bindings.transcript_moves.get(key) == .@"tui.altScreen.search")
                {
                    const command = "/session search";
                    if (io) |channel| try render.printLine(channel, command);
                    return a.dupe(u8, command);
                }
            }
        }
        if (action != .older and action != .newer and action != .page_up and action != .page_down) buf.preferred_column = null;
        const empty_forward_kill = buf.cursor == buf.bytes.items.len and
            (action == .delete_to_end or action == .delete_word_forward);
        if (action != .yank_pop and !empty_forward_kill) edits.yanked = null;
        switch (action) {
            .select_left,
            .select_right,
            .select_home,
            .select_end,
            .copy_selection,
            .left,
            .right,
            .delete,
            .backspace,
            .ignore,
            => {},
            else => buf.selection_anchor = null,
        }
        const active_range = buf.selection();
        // Boundary-only delete keys do not add a fake undo step.
        const text_changes = (action == .delete and (active_range != null or buf.cursor < buf.bytes.items.len)) or
            (action == .backspace and (active_range != null or buf.cursor > 0)) or action == .literal_newline or action == .paste;
        if (text_changes) try edits.save(a, &buf);
        switch (action) {
            .ignore, .ctrl_page_up, .ctrl_page_down, .reorder_up, .reorder_down => {},
            .page_up, .page_down => buf.stepPage(action == .page_up, opts),
            .jump_forward, .jump_backward => if (jump == null and !buf.masked) {
                pending_jump = if (action == .jump_forward) .forward else .backward;
            },
            .undo => edits.restore(a, &buf),
            .yank, .yank_pop => try edits.yank(a, &buf, budget, action == .yank_pop),
            .left => {
                buf.cursor = if (active_range) |range| range.from else previous(buf.bytes.items, buf.cursor);
                buf.selection_anchor = null;
            },
            .right => {
                buf.cursor = if (active_range) |range| range.to else next(buf.bytes.items, buf.cursor);
                buf.selection_anchor = null;
            },
            .select_left, .select_right, .select_home, .select_end => if (!block and !buf.literal and !buf.masked) {
                const text = buf.bytes.items;
                const target = switch (action) {
                    .select_left => previous(text, buf.cursor),
                    .select_right => next(text, buf.cursor),
                    .select_home => lineStart(text, buf.cursor),
                    .select_end => contentEnd(text, buf.cursor),
                    else => unreachable,
                };
                buf.extendSelection(target);
                // A real selection movement can copy its exact graphemes.
                // Typing, paste, history, mask and empty/no-op selections
                // never acquire that capability.
                if (opts.draft_copy_on_select and opts.draft_clipboard) if (io) |channel| {
                    const changed = buf.selection();
                    if (!std.meta.eql(active_range, changed)) if (changed) |range| {
                        _ = try @import("clipboard.zig").send(a, channel, text[range.from..range.to]);
                    };
                };
            },
            .copy_selection => if (!block and opts.draft_clipboard) {
                if (io) |channel| if (active_range) |range| {
                    _ = try @import("clipboard.zig").send(a, channel, buf.bytes.items[range.from..range.to]);
                };
            },
            .home => buf.cursor = lineStart(buf.bytes.items, buf.cursor),
            .end => buf.cursor = contentEnd(buf.bytes.items, buf.cursor),
            .buffer_home => buf.cursor = 0,
            .buffer_end => buf.cursor = buf.bytes.items.len,
            .delete, .backspace => {
                if (active_range) |range| {
                    buf.cut(range.from, range.to);
                } else if (action == .delete) {
                    buf.cut(buf.cursor, next(buf.bytes.items, buf.cursor));
                } else {
                    buf.cut(previous(buf.bytes.items, buf.cursor), buf.cursor);
                }
            },
            .delete_word_backward, .delete_word_forward => try edits.killWord(a, &buf, action == .delete_word_forward, prior_kill),
            .delete_to_end => {
                const end = contentEnd(buf.bytes.items, buf.cursor);
                try edits.kill(a, &buf, buf.cursor, if (end == buf.cursor) next(buf.bytes.items, end) else end, false, prior_kill);
            },
            .delete_to_start => {
                const start = lineStart(buf.bytes.items, buf.cursor);
                try edits.kill(a, &buf, if (start == buf.cursor) previous(buf.bytes.items, start) else start, buf.cursor, true, prior_kill);
            },
            .history_previous, .history_next => if (!block and !buf.literal and !buf.masked) {
                edits.clear(a);
                try buf.recall(a, opts.history, action == .history_previous, budget);
            },
            .previous_word => buf.cursor = previousWord(buf.bytes.items, buf.cursor),
            .next_word => buf.cursor = nextWord(buf.bytes.items, buf.cursor),
            .older, .newer => if (buf.literal) {
                if (!buf.stepVisualRows(action == .older, opts, 1)) buf.vertical(action == .older);
            } else if (!block) {
                edits.clear(a);
                try buf.recall(a, opts.history, action == .older, budget);
            },
            .literal_newline => {
                try buf.insert(a, "\n", budget);
                buf.literal = true;
            },
            .paste => {
                const text = try pasted(reader, a, budget - buf.bytes.items.len);
                defer a.free(text);
                try buf.insert(a, text, budget);
                buf.literal = true;
            },
        }
        // Inserting a base before a combining mark, or joining two
        // regional indicators, can remove the old cursor boundary. A
        // subsequent yank-pop must never erase the newly joined suffix.
        const snapped = clusters.ceil(buf.bytes.items, buf.cursor);
        if (snapped != buf.cursor) {
            buf.cursor = snapped;
            edits.yanked = null;
            edits.killing = false;
        }
        if (buf.masked or buf.bytes.items.len > Edits.limit) edits.clear(a);
        if (reader.bufferedLen() == 0) try frame.paint(io, &buf, opts, block, false);
    }
}

test "draft selection replaces whole graphemes without changing literal and protected input" {
    const t = std.testing;
    const a = t.allocator;
    const opts: Options = .{ .history = &.{}, .commands = &.{} };
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "ae\u{301}🧪z\x1b[D\x1b[1;2DX\r", "ae\u{301}Xz" },
        .{ "a🧪z\x1b[D\x1b[1;2D\x7f\r", "az" },
        .{ "abc\x1b[1;2H\x1b[3~\r", "" },
        .{ "abc\x1b[1;2H\x1b[CX\r", "abcX" },
        .{ "abc\x1b[1;2H\x1b[DX\r", "Xabc" },
    };
    for (cases) |case| {
        var source = Io.Reader.fixed(case[0]);
        const out = try edit(&source, a, null, opts, 128, false);
        defer a.free(out);
        try t.expectEqualStrings(case[1], out);
    }

    var masked: Buffer = .{};
    defer masked.deinit(a);
    try masked.insert(a, "/login openai inert-marker", 128);
    try t.expect(masked.masked);
    masked.extendSelection(0);
    try t.expect(masked.selection() == null);
}

test "explicit tail erase only starts on the first obsolete row of the owned frame" {
    const t = std.testing;
    var buf: Buffer = .{};
    defer buf.deinit(t.allocator);
    try buf.insert(t.allocator, "exact draft marker", 64);
    const opts = Options{ .history = &.{}, .commands = &.{} };
    var old_storage: [1024]u8 = undefined;
    var new_storage: [1024]u8 = undefined;
    var old = Io.Writer.fixed(&old_storage);
    var configured = Io.Writer.fixed(&new_storage);
    var frame_old = Frame{ .height = 4 };
    var frame_new = frame_old;
    var profile = opts;
    profile.clear_on_shrink = true;
    try frame_old.draw(&old, &buf, opts, false);
    try frame_new.draw(&configured, &buf, profile, false);
    try t.expect(std.mem.indexOf(u8, old.buffered(), "\x1b[J") == null);
    try t.expect(std.mem.startsWith(u8, configured.buffered(), "\r\n\r\x1b[J\x1b[1A"));
    try t.expect(std.mem.indexOf(u8, configured.buffered(), "exact draft marker") != null);
    try t.expectEqual(frame_old.height, frame_new.height);
    try t.expectEqualStrings("exact draft marker", buf.bytes.items);
}

test "stable editor keymaps reassign native chords before any editing side effects" {
    const t = std.testing;
    const a = t.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const map = try keys.Bindings.parse(arena.allocator(),
        \\{"$schema":"https://pi.dev/schemas/keybindings.schema.json",
        \\"tui.editor.cursorLineStart":"ctrl+w","tui.editor.cursorLeft":[],
        \\"tui.editor.deleteCharBackward":[],"tui.input.newLine":[],
        \\"tui.altScreen.search":"f2"}
    );
    const opts = Options{ .history = &.{}, .commands = &.{}, .bindings = map };
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "first second\x17!\r", "!first second", false },
        .{ "first second\x1b[119;5:2u!\r", "!first second", false },
        .{ "first second\x1b[119;5:3u!\r", "first second!", false },
        .{ "ab\x1b[DX\x7f!\r", "abX!", false },
        .{ "one\x1b[106;5utwo\r", "onetwo", false },
        .{ "one\x1b\rtwo\r", "onetwo", false },
        .{ "one\x1b\rtwo\r", input.start ++ "one\ntwo" ++ input.end, true },
        .{ "\x1b[12~", "/session search", false },
        .{ "draft\x1b[12~!\r", "draft!", false },
        .{ "\x1b[12~block\r", "block", true },
        .{ "/login mock DUMMY\x1b[12~\r", "/login mock DUMMY", false },
        .{ "clear without send\x03", "", false },
    }) |item| {
        var reader = Io.Reader.fixed(item[0]);
        const result = try edit(&reader, a, null, opts, 1024, item[2]);
        defer a.free(result);
        try t.expectEqualStrings(item[1], result);
    }
    var eof = Io.Reader.fixed("\x04");
    try t.expectError(error.EndOfStream, edit(&eof, a, null, opts, 1024, false));

    const legacy = try keys.Bindings.parse(arena.allocator(), "{\"tui.editor.cursorLeft\":[],\"tui.editor.deleteCharBackward\":[]}");
    var reader = Io.Reader.fixed("ab\x1b[DX\x7f!\r");
    var legacy_opts = opts;
    legacy_opts.bindings = legacy;
    const legacy_result = try edit(&reader, a, null, legacy_opts, 1024, false);
    defer a.free(legacy_result);
    try t.expectEqualStrings("a!b", legacy_result);
}

test "mapped editing gestures match native draft, history and literal operations" {
    const t = std.testing;
    const a = t.allocator;
    var history: History = .{};
    defer history.clear(a);
    var prompt = "historic draft".*;
    try history.remember(a, .{ .text = &prompt, .literal = false });
    const opts = Options{ .history = &history, .commands = &.{"demo"} };
    const translations = [_]struct { keys.Edit, []const u8 }{
        .{ .@"tui.editor.cursorUp", "\x1b[A" },
        .{ .@"tui.editor.cursorDown", "\x1b[B" },
        .{ .@"tui.editor.historyPrevious", "\x1b[A" },
        .{ .@"tui.editor.historyNext", "\x1b[B" },
        .{ .@"tui.editor.cursorLeft", "\x02" },
        .{ .@"tui.editor.cursorRight", "\x06" },
        .{ .@"tui.editor.cursorWordLeft", "\x1bb" },
        .{ .@"tui.editor.cursorWordRight", "\x1bf" },
        .{ .@"tui.editor.cursorLineStart", "\x01" },
        .{ .@"tui.editor.cursorLineEnd", "\x05" },
        .{ .@"tui.editor.jumpForward", "\x1d" },
        .{ .@"tui.editor.jumpBackward", "\x1b\x1d" },
        .{ .@"tui.editor.pageUp", "\x1b[5~" },
        .{ .@"tui.editor.pageDown", "\x1b[6~" },
        .{ .@"tui.editor.deleteCharBackward", "\x7f" },
        .{ .@"tui.editor.deleteCharForward", "\x1b[3~" },
        .{ .@"tui.editor.deleteWordBackward", "\x17" },
        .{ .@"tui.editor.deleteWordForward", "\x1bd" },
        .{ .@"tui.editor.deleteToLineStart", "\x15" },
        .{ .@"tui.editor.deleteToLineEnd", "\x0b" },
        .{ .@"tui.editor.yank", "\x19" },
        .{ .@"tui.editor.yankPop", "\x1by" },
        .{ .@"tui.editor.undo", "\x1f" },
        .{ .@"tui.input.newLine", "\x1b\r" },
        .{ .@"tui.input.tab", "\t" },
        .{ .@"tui.input.submit", "\r" },
        .{ .@"tui.input.copy", "\x1bOR" }, // Legacy inert F3: no terminal clipboard.
        .{ .@"app.clear", "\x03" },
        .{ .@"app.exit", "\x04" },
        .{ .@"app.message.followUp", "\x1bOR" },
        .{ .@"app.message.dequeue", "\x1bOR" },
        .{ .@"app.clipboard.pasteImage", "\x1bOR" },
        .{ .@"app.suspend", "\x1bOR" },
        .{ .@"app.editor.external", "\x1bOR" },
    };
    try t.expectEqual(std.meta.tags(keys.Edit).len, translations.len);
    var covered: std.enums.EnumSet(keys.Edit) = .initEmpty();
    for (translations) |entry| {
        const binding, const original = entry;
        try t.expect(!covered.contains(binding));
        covered.insert(binding);
        var modified = opts;
        modified.bindings.editing[@intFromEnum(keys.Key.f2)] = binding;
        const start: []const u8 = switch (binding) {
            .@"tui.editor.historyNext", .@"tui.editor.cursorDown" => "draft\x02\x1b[A",
            .@"tui.editor.yank" => "left right\x17",
            .@"tui.editor.yankPop" => "one two\x17\x02\x15\x19",
            .@"tui.editor.pageUp" => "one\x1b\rtwo\x1b\rthree",
            .@"tui.editor.pageDown" => "one\x1b\rtwo\x1b\rthree\x1b[1;5H",
            .@"tui.input.tab" => "/de",
            .@"tui.input.copy" => "abπz\x1b[D\x1b[1;2D",
            .@"app.exit" => "",
            else => "e\u{301}X 👩‍💻 X!\x1b[D\x1b[D\x1b[D",
        };
        const finish = "X+\r";
        const script = try std.mem.concat(a, u8, &.{ start, original, finish });
        defer a.free(script);
        const remapped = try std.mem.concat(a, u8, &.{ start, "\x1bOQ", finish });
        defer a.free(remapped);
        var default_reader = Io.Reader.fixed(script);
        var key_reader = Io.Reader.fixed(remapped);
        if (binding == .@"app.exit") {
            try t.expectError(error.EndOfStream, edit(&default_reader, a, null, opts, 512, false));
            try t.expectError(error.EndOfStream, edit(&key_reader, a, null, modified, 512, false));
            continue;
        }
        const want = try edit(&default_reader, a, null, opts, 512, false);
        defer a.free(want);
        const got = try edit(&key_reader, a, null, modified, 512, false);
        defer a.free(got);
        try t.expectEqualStrings(want, got);
        if (binding == .@"tui.input.copy") try t.expectEqualStrings("abX+z", got);
    }
}

test "configured clipboard gesture returns a draft for explicit review, never a submission" {
    const t = std.testing;
    const a = t.allocator;
    var intent: input.Intent = .submit;
    var opts: Options = .{ .history = &.{}, .commands = &.{}, .intent = &intent };
    opts.bindings.editing[@intFromEnum(keys.Key.f6)] = .@"app.clipboard.pasteImage";
    opts.bindings.editing[@intFromEnum(keys.Key.@"alt+v")] = .@"app.clipboard.pasteImage";
    for ([_][]const u8{ "draft text\x1b[17~", "draft text\x1bv", "draft text\x1b[118;3u" }) |packet| {
        intent = .submit;
        var reader = Io.Reader.fixed(packet);
        const draft = try edit(&reader, a, null, opts, 512, false);
        defer a.free(draft);
        try t.expectEqual(input.Intent.stage_clipboard_image, intent);
        try t.expectEqualStrings("draft text", draft);
    }
    intent = .submit;
    var literal = Io.Reader.fixed("\x1b[200~pasted text\x1b[201~\x1b[17~\r");
    const draft = try edit(&literal, a, null, opts, 512, false);
    defer a.free(draft);
    try t.expectEqual(input.Intent.submit, intent);
    try t.expectEqualStrings(input.start ++ "pasted text" ++ input.end, draft);
}

test "configured follow-up hold routes only normal drafts and leaves newline default intact" {
    const t = std.testing;
    const a = t.allocator;
    var intent: input.Intent = .submit;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var opts: Options = .{ .history = &.{}, .commands = &.{}, .intent = &intent };
    opts.bindings = try keys.Bindings.parse(arena.allocator(),
        \\{"app.message.followUp":["alt+enter","ctrl+q"],"app.message.dequeue":["alt+up","alt+q"]}
    );
    for ([_][]const u8{ "queued\x1b\r", "queued\x11", "queued\x1b[113;5u" }) |packet| {
        intent = .submit;
        var reader = Io.Reader.fixed(packet);
        const draft = try edit(&reader, a, null, opts, 512, false);
        defer a.free(draft);
        try t.expectEqual(input.Intent.hold_follow_up, intent);
        try t.expectEqualStrings("queued", draft);
    }
    for ([_][]const u8{ "\x1b[1;3A", "\x1bq", "\x1b[113;3u" }) |packet| {
        intent = .submit;
        var reader = Io.Reader.fixed(packet);
        const draft = try edit(&reader, a, null, opts, 512, false);
        defer a.free(draft);
        try t.expectEqual(input.Intent.restore_follow_up, intent);
        try t.expectEqualStrings("", draft);
    }
    intent = .submit;
    var release = Io.Reader.fixed("ordinary\x1b[113;5:3u\r");
    const ordinary = try edit(&release, a, null, opts, 512, false);
    defer a.free(ordinary);
    try t.expectEqual(input.Intent.submit, intent);
    try t.expectEqualStrings("ordinary", ordinary);

    var newline = Io.Reader.fixed("line one\x1b\rline two\r");
    const unchanged = try edit(&newline, a, null, .{ .history = &.{}, .commands = &.{} }, 512, false);
    defer a.free(unchanged);
    try t.expectEqualStrings(input.start ++ "line one\nline two" ++ input.end, unchanged);
}

test "configured follow-up keys preserve a drawable completion and its next Enter" {
    const t = std.testing;
    const a = t.allocator;
    var intent: input.Intent = .submit;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const policy = try keys.Bindings.parse(arena.allocator(),
        \\{"app.message.followUp":["alt+enter","ctrl+q"],"app.message.dequeue":["alt+up","alt+q"]}
    );
    var opts: Options = .{
        .history = &.{},
        .commands = &.{ "help", "hello" },
        .rows = 12,
        .bindings = policy,
        .intent = &intent,
    };
    for ([_][]const u8{ "\x1b\r", "\x11", "\x1b[1;3A", "\x1bq" }) |shortcut| {
        intent = .submit;
        const bytes = try std.fmt.allocPrint(a, "/hel\t\x1b[B{s}\r\rZ", .{shortcut});
        defer a.free(bytes);
        var keys_in = Io.Reader.fixed(bytes);
        const draft = try edit(&keys_in, a, null, opts, 512, false);
        defer a.free(draft);
        try t.expectEqual(input.Intent.submit, intent);
        try t.expectEqualStrings("/hello ", draft);
        // The first Enter chose the completion, the second submitted it.
        try t.expectEqual(@as(u8, 'Z'), try keys_in.takeByte());
    }

    intent = .submit;
    opts.bindings = try keys.Bindings.parse(arena.allocator(),
        \\{"app.message.followUp":[],"app.message.dequeue":[]}
    );
    var legacy = Io.Reader.fixed("one\x1b\rtwo\r");
    const literal = try edit(&legacy, a, null, opts, 512, false);
    defer a.free(literal);
    try t.expectEqual(input.Intent.submit, intent);
    try t.expectEqualStrings(input.start ++ "one\ntwo" ++ input.end, literal);
}

test "delayed follow-up input preserves a refused dequeue, paste, cancellation and typeahead" {
    const t = std.testing;
    const a = t.allocator;
    const DelayedInput = struct {
        reader: Io.Reader,
        parts: []const []const u8,
        part: usize = 0,
        offset: usize = 0,
        delay_next: bool = false,
        delays: usize = 0,

        fn stream(r: *Io.Reader, out: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const self: *@This() = @fieldParentPtr("reader", r);
            if (self.part == self.parts.len) return error.EndOfStream;
            if (self.delay_next) {
                // A legal no-progress read. The next fragment is not yet
                // available, without relying on a clock or a real terminal.
                self.delay_next = false;
                self.delays += 1;
                return 0;
            }
            const fragment = self.parts[self.part];
            const count = try out.write(limit.sliceConst(fragment[self.offset..]));
            self.offset += count;
            if (self.offset == fragment.len) {
                self.part += 1;
                self.offset = 0;
                self.delay_next = true;
            }
            return count;
        }
    };
    var buffer: [16]u8 = undefined;
    var delayed: DelayedInput = .{
        .reader = .{ .vtable = &.{ .stream = DelayedInput.stream }, .buffer = &buffer, .seek = 0, .end = 0 },
        .parts = &.{
            "ab\x1b[1;",
            "3Acd\x1fkept\r",
            "hold this draft\x11",
            "\x1b[20",
            "0~pasted\r\nrow",
            "\x1b[2",
            "01~\x03\x1b[1;3",
            "AZ",
        },
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const bindings = try keys.Bindings.parse(arena.allocator(),
        \\{"app.message.followUp":"ctrl+q","app.message.dequeue":"alt+up"}
    );
    var intent: input.Intent = .submit;
    var opts: Options = .{ .history = &.{}, .commands = &.{}, .bindings = bindings, .intent = &intent };

    // A delayed no-op inside typing must not split the word's undo checkpoint.
    const edited = try edit(&delayed.reader, a, null, opts, 512, false);
    defer a.free(edited);
    try t.expectEqual(input.Intent.submit, intent);
    try t.expectEqualStrings("kept", edited);

    intent = .submit;
    const held = try edit(&delayed.reader, a, null, opts, 512, false);
    defer a.free(held);
    try t.expectEqual(input.Intent.hold_follow_up, intent);
    try t.expectEqualStrings("hold this draft", held);

    // The split paste is a single literal payload. Only the real Ctrl+C
    // after its end cancels review; the following key is still typeahead.
    intent = .submit;
    opts.initial_literal = held;
    const canceled = try edit(&delayed.reader, a, null, opts, 512, false);
    defer a.free(canceled);
    try t.expectEqual(input.Intent.submit, intent);
    try t.expectEqualStrings("", canceled);

    intent = .submit;
    opts.initial_literal = null;
    const restored = try edit(&delayed.reader, a, null, opts, 512, false);
    defer a.free(restored);
    try t.expectEqual(input.Intent.restore_follow_up, intent);
    try t.expectEqualStrings("", restored);
    try t.expectEqual(@as(u8, 'Z'), try delayed.reader.takeByte());
    try t.expectEqual(delayed.parts.len - 1, delayed.delays);
}

test "editing aliases do not implicitly submit, edit masked input or reinterpret pasted text" {
    const t = std.testing;
    const a = t.allocator;
    var opts = Options{ .history = &.{}, .commands = &.{} };
    opts.bindings.editing[@intFromEnum(keys.Key.f2)] = .@"tui.input.newLine";
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "/login mock DUMMY\x1bOQ\r", "/login mock DUMMY", false },
        .{ "a\x1bOQb\r", "ab", true },
        .{ "/quit\x1bOQ/new\r", input.start ++ "/quit\n/new" ++ input.end, false },
        .{ "a\x1bOQb\x03", "", false },
    }) |entry| {
        var reader = Io.Reader.fixed(entry[0]);
        const got = try edit(&reader, a, null, opts, 1024, entry[2]);
        defer a.free(got);
        try t.expectEqualStrings(entry[1], got);
    }
    var pasted_key = Io.Reader.fixed(input.start ++ "a\x1bOQ" ++ input.end ++ "\r");
    try t.expectError(error.InvalidPaste, edit(&pasted_key, a, null, opts, 1024, false));
}

test "completion aliases leave masked, block and literal drafts alone" {
    const t = std.testing;
    const a = t.allocator;
    var opts = Options{ .history = &.{}, .commands = &.{"demo"} };
    opts.bindings.editing[@intFromEnum(keys.Key.f2)] = .@"tui.input.tab";
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "/de\x1bOQ\r", "/de", true },
        .{ "/login mock DUMMY\x1bOQ\r", "/login mock DUMMY", false },
        .{ input.start ++ "/de" ++ input.end ++ "\x1bOQ\r", input.start ++ "/de" ++ input.end, false },
        .{ "/de\x1bOQ\x03", "", false },
    }) |entry| {
        var reader = Io.Reader.fixed(entry[0]);
        const got = try edit(&reader, a, null, opts, 1024, entry[2]);
        defer a.free(got);
        try t.expectEqualStrings(entry[1], got);
    }
    var pasted_key = Io.Reader.fixed(input.start ++ "/de\x1bOQ" ++ input.end ++ "\r");
    try t.expectError(error.InvalidPaste, edit(&pasted_key, a, null, opts, 1024, false));
}

test "character jumps consume one key, stay on grapheme boundaries and cancel safely" {
    const a = std.testing.allocator;
    const history: History = .{};
    const opts = Options{ .history = &history, .commands = &.{} };
    for ([_]struct { typed: []const u8, want: []const u8 }{
        .{ .typed = "aXbXc\x01\x1dX!\r", .want = "a!XbXc" },
        .{ .typed = "xaXxa\x01\x1dx!\r", .want = "xaX!xa" },
        .{ .typed = "aXbXc\x1b\x1dX!\r", .want = "aXb!Xc" },
        .{ .typed = "aXb\x01\x1dZ!\r", .want = "!aXb" },
        .{ .typed = "aXb\x01\x1d\x1dX\r", .want = "XaXb" },
        .{ .typed = "aXb\x01\x1d\x1b[C!\r", .want = "a!Xb" },
        .{ .typed = "aXb\x01\x1d\x7fE\r", .want = "EaXb" },
        .{ .typed = "aXb\x01\x1d\r", .want = "aXb" },
        .{ .typed = "axX\x01\x1dX!\r", .want = "ax!X" },
        .{ .typed = "a🙂\u{200d}👩b👩c\x01\x1d👩!\r", .want = "a🙂\u{200d}👩b!👩c" },
        .{ .typed = "a🙂\u{200d}👩b👩c\x1b[93;7u👩!\r", .want = "a🙂\u{200d}👩b!👩c" },
        .{ .typed = "ae\u{301}b\x01\x1b[93;5ue!\r", .want = "a!e\u{301}b" },
        .{ .typed = "/login placeholder\x05\x1dp!\r", .want = "/login placeholderp!" },
        .{ .typed = input.start ++ "α\r\nX\r\nX" ++ input.end ++ "\x1b[1;5H\x1dX!\r", .want = input.start ++ "α\n!X\nX" ++ input.end },
    }) |case| {
        var reader = Io.Reader.fixed(case.typed);
        const got = try edit(&reader, a, null, opts, 512, false);
        defer a.free(got);
        try std.testing.expectEqualStrings(case.want, got);
    }
    var masked_prefix = Io.Reader.fixed("/login placeholder\x01\x1dp!\r");
    try std.testing.expectError(error.CredentialsInPaste, edit(&masked_prefix, a, null, opts, 512, false));
}

test "backward jump accepts explicit press and repeat without consuming its release" {
    const t = std.testing;
    const a = t.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const schema = "{\"$schema\":\"https://pi.dev/schemas/keybindings.schema.json\",";
    const remapped = try keys.Bindings.parse(arena.allocator(), schema ++ "\"tui.editor.jumpBackward\":\"f6\"}");
    const disabled = try keys.Bindings.parse(arena.allocator(), schema ++ "\"tui.editor.jumpBackward\":[]}");
    const draft = "aXbXc";
    const press = "\x1b[93;7:1u";
    const repeat = "\x1b[93;7:2u";
    const release = "\x1b[93;7:3u";
    const finish = "X!\rZ";
    const moved = "aXb!Xc";
    const unmoved = draft ++ "X!";
    const multiline = input.start ++ "αXmiddle\nfinal" ++ input.end;
    const history: History = .{};
    const Profile = enum { stock, remapped, disabled };
    for ([_]struct { typed: []const u8, want: []const u8, profile: Profile = .stock }{
        .{ .typed = draft ++ "\x1b\x1d" ++ finish, .want = moved },
        .{ .typed = draft ++ "\x1b[93;7u" ++ finish, .want = moved },
        .{ .typed = draft ++ press ++ finish, .want = moved },
        .{ .typed = draft ++ repeat ++ release ++ finish, .want = moved },
        .{ .typed = draft ++ release ++ finish, .want = unmoved },
        .{ .typed = draft ++ press ++ release ++ finish, .want = moved },
        .{ .typed = draft ++ press ++ repeat ++ release ++ finish, .want = unmoved },
        .{ .typed = draft ++ press ++ release ++ "\x1b[D!\rZ", .want = "aXbX!c" },
        .{ .typed = draft ++ press ++ release ++ "\x03Z", .want = "" },
        .{ .typed = multiline ++ press ++ release ++ finish, .want = input.start ++ "α!Xmiddle\nfinal" ++ input.end },
        .{ .typed = draft ++ "\x1b[17~" ++ finish, .want = moved, .profile = .remapped },
        .{ .typed = draft ++ press ++ release ++ finish, .want = unmoved, .profile = .remapped },
        .{ .typed = draft ++ repeat ++ release ++ finish, .want = unmoved, .profile = .disabled },
        .{ .typed = draft ++ "\x1bO93;7:1u" ++ finish, .want = unmoved },
    }) |case| {
        const opts: Options = .{
            .history = &history,
            .commands = &.{},
            .bindings = switch (case.profile) {
                .stock => .{},
                .remapped => remapped,
                .disabled => disabled,
            },
        };
        var reader = Io.Reader.fixed(case.typed);
        const got = try edit(&reader, a, null, opts, 1024, false);
        defer a.free(got);
        try t.expectEqualStrings(case.want, got);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());
    }
}

test "exact encoded editor key presses preserve existing literal and cut semantics" {
    const a = std.testing.allocator;
    const opts = Options{ .history = &.{}, .commands = &.{} };
    for ([_]struct { []const u8, []const u8 }{
        .{ "left\x1b[106;5uright\x1b[119;5u!\x19\r", input.start ++ "left\n!right" ++ input.end },
        .{ "red👩‍💻\x1b[127;2:2u!\r", "red!" },
        .{ "red blue\x1b[119;5:3u!\r", "red blue!" },
        .{ "red\x1b[106;5:3u!\r", "red!" },
        .{ "red\x1bO106;5u!\r", "red!" },
    }) |item| {
        var reader = Io.Reader.fixed(item[0]);
        const line = try edit(&reader, a, null, opts, 1024, false);
        defer a.free(line);
        try std.testing.expectEqualStrings(item[1], line);
    }
}

test "multiline page keys keep the grapheme column across a short line" {
    const a = std.testing.allocator;
    const history: History = .{};
    const opts = Options{ .history = &history, .commands = &.{}, .rows = 12 };
    const draft = input.start ++ "a🙂bcxy\none\ntwo\nthree\nfour\nz\nsix\nseven\nend" ++ input.end;
    const column = "\x1b[1;5H" ++ "\x1b[C" ** 4;
    for ([_]struct { typed: []const u8, want: []const u8 }{
        .{ .typed = draft ++ column ++ "\x1b[6~!\r", .want = input.start ++ "a🙂bcxy\none\ntwo\nthree\nfour\nz!\nsix\nseven\nend" ++ input.end },
        .{ .typed = draft ++ column ++ "\x1b[6~\x1b[5~!\r", .want = input.start ++ "a🙂bc!xy\none\ntwo\nthree\nfour\nz\nsix\nseven\nend" ++ input.end },
        .{ .typed = "alpha\x01\x1b[6~!\r", .want = "!alpha" },
    }) |case| {
        var reader = Io.Reader.fixed(case.typed);
        const got = try edit(&reader, a, null, opts, 512, false);
        defer a.free(got);
        try std.testing.expectEqualStrings(case.want, got);
    }
}

test "editor word movement recognizes Pi's Unicode whitespace without splitting graphemes" {
    const a = std.testing.allocator;
    const history: History = .{};
    const opts = Options{ .history = &history, .commands = &.{} };
    for ([_]struct { typed: []const u8, want: []const u8 }{
        .{ .typed = "one\u{a0}two\u{3000}three\x1b[1;5D\x1b[1;5D!\r", .want = "one\u{a0}!two\u{3000}three" },
        .{ .typed = "one\u{2009}two\x01\x1b[1;5C!\r", .want = "one!\u{2009}two" },
        .{ .typed = "one\u{a0}two\u{3000}three\x17!\r", .want = "one\u{a0}two\u{3000}!" },
        .{ .typed = "one\u{a0}two\u{3000}three\u{2009}\x17!\r", .want = "one\u{a0}two\u{3000}!" },
        .{ .typed = "a\u{85}b\x01\x1b[1;5C!\r", .want = "a\u{85}b!" },
        .{ .typed = "a\u{a0}\u{301}b\x01\x1b[1;5C\x1b[1;5C!\r", .want = "a\u{a0}\u{301}b!" },
    }) |case| {
        var reader = Io.Reader.fixed(case.typed);
        const got = try edit(&reader, a, null, opts, 256, false);
        defer a.free(got);
        try std.testing.expectEqualStrings(case.want, got);
    }
}

test "history keeps one entry per typed prompt and restores the draft cursor" {
    const a = std.testing.allocator;
    var history: History = .{};
    defer history.clear(a);
    for ([_]struct { []const u8, bool }{
        .{ " first ", false },
        .{ "second", false },
        .{ "first", false },
        .{ "not kept", true },
        .{ "/not-kept", false },
    }) |fixture| {
        var scratch: [16]u8 = undefined;
        const text = scratch[0..fixture[0].len];
        @memcpy(text, fixture[0]);
        try history.remember(a, .{ .text = text, .literal = fixture[1] });
    }
    try std.testing.expectEqual(@as(usize, 2), history.len);
    try std.testing.expectEqualStrings("second", history.entries[0]);
    try std.testing.expectEqualStrings("first", history.entries[1]);
    var reader = Io.Reader.fixed("a👩‍💻b\x1b[D\x1b[A\x1b[B!\r");
    const typed = try edit(&reader, a, null, .{ .history = &history, .commands = &.{} }, 1024, false);
    defer a.free(typed);
    try std.testing.expectEqualStrings("a👩‍💻!b", typed);
}

test "editor preserves scalar boundaries, draft history, editing keys and slash completions" {
    const a = std.testing.allocator;
    var history: History = .{};
    defer history.clear(a);
    var prompt: [5]u8 = "prior".*;
    try history.remember(a, .{ .text = &prompt, .literal = true });
    try std.testing.expectEqual(0, history.len);
    try history.remember(a, .{ .text = &prompt, .literal = false });
    const opts = Options{ .history = &history, .commands = &.{ "model", "models", "quit", "skill:demo" } };
    for ([_]struct { typed: []const u8, want: []const u8 }{
        .{ .typed = "a🙂界c\x1b[D\x7fβ\r", .want = "a🙂βc" },
        .{ .typed = "word\x01a\x05b\x1b[H\x1b[3~\r", .want = "wordb" },
        .{ .typed = "x\x1b[A\x1b[B\r", .want = "x" },
        .{ .typed = "\x1b[A!\r", .want = "prior!" },
        .{ .typed = "foo bar\x17baz\r", .want = "foo baz" },
        .{ .typed = "foo bar\x1b[1;5D\x0bbaz\r", .want = "foo baz" },
        .{ .typed = "foo\x15bar\r", .want = "bar" },
        .{ .typed = "/mo\t\r", .want = "/model" },
        .{ .typed = "/sk\targ\r", .want = "/skill:demo arg" },
        .{ .typed = "\x10", .want = "/cycle-model" },
        .{ .typed = "\x12", .want = "/reload" },
        .{ .typed = "\x1bp", .want = "/cycle-model previous" },
        .{ .typed = "\x1b[Z", .want = "/thinking next" },
        .{ .typed = "\x0c", .want = "/model" },
        .{ .typed = "\x0f", .want = "/tool-output" },
        .{ .typed = "\x1bOP", .want = "/help" },
        .{ .typed = "text\x0f\x10\x1b[Z\r", .want = "text" },
        .{ .typed = "do not submit\x03", .want = "" },
    }) |item| {
        var reader = Io.Reader.fixed(item.typed);
        const line = try edit(&reader, a, null, opts, 1024, false);
        defer a.free(line);
        try std.testing.expectEqualStrings(item.want, line);
    }
}

test "ambiguous fullscreen suggestions remain editable and never dispatch on selection" {
    const a = std.testing.allocator;
    const opts = Options{ .history = &.{}, .commands = &.{ "model", "models", "mode\x1b[1m", "help", "login", "logout", "quit" }, .rows = 20 };
    for ([_]struct { []const u8, []const u8 }{
        .{ "/mo\t\x1b[B\rarg\r", "/models arg" },
        .{ "/mo\t\x1b[A\t\r", "/models " },
        .{ "/mo\t\x1b[B\r\x03", "" },
        .{ "/mo\ts\r", "/models" },
        .{ "/lo\t\x1b[B\r\x03", "" },
        .{ "/\t\x1b[A\r\x03", "" },
        .{ "/lo\t\x1b[B" ++ input.start ++ "x" ++ input.end ++ "\r", input.start ++ "/logx" ++ input.end },
    }) |item| {
        var reader = Io.Reader.fixed(item[0]);
        const line = try edit(&reader, a, null, opts, 1024, false);
        defer a.free(line);
        try std.testing.expectEqualStrings(item[1], line);
    }
    var buf = Buffer{};
    defer buf.deinit(a);
    try buf.insert(a, "/mo", 100);
    try buf.complete(a, opts, 100);
    var storage: [8192]u8 = undefined;
    var writer = Io.Writer.fixed(&storage);
    var frame = Frame{};
    try frame.draw(&writer, &buf, opts, false);
    try std.testing.expectEqual(3, frame.height);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), ">/model") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), " /models") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\x1b[1m") == null);
}

test "draft-local cut ring, undo, and literal protection after editing" {
    const a = std.testing.allocator;
    const opts = Options{ .history = &.{}, .commands = &.{"model"} };
    for ([_]struct { []const u8, []const u8 }{
        .{ "alpha price\x1f\r", "alpha" },
        .{ "zero two\x1b[45;5u\r", "zero" },
        .{ "left\x1b[D\x7f\x1f!\r", "lef!t" },
        .{ "abc\x01\x0b\x19\r", "abc" },
        .{ "abc\x15\x19\x1f\r", "" },
        .{ "red blue\x17\x17\x19\x1by\r", "red blue" },
        .{ "red blue\x17\x17\x19x\x1by\r", "red bluex" },
        .{ "red blue\x17\x05\x17\x19\x1by\r", "blue" },
        .{ "red blue\x17\x05\x17\x19x\x1by\r", "red x" },
        .{ "abc\xc3\xa9\x17\x19\r", "abc\xc3\xa9" },
        .{ "/mod\t\x1f\r", "/mod" },
        .{ "/quit\x1b\r\x1f\r", input.start ++ "/quit" ++ input.end },
        .{ "/new" ++ input.start ++ "more" ++ input.end ++ "\x1f\r", input.start ++ "/new" ++ input.end },
        .{ "\x19\x1by\x1f\r", "" },
    }) |item| {
        var reader = Io.Reader.fixed(item[0]);
        const line = try edit(&reader, a, null, opts, 1024, false);
        defer a.free(line);
        try std.testing.expectEqualStrings(item[1], line);
    }
    var secret = Io.Reader.fixed("/login mock DUMMY-SECRET\x15\x19\x1f\r");
    try std.testing.expectError(error.CredentialsInPaste, edit(&secret, a, null, opts, 1024, false));
}

test "typing undo recognizes ECMAScript separators and skips no-op deletions" {
    const a = std.testing.allocator;
    const opts = Options{ .history = &.{}, .commands = &.{} };
    for ([_]struct { []const u8, []const u8 }{
        .{ "alpha\u{a0}bravo\x1f!\r", "alpha!" },
        .{ "alpha\u{a0}\u{3000}bravo\x1b[45;5u!\r", "alpha\u{a0}!" },
        .{ "alpha\u{feff}bravo\x1f!\r", "alpha!" },
        .{ "alpha\u{85}bravo\x1f!\r", "!" },
        .{ "alpha bravo\x1b[3~\x1f!\r", "alpha!" },
        .{ "alpha bravo\x1b[H\x7f\x1f!\r", "alpha!" },
        .{ "alpha bravo\x7f\x1f!\r", "alpha bravo!" },
    }) |item| {
        var reader = Io.Reader.fixed(item[0]);
        const line = try edit(&reader, a, null, opts, 1024, false);
        defer a.free(line);
        try std.testing.expectEqualStrings(item[1], line);
    }
}

test "word deletion honors line and grapheme boundaries with local undo" {
    const a = std.testing.allocator;
    const opts = Options{ .history = &.{}, .commands = &.{} };
    for ([_]struct { []const u8, []const u8 }{
        .{ "alpha\u{a0}βeta\x01\x1bd\r", "\u{a0}βeta" },
        .{ "alpha\u{a0}βeta\x1b\x7f\r", "alpha\u{a0}" },
        .{ "alpha\u{a0}βeta\x1b[127;3u\x19\r", "alpha\u{a0}βeta" },
        .{ "a\u{301}\u{2009}b\x01\x1b[3;3~\r", "\u{2009}b" },
        .{ "a\u{301}\u{2009}b\x01\x1b[100;3u\x1f\r", "a\u{301}\u{2009}b" },
        .{ "a\u{301}b\x01\x1b[3;2~\r", "b" },
        .{ "a\u{301}b\x01\x1b[3~\r", "b" },
    }) |item| {
        var reader = Io.Reader.fixed(item[0]);
        const line = try edit(&reader, a, null, opts, 1024, false);
        defer a.free(line);
        try std.testing.expectEqualStrings(item[1], line);
    }
    var initial = opts;
    initial.initial_literal = "keep\r\nnext";
    for ([_][]const u8{ "\x1b[1;5H\x05\x1bd\r", "\x1b[1;5F\x01\x17\r" }) |script| {
        var reader = Io.Reader.fixed(script);
        const line = try edit(&reader, a, null, initial, 1024, false);
        defer a.free(line);
        try std.testing.expectEqualStrings(input.start ++ "keepnext" ++ input.end, line);
    }
    var masked = Io.Reader.fixed("/login mock DUMMY-SECRET\x01\x1bd\x19\x1f\r");
    try std.testing.expectError(error.CredentialsInPaste, edit(&masked, a, null, opts, 1024, false));
}

test "consecutive backward and forward cuts track one bounded draft-local yank" {
    const a = std.testing.allocator;
    const opts = Options{ .history = &.{}, .commands = &.{} };
    for ([_]struct { []const u8, []const u8 }{
        .{ "one two\x01\x1bd\x1bd\x19\r", "one two" },
        .{ "left-right\x01\x1b[C\x1b[C\x1b[C\x1b[C\x0b\x15\x19\r", "left-right" },
        .{ "abc\x17\x17\x19\x1f\r", "" },
        .{ "abc\x17\x19\x1by\x1f\r", "" },
        .{ "head\x1b\rbody\x15\x15\x19\r", input.start ++ "head\nbody" ++ input.end },
    }) |item| {
        var reader = Io.Reader.fixed(item[0]);
        const line = try edit(&reader, a, null, opts, 1024, false);
        defer a.free(line);
        try std.testing.expectEqualStrings(item[1], line);
    }
    var split = try Edits.Cut.init(a, "c");
    defer a.free(split.storage);
    try split.join(a, "de", false);
    try split.join(a, "ab", true);
    try split.join(a, "f", false);
    try std.testing.expectEqualStrings("abcdef", split.text());
    try std.testing.expect(split.storage.len <= Edits.limit);

    var edits = Edits{};
    defer edits.clear(a);
    var buf = Buffer{};
    defer buf.deinit(a);
    const big = try a.alloc(u8, Edits.limit);
    defer a.free(big);
    @memset(big, 'a');
    try buf.insert(a, big, big.len);
    try edits.kill(a, &buf, 0, big.len, false, false);
    try buf.insert(a, "$", 4);
    // Exercise the accumulator limit with the same bounded storage used by
    // real kills. An oversized group becomes a new entry, not a truncated cut.
    try edits.kill(a, &buf, 0, 1, false, true);
    try std.testing.expectEqual(2, edits.count);
    try std.testing.expectEqual(Edits.limit, edits.cuts[0].text().len);
    try std.testing.expectEqualStrings("$", edits.cuts[1].text());
    edits.clear(a);
    try buf.insert(a, "/login mock DEMO-NOT-A-SECRET", 100);
    try std.testing.expect(buf.masked);
    try edits.kill(a, &buf, 0, buf.bytes.items.len, false, true);
    try std.testing.expectEqual(0, edits.count);
    try std.testing.expect(!edits.killing);
}

test "yank-pop makes the selected draft cut the next ordinary yank" {
    const t = std.testing;
    const a = t.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const schema = "{\"$schema\":\"https://pi.dev/schemas/keybindings.schema.json\",";
    const remapped = try keys.Bindings.parse(arena.allocator(), schema ++ "\"tui.editor.yankPop\":\"f6\"}");
    const disabled = try keys.Bindings.parse(arena.allocator(), schema ++ "\"tui.editor.yankPop\":[]}");
    const cuts = "one two\x17\x02\x15\x19";
    const stock_pop = "\x1by";
    const f6 = "\x1b[17~";
    const again = "\x06\x19\rZ";
    const history: History = .{};
    const Profile = enum { stock, remapped, disabled };
    for ([_]struct { typed: []const u8, want: []const u8, profile: Profile = .stock }{
        .{ .typed = cuts ++ stock_pop ++ again, .want = "two two" },
        .{ .typed = cuts ++ f6 ++ again, .want = "two two", .profile = .remapped },
        .{ .typed = cuts ++ f6 ++ f6 ++ again, .want = "one one", .profile = .remapped },
        .{ .typed = cuts ++ "\x06" ++ f6 ++ "\x19\rZ", .want = "one one", .profile = .remapped },
        .{ .typed = cuts ++ stock_pop ++ again, .want = "one one", .profile = .disabled },
    }) |case| {
        const opts: Options = .{
            .history = &history,
            .commands = &.{},
            .bindings = switch (case.profile) {
                .stock => .{},
                .remapped => remapped,
                .disabled => disabled,
            },
        };
        var reader = Io.Reader.fixed(case.typed);
        const got = try edit(&reader, a, null, opts, 128, false);
        defer a.free(got);
        try t.expectEqualStrings(case.want, got);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());
    }

    var buf: Buffer = .{};
    defer buf.deinit(a);
    var edits: Edits = .{};
    defer edits.clear(a);
    for ([_][]const u8{ "long", "mid", "x" }) |cut| {
        try buf.insert(a, cut, 4);
        try edits.kill(a, &buf, 0, cut.len, false, false);
    }
    try edits.yank(a, &buf, 1, false);
    const owners = [_][*]u8{ edits.cuts[0].storage.ptr, edits.cuts[1].storage.ptr, edits.cuts[2].storage.ptr };
    const undo_count = edits.len;
    try edits.yank(a, &buf, 1, true);
    var empty: [0]u8 = undefined;
    var failing = std.heap.FixedBufferAllocator.init(&empty);
    try t.expectError(error.OutOfMemory, edits.yank(failing.allocator(), &buf, 4, true));
    try t.expectEqualStrings("x", buf.bytes.items);
    try t.expectEqual(undo_count, edits.len);
    try t.expectEqual(@as(?usize, 2), edits.yanked);
    for (owners, edits.cuts[0..3]) |owner, cut| try t.expect(owner == cut.storage.ptr);

    for ([_]struct { []const u8, [3]usize }{
        .{ "mid", .{ 2, 0, 1 } },
        .{ "long", .{ 1, 2, 0 } },
        .{ "x", .{ 0, 1, 2 } },
    }) |step| {
        try edits.yank(a, &buf, 4, true);
        try t.expectEqualStrings(step[0], buf.bytes.items);
        try t.expectEqual(@as(usize, 3), edits.count);
        for (step[1], edits.cuts[0..3]) |original, cut| try t.expect(owners[original] == cut.storage.ptr);
    }
}

test "cut and undo history evicts old records and clears on oversize drafts" {
    const a = std.testing.allocator;
    var buf = Buffer{};
    defer buf.deinit(a);
    var edits = Edits{};
    defer edits.clear(a);
    for (0..40) |i| {
        const byte = [1]u8{'0' + @as(u8, @intCast(i % 10))};
        try buf.insert(a, &byte, 100);
        try edits.kill(a, &buf, 0, 1, false, false);
    }
    try std.testing.expectEqual(8, edits.count);
    try std.testing.expectEqualStrings("2", edits.cuts[0].text());
    try std.testing.expectEqual(32, edits.len);
    try std.testing.expectEqualStrings("8", edits.undo[0].text);
    const big = try a.alloc(u8, Edits.limit + 1);
    defer a.free(big);
    @memset(big, 'd');
    try buf.insert(a, big, big.len);
    try edits.kill(a, &buf, 0, big.len, false, false);
    try std.testing.expectEqual(0, edits.count);
    try std.testing.expectEqual(0, edits.len);
}

test "a forward kill that changes no bytes at draft end leaves yank-pop available" {
    const t = std.testing;
    const a = t.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const mapped = try keys.Bindings.parse(arena.allocator(),
        \\{"$schema":"https://pi.dev/schemas/keybindings.schema.json",
        \\"tui.editor.deleteToLineEnd":"f7","tui.editor.deleteWordForward":"f8","tui.editor.yankPop":"f6"}
    );
    const at_end = "one two\x17\x05\x17\x19";
    const interior = "one two\x17\x02\x15\x19";
    const at_newline = input.start ++ "one two\nkeep" ++ input.end ++ "\x1b[1;5H\x05\x17\x05\x17\x19";
    const pop = "\x1by";
    const f6 = "\x1b[17~";
    const end_pop = pop ++ "\rZ";
    const history: History = .{};
    for ([_]struct { typed: []const u8, want: []const u8, configured: bool = false }{
        .{ .typed = at_end ++ "\x0b" ++ end_pop, .want = "two" },
        .{ .typed = at_end ++ "\x1bd" ++ end_pop, .want = "two" },
        .{ .typed = at_end ++ "\x1b[18~" ++ f6 ++ "\rZ", .want = "two", .configured = true },
        .{ .typed = at_end ++ "\x1b[19~" ++ f6 ++ "\rZ", .want = "two", .configured = true },
        .{ .typed = at_end ++ "\x1b[3~" ++ end_pop, .want = "one " },
        .{ .typed = at_end ++ "\x06" ++ end_pop, .want = "one " },
        .{ .typed = interior ++ "\x0b" ++ end_pop, .want = "one" },
        .{ .typed = interior ++ "\x1bd" ++ end_pop, .want = "one" },
        .{ .typed = at_newline ++ "\x0b" ++ pop ++ "\x06\x19\rZ", .want = input.start ++ "one k\neep" ++ input.end },
        .{ .typed = at_end ++ "\x0b\x03Z", .want = "" },
    }) |case| {
        const opts: Options = .{
            .history = &history,
            .commands = &.{},
            .bindings = if (case.configured) mapped else .{},
        };
        var reader = Io.Reader.fixed(case.typed);
        const got = try edit(&reader, a, null, opts, 128, false);
        defer a.free(got);
        try t.expectEqualStrings(case.want, got);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());
    }
}

test "editor renders only safe text and does not replay local login commands" {
    const a = std.testing.allocator;
    var buf: Buffer = .{};
    defer buf.deinit(a);
    try buf.insert(a, "  /login mock NOT-A-SECRET", 128);
    var memory: [512]u8 = undefined;
    var writer = Io.Writer.fixed(&memory);
    try buf.draw(&writer, 80, false);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "NOT-A-SECRET") == null);
    var history: History = .{};
    defer history.clear(a);
    try history.remember(a, .{ .text = buf.bytes.items, .literal = false });
    try std.testing.expectEqual(0, history.len);
    buf.cut(0, 8);
    try std.testing.expectError(error.CredentialsInPaste, buf.submit(a));
}

test "archived draft needs confirmation and never enters the slash command path" {
    const a = std.testing.allocator;
    const history: History = .{};
    const opts = Options{ .history = &history, .commands = &.{}, .initial_literal = "/new" };
    var enter = Io.Reader.fixed("!\r");
    const raw = try edit(&enter, a, null, opts, 100, false);
    defer a.free(raw);
    try std.testing.expectEqualStrings(input.start ++ "/new!" ++ input.end, raw);
    var cancel = Io.Reader.fixed("\x03");
    const discarded = try edit(&cancel, a, null, opts, 100, false);
    defer a.free(discarded);
    try std.testing.expectEqual(@as(usize, 0), discarded.len);
    for ([_][]const u8{ "secret\n/login openai example", "\x1b[201~\r/quit", "a\x00b", "\xff" }) |bad| try std.testing.expect(!validDraft(bad));
}

test "literal vertical edits retain a grapheme goal across short lines, never dispatch commands" {
    const a = std.testing.allocator;
    const history: History = .{};
    const opts = Options{ .history = &history, .commands = &.{}, .rows = 22 };
    for ([_]struct { typed: []const u8, want: []const u8 }{
        .{ .typed = "a😀éde\x1b\rZ\x1b\rabc\x1b[A\x1b[A!\r", .want = "a😀é!de\nZ\nabc" },
        .{ .typed = "abc\x1b\r\x1b\rdefg\x1b[1;5H\x05\x1b[B\x1b[B!\r", .want = "abc\n\ndef!g" },
        .{ .typed = "abc\x1b\rdef\x1b[A\x01>\x05<\x1b[1;5F!\r", .want = ">abc<\ndef!" },
        .{ .typed = input.start ++ "abc\ndef\nghi" ++ input.end ++ "\x1b[A\x15x\x0b\r", .want = "abc\nxghi" },
        .{ .typed = input.start ++ "abc\ndef\nghi" ++ input.end ++ "\x01\x15\x01\x1b[C\x0b\r", .want = "abc\nd" },
        .{ .typed = "/quit\x1b\r\x01\x15\r", .want = "/quit" },
    }) |item| {
        var reader = Io.Reader.fixed(item.typed);
        const raw = try edit(&reader, a, null, opts, 1024, false);
        defer a.free(raw);
        try std.testing.expect(std.mem.startsWith(u8, raw, input.start));
        try std.testing.expect(std.mem.endsWith(u8, raw, input.end));
        try std.testing.expectEqualStrings(item.want, raw[input.start.len .. raw.len - input.end.len]);
    }
}

test "literal visual motion resets a rewrapped interior goal but keeps a soft-edge goal" {
    const t = std.testing;
    const a = t.allocator;
    const history: History = .{};
    const narrow: Options = .{ .history = &history, .commands = &.{}, .columns = 12, .rows = 22 };
    var wider = narrow;
    wider.columns = 14;
    const lines = "abcdefg\n0123456789abcdefghijklmnopqrstuvwxyz";
    var buf: Buffer = .{ .literal = true };
    defer buf.deinit(a);
    try buf.insert(a, lines, 128);

    buf.cursor = 7;
    try t.expect(buf.stepVisualRows(false, narrow, 1));
    try t.expectEqual(@as(usize, 14), buf.cursor);
    try t.expectEqual(@as(?usize, 7), buf.preferred_column);
    try t.expect(buf.stepVisualRows(false, wider, 1));
    try t.expectEqual(@as(usize, 23), buf.cursor);
    try t.expectEqual(@as(?usize, 6), buf.preferred_column);

    // With the same width, the clipped caret still belongs to the soft edge.
    buf.cursor = 7;
    buf.preferred_column = null;
    try t.expect(buf.stepVisualRows(false, narrow, 1));
    try t.expectEqual(@as(usize, 14), buf.cursor);
    try t.expect(buf.stepVisualRows(false, narrow, 1));
    try t.expectEqual(@as(usize, 21), buf.cursor);
    try t.expectEqual(@as(?usize, 7), buf.preferred_column);
    try t.expectEqualStrings(lines, buf.bytes.items);
}

test "five-row draft viewport follows active line, clears stale rows and masks credentials" {
    const a = std.testing.allocator;
    const history: History = .{};
    var opts = Options{ .history = &history, .commands = &.{}, .rows = 22 };
    var buf: Buffer = .{ .literal = true };
    defer buf.deinit(a);
    try buf.insert(a, "zero\none\ntwo\nthree\nfour\nfive\nsix", 128);
    var memory: [8192]u8 = undefined;
    var writer = Io.Writer.fixed(&memory);
    var frame: Frame = .{};
    for (0..3) |_| buf.vertical(true);
    try frame.draw(&writer, &buf, opts, false);
    try std.testing.expectEqual(5, frame.height);
    try std.testing.expectEqual(2, frame.above);
    for ([_][]const u8{ "^ one", ": two", "| thr", ": four", "v five", "\x1b[2A" }) |piece| {
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), piece) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "zero") == null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "six") == null);
    opts.rows = 3;
    writer = Io.Writer.fixed(&memory);
    try frame.draw(&writer, &buf, opts, false);
    try std.testing.expectEqual(1, frame.height);
    try std.testing.expectEqual(0, frame.above);
    try std.testing.expectEqual(5, std.mem.count(u8, writer.buffered(), "\x1b[2K"));
    buf.cut(0, buf.bytes.items.len);
    try buf.insert(a, "prefix\n  /LO\nGIN fake", 128);
    try std.testing.expect(!buf.masked);
    const join = std.mem.lastIndexOfScalar(u8, buf.bytes.items, '\n').?;
    buf.cut(join, join + 1);
    try std.testing.expect(buf.masked);
    opts.rows = 10;
    writer = Io.Writer.fixed(&memory);
    try frame.draw(&writer, &buf, opts, false);
    try std.testing.expectEqual(1, frame.height);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "fake") == null);
    try std.testing.expectError(error.CredentialsInPaste, buf.submit(a));
}

test "editing treats decomposed letters, joined emoji, flags and Indic conjuncts as single units" {
    const a = std.testing.allocator;
    const opts = Options{ .history = &.{}, .commands = &.{} };
    const woman_scientist = "\u{1f469}\u{1f3fd}\u{200d}\u{1f52c}";
    for ([_]struct { []const u8, []const u8 }{
        .{ "ab\u{301}\x7f\r", "a" },
        .{ "e\u{301}\x1b[D!\r", "!e\u{301}" },
        .{ "a" ++ woman_scientist ++ "c\x1b[D\x7f\r", "ac" },
        .{ woman_scientist ++ "c\x01\x1b[3~\r", "c" },
        .{ "a\u{1f1ec}\u{1f1e7}\x7f\x1f\r", "a\u{1f1ec}\u{1f1e7}" },
        .{ "a\u{915}\u{94d}\u{937}\x7f\r", "a" },
        .{ "\u{301}z\x01A!\r", "A\u{301}!z" },
        .{ "e\u{301}z\x01\x06!\r", "e\u{301}!z" },
    }) |item| {
        var reader = Io.Reader.fixed(item[0]);
        const actual = try edit(&reader, a, null, opts, 512, false);
        defer a.free(actual);
        try std.testing.expectEqualStrings(item[1], actual);
    }
}

test "literal cluster movement preserves bytes and login-safe viewport clipping" {
    const a = std.testing.allocator;
    const opts = Options{ .history = &.{}, .commands = &.{}, .initial_literal = "e\u{301}z\r\n12" };
    var reader = Io.Reader.fixed("\x1b[D\x1b[A!\x05?\r");
    const line = try edit(&reader, a, null, opts, 256, false);
    defer a.free(line);
    try std.testing.expectEqualStrings(input.start ++ "e\u{301}!z?\r\n12" ++ input.end, line);
    var raw: [128]u8 = undefined;
    var w = Io.Writer.fixed(&raw);
    const cluster = "a" ++ "\u{301}" ** 150;
    try Buffer.drawRow(&w, cluster ++ "!", cluster.len + 1, 20, "> ", false);
    try std.testing.expect(std.mem.endsWith(u8, w.buffered(), "<!"));
}

test "ignored Tab does not consume undo and applied completion keeps its checkpoint" {
    const t = std.testing;
    const a = t.allocator;
    const opts = Options{ .history = &.{}, .commands = &.{ "model", "choice-a", "choice-b" }, .rows = 20 };
    const argument_cursor = "/model arg" ++ ("\x1b[D" ** 4);

    for ([_]struct { wire: []const u8, want: []const u8 }{
        .{ .wire = "draft\t\x1fkept\rZ", .want = "kept" },
        .{ .wire = "/missing\t\x1fkept\rZ", .want = "kept" },
        .{ .wire = "/choice-\t\x1fkept\rZ", .want = "kept" },
        .{ .wire = "/mo\t\rZ", .want = "/model " },
        .{ .wire = "/mo\t\x1f!\rZ", .want = "/mo!" },
        .{ .wire = argument_cursor ++ "\t!\rZ", .want = "/model !arg" },
        .{ .wire = argument_cursor ++ "\t\x1f!\rZ", .want = "/model! arg" },
    }) |case| {
        var reader = Io.Reader.fixed(case.wire);
        const line = try edit(&reader, a, null, opts, 128, false);
        defer a.free(line);
        try t.expectEqualStrings(case.want, line);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());
    }
}

test "slash completion preserves an existing argument tail and needs selection" {
    const t = std.testing;
    const opts = Options{
        .history = &.{},
        .commands = &.{ "flavor-a", "flavor-b", "login" },
        .rows = 24,
    };
    var buf: Buffer = .{};
    defer buf.deinit(t.allocator);
    try buf.insert(t.allocator, "/flav   blue café", 128);
    buf.cursor = "/flav".len;
    try buf.complete(t.allocator, opts, 128);
    try t.expectEqual(@as(usize, 2), buf.suggestions.items.len);
    try t.expectEqualStrings("/flavor-   blue café", buf.bytes.items);
    buf.selected = 1;
    try buf.accept(t.allocator, 128);
    try t.expectEqualStrings("/flavor-b   blue café", buf.bytes.items);
    try t.expectEqual(@as(usize, "/flavor-b ".len), buf.cursor);

    buf.cut(0, buf.bytes.items.len);
    try buf.insert(t.allocator, "/flavor-a\tα", 128);
    buf.cursor = "/flavor-a".len;
    try buf.complete(t.allocator, opts, 128);
    try t.expectEqualStrings("/flavor-a\tα", buf.bytes.items);
    try t.expectEqual(@as(usize, "/flavor-a\t".len), buf.cursor);
    try t.expectEqual(@as(usize, 0), buf.suggestions.items.len);

    buf.cut(0, buf.bytes.items.len);
    try buf.insert(t.allocator, "/flavor-a \u{301}juice", 128);
    buf.cursor = "/flavor-a".len;
    try buf.complete(t.allocator, opts, 128);
    try t.expectEqualStrings("/flavor-a \u{301}juice", buf.bytes.items);
    try t.expectEqual(@as(usize, "/flavor-a \u{301}".len), buf.cursor);
    try t.expect(clusters.boundary(buf.bytes.items, buf.cursor));

    buf.cut(0, buf.bytes.items.len);
    try buf.insert(t.allocator, "/lo fixture-argument", 128);
    buf.cursor = "/lo".len;
    try buf.complete(t.allocator, opts, 128);
    try t.expectEqual(@as(usize, 0), buf.suggestions.items.len);
    try t.expectEqualStrings("/lo fixture-argument", buf.bytes.items);
}

test "editor PageUp remaps do not steer or dismiss the focused completion" {
    const t = std.testing;
    const a = t.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const schema = "{\"$schema\":\"https://pi.dev/schemas/keybindings.schema.json\",";
    const editor_f6 = "\"tui.editor.pageUp\":\"f6\"}";
    const remapped = try keys.Bindings.parse(arena.allocator(), schema ++ editor_f6);
    const legacy = try keys.Bindings.parse(arena.allocator(), "{" ++ editor_f6);
    const disabled = try keys.Bindings.parse(arena.allocator(), schema ++ "\"tui.editor.pageUp\":[]}");
    const open = "/picker-\t" ++ "\x1b[B" ** 4;
    const page_up = "\x1b[5~";
    const ctrl_page_up = "\x1b[5;5~";
    const f6 = "\x1b[17~";
    const complete_prompt = "\r\rZ";
    const body = input.start ++ "alpha\none\ntwo\nthree\nfour\nfive\nsix" ++ input.end;
    const history: History = .{};
    const Profile = enum { stock, remapped, legacy, disabled };
    for ([_]struct { typed: []const u8, want: []const u8, profile: Profile = .stock }{
        .{ .typed = open ++ page_up ++ complete_prompt, .want = "/picker-b " },
        .{ .typed = open ++ ctrl_page_up ++ complete_prompt, .want = "/picker-b " },
        .{ .typed = open ++ f6 ++ complete_prompt, .want = "/picker-e ", .profile = .remapped },
        .{ .typed = open ++ f6 ++ complete_prompt, .want = "/picker-e ", .profile = .legacy },
        .{ .typed = open ++ page_up ++ complete_prompt, .want = "/picker-b ", .profile = .remapped },
        .{ .typed = open ++ page_up ++ complete_prompt, .want = "/picker-b ", .profile = .disabled },
        .{ .typed = open ++ ctrl_page_up ++ "!\rZ", .want = "/picker-!", .profile = .remapped },
        .{ .typed = body ++ f6 ++ "!\rZ", .want = input.start ++ "alpha\none!\ntwo\nthree\nfour\nfive\nsix" ++ input.end, .profile = .remapped },
    }) |case| {
        const opts: Options = .{
            .history = &history,
            .commands = &.{ "picker-a", "picker-b", "picker-c", "picker-d", "picker-e", "picker-f" },
            .rows = 16,
            .autocomplete_max_visible = 3,
            .bindings = switch (case.profile) {
                .stock => .{},
                .remapped => remapped,
                .legacy => legacy,
                .disabled => disabled,
            },
        };
        var reader = Io.Reader.fixed(case.typed);
        const got = try edit(&reader, a, null, opts, 1024, false);
        defer a.free(got);
        try t.expectEqualStrings(case.want, got);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());
    }
}

test "autocomplete viewport respects preference and terminal capacity" {
    const t = std.testing;
    const opts = Options{
        .history = &.{},
        .commands = &.{ "picker-a", "picker-b", "picker-c", "picker-d", "picker-e", "picker-f" },
        .rows = 20,
        .autocomplete_max_visible = 3,
    };
    var buf: Buffer = .{};
    defer buf.deinit(t.allocator);
    try buf.insert(t.allocator, "/picker-", 100);
    try buf.complete(t.allocator, opts, 100);
    try t.expectEqual(6, buf.suggestions.items.len);
    var storage: [8192]u8 = undefined;
    var writer = Io.Writer.fixed(&storage);
    var frame: Frame = .{};
    try frame.draw(&writer, &buf, opts, false);
    try t.expectEqual(4, frame.height);
    try t.expect(std.mem.indexOf(u8, writer.buffered(), " /picker-c") != null);
    try t.expect(std.mem.indexOf(u8, writer.buffered(), " /picker-d") == null);
    var small = opts;
    small.rows = 8;
    small.autocomplete_max_visible = 20;
    try t.expectEqual(4, small.suggestionCapacity());
    try t.expect(buf.moveSuggestion(.page_down, small.suggestionCapacity()));
    try t.expectEqual(4, buf.selected);
    writer = Io.Writer.fixed(&storage);
    frame = .{};
    try frame.draw(&writer, &buf, small, false);
    try t.expectEqual(5, frame.height);
    try t.expect(std.mem.indexOf(u8, writer.buffered(), ">/picker-e") != null);

    var backing: [24][256]u8 = undefined;
    var longest: [24][]const u8 = undefined;
    for (&backing, &longest, 0..) |*line, *name, i| {
        @memset(line, 'x');
        @memcpy(line[0..7], "picker-");
        line[255] = 'a' + @as(u8, @intCast(i));
        name.* = line;
    }
    var wide = opts;
    wide.columns = 330;
    wide.rows = 30;
    wide.autocomplete_max_visible = 20;
    wide.commands = &longest;
    var tall: Buffer = .{};
    defer tall.deinit(t.allocator);
    try tall.insert(t.allocator, "/picker-", 1024);
    try tall.complete(t.allocator, wide, 1024);
    writer = Io.Writer.fixed(&storage);
    frame = .{};
    try frame.draw(&writer, &tall, wide, false);
    try t.expectEqual(21, frame.height);
    try t.expect(writer.buffered().len < storage.len);
}

test "editor PageDown remaps do not steer or dismiss the focused completion" {
    const t = std.testing;
    const a = t.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const schema = "{\"$schema\":\"https://pi.dev/schemas/keybindings.schema.json\",";
    const editor_f7 = "\"tui.editor.pageDown\":\"f7\"}";
    const remapped = try keys.Bindings.parse(arena.allocator(), schema ++ editor_f7);
    const legacy = try keys.Bindings.parse(arena.allocator(), "{" ++ editor_f7);
    const disabled = try keys.Bindings.parse(arena.allocator(), schema ++ "\"tui.editor.pageDown\":[]}");
    const open = "/list-\t\x1b[B";
    const page_down = "\x1b[6~";
    const ctrl_page_down = "\x1b[6;5~";
    const f7 = "\x1b[18~";
    const complete_prompt = "\r\rZ";
    const body = input.start ++ "alpha\none\ntwo\nthree\nfour\nfive\nsix" ++ input.end ++ "\x1b[1;5H\x1b[C\x1b[C";
    const history: History = .{};
    const Profile = enum { stock, remapped, legacy, disabled };
    for ([_]struct { typed: []const u8, want: []const u8, profile: Profile = .stock }{
        .{ .typed = open ++ page_down ++ complete_prompt, .want = "/list-e " },
        .{ .typed = open ++ ctrl_page_down ++ complete_prompt, .want = "/list-e " },
        .{ .typed = open ++ f7 ++ complete_prompt, .want = "/list-b ", .profile = .remapped },
        .{ .typed = open ++ f7 ++ complete_prompt, .want = "/list-b ", .profile = .legacy },
        .{ .typed = open ++ page_down ++ complete_prompt, .want = "/list-e ", .profile = .remapped },
        .{ .typed = open ++ page_down ++ complete_prompt, .want = "/list-e ", .profile = .disabled },
        .{ .typed = open ++ ctrl_page_down ++ "!\rZ", .want = "/list-!", .profile = .remapped },
        .{ .typed = body ++ f7 ++ "!\rZ", .want = input.start ++ "alpha\none\ntwo\nthree\nfour\nfi!ve\nsix" ++ input.end, .profile = .remapped },
    }) |case| {
        const opts: Options = .{
            .history = &history,
            .commands = &.{ "list-a", "list-b", "list-c", "list-d", "list-e", "list-f" },
            .rows = 16,
            .autocomplete_max_visible = 3,
            .bindings = switch (case.profile) {
                .stock => .{},
                .remapped => remapped,
                .legacy => legacy,
                .disabled => disabled,
            },
        };
        var reader = Io.Reader.fixed(case.typed);
        const got = try edit(&reader, a, null, opts, 1024, false);
        defer a.free(got);
        try t.expectEqualStrings(case.want, got);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());
    }
}

test "double Escape dispatches only a standalone key pair in an empty normal composer" {
    const a = std.testing.allocator;
    for ([_]DoubleEscapeAction{ .tree, .fork }, [_][]const u8{ "/tree", "/fork" }) |action, command| {
        var alone = Io.Reader.fixed("\x1b\x1b");
        const opts: Options = .{ .history = &.{}, .commands = &.{}, .double_escape = action };
        const out = try edit(&alone, a, null, opts, 128, false);
        defer a.free(out);
        try std.testing.expectEqualStrings(command, out);
    }
    const opts: Options = .{ .history = &.{}, .commands = &.{}, .double_escape = .tree };
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "\x1b\x1btyped\r", "typed", false },
        .{ "typed\x1b\x1b more\r", "typed more", false },
        .{ "\x1b\x1btyped\r", "typed", true },
        .{ "\x1b[Ctyped\r", "typed", false },
    }) |item| {
        var reader = Io.Reader.fixed(item[0]);
        const line = try edit(&reader, a, null, opts, 128, item[2]);
        defer a.free(line);
        try std.testing.expectEqualStrings(item[1], line);
    }
}

test "submit aliases cannot submit masked, block or literal drafts" {
    const a = std.testing.allocator;
    var opts: Options = .{ .history = &.{}, .commands = &.{} };
    opts.bindings.editing[@intFromEnum(keys.Key.f2)] = .@"tui.input.submit";
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "\x1bOQtyped\x1bOQremaining\r", "typed", false },
        .{ "/login mock DUMMY\x1bOQ-more\r", "/login mock DUMMY-more", false },
        .{ "a\x1bOQb\r", "ab", true },
        .{ input.start ++ "literal" ++ input.end ++ "\x1bOQ!\r", input.start ++ "literal!" ++ input.end, false },
        .{ "\x1bOQ\x03", "", false },
    }) |item| {
        var reader = Io.Reader.fixed(item[0]);
        const line = try edit(&reader, a, null, opts, 256, item[2]);
        defer a.free(line);
        try std.testing.expectEqualStrings(item[1], line);
    }
}

test "drawn caret highlights a whole grapheme and never exposes a masked draft" {
    const t = std.testing;
    var bytes: [384]u8 = undefined;
    var out = Io.Writer.fixed(&bytes);
    try Buffer.drawRowCaret(&out, "A👩🏽‍🔬Z", 1, 30, "> ", false, 0, true);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "\x1b[7m👩🏽‍🔬\x1b[27mZ") != null);
    out.end = 0;
    try Buffer.drawRowCaret(&out, "A", 1, 30, "> ", false, 0, true);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "A\x1b7\x1b[7m \x1b[27m\x1b8") != null);
    out.end = 0;
    try Buffer.drawRowCaret(&out, "/login mock PRIVATE-FIXTURE", 8, 30, "> ", true, 0, true);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "/login [hidden]") != null);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "PRIVATE-FIXTURE") == null);
}
