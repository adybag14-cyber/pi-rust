//! A small, fixed action vocabulary, never arbitrary commands, expansions or
//! executable keymaps. Only consulted by the enhanced fullscreen editor.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Key = enum {
    @"ctrl+p",
    @"ctrl+r",
    @"ctrl+l",
    @"ctrl+o",
    @"ctrl+n",
    @"ctrl+t",
    @"ctrl+x",
    @"alt+p",
    @"shift+tab",
    @"ctrl+shift+p",
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,

    pub fn control(b: u8) ?Key {
        return switch (b) {
            0x10 => .@"ctrl+p",
            0x12 => .@"ctrl+r",
            0x0c => .@"ctrl+l",
            0x0f => .@"ctrl+o",
            0x0e => .@"ctrl+n",
            0x14 => .@"ctrl+t",
            0x18 => .@"ctrl+x",
            else => null,
        };
    }

    pub fn sequence(code: []const u8) ?Key {
        for ([_]struct { []const u8, Key }{
            .{ "Z", .@"shift+tab" }, .{ "112;6u", .@"ctrl+shift+p" }, .{ "80;6u", .@"ctrl+shift+p" },
            .{ "P", .f1 },           .{ "Q", .f2 },                   .{ "R", .f3 },
            .{ "S", .f4 },           .{ "11~", .f1 },                 .{ "12~", .f2 },
            .{ "13~", .f3 },         .{ "14~", .f4 },                 .{ "15~", .f5 },
            .{ "17~", .f6 },         .{ "18~", .f7 },                 .{ "19~", .f8 },
            .{ "20~", .f9 },         .{ "21~", .f10 },                .{ "23~", .f11 },
            .{ "24~", .f12 },
        }) |pair| {
            if (std.mem.eql(u8, code, pair[0])) return pair[1];
        }
        return null;
    }

    fn parse(name: []const u8) !Key {
        if (std.mem.eql(u8, name, "shift+ctrl+p")) return .@"ctrl+shift+p";
        return std.meta.stringToEnum(Key, name) orelse error.UnknownEditorKey;
    }
};

const Action = enum {
    @"app.model.cycleForward",
    @"app.model.cycleBackward",
    @"app.model.select",
    @"app.thinking.cycle",
    @"app.tools.expand",
    @"app.session.tree",
    @"app.session.new",
    @"app.session.resume",
    @"app.session.fork",
    @"pi.settings",
    @"pi.sessionInfo",
    @"pi.reload",
    @"pi.help",

    fn command(self: Action) []const u8 {
        return switch (self) {
            .@"app.model.cycleForward" => "/cycle-model",
            .@"app.model.cycleBackward" => "/cycle-model previous",
            .@"app.model.select" => "/model",
            .@"app.thinking.cycle" => "/thinking next",
            .@"app.tools.expand" => "/tool-output",
            .@"app.session.tree" => "/tree",
            .@"app.session.new" => "/new",
            .@"app.session.resume" => "/resume",
            .@"app.session.fork" => "/fork",
            .@"pi.settings" => "/settings",
            .@"pi.sessionInfo" => "/session",
            .@"pi.reload" => "/reload",
            .@"pi.help" => "/help",
        };
    }
};

const keys = std.meta.tags(Key);
const Map = [keys.len]?Action;
const defaults: Map = blk: {
    var values = [_]?Action{null} ** keys.len;
    values[@intFromEnum(Key.@"ctrl+p")] = .@"app.model.cycleForward";
    values[@intFromEnum(Key.@"alt+p")] = .@"app.model.cycleBackward";
    values[@intFromEnum(Key.@"ctrl+shift+p")] = .@"app.model.cycleBackward";
    values[@intFromEnum(Key.@"ctrl+l")] = .@"app.model.select";
    values[@intFromEnum(Key.@"shift+tab")] = .@"app.thinking.cycle";
    values[@intFromEnum(Key.@"ctrl+o")] = .@"app.tools.expand";
    values[@intFromEnum(Key.@"ctrl+r")] = .@"pi.reload";
    values[@intFromEnum(Key.f1)] = .@"pi.help";
    break :blk values;
};

pub const Bindings = struct {
    bindings: Map = defaults,

    pub fn lookup(self: *const Bindings, key: Key) ?[]const u8 {
        const action = self.bindings[@intFromEnum(key)] orelse return null;
        return action.command();
    }

    pub fn describe(self: *const Bindings, a: Allocator) ![]u8 {
        var result: Io.Writer.Allocating = .init(a);
        defer result.deinit();
        try result.writer.writeAll("  Empty input:");
        for (keys) |key| {
            const command = self.lookup(key) orelse continue;
            try result.writer.print("\n    {s} -> {s}", .{ @tagName(key), command });
        }
        return result.toOwnedSlice();
    }

    pub fn load(gpa: Allocator, io: Io, path: ?[]const u8) !Bindings {
        const file = path orelse return .{};
        var store = std.heap.ArenaAllocator.init(gpa);
        defer store.deinit();
        const a = store.allocator();
        const dir = Io.Dir.cwd();
        if ((try dir.statFile(io, file, .{ .follow_symlinks = false })).kind != .file) return error.InvalidKeybindings;
        return parse(a, try dir.readFileAlloc(io, file, a, .limited(32 * 1024)));
    }

    /// Explicit file paths are strict. The one implicit source is the
    /// selected agent profile, not an arbitrary current/project directory.
    pub fn loadForProfile(gpa: Allocator, io: Io, explicit: ?[]const u8, agent_dir: ?[]const u8) !Bindings {
        if (explicit) |path| return load(gpa, io, path);
        const dir = agent_dir orelse return .{};
        const path = try std.fs.path.join(gpa, &.{ dir, "keybindings.json" });
        defer gpa.free(path);
        return load(gpa, io, path) catch |err| switch (err) {
            error.FileNotFound => .{},
            else => return err,
        };
    }

    fn parse(a: Allocator, raw: []const u8) !Bindings {
        const bom = "\xef\xbb\xbf";
        const bytes = if (std.mem.startsWith(u8, raw, bom)) raw[bom.len..] else raw;
        try @import("../ai/wire.zig").checkJson(a, bytes);
        const root = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
        if (root != .object) return error.InvalidKeybindings;
        var selections = [_]?Action{null} ** keys.len;
        var result: Bindings = .{};
        var it = root.object.iterator();
        while (it.next()) |field| {
            const action = std.meta.stringToEnum(Action, field.key_ptr.*) orelse return error.UnknownEditorAction;
            // Custom assignments override defaults independently of JSON
            // field order. An empty array unbinds the action.
            for (&result.bindings) |*entry| {
                if (entry.* == action) entry.* = null;
            }
            const value = field.value_ptr;
            const list: []const std.json.Value = switch (value.*) {
                .string => value[0..1],
                .array => |items| items.items,
                else => return error.InvalidKeybindings,
            };
            if (list.len > keys.len) return error.InvalidKeybindings;
            for (list) |item| {
                if (item != .string) return error.InvalidKeybindings;
                const index = @intFromEnum(try Key.parse(item.string));
                if (selections[index] != null) return error.DuplicateEditorKey;
                selections[index] = action;
            }
        }
        for (selections, &result.bindings) |override, *dest| if (override) |action| {
            dest.* = action;
        };
        return result;
    }
};

test "keymap editing changes only named non-executable actions and cannot mask cancel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const corrected = try Bindings.parse(a,
        \\{"app.model.cycleForward":["f5","ctrl+l"],"app.model.select":"ctrl+p","pi.reload":[]}
    );
    try std.testing.expectEqualStrings("/model", corrected.lookup(.@"ctrl+p").?);
    try std.testing.expectEqualStrings("/cycle-model", corrected.lookup(.@"ctrl+l").?);
    try std.testing.expectEqualStrings("/cycle-model", corrected.lookup(.f5).?);
    try std.testing.expect(corrected.lookup(.@"ctrl+r") == null);
    try std.testing.expectError(error.UnknownEditorAction, Bindings.parse(a,
        \\{"/execute":"f4"}
    ));
    try std.testing.expectError(error.UnknownEditorKey, Bindings.parse(a,
        \\{"app.session.tree":"ctrl+c"}
    ));
    try std.testing.expectError(error.DuplicateEditorKey, Bindings.parse(a,
        \\{"pi.reload":"f2","app.model.select":["f2"]}
    ));
}

test "session actions require explicit bindings and resolve only to builtins" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const custom = try Bindings.parse(arena.allocator(),
        \\{"app.session.new":"f2","app.session.resume":"f3","app.session.fork":"f4","pi.sessionInfo":"f6","pi.settings":"f7"}
    );
    const original: Bindings = .{};
    try t.expect(original.lookup(.f2) == null);
    try t.expectEqualStrings("/new", custom.lookup(.f2).?);
    try t.expectEqualStrings("/resume", custom.lookup(.f3).?);
    try t.expectEqualStrings("/fork", custom.lookup(.f4).?);
    try t.expectEqualStrings("/session", custom.lookup(.f6).?);
    try t.expectEqualStrings("/settings", custom.lookup(.f7).?);
}
