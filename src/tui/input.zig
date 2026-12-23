//! Canonical line input and bounded multiline paste. A paste is a single
//! literal message: no line in it can execute a local slash command.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const render = @import("render.zig");
const editor = @import("editor.zig");
const Keyboard = @import("terminal.zig").Keyboard;
pub const Foreground = @import("terminal.zig").Foreground;
pub const consoleReader = @import("terminal.zig").consoleReader;
pub const escapeTimeout = @import("terminal.zig").escapeTimeout;

pub const enable_paste = "\x1b[?2004h";
pub const disable_paste = "\x1b[?2004l";
pub const start = "\x1b[200~";
pub const end = "\x1b[201~";
const limit = 8 * 1024 * 1024;

pub const Intent = enum { submit, hold_follow_up, restore_follow_up, stage_clipboard_image };

pub const Message = struct {
    text: []u8,
    literal: bool,
    intent: Intent = .submit,
    // Only ordinary line input can set this. Paste and the key editor
    // retain their own submission rules.
    unconfirmed_plain_submission: bool = false,
};

const PhysicalLine = struct {
    text: []u8,
    unconfirmed_plain_submission: bool = false,
};

pub fn line(reader: *Io.Reader, a: Allocator) ![]u8 {
    var budget: usize = limit;
    return (try readLine(reader, a, &budget)).text;
}

fn readLine(reader: *Io.Reader, a: Allocator, budget: *usize) !PhysicalLine {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    var terminated = false;
    var trailing_cr = false;
    var discarded_cr = false;
    while (true) {
        const b = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => if (buf.items.len == 0) return error.EndOfStream else break,
            else => return err,
        };
        if (b == '\n') {
            terminated = true;
            break;
        }
        if (budget.* == 0) return error.LineTooLong;
        budget.* -= 1;
        // Only one CR immediately adjacent to a real LF is framing.
        // Keep the existing bytes and byte budget for all other callers.
        discarded_cr = discarded_cr or trailing_cr;
        trailing_cr = b == '\r';
        if (!trailing_cr) try buf.append(a, b);
    }
    return .{ .text = try buf.toOwnedSlice(a), .unconfirmed_plain_submission = !terminated or discarded_cr };
}

pub fn read(reader: *Io.Reader, a: Allocator, io: ?Io) !Message {
    return readBounded(reader, a, io, limit, null);
}

/// The editor owns input only during foreground reads. A separate monitor
/// handles cancellation while waiting for a model. Keep line input without VT.
pub fn readInteractive(reader: *Io.Reader, a: Allocator, io: Io, enabled: bool, history: *editor.History, commands: []const []const u8, bindings: @import("keys.zig").Bindings) !Message {
    return readWithDraft(reader, a, io, enabled, history, commands, bindings, null);
}

pub fn readWithDraft(reader: *Io.Reader, a: Allocator, io: Io, enabled: bool, history: *editor.History, commands: []const []const u8, bindings: @import("keys.zig").Bindings, initial_literal: ?[]const u8) !Message {
    return readWithDraftPreferences(reader, a, io, enabled, history, commands, bindings, initial_literal, .{});
}

pub const DraftPreferences = struct {
    autocomplete_max_visible: usize = 4,
    editor_padding_x: usize = 0,
    double_escape: editor.DoubleEscapeAction = .none,
    software_caret: bool = false,
    clear_on_shrink: bool = false,
    escape_timeout_ms: ?u16 = null,
    draft_clipboard: bool = false,
    draft_copy_on_select: bool = false,
    fullscreen_ownership: ?FullscreenOwnership = null,
    external_editor: ?ExternalEditor = null,
    // Optional foreground-only acknowledgement, never set by line fallback.
    seeded_literal_entered: ?*bool = null,
};

pub const ExternalEditor = struct {
    profile: []const u8,
    program: []const u8,
    environment: *const std.process.Environ.Map,
};

/// Supplied only by the actual fullscreen REPL. These bits keep its outer
/// cleanup from writing to a terminal Pi no longer owns after a resume.
pub const FullscreenOwnership = struct {
    screen: *bool,
    paste: *bool,
    idle_resize: bool = false,
};

pub const ComposerJob = struct {
    ownership: FullscreenOwnership,
    keyboard: *Keyboard,
    raw: *bool,
    hidden: *bool,

    pub fn ownsIdleResize(self: ComposerJob) bool {
        return self.ownership.idle_resize and self.raw.* and
            self.ownership.screen.* and self.ownership.paste.*;
    }

    pub fn pause(self: ComposerJob, io: Io, software_caret: bool) !void {
        const terminal = @import("terminal.zig");
        if (!terminal.canSuspendComposer()) {
            try render.writeAll(io, "\r\n");
            try render.printLine(io, if (@import("builtin").os.tag == .windows)
                "Suspend is unavailable on Windows; draft kept."
            else
                "Suspend needs a separate foreground job; draft kept.");
            return;
        }
        try self.leave(io);
        const resumed = terminal.suspendComposer();
        // A shell's background continuation does not grant terminal I/O.
        if (!terminal.canSuspendComposer()) return error.TerminalForegroundLost;
        try self.enter(io, software_caret);
        try render.printLine(io, if (resumed)
            "Composer resumed. /session search shows the active transcript."
        else
            "Suspend was not available; draft kept.");
    }

    pub fn external(self: ComposerJob, a: Allocator, io: Io, choice: ExternalEditor, draft: []const u8, software_caret: bool) !?[]u8 {
        try self.leave(io);
        const edited = @import("draft_exchange.zig").run(a, io, choice.profile, choice.program, draft, choice.environment) catch null;
        errdefer if (edited) |accepted| a.free(accepted);
        try self.enter(io, software_caret);
        try render.printLine(io, if (edited != null)
            "Returned from external editor. Review this literal draft before sending."
        else
            "No valid edit returned; draft kept.");
        return edited;
    }

    fn leave(self: ComposerJob, io: Io) !void {
        if (!self.ownership.screen.* or !self.ownership.paste.* or !self.raw.*)
            return error.TerminalForegroundLost;
        try self.keyboard.restore();
        self.raw.* = false;
        try render.writeAll(io, "\x1b[?25h");
        self.hidden.* = false;
        try render.writeAll(io, disable_paste);
        self.ownership.paste.* = false;
        try render.writeAll(io, "\x1b[?1049l");
        self.ownership.screen.* = false;
    }

    fn enter(self: ComposerJob, io: Io, software_caret: bool) !void {
        self.keyboard.* = Keyboard.enter(io) orelse return error.TerminalRestoreFailed;
        self.raw.* = true;
        try render.writeAll(io, "\x1b[?1049h\x1b[H");
        self.ownership.screen.* = true;
        try render.writeAll(io, enable_paste);
        self.ownership.paste.* = true;
        if (software_caret) {
            try render.writeAll(io, "\x1b[?25l");
            self.hidden.* = true;
        }
    }
};

pub fn readWithDraftPreferences(reader: *Io.Reader, a: Allocator, io: Io, enabled: bool, history: *editor.History, commands: []const []const u8, bindings: @import("keys.zig").Bindings, initial_literal: ?[]const u8, prefs: DraftPreferences) !Message {
    return switch (try readWithOwnedChooser(reader, a, io, enabled, history, commands, bindings, initial_literal, prefs, null)) {
        .message => |message| message,
        .chooser => unreachable,
    };
}

pub const ForegroundRead = union(enum) {
    message: Message,
    chooser: editor.OwnedChooserAction,
};

pub fn readWithOwnedChooser(reader: *Io.Reader, a: Allocator, io: Io, enabled: bool, history: *editor.History, commands: []const []const u8, bindings: @import("keys.zig").Bindings, initial_literal: ?[]const u8, prefs: DraftPreferences, chooser: ?*editor.OwnedChooser) !ForegroundRead {
    if (prefs.seeded_literal_entered) |entered| entered.* = false;
    const owned = if (enabled and initial_literal == null and prefs.fullscreen_ownership != null) chooser else null;
    if (chooser) |previous| if (previous.willRestore() and owned == null) return error.TerminalForegroundLost;
    var keyboard = (if (enabled) Keyboard.enter(io) else null) orelse {
        if (owned) |previous| if (previous.willRestore()) return error.TerminalForegroundLost;
        if (initial_literal != null) try render.printLine(io, "Cannot edit here; no draft was sent.");
        try render.prompt(io);
        return .{ .message = try read(reader, a, io) };
    };
    var restore = true;
    defer if (restore) keyboard.restore() catch {};
    var cursor_hidden = prefs.software_caret;
    defer if (cursor_hidden) render.writeAll(io, "\x1b[?25h") catch {};
    if (cursor_hidden) try render.writeAll(io, "\x1b[?25l");
    const padding = editor.horizontalPadding(keyboard.columns, prefs.editor_padding_x);
    try render.writeAll(io, "   "[0..padding]);
    try render.prompt(io);
    var intent: Intent = .submit;
    const job: ?ComposerJob = if (prefs.fullscreen_ownership) |ownership|
        .{ .ownership = ownership, .keyboard = &keyboard, .raw = &restore, .hidden = &cursor_hidden }
    else
        null;
    const from_reader = readBoundedWithOwnedChooser(reader, a, io, limit, .{
        .history = history,
        .bindings = bindings,
        .commands = commands,
        .columns = keyboard.columns,
        .rows = keyboard.rows,
        .live_viewport = true,
        .initial_literal = initial_literal,
        .autocomplete_max_visible = prefs.autocomplete_max_visible,
        .editor_padding_x = prefs.editor_padding_x,
        .double_escape = prefs.double_escape,
        .software_caret = prefs.software_caret,
        .clear_on_shrink = prefs.clear_on_shrink,
        .escape_timeout_ms = prefs.escape_timeout_ms,
        .draft_clipboard = prefs.draft_clipboard,
        .draft_copy_on_select = prefs.draft_copy_on_select,
        .composer_job = if (job) |*control| control else null,
        .external_editor = prefs.external_editor,
        .intent = &intent,
    }, owned);
    const received: ?Message = if (from_reader) |message| message else |err| parked: {
        const previous = owned orelse return err;
        if (err != error.OwnedChooserReady or !previous.inputPending()) return err;
        break :parked null;
    };
    errdefer if (received) |message| a.free(message.text);
    if (cursor_hidden) {
        try render.writeAll(io, "\x1b[?25h");
        cursor_hidden = false;
    }
    try keyboard.restore();
    restore = false;
    if (received) |message| {
        if (message.intent == .submit) try history.remember(a, message);
        if (prefs.seeded_literal_entered) |entered| entered.* = didEnterLiteralSeed(initial_literal, message);
        return .{ .message = message };
    }
    const action = owned.?.releaseInput() orelse return error.InvalidInput;
    return .{ .chooser = action };
}

// Called only after a successful raw editor read. A non-null seed is copied
// before reading, and only Enter returns its literal framing. Ctrl+C does not.
fn didEnterLiteralSeed(raw_editor_seed: ?[]const u8, message: Message) bool {
    return raw_editor_seed != null and message.literal and message.intent == .submit;
}

fn physical(reader: *Io.Reader, a: Allocator, io: ?Io, budget: *usize, opts: ?editor.Options, block: bool, chooser: ?*editor.OwnedChooser) !PhysicalLine {
    var config = opts orelse return readLine(reader, a, budget);
    var receipt: ?editor.SeededReviewFrame = null;
    config.seeded_review_frame = &receipt;
    const text = try editor.editWithOwnedChooser(reader, a, io, config, budget.*, block, chooser);
    errdefer a.free(text);
    const charge = if (receipt) |frame| owned: {
        const framing = start.len + end.len;
        if (block or config.initial_literal == null or text.ptr != frame.wire.ptr or text.len != frame.wire.len or
            text.len < framing or text.len - framing != frame.body_len or
            !std.mem.startsWith(u8, text, start) or !std.mem.endsWith(u8, text, end)) return error.InvalidInput;
        break :owned frame.body_len;
    } else text.len;
    if (charge > budget.*) return error.LineTooLong;
    budget.* -= charge;
    return .{ .text = text };
}

pub const containsLogin = @import("../agent/transcript.zig").containsLogin;

fn readBounded(reader: *Io.Reader, a: Allocator, io: ?Io, max: usize, opts: ?editor.Options) !Message {
    return readBoundedWithOwnedChooser(reader, a, io, max, opts, null);
}

fn readBoundedWithOwnedChooser(reader: *Io.Reader, a: Allocator, io: ?Io, max: usize, opts: ?editor.Options, chooser: ?*editor.OwnedChooser) !Message {
    var remaining = max;
    var block = false;
    var pasted = false;
    var open = false;
    var first = true;
    var unconfirmed_plain_submission = false;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    while (true) {
        const owned = if (first and !block and !open) chooser else null;
        const physical_line = physical(reader, a, io, &remaining, opts, block, owned) catch |err| switch (err) {
            error.EndOfStream => if (block or open) return error.UnterminatedPaste else return err,
            else => return err,
        };
        const raw = physical_line.text;
        var release_raw = true;
        defer if (release_raw) a.free(raw);
        unconfirmed_plain_submission = unconfirmed_plain_submission or physical_line.unconfirmed_plain_submission;
        if (opts) |configuration| if (configuration.intent) |received| {
            if (received.* != .submit) {
                if (block or open or !first or !editor.validDraft(raw)) return error.InvalidInput;
                if (received.* == .hold_follow_up) {
                    // The editor already returned this allocation to our allocator.
                    release_raw = false;
                    return .{ .text = raw, .literal = true, .intent = received.* };
                }
                return .{ .text = try a.dupe(u8, raw), .literal = true, .intent = received.* };
            }
        };
        if (!block and !open and std.mem.eql(u8, std.mem.trim(u8, raw, " \t"), "/paste")) {
            block = true;
            if (io) |channel| try render.printLine(channel, "Paste mode: enter /send on a line by itself or /cancel to discard.");
            continue;
        }
        if (block and !open) {
            if (std.mem.eql(u8, raw, "/send")) break;
            if (std.mem.eql(u8, raw, "/cancel")) {
                out.clearRetainingCapacity();
                break;
            }
        }
        if (!first) {
            if (remaining == 0) return error.LineTooLong;
            remaining -= 1;
            try out.append(a, '\n');
        }
        first = false;
        var rest: []const u8 = raw;
        while (std.mem.indexOfScalar(u8, rest, 0x1b)) |i| {
            try out.appendSlice(a, rest[0..i]);
            rest = rest[i..];
            if (std.mem.startsWith(u8, rest, start)) {
                if (open) return error.InvalidPaste;
                open = true;
                pasted = true;
                rest = rest[start.len..];
            } else if (std.mem.startsWith(u8, rest, end)) {
                if (!open) return error.InvalidPaste;
                open = false;
                rest = rest[end.len..];
            } else if (open or block) {
                return error.InvalidPaste;
            } else {
                // Ordinary terminal input: strip no controls here. In
                // particular, never turn an arrow key into a slash command.
                try out.append(a, rest[0]);
                rest = rest[1..];
            }
        }
        try out.appendSlice(a, rest);
        if (!open and !block) break;
    }

    const literal = block or pasted;
    if (!std.unicode.utf8ValidateSlice(out.items) or std.mem.indexOfScalar(u8, out.items, 0) != null) return error.InvalidInput;
    if (literal and containsLogin(out.items)) return error.CredentialsInPaste;
    return .{
        .text = try out.toOwnedSlice(a),
        .literal = literal,
        .unconfirmed_plain_submission = !literal and unconfirmed_plain_submission,
    };
}

test "manual blocks and bracketed paste preserve formatting and local command boundaries" {
    const a = std.testing.allocator;
    var r = Io.Reader.fixed("/paste\r\n  foo\n\n/quit\n/send\nbefore " ++ start ++ "/new\n/copy" ++ end ++ " after\nnormal");
    const one = try read(&r, a, null);
    defer a.free(one.text);
    try std.testing.expect(one.literal);
    try std.testing.expectEqualStrings("  foo\n\n/quit", one.text);
    const two = try read(&r, a, null);
    defer a.free(two.text);
    try std.testing.expect(two.literal);
    try std.testing.expectEqualStrings("before /new\n/copy after", two.text);
    const three = try read(&r, a, null);
    defer a.free(three.text);
    try std.testing.expect(!three.literal);
    try std.testing.expectEqualStrings("normal", three.text);
    try std.testing.expectError(error.EndOfStream, read(&r, a, null));
}

test "discard, fail closed on malformed framing, enforce one aggregate budget" {
    const a = std.testing.allocator;
    var cancel = Io.Reader.fixed("/paste\nfirst\n/cancel\n");
    const empty = try read(&cancel, a, null);
    defer a.free(empty.text);
    try std.testing.expectEqualStrings("", empty.text);
    var incomplete = Io.Reader.fixed(start ++ "never submit\nanother line");
    try std.testing.expectError(error.UnterminatedPaste, read(&incomplete, a, null));
    var nested = Io.Reader.fixed(start ++ start ++ "bad\n");
    try std.testing.expectError(error.InvalidPaste, read(&nested, a, null));
    var orphan = Io.Reader.fixed(end ++ "\n");
    try std.testing.expectError(error.InvalidPaste, read(&orphan, a, null));
    var many = Io.Reader.fixed("/paste\naaaa\nbbbb\n/send\n");
    try std.testing.expectError(error.LineTooLong, readBounded(&many, a, null, 14, null));
    var secret = Io.Reader.fixed("/paste\n /login demo fixture\n/send\n");
    try std.testing.expectError(error.CredentialsInPaste, read(&secret, a, null));
}

test "seeded review charges the exact body and keeps raw frame limits" {
    const t = std.testing;
    const a = t.allocator;
    const Delayed = struct {
        reader: Io.Reader,
        parts: []const []const u8,
        part: usize = 0,
        offset: usize = 0,
        wait_once: bool = false,
        pauses: usize = 0,

        fn init(storage: []u8, parts: []const []const u8) @This() {
            return .{
                .reader = .{ .vtable = &.{ .stream = stream }, .buffer = storage, .seek = 0, .end = 0 },
                .parts = parts,
            };
        }

        fn stream(r: *Io.Reader, out: *Io.Writer, available: Io.Limit) Io.Reader.StreamError!usize {
            const self: *@This() = @fieldParentPtr("reader", r);
            if (self.part == self.parts.len) return error.EndOfStream;
            if (self.wait_once) {
                self.wait_once = false;
                self.pauses += 1;
                return 0;
            }
            const fragment = self.parts[self.part];
            const count = try out.write(available.sliceConst(fragment[self.offset..]));
            self.offset += count;
            if (self.offset == fragment.len) {
                self.part += 1;
                self.offset = 0;
                self.wait_once = true;
            }
            return count;
        }
    };
    const body = "north star";
    const budget = body.len;
    var intent: Intent = .submit;
    const seeded: editor.Options = .{ .history = &.{}, .commands = &.{}, .initial_literal = "north", .intent = &intent };
    const fragments = &[_][]const u8{ "\x1b[2", "00~ st", "ar\x1b[20", "1~\rZ" };
    var good_storage: [16]u8 = undefined;
    var exact = Delayed.init(&good_storage, fragments);
    const submitted = try readBounded(&exact.reader, a, null, budget, seeded);
    defer a.free(submitted.text);
    try t.expectEqualStrings(body, submitted.text);
    try t.expect(didEnterLiteralSeed(seeded.initial_literal, submitted));
    try t.expectEqual(@as(u8, 'Z'), try exact.reader.takeByte());
    try t.expectEqual(@as(usize, fragments.len - 1), exact.pauses);

    var over = Io.Reader.fixed(start ++ " stars" ++ end ++ "\r");
    try t.expectError(error.LineTooLong, readBounded(&over, a, null, budget, seeded));

    var cancel_storage: [16]u8 = undefined;
    var canceled = Delayed.init(&cancel_storage, &.{ "\x1b[2", "00~ st", "ar\x1b[20", "1~\x03Y" });
    const discarded = try readBounded(&canceled.reader, a, null, budget, seeded);
    defer a.free(discarded.text);
    try t.expectEqualStrings("", discarded.text);
    try t.expect(!discarded.literal);
    try t.expect(!didEnterLiteralSeed(seeded.initial_literal, discarded));
    try t.expect(canceled.pauses != 0);
    try t.expectEqual(@as(u8, 'Y'), try canceled.reader.takeByte());

    var unseeded = seeded;
    unseeded.initial_literal = null;
    var plain_editor = Io.Reader.fixed(start ++ body ++ end ++ "\r");
    try t.expectError(error.LineTooLong, readBounded(&plain_editor, a, null, budget, unseeded));
    var plain_line = Io.Reader.fixed(start ++ body ++ end ++ "\n");
    try t.expectError(error.LineTooLong, readBounded(&plain_line, a, null, budget, null));
}

test "only a seeded raw Enter can acknowledge a follow-up review" {
    const t = std.testing;
    const a = t.allocator;
    const seed = "held draft";
    const opts = editor.Options{ .history = &.{}, .commands = &.{}, .initial_literal = seed };

    var cancel = Io.Reader.fixed("\x03");
    const discarded = try readBounded(&cancel, a, null, 1024, opts);
    defer a.free(discarded.text);
    try t.expectEqualStrings("", discarded.text);
    try t.expect(!discarded.literal);
    try t.expect(!didEnterLiteralSeed(seed, discarded));

    var enter = Io.Reader.fixed("!\r");
    const reviewed = try readBounded(&enter, a, null, 1024, opts);
    defer a.free(reviewed.text);
    try t.expectEqualStrings("held draft!", reviewed.text);
    try t.expect(didEnterLiteralSeed(seed, reviewed));

    var clear_enter = Io.Reader.fixed("\x15\r");
    const cleared = try readBounded(&clear_enter, a, null, 1024, opts);
    defer a.free(cleared.text);
    try t.expectEqualStrings("", cleared.text);
    try t.expect(didEnterLiteralSeed(seed, cleared));

    var fallback = Io.Reader.fixed("/paste\n/send\n");
    const plain = try readBounded(&fallback, a, null, 1024, null);
    defer a.free(plain.text);
    try t.expectEqualStrings(cleared.text, plain.text);
    try t.expectEqual(cleared.literal, plain.literal);
    try t.expectEqual(cleared.intent, plain.intent);
    try t.expectEqual(cleared.unconfirmed_plain_submission, plain.unconfirmed_plain_submission);
    try t.expect(!didEnterLiteralSeed(null, plain));
}

test "typed held follow-up transfers editor allocation without losing typeahead" {
    const t = std.testing;
    const a = t.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const bindings = try @import("keys.zig").Bindings.parse(arena.allocator(),
        \\{"app.message.followUp":"ctrl+q"}
    );
    var intent: Intent = .submit;
    const opts: editor.Options = .{ .history = &.{}, .commands = &.{}, .bindings = bindings, .intent = &intent };
    const wire = "hold\x11Z";
    const budget = 64;

    // Learn the real editor's allocation budget, then reject any extra copy.
    const editor_allocs = count: {
        var reader = Io.Reader.fixed(wire);
        var probe = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
        const draft = try editor.edit(&reader, probe.allocator(), null, opts, budget, false);
        defer probe.allocator().free(draft);
        try t.expectEqual(Intent.hold_follow_up, intent);
        try t.expectEqualStrings("hold", draft);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());
        try t.expect(probe.alloc_index != 0);
        break :count probe.alloc_index;
    };

    intent = .submit;
    var reader = Io.Reader.fixed(wire);
    var tight = std.testing.FailingAllocator.init(a, .{ .fail_index = editor_allocs, .resize_fail_index = 0 });
    {
        const held = try readBounded(&reader, tight.allocator(), null, budget, opts);
        defer tight.allocator().free(held.text);
        try t.expectEqual(Intent.hold_follow_up, held.intent);
        try t.expect(held.literal);
        try t.expectEqualStrings("hold", held.text);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());
        try t.expectEqual(editor_allocs, tight.alloc_index);
    }
    try t.expectEqual(tight.allocated_bytes, tight.freed_bytes);
}

test "key editor shares multiline framing and protects pasted local commands" {
    const a = std.testing.allocator;
    const history = editor.History{};
    const opts = editor.Options{ .history = &history, .commands = &.{} };
    var source = Io.Reader.fixed(start ++ "/new\r\n/quit" ++ end ++ "\r/paste\r/quit\r/send\rfirst\x1b\rsecond\r");
    for ([_][]const u8{ "/new\n/quit", "/quit", "first\nsecond" }) |item| {
        const result = try readBounded(&source, a, null, 1024, opts);
        defer a.free(result.text);
        try std.testing.expect(result.literal);
        try std.testing.expectEqualStrings(item, result.text);
    }
    var secret = Io.Reader.fixed(start ++ "example\n/login provider fake" ++ end ++ "\r");
    try std.testing.expectError(error.CredentialsInPaste, readBounded(&secret, a, null, 1024, opts));
    var unfinished = Io.Reader.fixed(start ++ "never forward\n");
    try std.testing.expectError(error.UnterminatedPaste, readBounded(&unfinished, a, null, 1024, opts));
    var short = Io.Reader.fixed("prompt is too long\r");
    try std.testing.expectError(error.LineTooLong, readBounded(&short, a, null, 9, opts));
}
