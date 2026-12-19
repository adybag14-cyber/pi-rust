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
pub const Appearance = enum { dark, light };
const Origin = enum { builtin, user, project, explicit };

/// Read only the bounded ANSI background hint. No terminal query, input
/// consumption, shell, OS theme lookup, or remote/multiplexer assumption.
pub fn terminalAppearance(hint: ?[]const u8) Appearance {
    const raw = hint orelse return .dark;
    const start = if (std.mem.lastIndexOfScalar(u8, raw, ';')) |last| last + 1 else 0;
    const bg = std.mem.trim(u8, raw[start..], " \t\r\n");
    if (bg.len == 0 or bg.len > 2) return .dark;
    for (bg) |digit| if (!std.ascii.isDigit(digit)) return .dark;
    const index = std.fmt.parseInt(u8, bg, 10) catch return .dark;
    return if (index == 7 or (index >= 9 and index <= 15)) .light else .dark;
}

pub const Palette = struct {
    name: []const u8 = "dark",
    origin: Origin = .builtin,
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
        if (comptime f.type == []const u8 and !std.mem.eql(u8, f.name, "name")) {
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
const light_palette: Palette = .{ .name = "light", .accent = ansi.blue, .muted = "\x1b[90m", .toolTitle = ansi.blue };

pub const Registry = struct {
    arena: Allocator,
    items: std.ArrayList(Palette) = .empty,
    active: usize = 0,
    attempts: usize = 0,
    rgb_enabled: bool = true,
    appearance: Appearance = .dark,

    pub fn get(self: Registry) Palette {
        return self.items.items[self.active];
    }

    fn index(self: Registry, name: []const u8) ?usize {
        for (self.items.items, 0..) |palette, i| if (std.mem.eql(u8, palette.name, name)) return i;
        return null;
    }

    const Pair = struct { light: []const u8, dark: []const u8 };

    fn themePair(name: []const u8) !?Pair {
        const slash = std.mem.indexOfScalar(u8, name, '/') orelse return null;
        const light = std.mem.trim(u8, name[0..slash], " \t\r\n");
        const dark = std.mem.trim(u8, name[slash + 1 ..], " \t\r\n");
        if (!validName(light) or !validName(dark)) return error.UnknownTheme;
        return .{ .light = light, .dark = dark };
    }

    pub fn select(self: *Registry, name: []const u8) !void {
        const effective = if (try themePair(name)) |pair|
            if (self.appearance == .light) pair.light else pair.dark
        else
            name;
        self.active = self.index(effective) orelse return error.UnknownTheme;
    }

    fn persistableName(self: Registry, name: []const u8) bool {
        const selected = self.items.items[self.index(name) orelse return false];
        return selected.origin == .builtin or selected.origin == .user;
    }

    /// Explicit CLI and project selections are local to the live session.
    /// A user-profile startup choice can only name bounded, inert palettes
    /// already loaded from this profile, or a built-in theme.
    pub fn canSaveProfileChoice(self: Registry, name: []const u8) bool {
        if (themePair(name) catch return false) |pair|
            return self.persistableName(pair.light) and self.persistableName(pair.dark);
        return self.persistableName(name);
    }

    pub fn profileChoices(self: Registry, a: Allocator, include_builtins: bool) ![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        errdefer found.deinit(a);
        for (self.items.items) |palette| {
            if (palette.origin == .user or (include_builtins and palette.origin == .builtin))
                try found.append(a, palette.name);
        }
        return try found.toOwnedSlice(a);
    }

    fn reserveFile(self: *Registry) !void {
        if (self.attempts >= max_files) return error.TooManyThemes;
        self.attempts += 1;
    }

    fn loadFile(self: *Registry, io: Io, dir: Io.Dir, path: []const u8, origin: Origin) !void {
        try self.reserveFile();
        const stat = try dir.statFile(io, path, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.ExpectedThemeFile;
        const json = try dir.readFileAlloc(io, path, self.arena, .limited(max_file_size));
        try self.applyFile(json, origin);
    }

    fn applyFile(self: *Registry, json: []const u8, origin: Origin) !void {
        var parsed = try parseDepth(self.arena, json, self.rgb_enabled);
        parsed.origin = origin;
        if (self.index(parsed.name)) |i| {
            self.items.items[i] = parsed;
        } else try self.items.append(self.arena, parsed);
    }

    fn loadDir(self: *Registry, io: Io, path: []const u8, origin: Origin) !void {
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
        for (files.items) |file| self.loadDirectoryChild(io, dir, file, origin) catch |err| {
            if (origin == .explicit or err == error.OutOfMemory or err == error.Canceled) return err;
        };
    }

    fn loadDirectoryChild(self: *Registry, io: Io, dir: Io.Dir, leaf: []const u8, origin: Origin) !void {
        try self.reserveFile();
        const bytes = (try @import("../coding_agent/configured_files.zig").readOrdinaryChild(self.arena, io, dir, leaf, max_file_size, false)) orelse unreachable;
        try self.applyFile(bytes, origin);
    }

    fn discover(self: *Registry, io: Io, base: []const u8, project: bool) !void {
        const path = try std.fs.path.join(self.arena, if (project) &.{ base, ".pi", "themes" } else &.{ base, "themes" });
        const origin: Origin = if (project) .project else .user;
        self.loadDir(io, path, origin) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied => {},
            else => return err,
        };
        const profile = if (project) try std.fs.path.join(self.arena, &.{ base, ".pi" }) else base;
        const configured = @import("../coding_agent/configured_files.zig");
        // Theme parser values may borrow the JSON; keep both inside this arena.
        for (try configured.load(self.arena, io, profile, .theme, max_files - self.attempts)) |file| {
            try self.reserveFile();
            try self.applyFile(file.bytes, origin);
        }
    }

    /// All storage belongs to the interactive session's arena. No theme
    /// resources are consulted for providers, print mode or RPC commands.
    pub fn init(a: Allocator, io: Io, agent_dir: ?[]const u8, project_dir: ?[]const u8, paths: []const []const u8, disabled: bool) !Registry {
        return initDepth(a, io, agent_dir, project_dir, paths, disabled, true, .dark);
    }

    fn initDepth(a: Allocator, io: Io, agent_dir: ?[]const u8, project_dir: ?[]const u8, paths: []const []const u8, disabled: bool, rgb_enabled: bool, appearance: Appearance) !Registry {
        var self = Registry{ .arena = a, .rgb_enabled = rgb_enabled, .appearance = appearance };
        try self.items.append(a, .{});
        try self.items.append(a, light_palette);
        var system: Palette = if (appearance == .light) light_palette else .{};
        system.name = "system";
        try self.items.append(a, system);
        if (disabled) return self;
        if (agent_dir) |dir| try self.discover(io, dir, false);
        if (project_dir) |dir| try self.discover(io, dir, true);
        for (paths) |path| {
            const stat = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
            if (stat.kind == .directory) try self.loadDir(io, path, .explicit) else try self.loadFile(io, Io.Dir.cwd(), path, .explicit);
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
        appearance: Appearance = .dark,
    };

    pub fn init(gpa: Allocator, io: Io, opts: Options) !Snapshot {
        const storage = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(storage);
        storage.* = std.heap.ArenaAllocator.init(gpa);
        errdefer storage.deinit();
        const entries = try Registry.initDepth(storage.allocator(), io, opts.agent_dir, opts.project_dir, opts.paths, opts.disabled, opts.rgb_enabled, opts.appearance);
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

test "theme appearance follows only a valid ANSI background hint" {
    const t = std.testing;
    for ([_][]const u8{ "0;7", "8;15", "1;xpm;09", "0; 12 ", "7" }) |hint|
        try t.expectEqual(Appearance.light, terminalAppearance(hint));
    for ([_][]const u8{ "", "0;", "15;0", "15;6", "15;8", "0;16", "0;42", "0;default", "0;-7", "0;0x7", "0;007", "0;\x1b[7m" }) |hint|
        try t.expectEqual(Appearance.dark, terminalAppearance(hint));
    try t.expectEqual(Appearance.dark, terminalAppearance(null));
}

test "system and paired themes resolve without changing named palettes or failed selections" {
    const t = std.testing;
    for ([_]Appearance{ .light, .dark }, [_][]const u8{ ansi.blue, ansi.cyan }) |appearance, accent| {
        var snapshot = try Snapshot.init(t.allocator, t.io, .{
            .agent_dir = null,
            .project_dir = null,
            .paths = &.{},
            .disabled = false,
            .appearance = appearance,
        });
        defer snapshot.deinit();
        try t.expectEqualStrings("dark", snapshot.registry.get().name);
        try snapshot.registry.select("system");
        try t.expectEqualStrings("system", snapshot.registry.get().name);
        try t.expectEqualStrings(accent, snapshot.registry.get().accent);
        var reloaded = try snapshot.reload(t.io);
        defer reloaded.deinit();
        try t.expectEqualStrings(accent, reloaded.registry.get().accent);
        try snapshot.registry.select(" light / dark ");
        try t.expectEqualStrings(if (appearance == .light) "light" else "dark", snapshot.registry.get().name);
        try t.expectEqualStrings(accent, snapshot.registry.get().accent);
        for ([_][]const u8{ "light/", "/dark", "light/dark/system", "lost/lost" }) |bad| {
            try t.expectError(error.UnknownTheme, snapshot.registry.select(bad));
            try t.expectEqualStrings(accent, snapshot.registry.get().accent);
        }
        try snapshot.registry.select("light");
        try t.expectEqualStrings(ansi.blue, snapshot.registry.get().accent);
        try snapshot.registry.select("dark");
        try t.expectEqualStrings(ansi.cyan, snapshot.registry.get().accent);
    }
}

test "profile palette choices exclude transient and project definitions and preserve live selection" {
    const t = std.testing;
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var palette = try Registry.init(a, t.io, null, null, &.{}, true);
    try palette.applyFile("{\"name\":\"profile-light\",\"colors\":{\"accent\":25}}", .user);
    try palette.applyFile("{\"name\":\"profile-dark\",\"colors\":{\"accent\":31}}", .user);
    try palette.applyFile("{\"name\":\"demo-project\",\"colors\":{\"accent\":33,\"origin\":\"user\"}}", .project);
    try palette.applyFile("{\"name\":\"demo-cli\",\"colors\":{\"accent\":47}}", .explicit);
    const user_choices = try palette.profileChoices(a, false);
    try t.expectEqual(@as(usize, 2), user_choices.len);
    try t.expectEqualStrings("profile-light", user_choices[0]);
    try t.expectEqualStrings("profile-dark", user_choices[1]);
    try t.expect(palette.canSaveProfileChoice("profile-light"));
    try t.expect(palette.canSaveProfileChoice("profile-light/profile-dark"));
    try t.expect(!palette.canSaveProfileChoice("profile-light/demo-project"));
    try t.expect(!palette.canSaveProfileChoice("demo-cli"));
    try t.expect(!palette.canSaveProfileChoice("profile-light/../profile-dark"));
    try t.expectEqualStrings("dark", palette.get().name);
    try palette.select("demo-project");
    try t.expectEqualStrings("demo-project", palette.get().name);
    try palette.applyFile("{\"name\":\"profile-dark\",\"colors\":{\"accent\":88}}", .project);
    try t.expect(!palette.canSaveProfileChoice("profile-light/profile-dark"));
    try t.expectEqualStrings("demo-project", palette.get().name);
}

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
