//! Explicit presentation-only preferences for the owner-selected profile.
//! This layer cannot persist tools, provider/auth, trust, or network options.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const max_bytes = 1024 * 1024;

pub const Field = enum {
    quiet_startup,
    terminal_mode,
    hardware_cursor,
    scrollbar,
    wheel,
    clear_tail,
    color,
    progress,
    exit_output,
    completion_rows,
    editor_padding,
    double_escape,
    collapse_changelog,
};

pub const Choice = struct {
    label: []const u8,
    value: ?Value,
};

const Spec = struct {
    label: []const u8,
    key: []const u8,
    terminal: bool = false,
    choices: []const Choice,
};

const on_off = [_]Choice{
    .{ .label = "Off", .value = .{ .bool = false } },
    .{ .label = "On", .value = .{ .bool = true } },
    .{ .label = "Use defaults", .value = null },
};

fn text(label: []const u8, value: []const u8) Choice {
    return .{ .label = label, .value = .{ .string = value } };
}

fn number(comptime label: []const u8, value: i64) Choice {
    return .{ .label = label, .value = .{ .integer = value } };
}

const inherit: Choice = .{ .label = "Use defaults", .value = null };

pub fn spec(field: Field) Spec {
    return switch (field) {
        .quiet_startup => .{ .label = "Startup detail", .key = "quietStartup", .choices = &.{ .{ .label = "Full", .value = .{ .bool = false } }, text("Header only", "header"), .{ .label = "Quiet", .value = .{ .bool = true } }, inherit } },
        .terminal_mode => .{ .label = "Startup terminal mode", .key = "tuiMode", .choices = &.{ text("Regular", "regular"), text("Fullscreen", "fullscreen"), inherit } },
        .hardware_cursor => .{ .label = "Terminal cursor", .key = "showHardwareCursor", .choices = &.{ .{ .label = "Software caret", .value = .{ .bool = false } }, .{ .label = "Hardware cursor", .value = .{ .bool = true } }, inherit } },
        .scrollbar => .{ .label = "Transcript scrollbar", .key = "fullscreenScrollbar", .choices = &.{ text("Automatic", "auto"), text("Always", "always"), text("Hidden", "hidden"), inherit } },
        .wheel => .{ .label = "Transcript mouse wheel", .key = "fullscreenWheelScrollLines", .choices = &.{ inherit, text("Automatic", "auto"), number("One row", 1), number("Three rows", 3), number("Six rows", 6) } },
        .clear_tail => .{ .label = "Clear shrinking fullscreen drafts", .key = "clearOnShrink", .terminal = true, .choices = &on_off },
        .color => .{ .label = "Terminal true color", .key = "trueColor", .terminal = true, .choices = &.{ inherit, .{ .label = "Enable", .value = .{ .bool = true } }, .{ .label = "Disable", .value = .{ .bool = false } } } },
        .progress => .{ .label = "Terminal progress indication", .key = "showTerminalProgress", .terminal = true, .choices = &on_off },
        .exit_output => .{ .label = "Fullscreen exit output", .key = "fullscreenExitOutput", .choices = &.{ inherit, text("Resume hint", "resume-hint"), text("Print active transcript to normal scrollback", "transcript") } },
        .completion_rows => .{ .label = "Completion list rows", .key = "autocompleteMaxVisible", .choices = &.{ inherit, number("Four", 4), number("Six", 6), number("Eight", 8) } },
        .editor_padding => .{ .label = "Editor horizontal padding", .key = "editorPaddingX", .choices = &.{ inherit, number("None", 0), number("One column", 1), number("Two columns", 2), number("Three columns", 3) } },
        .double_escape => .{ .label = "Empty draft, double Escape", .key = "doubleEscapeAction", .choices = &.{ inherit, text("None", "none"), text("Session tree", "tree"), text("Fork picker", "fork") } },
        .collapse_changelog => .{ .label = "Condensed changelog", .key = "collapseChangelog", .choices = &on_off },
    };
}

pub const Snapshot = struct {
    path: []const u8,
    original: ?[]const u8,

    pub fn open(a: Allocator, io: Io, profile_dir: []const u8) !Snapshot {
        const path = try std.fs.path.join(a, &.{ profile_dir, "settings.json" });
        return .{ .path = path, .original = try read(a, io, path) };
    }

    /// The caller supplies an explicit confirmed choice. Do not overwrite a
    /// profile if it changed since the menu opened, or if it has an invalid shape.
    pub fn save(self: Snapshot, a: Allocator, io: Io, field: Field, selection: usize) !bool {
        const details = spec(field);
        if (selection >= details.choices.len) return error.InvalidProfileDisplayChoice;
        const value = details.choices[selection].value;
        var document = try parse(a, self.original orelse "{}");
        var object = &document.object;
        if (details.terminal) {
            if (object.getPtr("terminal")) |node| {
                if (node.* != .object) return error.InvalidProfileDisplaySection;
                object = &node.object;
            } else {
                if (value == null) return false;
                const entry = try object.getOrPut(a, "terminal");
                entry.value_ptr.* = .{ .object = .empty };
                object = &entry.value_ptr.object;
            }
        }
        if (value) |replacement| {
            if (object.get(details.key)) |prior| {
                if (equal(prior, replacement)) return false;
            }
            try object.put(a, details.key, replacement);
        } else if (!object.orderedRemove(details.key)) return false;

        const encoded = try std.json.Stringify.valueAlloc(a, document, .{ .whitespace = .indent_2 });
        const bom = "\xef\xbb\xbf";
        const preserve_bom = self.original != null and std.mem.startsWith(u8, self.original.?, bom);
        const offset: usize = if (preserve_bom) bom.len else 0;
        if (encoded.len + offset >= max_bytes) return error.ProfileDisplayFileTooLarge;
        var out = try Io.Dir.cwd().createFileAtomic(io, self.path, .{
            .make_path = true,
            .replace = self.original != null,
            .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
        });
        defer out.deinit(io);
        if (preserve_bom) try out.file.writePositionalAll(io, bom, 0);
        try out.file.writePositionalAll(io, encoded, offset);
        try out.file.writePositionalAll(io, "\n", offset + encoded.len);
        try out.file.sync(io);
        if (self.original) |original| {
            const current = try read(a, io, self.path) orelse return error.ProfileDisplayFileChanged;
            if (!std.mem.eql(u8, original, current)) return error.ProfileDisplayFileChanged;
            try out.replace(io);
        } else try out.link(io);
        return true;
    }
};

fn equal(a: Value, b: Value) bool {
    return switch (a) {
        .bool => b == .bool and a.bool == b.bool,
        .integer => b == .integer and a.integer == b.integer,
        .number_string => b == .integer and (std.fmt.parseInt(i64, a.number_string, 10) catch return false) == b.integer,
        .string => b == .string and std.mem.eql(u8, a.string, b.string),
        else => false,
    };
}

fn parse(a: Allocator, bytes: []const u8) !Value {
    const bom = "\xef\xbb\xbf";
    const json = if (std.mem.startsWith(u8, bytes, bom)) bytes[bom.len..] else bytes;
    const value = try std.json.parseFromSliceLeaky(Value, a, json, .{ .parse_numbers = false });
    if (value != .object) return error.InvalidProfileDisplayFile;
    return value;
}

fn read(a: Allocator, io: Io, path: []const u8) !?[]const u8 {
    const dir = Io.Dir.cwd();
    const named = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (named.kind != .file or named.size > max_bytes) return error.InvalidProfileDisplayFile;
    const handle = try dir.openFile(io, path, .{ .mode = .read_only, .allow_directory = false, .follow_symlinks = false });
    const target = @import("builtin");
    const version = target.zig_version;
    const file = if (comptime target.os.tag == .windows and version.major == 0 and version.minor == 16 and version.patch == 0) mode: {
        var adjusted = handle;
        adjusted.flags.nonblocking = true;
        break :mode adjusted;
    } else handle;
    defer file.close(io);
    const opened = try file.stat(io);
    if (opened.kind != .file or opened.inode != named.inode or opened.size != named.size) return error.InvalidProfileDisplayFile;
    var bytes: [4096]u8 = undefined;
    var reader: Io.File.Reader = .init(file, io, &bytes);
    const data = try reader.interface.allocRemaining(a, .limited(max_bytes));
    const after = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (after.kind != .file or after.inode != opened.inode or after.size != opened.size or data.len != after.size)
        return error.ProfileDisplayFileChanged;
    return data;
}

test "presentation saving changes one leaf, retains unknown metadata and refuses a stale snapshot" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const io = t.io;
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"unknown\":{\"keep\":9007199254740993},\"terminal\":{\"trueColor\":\"auto\"}}" });
    const first = try Snapshot.open(a, io, root);
    try t.expect(try first.save(a, io, .progress, 1));
    const green = try Snapshot.open(a, io, root);
    const value = try parse(a, green.original.?);
    try t.expectEqualStrings("9007199254740993", value.object.get("unknown").?.object.get("keep").?.number_string);
    const terminal = value.object.get("terminal").?.object;
    try t.expectEqualStrings("auto", terminal.get("trueColor").?.string);
    try t.expect(terminal.get("showTerminalProgress").?.bool);
    try t.expect(!(try green.save(a, io, .progress, 1)));
    try t.expectError(error.ProfileDisplayFileChanged, first.save(a, io, .collapse_changelog, 1));
    try t.expect(try green.save(a, io, .progress, 2));
    const removed = try parse(a, (try Snapshot.open(a, io, root)).original.?);
    try t.expect(removed.object.get("terminal").?.object.get("showTerminalProgress") == null);
}

test "presentation saving creates only the explicit profile and rejects malformed or foreign-shaped data" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const io = t.io;
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const empty = try Snapshot.open(a, io, root);
    try t.expect(empty.original == null);
    try t.expect(!(try empty.save(a, io, .progress, 2)));
    try t.expect(try empty.save(a, io, .editor_padding, 2));
    const value = try parse(a, (try Snapshot.open(a, io, root)).original.?);
    try t.expectEqualStrings("1", value.object.get("editorPaddingX").?.number_string);
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"terminal\":true,\"safe\":4}" });
    const invalid = try Snapshot.open(a, io, root);
    try t.expectError(error.InvalidProfileDisplaySection, invalid.save(a, io, .progress, 1));
    try t.expectEqualStrings(invalid.original.?, (try Snapshot.open(a, io, root)).original.?);
}

test "confirmed display choices round trip through the actual startup settings reader" {
    const t = std.testing;
    const config = @import("settings.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const io = t.io;
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const bom = "\xef\xbb\xbf";
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = bom ++ "{}" });
    for ([_]struct { Field, usize }{
        .{ .quiet_startup, 2 },
        .{ .terminal_mode, 1 },
        .{ .hardware_cursor, 0 },
        .{ .scrollbar, 1 },
        .{ .wheel, 4 },
        .{ .clear_tail, 1 },
        .{ .color, 1 },
        .{ .progress, 1 },
        .{ .exit_output, 2 },
        .{ .completion_rows, 3 },
        .{ .editor_padding, 4 },
        .{ .double_escape, 2 },
        .{ .collapse_changelog, 1 },
    }) |pair| {
        try t.expect(try (try Snapshot.open(a, io, root)).save(a, io, pair[0], pair[1]));
    }
    const persisted = (try Snapshot.open(a, io, root)).original.?;
    try t.expect(std.mem.startsWith(u8, persisted, bom));
    var settings = try config.parse(a, persisted);
    defer settings.deinit(a);
    try t.expectEqual(config.QuietStartup.quiet, settings.quiet_startup);
    try t.expect(settings.tui_mode == .fullscreen);
    try t.expect(!settings.show_hardware_cursor);
    try t.expect(settings.transcript_scrollbar == .always);
    try t.expectEqual(@as(u8, 6), settings.transcript_wheel.?.lines);
    try t.expectEqual(@as(?bool, true), settings.terminal_clear_on_shrink);
    try t.expectEqual(@as(?bool, true), settings.true_color);
    try t.expect(settings.terminal_progress);
    try t.expectEqual(config.FullscreenExitOutput.transcript, settings.fullscreen_exit_output);
    try t.expectEqual(@as(usize, 8), settings.autocomplete_max_visible);
    try t.expectEqual(@as(usize, 3), settings.editor_padding_x);
    try t.expect(settings.double_escape == .tree);
    try t.expect(settings.collapse_changelog);
}
