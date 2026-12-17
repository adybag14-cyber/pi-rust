//! Session-local, data-only Pi theme registry. ANSI escapes are generated
//! here, never copied from a settings file or printed directly from JSON.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const colors = @import("colors.zig");
const ansi = @import("ansi.zig");
const depth = @import("color_depth.zig");
pub const trueColor = depth.enabled;

pub const Mode = enum { regular, fullscreen };
pub const Palette = struct {
    name: []const u8 = "dark",
    accent: []const u8 = ansi.cyan,
    muted: []const u8 = ansi.dim,
    success: []const u8 = ansi.green,
    @"error": []const u8 = ansi.red,
    toolTitle: []const u8 = ansi.cyan,
    toolOutput: []const u8 = "",
    mdHeading: []const u8 = ansi.blue,
    mdCode: []const u8 = ansi.magenta,
    mdCodeBlock: []const u8 = "",
    mdCodeBlockBorder: []const u8 = ansi.dim,
    mdLink: []const u8 = ansi.cyan,
    mdLinkUrl: []const u8 = ansi.dim,
    syntaxComment: []const u8 = ansi.dim,
    syntaxKeyword: []const u8 = ansi.cyan,
    syntaxFunction: []const u8 = ansi.yellow,
    syntaxString: []const u8 = ansi.green,
    syntaxNumber: []const u8 = ansi.magenta,
    syntaxType: []const u8 = ansi.blue,
    mdQuote: []const u8 = ansi.dim,
    mdListBullet: []const u8 = ansi.cyan,
};

fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 80 or !std.unicode.utf8ValidateSlice(s)) return false;
    for (s) |b| if (b < 32 or b == 127 or b == '/' or b == '\\') return false;
    return true;
}

fn code(a: Allocator, value: Value, vars: ?Value, rgb_enabled: bool) ![]const u8 {
    var current = value;
    for (0..24) |_| {
        switch (current) {
            .integer => |n| {
                if (n < 0 or n > 255) return error.InvalidColor;
                return std.fmt.allocPrint(a, "\x1b[38;5;{d}m", .{n});
            },
            .string => |s| {
                if (s.len == 0) return "";
                if (vars) |v| {
                    if (v.object.get(s)) |next| {
                        current = next;
                        continue;
                    }
                }
                const rgb = try colors.parse(s);
                if (!rgb_enabled) return std.fmt.allocPrint(a, "\x1b[38;5;{d}m", .{depth.paletteIndex(rgb)});
                return std.fmt.allocPrint(a, "\x1b[38;2;{d};{d};{d}m", .{ rgb[0], rgb[1], rgb[2] });
            },
            else => return error.InvalidColor,
        }
    }
    return error.CyclicThemeColor;
}

fn parse(a: Allocator, json: []const u8) !Palette {
    return parseDepth(a, json, true);
}

fn parseDepth(a: Allocator, json: []const u8, rgb_enabled: bool) !Palette {
    const obj = try std.json.parseFromSliceLeaky(Value, a, json, .{});
    if (obj != .object) return error.InvalidTheme;
    const name = obj.object.get("name") orelse return error.MissingThemeName;
    if (name != .string or !validName(name.string)) return error.InvalidThemeName;
    const vars = obj.object.get("vars");
    if (vars != null and vars.? != .object) return error.InvalidThemeVariables;
    const palette = obj.object.get("colors") orelse return error.InvalidThemeColors;
    if (palette != .object or palette.object.count() == 0) return error.InvalidThemeColors;
    var out: Palette = .{ .name = name.string };
    inline for (std.meta.fields(Palette)) |f| {
        if (comptime !std.mem.eql(u8, f.name, "name")) {
            if (palette.object.get(f.name)) |v| @field(out, f.name) = try code(a, v, vars, rgb_enabled);
        }
    }
    if (!palette.object.contains("toolTitle")) out.toolTitle = out.accent;
    if (!palette.object.contains("mdCodeBlock")) out.mdCodeBlock = out.mdCode;
    if (!palette.object.contains("mdCodeBlockBorder")) out.mdCodeBlockBorder = out.mdCode;
    return out;
}

const max_files = 64;
const max_file_size = 64 * 1024;
pub const Registry = struct {
    arena: Allocator,
    items: std.ArrayList(Palette) = .empty,
    active: usize = 0,
    attempts: usize = 0,
    rgb_enabled: bool = true,

    pub fn get(self: Registry) Palette {
        return self.items.items[self.active];
    }

    fn index(self: Registry, name: []const u8) ?usize {
        for (self.items.items, 0..) |palette, i| if (std.mem.eql(u8, palette.name, name)) return i;
        return null;
    }

    pub fn select(self: *Registry, name: []const u8) !void {
        self.active = self.index(name) orelse return error.UnknownTheme;
    }

    fn reserveFile(self: *Registry) !void {
        if (self.attempts >= max_files) return error.TooManyThemes;
        self.attempts += 1;
    }

    fn loadFile(self: *Registry, io: Io, dir: Io.Dir, path: []const u8) !void {
        try self.reserveFile();
        const stat = try dir.statFile(io, path, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.ExpectedThemeFile;
        const json = try dir.readFileAlloc(io, path, self.arena, .limited(max_file_size));
        try self.applyFile(json);
    }

    fn applyFile(self: *Registry, json: []const u8) !void {
        const parsed = try parseDepth(self.arena, json, self.rgb_enabled);
        if (self.index(parsed.name)) |i| {
            self.items.items[i] = parsed;
        } else try self.items.append(self.arena, parsed);
    }

    fn loadDir(self: *Registry, io: Io, path: []const u8, explicit: bool) !void {
        var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        var it = dir.iterate();
        var files: std.ArrayList([]const u8) = .empty;
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.name, ".json")) continue;
            if (files.items.len >= max_files - self.attempts) return error.TooManyThemes;
            try files.append(self.arena, try self.arena.dupe(u8, entry.name));
        }
        std.mem.sortUnstable([]const u8, files.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        for (files.items) |file| self.loadFile(io, dir, file) catch |err| {
            if (explicit or err == error.OutOfMemory or err == error.Canceled) return err;
        };
    }

    fn discover(self: *Registry, io: Io, base: []const u8, project: bool) !void {
        const path = try std.fs.path.join(self.arena, if (project) &.{ base, ".pi", "themes" } else &.{ base, "themes" });
        self.loadDir(io, path, false) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied => {},
            else => return err,
        };
        const profile = if (project) try std.fs.path.join(self.arena, &.{ base, ".pi" }) else base;
        const configured = @import("../coding_agent/configured_files.zig");
        // Theme parser values may borrow the JSON; keep both inside this arena.
        for (try configured.load(self.arena, io, profile, .theme, max_files - self.attempts)) |file| {
            try self.reserveFile();
            try self.applyFile(file.bytes);
        }
    }

    /// All storage belongs to the interactive session's arena. No theme
    /// resources are consulted for providers, print mode or RPC commands.
    pub fn init(a: Allocator, io: Io, agent_dir: ?[]const u8, project_dir: ?[]const u8, paths: []const []const u8, disabled: bool) !Registry {
        return initDepth(a, io, agent_dir, project_dir, paths, disabled, true);
    }

    fn initDepth(a: Allocator, io: Io, agent_dir: ?[]const u8, project_dir: ?[]const u8, paths: []const []const u8, disabled: bool, rgb_enabled: bool) !Registry {
        var self = Registry{ .arena = a, .rgb_enabled = rgb_enabled };
        try self.items.append(a, .{});
        try self.items.append(a, .{ .name = "light", .accent = ansi.blue, .muted = "\x1b[90m", .toolTitle = ansi.blue });
        if (disabled) return self;
        if (agent_dir) |dir| try self.discover(io, dir, false);
        if (project_dir) |dir| try self.discover(io, dir, true);
        for (paths) |path| {
            const stat = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
            if (stat.kind == .directory) try self.loadDir(io, path, true) else try self.loadFile(io, Io.Dir.cwd(), path);
        }
        return self;
    }
};

/// A reload owns a separate arena. Parse into a new snapshot before
/// replacing the current colors and release the old data in one operation.
pub const Snapshot = struct {
    gpa: Allocator,
    arena: *std.heap.ArenaAllocator,
    options: Options,
    registry: Registry,

    pub const Options = struct {
        agent_dir: ?[]const u8,
        project_dir: ?[]const u8,
        paths: []const []const u8,
        disabled: bool,
        rgb_enabled: bool = true,
    };

    pub fn init(gpa: Allocator, io: Io, opts: Options) !Snapshot {
        const storage = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(storage);
        storage.* = std.heap.ArenaAllocator.init(gpa);
        errdefer storage.deinit();
        const entries = try Registry.initDepth(storage.allocator(), io, opts.agent_dir, opts.project_dir, opts.paths, opts.disabled, opts.rgb_enabled);
        return .{ .gpa = gpa, .arena = storage, .options = opts, .registry = entries };
    }

    pub fn reload(self: *const Snapshot, io: Io) !Snapshot {
        var fresh = try init(self.gpa, io, self.options);
        fresh.registry.select(self.registry.get().name) catch {};
        return fresh;
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.gpa.destroy(self.arena);
        self.* = undefined;
    }
};

test "theme registry resolves RGB, palette indices and OKHSL aliases without raw controls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(),
        \\{"name":"demo","vars":{"violet":"#123","accent":"violet","danger":"okhsl(29.23 100% 56.8%)"},
        \\ "colors":{"accent":"accent","success":89,"error":"danger","muted":""}}
    );
    try std.testing.expectEqualStrings("\x1b[38;2;17;34;51m", p.accent);
    try std.testing.expectEqualStrings(p.accent, p.toolTitle);
    try std.testing.expectEqualStrings("\x1b[38;5;89m", p.success);
    try std.testing.expectEqualStrings("\x1b[38;2;255;0;0m", p.@"error");
    try std.testing.expectEqualStrings("", p.muted);
}

test "theme fallback quantizes RGB only, keeping explicit indices and aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const palette = try parseDepth(arena.allocator(),
        \\{"name":"data","vars":{"night":"#123456"},"colors":{"accent":"night","mdCode":9,"muted":"","success":"#121212","error":"okhsl(29.23 100% 56.8%)"}}
    , false);
    try std.testing.expectEqualStrings("\x1b[38;5;23m", palette.accent);
    try std.testing.expectEqualStrings(palette.accent, palette.toolTitle);
    try std.testing.expectEqualStrings("\x1b[38;5;9m", palette.mdCodeBlock);
    try std.testing.expectEqualStrings("\x1b[38;5;233m", palette.success);
    try std.testing.expectEqualStrings("\x1b[38;5;196m", palette.@"error");
    try std.testing.expectEqualStrings("", palette.muted);
}

test "theme values cannot supply ANSI, escape the palette range or loop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidColor, parse(arena.allocator(),
        \\{"name":"a","colors":{"toolTitle":"\u001b[2J"}}
    ));
    try std.testing.expectError(error.InvalidColor, parse(arena.allocator(),
        \\{"name":"a","colors":{"toolOutput":256}}
    ));
    try std.testing.expectError(error.CyclicThemeColor, parse(arena.allocator(),
        \\{"name":"a","vars":{"a":"b","b":"a"},"colors":{"accent":"a"}}
    ));
}
