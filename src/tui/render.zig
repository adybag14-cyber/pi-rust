//! Format tool calls and assistant messages for the terminal.
const std = @import("std");
const Io = std.Io;
const ansi = @import("ansi.zig");
const terminal = @import("terminal.zig");

/// When true, suppress terminal writes (used by unit tests to avoid pipe deadlock).
var silent: bool = false;

pub fn setSilent(v: bool) void {
    silent = v;
}

pub fn terminalWritesEnabled() bool {
    return !silent;
}

var color: bool = false;
const Palette = @import("theme.zig").Palette;
var palette: Palette = .{};
pub fn setPalette(p: Palette) void {
    palette = p;
}
pub fn prompt(io: Io) !void {
    try styled(io, palette.accent, "> ");
}
pub fn status(io: Io, provider: []const u8, model: []const u8, count: usize) !void {
    var buf: [64]u8 = undefined;
    try styled(io, palette.muted, preview(provider, 48));
    try writeAll(io, " / ");
    try styled(io, palette.accent, statusModelPreview(model));
    try styled(io, palette.muted, try std.fmt.bufPrint(&buf, "  |  {d} session entries\n", .{count}));
}

// Only the model label in the fullscreen status line needs this cutoff.
fn statusModelPreview(label: []const u8) []const u8 {
    const prefix = preview(label, 80);
    const end = prefix.len;
    if (end == 0 or end == label.len) return prefix;
    if (label[end - 1] < 0x80 and label[end] < 0x80) return prefix;

    // Keep the existing scalar prefix on malformed metadata. The only
    // extra source bytes considered are the scalar at the proposed cut.
    const following = std.unicode.utf8ByteSequenceLength(label[end]) catch return prefix;
    if (following > label.len - end) return prefix;
    const context = label[0 .. end + following];
    if (!std.unicode.utf8ValidateSlice(context)) return prefix;

    const grapheme = @import("grapheme.zig");
    if (grapheme.boundary(context, end)) return prefix;
    return prefix[0..grapheme.previous(context, end)];
}

test "fullscreen status model clipping keeps complete graphemes at the existing byte cap" {
    const t = std.testing;
    const before_accent = "m" ** 79;
    const split_accent = before_accent ++ "e\u{301}-suffix";
    try t.expectEqualStrings(before_accent ++ "e", preview(split_accent, 80));
    try t.expectEqualStrings(before_accent, statusModelPreview(split_accent));
    const exact_fit = "m" ** 77 ++ "e\u{301}";
    try t.expectEqualStrings(exact_fit, statusModelPreview(exact_fit ++ "-suffix"));
    try t.expectEqualStrings(exact_fit, statusModelPreview(exact_fit));

    const before_emoji = "m" ** 73;
    const split_emoji = before_emoji ++ "\u{1f469}\u{200d}\u{1f4bb}-suffix";
    try t.expectEqualStrings(before_emoji ++ "\u{1f469}\u{200d}", preview(split_emoji, 80));
    try t.expectEqualStrings(before_emoji, statusModelPreview(split_emoji));

    const ascii = "m" ** 80;
    try t.expectEqualStrings(ascii, statusModelPreview(ascii ++ "-suffix"));
    for ([_][]const u8{ before_accent ++ "e\xc2!", before_accent ++ "e\xc2", before_accent ++ "\r\n" }) |old_fallback| {
        try t.expectEqualStrings(preview(old_fallback, 80), statusModelPreview(old_fallback));
    }
}

const Context = @import("../agent/budget.zig").Usage;
const Totals = @import("../agent/accounting.zig").Totals;

fn usageLine(buf: []u8, active: Context, totals: Totals) ![]const u8 {
    var out = Io.Writer.fixed(buf);
    try out.print("active={d}  ctx=", .{active.activeMessages});
    if (active.awaitingFreshUsage) {
        try out.writeAll("pending");
    } else {
        const estimated = active.method == .text_estimate or active.estimatedTrailingTokens != 0;
        try out.print("{s}{d}", .{ if (estimated) "~" else "", active.tokens });
    }
    if (active.contextWindow) |window| try out.print("/{d}", .{window});
    try out.writeAll("  session tokens=");
    if (totals.usageRecords == 0) {
        try out.writeAll("?");
    } else {
        try out.print("{d}{s}", .{ totals.tokens.total, if (totals.usageComplete) "" else "+?" });
    }
    try out.writeAll("  cost=");
    if (totals.cost == .float) {
        var price: [48]u8 = undefined;
        const amount = std.fmt.bufPrint(&price, "{d}", .{totals.cost.float}) catch "out of range";
        try out.print("{s} ({s})", .{ amount, @tagName(totals.costBasis) });
    } else try out.writeByte('?');
    try out.writeByte('\n');
    return out.buffered();
}

pub fn sessionUsage(io: Io, active: Context, totals: Totals) !void {
    var buf: [256]u8 = undefined;
    try styled(io, palette.muted, try usageLine(&buf, active, totals));
}

/// Explicit opt-in only: model IDs may expose local deployment names.
pub fn modelUsage(io: Io, report: @import("../agent/accounting.zig").Models) !void {
    if (report.groups.len == 0) return printLine(io, "No recorded model usage.");
    for (report.groups) |group| {
        const t = group.totals;
        var cost_buf: [80]u8 = undefined;
        const cost = if (t.cost == .float) std.fmt.bufPrint(&cost_buf, "{d}", .{t.cost.float}) catch "out of range" else "unknown";
        var buf: [1120]u8 = undefined;
        try printLine(io, try std.fmt.bufPrint(&buf, "provider={s} api={s} model={s}  tokens={d} (complete={}) cost={s} ({s})", .{
            group.provider orelse "(unknown)", group.api orelse "(unknown)", group.model orelse "(unknown)",
            t.tokens.total,                    t.usageComplete,              cost,
            @tagName(t.costBasis),
        }));
    }
}

/// The branch has already passed session import validation. Render one row
/// at a time; never trust a session ID or message as a terminal sequence.
pub fn transcript(io: Io, a: std.mem.Allocator, sess: *const @import("../agent/session.zig").Session, json: bool) !void {
    const entries = try sess.branchEntries(a);
    defer a.free(entries);
    for (entries) |e| {
        const row = @import("../agent/transcript.zig").Row.from(e);
        if (json) {
            const line = try std.json.Stringify.valueAlloc(a, row, .{ .escape_unicode = true });
            defer a.free(line);
            try printLine(io, line);
            continue;
        }
        try writeAll(io, "[");
        try writeText(io, if (@import("../agent/session.zig").validLabel(row.entryId)) row.entryId else "?");
        try writeAll(io, "] ");
        try writeAll(io, @tagName(row.role));
        if (row.kind == .replay) try writeAll(io, " (replay)");
        if (row.stopReason == .length) try writeAll(io, " (truncated)");
        if (row.hasToolCalls) try writeAll(io, " (tool arguments omitted)");
        try writeAll(io, ": ");
        if (row.text) |text| {
            try printLine(io, text);
        } else {
            try writeAll(io, "[");
            try writeAll(io, @tagName(row.omitted.?));
            try writeAll(io, " omitted]\n");
        }
    }
}

const ExitSession = @import("../agent/session.zig");
const exit_record_limit = 32;

/// Keep only the display tail, but validate the complete active ancestry
/// just as branchEntries does, including older missing or repeated parents.
/// The entries are borrowed for this call; nothing is kept on the session.
fn exitRecordTail(sess: *const ExitSession.Session, storage: *[exit_record_limit]*const ExitSession.SessionEntry) error{InvalidSession}![]const *const ExitSession.SessionEntry {
    var current = sess.lastEntryId();
    var visited: usize = 0;
    var kept: usize = 0;
    while (current) |id| {
        const entry = sess.entry(id) orelse return error.InvalidSession;
        if (visited >= sess.entries.items.len) return error.InvalidSession;
        if (kept < storage.len) {
            storage[kept] = entry;
            kept += 1;
        }
        visited += 1;
        current = entry.parent_id;
    }
    std.mem.reverse(*const ExitSession.SessionEntry, storage[0..kept]);
    return storage[0..kept];
}

const exit_body_limit = 1024;
const ExitBodyStorage = [3 * exit_body_limit + 4]u8;
const ExitBody = struct { text: []const u8, clipped: bool };

fn exitRawCut(text: []const u8) usize {
    const end = @min(text.len, exit_body_limit);
    if (end == 0 or end == text.len or text[end] & 0xc0 != 0x80) return end;

    // An excluded orphan continuation cannot undo an admitted scalar.
    const floor = end -| 3;
    var start = end - 1;
    while (start > floor and text[start] & 0xc0 == 0x80) start -= 1;
    const width: usize = std.unicode.utf8ByteSequenceLength(text[start]) catch return end;
    if (width <= end - start or width > text.len - start) return end;
    _ = std.unicode.utf8Decode(text[start..][0..width]) catch return end;
    return start;
}

fn exitBody(storage: *ExitBodyStorage, text: []const u8) !ExitBody {
    const raw = text[0..exitRawCut(text)];
    const split_break = raw.len != 0 and raw.len < text.len and raw[raw.len - 1] == '\r' and text[raw.len] == '\n';
    const raw_end = raw.len - @as(usize, @intFromBool(split_break));
    var sanitized = Io.Writer.fixed(storage);
    try safeText(&sanitized, text[0..raw_end]);
    const safe_end = sanitized.buffered().len;
    if (raw_end < text.len) {
        // This witness is never emitted. CRLF is one normalized break
        // whether the raw cap fell before the pair or inside it.
        const suffix = text[raw_end..];
        if (std.mem.startsWith(u8, suffix, "\r\n")) {
            try sanitized.writeByte('\n');
        } else {
            const right: usize = probe: {
                const n = std.unicode.utf8ByteSequenceLength(suffix[0]) catch break :probe 1;
                if (n > suffix.len) break :probe 1;
                _ = std.unicode.utf8Decode(suffix[0..n]) catch break :probe 1;
                break :probe n;
            };
            try safeText(&sanitized, suffix[0..right]);
        }
    }

    const witness = sanitized.buffered();
    if (!std.unicode.utf8ValidateSlice(witness)) return error.InvalidExitBody;
    const grapheme = @import("grapheme.zig");
    var end = preview(witness[0..safe_end], exit_body_limit).len;
    if (!grapheme.boundary(witness, end)) end = grapheme.previous(witness, end);
    return .{ .text = witness[0..end], .clipped = raw_end != text.len or end != safe_end };
}

/// Explicit opt-in fullscreen exit. Limit scrollback to a small active-only
/// conversation excerpt; never redisplay imported commands or tool payloads.
pub fn exitTranscript(io: Io, _: std.mem.Allocator, sess: *const ExitSession.Session) !void {
    var storage: [exit_record_limit]*const ExitSession.SessionEntry = undefined;
    const entries = try exitRecordTail(sess, &storage);
    var body_storage: ExitBodyStorage = undefined;
    var header = false;
    for (entries) |entry| {
        const row = @import("../agent/transcript.zig").Row.from(entry);
        if (row.kind != .message or (row.role != .user and row.role != .assistant) or row.hasToolCalls) continue;
        const text = row.text orelse continue;
        if (text.len == 0) continue;
        if (!header) {
            try printLine(io, "Recent conversation (active branch):");
            header = true;
        }
        try writeAll(io, @tagName(row.role));
        try writeAll(io, ": ");
        const body = try exitBody(&body_storage, text);
        try writeText(io, body.text);
        try writeAll(io, if (body.clipped) " […]\n" else "\n");
    }
}

pub fn exitResumeHint(io: Io, id: []const u8) !void {
    @import("../agent/session.zig").validateSessionId(id) catch return;
    try writeAll(io, "Saved session ID: ");
    try printLine(io, id);
    try printLine(io, "Use /resume in the same Pi profile to select it.");
}

pub fn setColor(enabled: bool) void {
    color = enabled;
}

/// Only for protocol JSON and trusted renderer control sequences. A failed
/// pipe must never reroute a private transcript to the diagnostic channel.
pub fn writeAll(io: Io, bytes: []const u8) !void {
    if (silent) return;
    if (terminal.consoleOutput()) return terminal.writeConsole(bytes);
    try Io.File.stdout().writeStreamingAll(io, bytes);
}

/// Optional fullscreen display only. The two protocol messages are
/// fixed, with no model/tool/label text or terminal reply parsing.
pub const TurnProgress = struct {
    const active = "\x1b]9;4;3\x07";
    const clear = "\x1b]9;4;0\x07";
    channel: ?Io = null,

    pub fn begin(io: Io, enabled: bool) TurnProgress {
        if (!enabled) return .{};
        writeAll(io, active) catch {
            writeAll(io, clear) catch {};
            return .{};
        };
        return .{ .channel = io };
    }

    pub fn finish(self: *TurnProgress) void {
        const io = self.channel orelse return;
        self.channel = null;
        // Status decoration cannot prevent the real error or reply.
        writeAll(io, clear) catch {};
    }
};

pub fn safeText(writer: *Io.Writer, bytes: []const u8) !void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b == '\t' or b == '\n' or (b >= 0x20 and b < 0x7f)) {
            i += 1;
            continue;
        }
        var count: usize = 1;
        if (b >= 0x80) {
            const n = std.unicode.utf8ByteSequenceLength(b) catch 0;
            if (n > 0 and n <= bytes.len - i) {
                if (std.unicode.utf8Decode(bytes[i..][0..n])) |cp| {
                    count = n;
                    // Preserve normal Unicode, including combining marks.
                    if (cp >= 0xa0 and !(cp >= 0x202a and cp <= 0x202e) and !(cp >= 0x2066 and cp <= 0x2069)) {
                        i += n;
                        continue;
                    }
                } else |_| {}
            }
        }
        try writer.writeAll(bytes[start..i]);
        if (b != '\r' or i + 1 >= bytes.len or bytes[i + 1] != '\n') try writer.writeAll("\u{fffd}");
        i += count;
        start = i;
    }
    try writer.writeAll(bytes[start..]);
}

pub fn writeText(io: Io, bytes: []const u8) !void {
    if (silent) return;
    var buf: [4096]u8 = undefined;
    if (terminal.consoleOutput()) {
        var rest = bytes;
        while (rest.len > 0) {
            var n = @min(rest.len, 1024);
            while (n > 0 and n < rest.len and (rest[n] & 0xc0) == 0x80) n -= 1;
            if (n > 0 and n < rest.len and rest[n - 1] == '\r' and rest[n] == '\n') n -= 1;
            if (n == 0) n = 1;
            var sanitized = Io.Writer.fixed(&buf);
            try safeText(&sanitized, rest[0..n]);
            try terminal.writeConsole(sanitized.buffered());
            rest = rest[n..];
        }
        return;
    }
    var stdout: Io.File.Writer = .initStreaming(.stdout(), io, &buf);
    try safeText(&stdout.interface, bytes);
    try stdout.interface.flush();
}

pub fn printLine(io: Io, text: []const u8) !void {
    try writeText(io, text);
    try writeAll(io, "\n");
}

const max_report_bytes = 1536;
const max_report_lines = 8;

/// Stage the whole presentation before writing. Only the small, printable
/// app report class is decorated; an unexpected shape keeps the old bytes.
fn paddedReportBody(storage: []u8, text: []const u8) ?[]const u8 {
    if (text.len == 0 or text.len > max_report_bytes) return null;
    var writer = Io.Writer.fixed(storage);
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (n == max_report_lines or line.len == 0) return null;
        for (line) |byte| {
            if (byte < ' ' or byte > '~') return null;
        }
        if (n != 0) writer.writeByte('\n') catch return null;
        writer.writeByte(' ') catch return null;
        writer.writeAll(line) catch return null;
        writer.writeByte(' ') catch return null;
        n += 1;
    }
    return writer.buffered();
}

fn collectedReportBody(storage: []u8, text: []const u8, pad: bool) []const u8 {
    if (!pad) return text;
    return paddedReportBody(storage, text) orelse text;
}

/// Render a finished plain report through the existing terminal text path.
pub fn printCollectedReport(io: Io, text: []const u8, pad: bool) !void {
    if (!pad) return printLine(io, text);
    var storage: [max_report_bytes + 2 * max_report_lines]u8 = undefined;
    return printLine(io, collectedReportBody(&storage, text, pad));
}

fn styled(io: Io, style: []const u8, text: []const u8) !void {
    if (color and style.len != 0) try writeAll(io, style);
    try writeText(io, text);
    if (color and style.len != 0) try writeAll(io, ansi.reset);
}

fn preview(bytes: []const u8, limit: usize) []const u8 {
    var end = @min(limit, bytes.len);
    while (end > 0 and end < bytes.len and (bytes[end] & 0xc0) == 0x80) end -= 1;
    return bytes[0..end];
}

pub fn renderHeader(io: Io, version: []const u8, context_count: usize, skills_count: usize) !void {
    var buf: [512]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, " coding agent {s}  context={d} skills={d}", .{
        version, context_count, skills_count,
    });
    try styled(io, palette.accent, "pi (pi-zig)");
    try printLine(io, line);
}

pub fn renderStartupHeaderOnly(io: Io, version: []const u8) !void {
    var buf: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, " coding agent {s}", .{version});
    try styled(io, palette.accent, "pi (pi-zig)");
    try printLine(io, line);
}

pub fn renderToolCall(io: Io, name: []const u8, args: []const u8) !void {
    try styled(io, palette.toolTitle, preview(name, 80));
    try writeAll(io, " ");
    try styled(io, palette.muted, preview(args, 120));
    try writeAll(io, if (args.len > 120) " …\n" else "\n");
}

pub fn renderToolResult(io: Io, name: []const u8, content: []const u8, is_error: bool) !void {
    _ = name;
    try styled(io, if (is_error) palette.@"error" else palette.success, if (is_error) "✗ tool error" else "✓ tool ok");
    try writeAll(io, "\n");
    try styled(io, palette.toolOutput, preview(content, 400));
    try writeAll(io, "\n");
    if (content.len > 400) try printLine(io, "…");
}

pub fn renderAssistant(io: Io, text: []const u8) !void {
    return renderAssistantIndented(io, text, .{});
}

pub fn renderAssistantIndented(io: Io, text: []const u8, code_indent: @import("markdown.zig").CodeIndent) !void {
    return renderAssistantPresented(io, text, code_indent, false);
}

pub fn renderAssistantPresented(io: Io, text: []const u8, code_indent: @import("markdown.zig").CodeIndent, output_pad: bool) !void {
    return renderAssistantWithLinks(io, text, code_indent, output_pad, false);
}

/// Only the explicitly enabled interactive collected-answer path calls this.
pub fn renderAssistantWithLinks(io: Io, text: []const u8, code_indent: @import("markdown.zig").CodeIndent, output_pad: bool, terminal_links: bool) !void {
    return renderAssistantWithDiagrams(io, text, code_indent, output_pad, terminal_links, false);
}

pub fn renderAssistantWithDiagrams(io: Io, text: []const u8, code_indent: @import("markdown.zig").CodeIndent, output_pad: bool, terminal_links: bool, terminal_diagrams: bool) !void {
    if (text.len == 0) return;
    const indent = code_indent.text();
    if (!color and indent.len == 0 and !output_pad and !terminal_links and !terminal_diagrams) return printLine(io, text);
    const md = @import("markdown.zig");
    var fmt: md.Formatter = .{ .links = terminal_links };
    errdefer if (terminal_links) writeAll(io, md.link_close) catch {};
    var parsed: md.Line = .{};
    var buf: [40960]u8 = undefined;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = if (lines.index != null and std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        if (terminal_diagrams and fmt.outsideCode()) {
            if (md.mermaid.readBlock(line, text, &lines)) |diagram| {
                var rendered = Io.Writer.fixed(&buf);
                try diagram.draw(&rendered, output_pad);
                try writeText(io, rendered.buffered());
                continue;
            }
        }
        fmt.classify(&parsed, palette, line);
        if (output_pad) try writeAll(io, " ");
        if (parsed.code_body and indent.len != 0) try writeText(io, indent);
        if (!color and !terminal_links) {
            try writeText(io, line);
        } else if (parsed.used == 0) {
            try styled(io, parsed.base, line);
        } else {
            var rendered = Io.Writer.fixed(&buf);
            parsed.drawWithColor(&rendered, line, color) catch {
                // A future palette may exceed the bounded styled-line buffer.
                try writeText(io, line);
                if (output_pad) try writeAll(io, " ");
                try writeAll(io, "\n");
                continue;
            };
            try writeAll(io, rendered.buffered());
        }
        if (output_pad) try writeAll(io, " ");
        try writeAll(io, "\n");
    }
}

test "collected report pads each complete ASCII row and keeps exact unpadded fallbacks" {
    const t = std.testing;
    var storage: [max_report_bytes + 2 * max_report_lines]u8 = undefined;
    const raw = "Branch preview: retain 7.\ninput: 0 observed";
    try t.expectEqualStrings(" Branch preview: retain 7. \n input: 0 observed ", collectedReportBody(&storage, raw, true));
    try t.expectEqualStrings(raw, collectedReportBody(&storage, raw, false));

    var short: [5]u8 = undefined;
    try t.expectEqualStrings(raw, collectedReportBody(&short, raw, true));
    const eight = "0\n1\n2\n3\n4\n5\n6\n7";
    try t.expectEqualStrings(" 0 \n 1 \n 2 \n 3 \n 4 \n 5 \n 6 \n 7 ", collectedReportBody(&storage, eight, true));
    const full = "x" ** max_report_bytes;
    try t.expectEqualStrings(" " ++ full ++ " ", collectedReportBody(&storage, full, true));
    for ([_][]const u8{ "", "line\n", "\nrow", "a\n\nb", "0\n1\n2\n3\n4\n5\n6\n7\n8", "bad\trow", "stray\r\nnewline", "bad\x1b", "non-ASCII \u{2603}", full ++ "x" }) |ineligible| {
        try t.expectEqualStrings(ineligible, collectedReportBody(&storage, ineligible, true));
    }
}

test "fullscreen recap keeps a fixed active tail but still rejects invalid older ancestry" {
    const t = std.testing;
    const a = t.allocator;
    var sess = try ExitSession.Session.init(a, "recap-tail-fixture", ".");
    defer sess.deinit();
    var storage: [exit_record_limit]*const ExitSession.SessionEntry = undefined;
    try t.expectEqual(@as(usize, 0), (try exitRecordTail(&sess, &storage)).len);

    const root = try sess.appendMessage(null, "user", "oldest active root", null, null);
    const early = try sess.appendMessage(root, "assistant", "early active record", null, null);
    const sibling = try sess.appendMessage(root, "assistant", "inactive sibling witness", null, null);
    try sess.setTip(early);
    const short = try exitRecordTail(&sess, &storage);
    try t.expectEqual(@as(usize, 2), short.len);
    try t.expectEqualStrings(root, short[0].id);
    try t.expectEqualStrings(early, short[1].id);

    var tip = early;
    for (0..40) |_| tip = try sess.appendMessage(tip, "assistant", "active recap fixture", null, null);
    tip = try sess.append(.{ .id = "", .parent_id = tip, .role = "assistant", .kind = .summary, .content = "non-message budget witness" });
    // The last physical row is not the active tip.
    _ = try sess.appendMessage(sibling, "assistant", "inactive physical last row", null, null);
    try sess.setTip(tip);
    const reference = try sess.branchEntries(a);
    defer a.free(reference);
    const cut = reference[reference.len - exit_record_limit ..];
    const candidate = try exitRecordTail(&sess, &storage);
    try t.expectEqual(exit_record_limit, candidate.len);
    try t.expectEqualSlices(*const ExitSession.SessionEntry, cut, candidate);
    try t.expectEqualStrings(tip, candidate[candidate.len - 1].id);
    try t.expectEqual(ExitSession.EntryKind.summary, candidate[candidate.len - 1].kind);

    // Test only: corrupt the oldest root after normal admission. It sits
    // behind the display cutoff. Restore the owned pointer before deinit.
    const oldest = &sess.entries.items[0];
    const original_parent = oldest.parent_id;
    defer oldest.parent_id = original_parent;
    oldest.parent_id = "missing-recap-fixture-id";
    try t.expectError(error.InvalidSession, sess.branchEntries(a));
    try t.expectError(error.InvalidSession, exitRecordTail(&sess, &storage));
    oldest.parent_id = oldest.id;
    try t.expectError(error.InvalidSession, sess.branchEntries(a));
    try t.expectError(error.InvalidSession, exitRecordTail(&sess, &storage));
}

test "fullscreen exit recap caps emitted body bytes and retains only whole graphemes" {
    const t = std.testing;
    const limit = exit_body_limit;
    const plain = "a" ** limit;
    const accent_fit = ("a" ** (limit - 3)) ++ "e\u{301}";
    const accent_prefix = "a" ** (limit - 1);
    const joined_prefix = "j" ** (limit - 7);
    const with_break = ("r" ** (limit - 2)) ++ "\r\n";
    const break_prefix = "r" ** (limit - 1);
    const before_prepend = "p" ** (limit - 2);
    const prepend_fit = before_prepend ++ "\u{0600}";
    const replacement_prefix = "d" ** (limit - 4);
    const after_invalid = "m" ** (limit - 10);
    for ([_]struct { input: []const u8, expected: []const u8, clipped: bool }{
        .{ .input = plain, .expected = plain, .clipped = false },
        .{ .input = accent_fit, .expected = accent_fit, .clipped = false },
        .{ .input = accent_fit ++ "z", .expected = accent_fit, .clipped = true },
        .{ .input = accent_prefix ++ "e\u{301}", .expected = accent_prefix, .clipped = true },
        .{ .input = joined_prefix ++ "\u{1f469}\u{200d}\u{1f4bb}", .expected = joined_prefix, .clipped = true },
        .{ .input = "\x01" ** limit, .expected = "\u{fffd}" ** (limit / 3), .clipped = true },
        .{ .input = replacement_prefix ++ "\x01\u{301}k", .expected = replacement_prefix, .clipped = true },
        .{ .input = "\xff\x80ok", .expected = "\u{fffd}\u{fffd}ok", .clipped = false },
        .{
            .input = "\xff" ++ ("\r\n" ** 4) ++ after_invalid ++ "e\u{301}",
            .expected = "\u{fffd}" ++ ("\n" ** 4) ++ after_invalid,
            .clipped = true,
        },
        .{ .input = accent_fit ++ "\x80z", .expected = accent_fit, .clipped = true },
        .{ .input = "\x80" ** (limit + 7), .expected = "\u{fffd}" ** (limit / 3), .clipped = true },
        .{
            .input = ("u" ** (limit - 3)) ++ "\u{1f642}",
            .expected = "u" ** (limit - 3),
            .clipped = true,
        },
        .{ .input = plain ++ "\xf0\x9f", .expected = plain, .clipped = true },
        .{ .input = with_break, .expected = ("r" ** (limit - 2)) ++ "\n", .clipped = false },
        .{ .input = break_prefix ++ "\r\n", .expected = break_prefix, .clipped = true },
        .{ .input = prepend_fit ++ "\r\n", .expected = prepend_fit, .clipped = true },
        .{ .input = prepend_fit ++ "\rz", .expected = before_prepend, .clipped = true },
        .{ .input = "e" ++ ("\u{301}" ** limit), .expected = "", .clipped = true },
    }) |case| {
        var staged: ExitBodyStorage = undefined;
        const body = try exitBody(&staged, case.input);
        var emitted: [limit]u8 = undefined;
        var writer = Io.Writer.fixed(&emitted);
        try safeText(&writer, body.text);
        try t.expectEqualStrings(case.expected, writer.buffered());
        try t.expectEqual(case.clipped, body.clipped);
        try t.expect(writer.buffered().len <= limit and std.unicode.utf8ValidateSlice(writer.buffered()));
    }
}

test "terminal output filters controls, C1, bidi, invalid bytes and keeps Unicode" {
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try safeText(&out.writer, "\x1b]52;\x07\u{9b}\u{202e}!\r\ntest\t☃\xff");
    try std.testing.expectEqualStrings("�]52;���!\ntest\t☃�", out.written());
    try std.testing.expectEqualStrings("tag", preview("tag☃", 5));
    try std.testing.expectEqualStrings("tag☃", preview("tag☃!", 6));
}

test "footer distinguishes estimated context, unknown usage and known zero pricing" {
    const t = std.testing;
    var buf: [256]u8 = undefined;
    var context = @import("../agent/budget.zig").estimate(&.{}, .{
        .policy = .{},
        .system = "",
        .context = "",
        .schemas = "",
        .provider = null,
        .api = null,
        .model = null,
    });
    context.tokens = 31;
    context.contextWindow = 100;
    var totals: Totals = .{};
    const empty = try usageLine(&buf, context, totals);
    try t.expectEqualStrings("active=0  ctx=~31/100  session tokens=?  cost=?\n", empty);
    totals.add(.{ .input = 12, .output = 3, .cost = .{ .total = 0, .totalFromProvider = true } });
    totals.finish();
    context.awaitingFreshUsage = true;
    try t.expectEqualStrings("active=0  ctx=pending/100  session tokens=15  cost=0 (reported)\n", try usageLine(&buf, context, totals));
    totals.add(null);
    totals.finish();
    try t.expectEqualStrings("active=0  ctx=pending/100  session tokens=15+?  cost=?\n", try usageLine(&buf, context, totals));
}
