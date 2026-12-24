//! Session-local, data-only Pi theme registry. ANSI escapes are generated
//! here, never copied from a settings file or printed directly from JSON.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const colors = @import("colors.zig");
const ansi = @import("ansi.zig");
const depth = @import("color_depth.zig");
const packages = @import("../coding_agent/packages.zig");
const package_selection = @import("../coding_agent/package_selection.zig");
pub const trueColor = depth.enabled;

pub const Mode = enum { regular, fullscreen };
pub const Appearance = enum { dark, light };
const Origin = enum { builtin, user, project, explicit, package };

/// Read only the bounded ANSI background hint. No terminal query, input
/// consumption, shell, OS theme lookup, or remote/multiplexer assumption.
pub fn terminalAppearance(hint: ?[]const u8) Appearance {
    const raw = hint orelse return .dark;
    const start = if (std.mem.lastIndexOfScalar(u8, raw, ';')) |last| last + 1 else 0;
    const bg = std.mem.trim(u8, raw[start..], " \t\r\n");
    if (bg.len == 0 or bg.len > 3) return .dark;
    for (bg) |digit| if (!std.ascii.isDigit(digit)) return .dark;
    const index = std.fmt.parseInt(u8, bg, 10) catch return .dark;
    if (bg.len == 3) {
        if (index < 232) return .dark;
        // Match the xterm grayscale ramp used by color_depth.paletteIndex.
        const intensity: u8 = 8 + 10 * (index - 232);
        return if (intensity >= 128) .light else .dark;
    }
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
    mdQuoteBorder: ?[]const u8 = null,
    mdListBullet: []const u8 = ansi.cyan,
};

fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 80 or !std.unicode.utf8ValidateSlice(s)) return false;
    for (s) |b| if (b < 32 or b == 127 or b == '/' or b == '\\') return false;
    return true;
}

const palette_fields = std.meta.fields(Palette);

// Only colors actually resolved from RGB need to be materialized again.
// Keep aliases explicit; the other generated codes are depth-independent.
const PaletteDepth = struct {
    rgb: [palette_fields.len]?colors.RGB = [_]?colors.RGB{null} ** palette_fields.len,
    use_accent_for_title: bool = false,
    use_md_code_for_block: bool = false,
    use_md_code_for_border: bool = false,

    fn capture(staged: ?*PaletteDepth, comptime field_name: []const u8) ?*?colors.RGB {
        if (staged) |entry| {
            inline for (palette_fields, 0..) |field, index| {
                if (comptime std.mem.eql(u8, field.name, field_name)) return &entry.rgb[index];
            }
        }
        return null;
    }

    fn materialize(self: *const PaletteDepth, a: Allocator, palette: *Palette, rgb_enabled: bool) !void {
        inline for (palette_fields, 0..) |field, index| {
            if (comptime ((field.type == []const u8 and !std.mem.eql(u8, field.name, "name")) or field.type == ?[]const u8)) {
                if (self.rgb[index]) |components| @field(palette.*, field.name) = try rgbCode(a, components, rgb_enabled);
            }
        }
        if (self.use_accent_for_title) palette.toolTitle = palette.accent;
        if (self.use_md_code_for_block) palette.mdCodeBlock = palette.mdCode;
        if (self.use_md_code_for_border) palette.mdCodeBlockBorder = palette.mdCode;
    }
};

fn rgbCode(a: Allocator, rgb: colors.RGB, rgb_enabled: bool) ![]const u8 {
    if (!rgb_enabled) return std.fmt.allocPrint(a, "\x1b[38;5;{d}m", .{depth.paletteIndex(rgb)});
    return std.fmt.allocPrint(a, "\x1b[38;2;{d};{d};{d}m", .{ rgb[0], rgb[1], rgb[2] });
}

fn code(a: Allocator, value: Value, vars: ?Value, rgb_enabled: bool, capture: ?*?colors.RGB) ![]const u8 {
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
                if (capture) |destination| destination.* = rgb;
                return rgbCode(a, rgb, rgb_enabled);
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
    return parseDepthCapturing(a, json, rgb_enabled, null);
}

fn parseDepthCapturing(a: Allocator, json: []const u8, rgb_enabled: bool, capture: ?*PaletteDepth) !Palette {
    const obj = try std.json.parseFromSliceLeaky(Value, a, json, .{});
    if (obj != .object) return error.InvalidTheme;
    const name = obj.object.get("name") orelse return error.MissingThemeName;
    if (name != .string or !validName(name.string)) return error.InvalidThemeName;
    const vars = obj.object.get("vars");
    if (vars != null and vars.? != .object) return error.InvalidThemeVariables;
    const palette = obj.object.get("colors") orelse return error.InvalidThemeColors;
    if (palette != .object or palette.object.count() == 0) return error.InvalidThemeColors;
    var out: Palette = .{ .name = name.string };
    inline for (palette_fields) |f| {
        if (comptime f.type == []const u8 and !std.mem.eql(u8, f.name, "name")) {
            if (palette.object.get(f.name)) |v| @field(out, f.name) = try code(a, v, vars, rgb_enabled, PaletteDepth.capture(capture, f.name));
        }
    }
    if (palette.object.get("mdQuoteBorder")) |v| out.mdQuoteBorder = try code(a, v, vars, rgb_enabled, PaletteDepth.capture(capture, "mdQuoteBorder"));
    if (!palette.object.contains("toolTitle")) {
        out.toolTitle = out.accent;
        if (capture) |staged| staged.use_accent_for_title = true;
    }
    if (!palette.object.contains("mdCodeBlock")) {
        out.mdCodeBlock = out.mdCode;
        if (capture) |staged| staged.use_md_code_for_block = true;
    }
    if (!palette.object.contains("mdCodeBlockBorder")) {
        out.mdCodeBlockBorder = out.mdCode;
        if (capture) |staged| staged.use_md_code_for_border = true;
    }
    return out;
}

const max_files = 64;
const max_file_size = 64 * 1024;
// Each loaded file can introduce at most one name alongside the three built-ins.
const PaletteDepthSlots = [max_files + 3]PaletteDepth;
const light_palette: Palette = .{ .name = "light", .accent = ansi.blue, .muted = "\x1b[90m", .toolTitle = ansi.blue };

pub const Registry = struct {
    arena: Allocator,
    items: std.ArrayList(Palette) = .empty,
    active: usize = 0,
    attempts: usize = 0,
    rgb_enabled: bool = true,
    appearance: Appearance = .dark,
    depth_slots: ?*PaletteDepthSlots = null,

    pub fn get(self: Registry) Palette {
        return self.items.items[self.active];
    }

    fn index(self: Registry, name: []const u8) ?usize {
        for (self.items.items, 0..) |palette, i| if (std.mem.eql(u8, palette.name, name)) return i;
        return null;
    }

    const Pair = struct { light: []const u8, dark: []const u8 };

    fn trimPairPart(value: []const u8, comptime explicit_cli: bool) []const u8 {
        return if (explicit_cli)
            @import("../agent/command_space.zig").trim(value)
        else
            std.mem.trim(u8, value, " \t\r\n");
    }

    fn themePair(name: []const u8) !?Pair {
        return themePairWithSpace(name, false);
    }

    fn themePairWithSpace(name: []const u8, comptime explicit_cli: bool) !?Pair {
        const slash = std.mem.indexOfScalar(u8, name, '/') orelse return null;
        const light = trimPairPart(name[0..slash], explicit_cli);
        const dark = trimPairPart(name[slash + 1 ..], explicit_cli);
        if (!validName(light) or !validName(dark)) return error.UnknownTheme;
        return .{ .light = light, .dark = dark };
    }

    fn selectWithPairSpace(self: *Registry, name: []const u8, comptime explicit_cli: bool) !void {
        const effective = if (try themePairWithSpace(name, explicit_cli)) |pair|
            if (self.appearance == .light) pair.light else pair.dark
        else
            name;
        self.active = self.index(effective) orelse return error.UnknownTheme;
    }

    pub fn select(self: *Registry, name: []const u8) !void {
        return self.selectWithPairSpace(name, false);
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
        if (stat.kind != .file or !std.ascii.endsWithIgnoreCase(path, ".json")) return error.ExpectedThemeFile;
        // The reader cutoff is exclusive; reserve one EOF byte without
        // admitting a palette beyond the documented limit.
        const json = read: {
            var file = try dir.openFile(io, path, .{
                .mode = .read_only,
                .allow_directory = if (@import("builtin").os.tag == .windows) false else true,
                .follow_symlinks = false,
            });
            defer file.close(io);
            if (@import("builtin").os.tag == .windows) file.flags.nonblocking = true;
            var file_reader = file.reader(io, &.{});
            break :read file_reader.interface.allocRemainingAlignedSentinel(self.arena, .limited(max_file_size + 1), .of(u8), null) catch |err| switch (err) {
                error.ReadFailed => return file_reader.err.?,
                error.OutOfMemory, error.StreamTooLong => |e| return e,
            };
        };
        if (json.len > max_file_size) return error.StreamTooLong;
        try self.applyFile(json, origin);
    }

    fn applyFile(self: *Registry, json: []const u8, origin: Origin) !void {
        var captured: PaletteDepth = undefined;
        const capture = if (self.depth_slots != null) &captured else null;
        if (capture) |entry| entry.* = .{};
        const bom = "\xef\xbb\xbf";
        const content = if (origin == .explicit and std.mem.startsWith(u8, json, bom)) json[bom.len..] else json;
        var parsed = try parseDepthCapturing(self.arena, content, self.rgb_enabled, capture);
        // "system" is the built-in appearance-derived choice, not an
        // inventory name a custom palette can claim.
        if (std.mem.eql(u8, parsed.name, "system")) return;
        if (origin == .package) {
            // New package titles are display-only and cannot carry C1/Bidi
            // controls, raw escape bytes or leading/trailing blanks.
            for (parsed.name) |c| if (c < 32 or c > 126) return error.InvalidPackagePaletteName;
            if (parsed.name[0] == ' ' or parsed.name[parsed.name.len - 1] == ' ') return error.InvalidPackagePaletteName;
        }
        parsed.origin = origin;
        if (self.index(parsed.name)) |i| {
            if (origin == .package or (origin == .explicit and self.items.items[i].origin == .explicit)) return;
            self.items.items[i] = parsed;
            if (self.depth_slots) |slots| slots[i] = captured;
        } else {
            const i = self.items.items.len;
            try self.items.append(self.arena, parsed);
            if (self.depth_slots) |slots| slots[i] = captured;
        }
    }

    fn materializeDepth(self: *Registry, rgb_enabled: bool) !void {
        const slots = self.depth_slots orelse unreachable;
        if (self.rgb_enabled == rgb_enabled) return;
        for (self.items.items, slots[0..self.items.items.len]) |*palette, *captured| {
            try captured.materialize(self.arena, palette, rgb_enabled);
        }
        self.rgb_enabled = rgb_enabled;
    }

    const DirectoryPalettes = struct { dir: Io.Dir, leaves: []const []const u8 };

    fn enumerateDir(self: *Registry, io: Io, path: []const u8) !DirectoryPalettes {
        const dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
        errdefer dir.close(io);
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
        return .{ .dir = dir, .leaves = files.items };
    }

    fn applyDirectory(self: *Registry, io: Io, ready: DirectoryPalettes, origin: Origin, plan: ?*const scope_files.ThemePlan) !void {
        for (ready.leaves) |leaf| {
            if (plan) |rules| {
                if (!rules.allowsAutomatic(leaf)) {
                    // Keep the old attempt budget, but never open the leaf.
                    try self.reserveFile();
                    continue;
                }
            }
            self.loadDirectoryChild(io, ready.dir, leaf, origin) catch |err| {
                if (origin == .explicit or err == error.OutOfMemory or err == error.Canceled) return err;
            };
        }
    }

    fn loadDir(self: *Registry, io: Io, path: []const u8, origin: Origin) !void {
        const ready = try self.enumerateDir(io, path);
        defer ready.dir.close(io);
        try self.applyDirectory(io, ready, origin, null);
    }

    fn loadDirectoryChild(self: *Registry, io: Io, dir: Io.Dir, leaf: []const u8, origin: Origin) !void {
        try self.reserveFile();
        const configured = @import("../coding_agent/configured_files.zig");
        const bytes = if (origin == .explicit)
            try configured.readHeldExplicitPalette(self.arena, io, dir, leaf)
        else
            (try configured.readOrdinaryChild(self.arena, io, dir, leaf, max_file_size, false)) orelse unreachable;
        try self.applyFile(bytes, origin);
    }

    const scope_files = @import("../coding_agent/configured_files.zig");
    const ScopeSettings = scope_files.ScopeSettings;

    fn discover(self: *Registry, io: Io, base: []const u8, project: bool, capture: ?*?ScopeSettings) !void {
        const path = try std.fs.path.join(self.arena, if (project) &.{ base, ".pi", "themes" } else &.{ base, "themes" });
        const origin: Origin = if (project) .project else .user;
        var ready: ?DirectoryPalettes = if (self.enumerateDir(io, path)) |dir| dir else |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied => null,
            else => return err,
        };
        defer if (ready) |dir| dir.dir.close(io);

        const profile = if (project) try std.fs.path.join(self.arena, &.{ base, ".pi" }) else base;
        // Enumerating ordinary names comes first. Both local lanes then use
        // the same settings generation before any automatic payload is read.
        const owner = try ScopeSettings.open(self.arena, io, profile);
        if (capture) |held| held.* = owner;
        defer if (capture == null) {
            if (owner) |scope| scope.deinit(self.arena);
        };
        const declarations = if (owner) |*scope| try scope.themePlan() else null;
        const rules = if (declarations) |*plan| plan else null;
        if (ready) |dir| {
            defer dir.dir.close(io);
            ready = null;
            try self.applyDirectory(io, dir, origin, rules);
        }

        if (rules) |plan| {
            const scope = if (owner) |*held| held else unreachable;
            for (try plan.files(scope, self.arena, max_files - self.attempts)) |file| {
                try self.reserveFile();
                try self.applyFile(file.bytes, origin);
            }
        }
    }

    fn loadPackagePalettes(
        self: *Registry,
        gpa: Allocator,
        io: Io,
        agent_dir: ?[]const u8,
        project_dir: ?[]const u8,
        personal_settings: ?*const ScopeSettings,
        project_settings: ?*const ScopeSettings,
    ) !void {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const trusted_profile = if (project_dir) |dir| try std.fs.path.join(a, &.{ dir, ".pi" }) else null;
        const planned = if (personal_settings) |scope|
            try package_selection.loadRegisteredForPaletteOwner(a, scope, trusted_profile)
        else
            try package_selection.loadRegistered(a, io, agent_dir, trusted_profile);
        const project_filters = if (project_settings) |scope|
            try package_selection.projectPaletteFiltersFromHeldPlan(a, scope, project_dir.?, planned)
        else
            package_selection.ProjectPaletteFilters{};
        const scopes = [_][]const packages.Package{ planned.project, planned.user };
        var eligible: usize = 0;
        for (scopes, 0..) |scope, i| {
            for (scope) |pkg| {
                const filter = if (i == 1) project_filters.forPersonalPath(planned, pkg.path) else project_filters.forPath(pkg.path);
                if (filter) |members| if (members.len == 0) continue;
                if (pkg.loads(.skills) or pkg.loads(.prompts)) eligible += 1;
            }
        }
        if (eligible > 32) return error.TooManyPackagePaletteSources;
        for (scopes, 0..) |scope, i| {
            for (scope) |pkg| {
                const filter = if (i == 1) project_filters.forPersonalPath(planned, pkg.path) else project_filters.forPath(pkg.path);
                const personal_typed = i == 1 and planned.personalHasTypedMembers(pkg.path);
                const project_typed = if (project_settings) |held|
                    package_selection.projectHasTypedPaletteFallbackBlock(held, project_dir.?, planned.project, pkg.path)
                else
                    false;
                const palettes = try packages.declaredPaletteFilesForRegistered(self.arena, gpa, io, pkg, max_files - self.attempts, filter, !personal_typed and !project_typed);
                for (palettes) |json| {
                    try self.reserveFile();
                    try self.applyFile(json, .package);
                }
            }
        }
    }

    /// All storage belongs to the interactive session's arena. No theme
    /// resources are consulted for providers, print mode or RPC commands.
    pub fn init(a: Allocator, io: Io, agent_dir: ?[]const u8, project_dir: ?[]const u8, paths: []const []const u8, disabled: bool) !Registry {
        return initDepth(a, io, agent_dir, project_dir, paths, disabled, true, .dark, null, false, null);
    }

    /// Compare one ordinary leading-dot spelling without resolving a path
    /// or changing the original explicit input used for the actual load.
    fn explicitComparisonKey(path: []const u8) []const u8 {
        if (std.mem.startsWith(u8, path, "./") and scope_files.isPortableRelativePath(path[2..])) return path[2..];
        return path;
    }

    fn initDepth(
        a: Allocator,
        io: Io,
        agent_dir: ?[]const u8,
        project_dir: ?[]const u8,
        paths: []const []const u8,
        disabled: bool,
        rgb_enabled: bool,
        appearance: Appearance,
        package_gpa: ?Allocator,
        project_package_palette_filters: bool,
        depth_slots: ?*PaletteDepthSlots,
    ) !Registry {
        var self = Registry{ .arena = a, .rgb_enabled = rgb_enabled, .appearance = appearance, .depth_slots = depth_slots };
        try self.items.append(a, .{});
        try self.items.append(a, light_palette);
        var system: Palette = if (appearance == .light) light_palette else .{};
        system.name = "system";
        try self.items.append(a, system);
        var personal_settings: ?ScopeSettings = null;
        defer if (personal_settings) |scope| scope.deinit(a);
        var project_settings: ?ScopeSettings = null;
        defer if (project_settings) |scope| scope.deinit(a);
        if (!disabled) {
            if (agent_dir) |dir| try self.discover(io, dir, false, if (package_gpa != null) &personal_settings else null);
            if (project_dir) |dir| {
                const capture = if (project_package_palette_filters and package_gpa != null) &project_settings else null;
                try self.discover(io, dir, true, capture);
            }
        }
        var loaded_explicit: std.StringHashMapUnmanaged(void) = .empty;
        defer loaded_explicit.deinit(a);
        for (paths) |path| {
            const key = explicitComparisonKey(path);
            if (loaded_explicit.contains(key)) continue;
            const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                // Preserve the discovery-off missing-path no-op, without
                // ignoring any present explicit source or later read error.
                error.FileNotFound => if (disabled) continue else return err,
                else => return err,
            };
            if (stat.kind == .directory) try self.loadDir(io, path, .explicit) else try self.loadFile(io, Io.Dir.cwd(), path, .explicit);
            // Remember the comparison key only after the original explicit input completes.
            if (paths.len > 1) try loaded_explicit.put(a, key, {});
        }
        if (!disabled) {
            // Registered palettes are fallbacks. Existing choices, including
            // CLI files, reserve their names and file budget first.
            if (package_gpa) |gpa| {
                const personal = if (personal_settings) |*scope| scope else null;
                const project = if (project_settings) |*scope| scope else null;
                try self.loadPackagePalettes(gpa, io, agent_dir, project_dir, personal, project);
            }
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
    // This borrows only the original, process-lifetime CLI argument.
    cli_selection: ?[]const u8 = null,

    pub const Options = struct {
        agent_dir: ?[]const u8,
        project_dir: ?[]const u8,
        paths: []const []const u8,
        disabled: bool,
        package_themes: bool = false,
        project_package_palette_filters: bool = false,
        rgb_enabled: bool = true,
        appearance: Appearance = .dark,
    };

    pub fn init(gpa: Allocator, io: Io, opts: Options) !Snapshot {
        return initCapturingDepth(gpa, io, opts, false);
    }

    fn initCapturingDepth(gpa: Allocator, io: Io, opts: Options, capture: bool) !Snapshot {
        const slots = if (capture) try gpa.create(PaletteDepthSlots) else null;
        errdefer if (slots) |owned| gpa.destroy(owned);
        if (slots) |owned| @memset(owned[0..], PaletteDepth{});
        const storage = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(storage);
        storage.* = std.heap.ArenaAllocator.init(gpa);
        errdefer storage.deinit();
        const entries = try Registry.initDepth(
            storage.allocator(),
            io,
            opts.agent_dir,
            opts.project_dir,
            opts.paths,
            opts.disabled,
            opts.rgb_enabled,
            opts.appearance,
            if (opts.package_themes) gpa else null,
            opts.project_package_palette_filters,
            slots,
        );
        return .{ .gpa = gpa, .arena = storage, .options = opts, .registry = entries };
    }

    /// Keep the process-owned argv spelling after a successful explicit choice.
    pub fn selectExplicitCli(self: *Snapshot, name: []const u8) !void {
        try self.registry.selectWithPairSpace(name, true);
        self.cli_selection = name;
    }

    fn reselectAfterReload(self: *const Snapshot, fresh: *Snapshot) void {
        fresh.cli_selection = self.cli_selection;
        if (self.cli_selection) |requested| {
            fresh.registry.selectWithPairSpace(requested, true) catch {
                fresh.registry.select("system") catch unreachable;
            };
        } else {
            fresh.registry.select(self.registry.get().name) catch {};
        }
    }

    pub fn reload(self: *const Snapshot, io: Io) !Snapshot {
        var fresh = try init(self.gpa, io, self.options);
        self.reselectAfterReload(&fresh);
        return fresh;
    }

    /// For the existing owner reload, carry parsed RGB until its staged
    /// settings decide the depth. Neither step opens another palette.
    pub fn reloadForOwnerDepth(self: *const Snapshot, io: Io) !Snapshot {
        var fresh = try initCapturingDepth(self.gpa, io, self.options, true);
        self.reselectAfterReload(&fresh);
        return fresh;
    }

    pub fn finishOwnerDepth(self: *Snapshot, rgb_enabled: bool) !void {
        try self.registry.materializeDepth(rgb_enabled);
        self.options.rgb_enabled = rgb_enabled;
        self.releaseDepthCapture();
    }

    fn releaseDepthCapture(self: *Snapshot) void {
        if (self.registry.depth_slots) |owned| {
            self.gpa.destroy(owned);
            self.registry.depth_slots = null;
        }
    }

    pub fn deinit(self: *Snapshot) void {
        self.releaseDepthCapture();
        self.arena.deinit();
        self.gpa.destroy(self.arena);
        self.* = undefined;
    }
};

test "explicit CLI theme selection recovers through system across valid reloads" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();

    const file = "remember.json";
    const other = "alternate.json";
    const remembered = "{\"name\":\"owned-requested\",\"colors\":{\"accent\":\"#123456\"}}";
    const alternate = "{\"name\":\"owned-alternate\",\"colors\":{\"accent\":54}}";
    const renamed = "{\"name\":\"owned-renamed\",\"colors\":{\"accent\":63}}";
    const invalid = "{\"name\":\"owned-requested\",\"colors\":{\"accent\":null}}";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = remembered });
    try tmp.dir.writeFile(io, .{ .sub_path = other, .data = alternate });
    const paths = [_][]const u8{
        try tmp.dir.realPathFileAlloc(io, file, a),
        try tmp.dir.realPathFileAlloc(io, other, a),
    };

    for ([_]bool{ false, true }) |rgb| {
        const opts: Snapshot.Options = .{
            .agent_dir = null,
            .project_dir = null,
            .paths = &paths,
            .disabled = true,
            .rgb_enabled = rgb,
            .appearance = if (rgb) .dark else .light,
        };
        const ordinary_request = if (rgb) "owned-alternate/owned-requested" else "owned-requested/owned-alternate";
        const requested = if (rgb)
            "\u{a0}owned-alternate\u{feff}/\u{feff}owned-requested\u{a0}"
        else
            "\u{a0}owned-requested\u{feff}/\u{feff}owned-alternate\u{a0}";
        const expected = try parseDepth(a, remembered, rgb);
        var current = try Snapshot.init(t.allocator, io, opts);
        defer current.deinit();
        try current.selectExplicitCli(requested);

        const nel = if (rgb)
            "owned-alternate/owned-requested\u{85}"
        else
            "\u{85}owned-requested/owned-alternate";
        for ([_][]const u8{
            "\u{feff}owned-requested",
            "owned-requested\u{a0}",
            "owned-requested/\u{feff}",
            "\u{a0}/owned-requested",
            "owned-requested/owned-alternate/system",
            nel,
        }) |invalid_cli_pair| {
            try t.expectError(error.UnknownTheme, current.selectExplicitCli(invalid_cli_pair));
        }
        try t.expectError(error.UnknownTheme, current.registry.select(requested));
        try t.expectEqualStrings(requested, current.cli_selection.?);
        try t.expectEqualStrings(expected.name, current.registry.get().name);
        try t.expectEqualStrings(expected.accent, current.registry.get().accent);

        var ordinary = try Snapshot.init(t.allocator, io, opts);
        defer ordinary.deinit();
        try ordinary.registry.select(ordinary_request);
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = renamed });
        var old_fallback = try ordinary.reload(io);
        defer old_fallback.deinit();
        try t.expectEqualStrings("dark", old_fallback.registry.get().name);
        try t.expect(old_fallback.cli_selection == null);

        var missing = try current.reload(io);
        defer missing.deinit();
        var staged_missing = try current.reloadForOwnerDepth(io);
        defer staged_missing.deinit();
        try staged_missing.finishOwnerDepth(!rgb);
        try t.expectEqualStrings("system", missing.registry.get().name);
        try t.expectEqualStrings("system", staged_missing.registry.get().name);
        try t.expectEqualStrings(requested, missing.cli_selection.?);
        try t.expectEqualStrings(requested, staged_missing.cli_selection.?);
        try t.expectEqual(!rgb, staged_missing.options.rgb_enabled);

        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = invalid });
        try t.expectError(error.InvalidColor, missing.reload(io));
        try t.expectError(error.InvalidColor, staged_missing.reloadForOwnerDepth(io));
        try t.expectEqualStrings("system", missing.registry.get().name);
        try t.expectEqualStrings(requested, staged_missing.cli_selection.?);
        try t.expectEqualStrings(expected.name, current.registry.get().name);
        try t.expectEqualStrings(expected.accent, current.registry.get().accent);

        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = remembered });
        var restored = try missing.reload(io);
        defer restored.deinit();
        var restored_owner = try staged_missing.reloadForOwnerDepth(io);
        defer restored_owner.deinit();
        try restored_owner.finishOwnerDepth(rgb);
        for ([_]*const Snapshot{ &restored, &restored_owner }) |candidate| {
            try t.expectEqualStrings(expected.name, candidate.registry.get().name);
            try t.expectEqualStrings(expected.accent, candidate.registry.get().accent);
            try t.expectEqualStrings(requested, candidate.cli_selection.?);
            try t.expectEqual(rgb, candidate.options.rgb_enabled);
        }
    }
}

test "a direct explicit palette accepts its exact documented byte limit" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const path = try std.fs.path.join(a, &.{ root, "explicit-boundary.json" });
    defer a.free(path);

    const bytes = try a.alloc(u8, max_file_size + 1);
    defer a.free(bytes);
    @memset(bytes, ' ');
    const json = "{\"name\":\"explicit-boundary\",\"colors\":{\"accent\":37}}";
    @memcpy(bytes[0..json.len], json);
    try tmp.dir.writeFile(io, .{ .sub_path = "explicit-boundary.json", .data = bytes[0..max_file_size] });
    const opts: Snapshot.Options = .{
        .agent_dir = null,
        .project_dir = null,
        .paths = &.{path},
        .disabled = true,
    };
    var snapshot = try Snapshot.init(a, io, opts);
    defer snapshot.deinit();
    try t.expectEqual(@as(usize, 1), snapshot.registry.attempts);
    try snapshot.registry.select("explicit-boundary");
    try t.expectEqualStrings("explicit-boundary", snapshot.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;37m", snapshot.registry.get().accent);

    try tmp.dir.writeFile(io, .{ .sub_path = "explicit-boundary.json", .data = bytes });
    try t.expectError(error.StreamTooLong, snapshot.reload(io));
    try t.expectEqualStrings("explicit-boundary", snapshot.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;37m", snapshot.registry.get().accent);
}

test "direct explicit palette no-follow open preserves the ordinary byte boundary and last good" {
    const t = std.testing;
    const plain = t.io;
    const a = t.allocator;
    const Observation = struct {
        threadlocal var opens: usize = 0;
        threadlocal var expected_flags: usize = 0;

        fn reset() void {
            opens = 0;
            expected_flags = 0;
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (std.mem.eql(u8, std.fs.path.basename(path), "direct-nofollow.json")) {
                opens += 1;
                const allow_directory = @import("builtin").os.tag != .windows;
                if (opts.mode == .read_only and !opts.follow_symlinks and opts.allow_directory == allow_directory)
                    expected_flags += 1;
            }
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn expectOne() !void {
            try t.expectEqual(@as(usize, 1), opens);
            try t.expectEqual(@as(usize, 1), expected_flags);
        }
    };

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try a.alloc(u8, max_file_size + 1);
    defer a.free(bytes);
    @memset(bytes, ' ');
    const first = "\xef\xbb\xbf" ++ "{\"name\":\"direct-boundary-choice\",\"colors\":{\"accent\":23}}";
    const updated = "\xef\xbb\xbf" ++ "{\"name\":\"direct-boundary-choice\",\"colors\":{\"accent\":41}}";
    @memcpy(bytes[0..first.len], first);
    try tmp.dir.writeFile(plain, .{ .sub_path = "direct-nofollow.json", .data = bytes[0..max_file_size] });
    const path = try tmp.dir.realPathFileAlloc(plain, "direct-nofollow.json", a);
    defer a.free(path);

    var table = plain.vtable.*;
    table.dirOpenFile = Observation.openFile;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Observation.reset();
    defer Observation.reset();
    var original = try Snapshot.init(a, io, .{
        .agent_dir = null,
        .project_dir = null,
        .paths = &.{path},
        .disabled = true,
    });
    defer original.deinit();
    try Observation.expectOne();
    try t.expectEqual(@as(usize, 1), original.registry.attempts);
    try original.registry.select("direct-boundary-choice");
    try t.expectEqualStrings("\x1b[38;5;23m", original.registry.get().accent);

    @memcpy(bytes[0..updated.len], updated);
    try tmp.dir.writeFile(plain, .{ .sub_path = "direct-nofollow.json", .data = bytes[0..max_file_size] });
    Observation.reset();
    var refreshed = try original.reload(io);
    defer refreshed.deinit();
    try Observation.expectOne();
    try t.expectEqual(@as(usize, 1), refreshed.registry.attempts);
    try t.expectEqualStrings("direct-boundary-choice", refreshed.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;41m", refreshed.registry.get().accent);

    try tmp.dir.writeFile(plain, .{ .sub_path = "direct-nofollow.json", .data = bytes });
    Observation.reset();
    try t.expectError(error.StreamTooLong, refreshed.reload(io));
    try Observation.expectOne();
    try t.expectEqual(@as(usize, 1), refreshed.registry.attempts);
    try t.expectEqualStrings("direct-boundary-choice", refreshed.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;41m", refreshed.registry.get().accent);
    try t.expectEqualStrings("\x1b[38;5;23m", original.registry.get().accent);
}

test "theme appearance follows only a valid ANSI background hint" {
    const t = std.testing;
    for ([_][]const u8{ "0;7", "8;15", "1;xpm;09", "0; 12 ", "7" }) |hint|
        try t.expectEqual(Appearance.light, terminalAppearance(hint));
    for ([_][]const u8{ "", "0;", "15;0", "15;6", "15;8", "0;16", "0;42", "0;default", "0;-7", "0;0x7", "0;007", "0;\x1b[7m" }) |hint|
        try t.expectEqual(Appearance.dark, terminalAppearance(hint));
    try t.expectEqual(Appearance.dark, terminalAppearance(null));
}

test "portable leading-dot explicit theme directory aliases share one successful snapshot load" {
    const t = std.testing;
    const plain = t.io;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const owned = memory.allocator();

    try t.expectEqualStrings("themes", Registry.explicitComparisonKey("themes"));
    try t.expectEqualStrings("themes", Registry.explicitComparisonKey("./themes"));
    try t.expectEqualStrings("themes/nested", Registry.explicitComparisonKey("./themes/nested"));
    try t.expectEqualStrings("Themes", Registry.explicitComparisonKey("./Themes"));
    for ([_][]const u8{
        "./",
        "././themes",
        "./../themes",
        "../themes",
        "./themes/./nested",
        "./themes//nested",
        "./themes/",
        "./.hidden",
        "./con.json",
        ".\\themes",
        "/themes",
        "C:\\themes",
    }) |other_spelling| try t.expectEqualStrings(other_spelling, Registry.explicitComparisonKey(other_spelling));

    const Probe = struct {
        threadlocal var fixture_root: ?Io.Dir = null;
        threadlocal var group_dirs: usize = 0;
        threadlocal var tail_dirs: usize = 0;
        threadlocal var group_payloads: usize = 0;
        threadlocal var tail_payloads: usize = 0;
        threadlocal var group_opened_with_dot: bool = false;

        fn reset() void {
            group_dirs = 0;
            tail_dirs = 0;
            group_payloads = 0;
            tail_payloads = 0;
            group_opened_with_dot = false;
        }

        fn groupPath(path: []const u8) bool {
            return std.mem.eql(u8, path, "themes") or std.mem.eql(u8, path, "./themes");
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            // Keep the real relative spelling; substitute only the fictional
            // fixture's already held root for CWD in this local test.
            if (dir.handle == Io.Dir.cwd().handle and (groupPath(path) or std.mem.eql(u8, path, "tail")))
                return t.io.vtable.dirStatFile(userdata, fixture_root.?, path, options);
            return t.io.vtable.dirStatFile(userdata, dir, path, options);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (dir.handle == Io.Dir.cwd().handle) {
                if (groupPath(path)) {
                    group_dirs += 1;
                    group_opened_with_dot = std.mem.startsWith(u8, path, "./");
                    return t.io.vtable.dirOpenDir(userdata, fixture_root.?, path, options);
                }
                if (std.mem.eql(u8, path, "tail")) {
                    tail_dirs += 1;
                    return t.io.vtable.dirOpenDir(userdata, fixture_root.?, path, options);
                }
            }
            return t.io.vtable.dirOpenDir(userdata, dir, path, options);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            const leaf = std.fs.path.basename(path);
            if (std.mem.startsWith(u8, leaf, "alias-member-")) group_payloads += 1;
            if (std.mem.startsWith(u8, leaf, "tail-member-")) tail_payloads += 1;
            return t.io.vtable.dirOpenFile(userdata, dir, path, options);
        }

        fn expectCounts(directories: [2]usize, payloads: [2]usize, leading_dot: bool) !void {
            try t.expectEqual(directories[0], group_dirs);
            try t.expectEqual(directories[1], tail_dirs);
            try t.expectEqual(payloads[0], group_payloads);
            try t.expectEqual(payloads[1], tail_payloads);
            try t.expectEqual(leading_dot, group_opened_with_dot);
        }
    };

    const Fixture = struct {
        fn members(alloc: Allocator, dir: Io.Dir, folder: []const u8, prefix: []const u8, count: usize) !void {
            try dir.createDirPath(t.io, folder);
            for (0..count) |i| {
                const name = try std.fmt.allocPrint(alloc, "{s}-{d}", .{ prefix, i });
                const path = try std.fmt.allocPrint(alloc, "{s}/{s}.json", .{ folder, name });
                const data = try std.fmt.allocPrint(alloc, "{{\"name\":\"{s}\",\"colors\":{{\"accent\":23}}}}", .{name});
                try dir.writeFile(t.io, .{ .sub_path = path, .data = data });
            }
        }

        fn options(paths: []const []const u8) Snapshot.Options {
            return .{ .agent_dir = null, .project_dir = null, .paths = paths, .disabled = true };
        }
    };

    try Fixture.members(owned, tmp.dir, "themes", "alias-member", 33);
    try Fixture.members(owned, tmp.dir, "tail", "tail-member", 31);
    Probe.fixture_root = tmp.dir;
    defer {
        Probe.reset();
        Probe.fixture_root = null;
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.openFile;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };

    const orders = [_][2][]const u8{
        .{ "themes", "./themes" },
        .{ "./themes", "themes" },
    };
    for (orders, 0..) |order, i| {
        Probe.reset();
        var snapshot = try Snapshot.init(a, io, Fixture.options(&order));
        defer snapshot.deinit();
        try Probe.expectCounts(.{ 1, 0 }, .{ 33, 0 }, i == 1);
        try t.expectEqual(@as(usize, 33), snapshot.registry.attempts);
        try snapshot.registry.select("alias-member-0");
        try t.expectEqualStrings("\x1b[38;5;23m", snapshot.registry.get().accent);
    }

    const full_paths = [_][]const u8{ "./themes", "themes", "tail" };
    Probe.reset();
    var full = try Snapshot.init(a, io, Fixture.options(&full_paths));
    defer full.deinit();
    try Probe.expectCounts(.{ 1, 1 }, .{ 33, 31 }, true);
    try t.expectEqual(@as(usize, max_files), full.registry.attempts);
    try full.registry.select("alias-member-0");

    try tmp.dir.writeFile(plain, .{ .sub_path = "themes/alias-member-0.json", .data = "{\"name\":\"alias-member-0\",\"colors\":{\"accent\":49}}" });
    Probe.reset();
    var refreshed = try full.reload(io);
    defer refreshed.deinit();
    try Probe.expectCounts(.{ 1, 1 }, .{ 33, 31 }, true);
    try t.expectEqual(@as(usize, max_files), refreshed.registry.attempts);
    try t.expectEqualStrings("alias-member-0", refreshed.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;49m", refreshed.registry.get().accent);

    try tmp.dir.writeFile(plain, .{ .sub_path = "tail/tail-member-31.json", .data = "{\"name\":\"tail-member-31\",\"colors\":{\"accent\":23}}" });
    Probe.reset();
    try t.expectError(error.TooManyThemes, refreshed.reload(io));
    try Probe.expectCounts(.{ 1, 1 }, .{ 33, 0 }, true);
    try t.expectEqual(@as(usize, max_files), refreshed.registry.attempts);
    try t.expectEqualStrings("alias-member-0", refreshed.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;49m", refreshed.registry.get().accent);
    try tmp.dir.deleteFile(plain, "tail/tail-member-31.json");

    try tmp.dir.writeFile(plain, .{ .sub_path = "themes/alias-member-0.json", .data = "{\"name\":\"alias-member-0\",\"colors\":{\"accent\":null}}" });
    for (orders, 0..) |order, i| {
        const failure_paths = [_][]const u8{ order[0], order[1], "tail" };
        Probe.reset();
        try t.expectError(error.InvalidColor, Snapshot.init(a, io, Fixture.options(&failure_paths)));
        try Probe.expectCounts(.{ 1, 0 }, .{ 1, 0 }, i == 1);
    }
    Probe.reset();
    try t.expectError(error.InvalidColor, refreshed.reload(io));
    try Probe.expectCounts(.{ 1, 0 }, .{ 1, 0 }, true);
    try t.expectEqualStrings("alias-member-0", refreshed.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;49m", refreshed.registry.get().accent);
    try t.expectEqualStrings("\x1b[38;5;23m", full.registry.get().accent);
}

test "theme appearance handles canonical xterm grayscale without guessing other indices" {
    const t = std.testing;
    for ([_][]const u8{ "0;232", "0;243", "0;231", "0;256", "0;0244", "0;24x" }) |hint|
        try t.expectEqual(Appearance.dark, terminalAppearance(hint));
    for ([_][]const u8{ "0;244", "0;255", "244", "0; 244 " }) |hint|
        try t.expectEqual(Appearance.light, terminalAppearance(hint));
}

test "explicit palettes accept one leading UTF-8 BOM without widening discovery" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "profile/themes");
    try tmp.dir.createDirPath(io, "explicit");

    const bom = "\xef\xbb\xbf";
    const file_json = "{\"name\":\"explicit-bom-file\",\"colors\":{\"accent\":37}}";
    const dir_json = "{\"name\":\"explicit-bom-dir\",\"colors\":{\"accent\":54}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/themes/ordinary.json", .data = bom ++ file_json });
    try tmp.dir.writeFile(io, .{ .sub_path = "explicit/ordinary.json", .data = bom ++ dir_json });

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const profile = try std.fs.path.join(a, &.{ root, "profile" });
    defer a.free(profile);
    const file = try std.fs.path.join(a, &.{ root, "profile", "themes", "ordinary.json" });
    defer a.free(file);
    const folder = try std.fs.path.join(a, &.{ root, "explicit" });
    defer a.free(folder);

    var discovered = try Snapshot.init(a, io, .{
        .agent_dir = profile,
        .project_dir = null,
        .paths = &.{},
        .disabled = false,
    });
    defer discovered.deinit();
    try t.expect(discovered.registry.index("explicit-bom-file") == null);

    var explicit = try Snapshot.init(a, io, .{
        .agent_dir = null,
        .project_dir = null,
        .paths = &.{ file, folder },
        .disabled = true,
    });
    defer explicit.deinit();
    try t.expectEqual(@as(usize, 2), explicit.registry.attempts);
    try explicit.registry.select("explicit-bom-file");
    try t.expectEqualStrings("\x1b[38;5;37m", explicit.registry.get().accent);
    try explicit.registry.select("explicit-bom-dir");
    try t.expectEqualStrings("\x1b[38;5;54m", explicit.registry.get().accent);

    try tmp.dir.writeFile(io, .{ .sub_path = "profile/themes/ordinary.json", .data = bom ++ bom ++ file_json });
    try t.expectError(error.SyntaxError, explicit.reload(io));
    try t.expectEqualStrings("explicit-bom-dir", explicit.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;54m", explicit.registry.get().accent);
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

test "direct explicit palettes check the JSON filename before opening the payload" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    const Observation = struct {
        threadlocal var wrong_stats: usize = 0;
        threadlocal var followed_stats: usize = 0;
        threadlocal var wrong_opens: usize = 0;
        threadlocal var json_opens: usize = 0;

        fn reset() void {
            wrong_stats = 0;
            followed_stats = 0;
            wrong_opens = 0;
            json_opens = 0;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (std.mem.eql(u8, std.fs.path.basename(path), "ordinary.txt")) {
                wrong_stats += 1;
                if (opts.follow_symlinks) followed_stats += 1;
            }
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            const leaf = std.fs.path.basename(path);
            if (std.mem.eql(u8, leaf, "ordinary.txt")) wrong_opens += 1;
            if (std.mem.eql(u8, leaf, "lower.json") or std.mem.eql(u8, leaf, "upper.JSON")) json_opens += 1;
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
    };
    try tmp.dir.writeFile(plain, .{ .sub_path = "ordinary.txt", .data = "{\"name\":\"non-json-name\",\"colors\":{\"accent\":44}}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "lower.json", .data = "{\"name\":\"lower-choice\",\"colors\":{\"accent\":37}}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "upper.JSON", .data = "{\"name\":\"upper-choice\",\"colors\":{\"accent\":54}}" });
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(plain, &path_buf)];
    const wrong = try std.fs.path.join(a, &.{ root, "ordinary.txt" });
    const lower = try std.fs.path.join(a, &.{ root, "lower.json" });
    const upper = try std.fs.path.join(a, &.{ root, "upper.JSON" });

    var table = plain.vtable.*;
    table.dirStatFile = Observation.stat;
    table.dirOpenFile = Observation.openFile;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Observation.reset();
    defer Observation.reset();
    try t.expectError(error.ExpectedThemeFile, Snapshot.init(t.allocator, io, .{
        .agent_dir = null,
        .project_dir = null,
        .paths = &.{wrong},
        .disabled = true,
    }));
    try t.expectEqual(@as(usize, 2), Observation.wrong_stats);
    try t.expectEqual(@as(usize, 0), Observation.followed_stats);
    try t.expectEqual(@as(usize, 0), Observation.wrong_opens);

    var good = try Snapshot.init(t.allocator, io, .{
        .agent_dir = null,
        .project_dir = null,
        .paths = &.{ lower, upper },
        .disabled = true,
    });
    defer good.deinit();
    try t.expectEqual(@as(usize, 2), Observation.json_opens);
    try good.registry.select("lower-choice");
    try t.expectEqualStrings("\x1b[38;5;37m", good.registry.get().accent);
    try good.registry.select("upper-choice");
    try t.expectEqualStrings("\x1b[38;5;54m", good.registry.get().accent);
}

test "explicit palette name collisions retain the first validated color generation" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    const a = storage.allocator();

    const name = "m04-explicit-collision";
    const file_json = "{\"name\":\"" ++ name ++ "\",\"vars\":{\"ink\":\"#123456\"},\"colors\":{\"accent\":\"ink\",\"mdCode\":19,\"mdQuoteBorder\":\"#0f8\"}}";
    const alpha = "{\"name\":\"" ++ name ++ "\",\"colors\":{\"accent\":\"#ff0000\",\"mdCode\":31,\"mdQuoteBorder\":\"\"}}";
    const zulu = "{\"name\":\"" ++ name ++ "\",\"colors\":{\"accent\":\"#005fff\",\"mdCode\":42,\"mdQuoteBorder\":\"#c9a\"}}";
    const ambient = "{\"name\":\"" ++ name ++ "\",\"colors\":{\"accent\":72}}";
    const distinct = "{\"name\":\"m04-explicit-distinct\",\"colors\":{\"accent\":63}}";
    const malformed = "{\"name\":\"" ++ name ++ "\",\"colors\":{\"accent\":null}}";

    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, text: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = path, .data = text });
        }

        fn expectWinner(alloc: Allocator, snapshot: *const Snapshot, bytes: []const u8, rgb: bool, attempts: usize) !void {
            var expected = try parseDepth(alloc, bytes, rgb);
            expected.origin = .explicit;
            const actual = snapshot.registry.get();
            try t.expectEqualDeep(expected, actual);
            try t.expect(actual.toolTitle.ptr == actual.accent.ptr);
            try t.expectEqual(rgb, snapshot.options.rgb_enabled);
            try t.expectEqual(attempts, snapshot.registry.attempts);
            const other = snapshot.registry.index("m04-explicit-distinct") orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings("\x1b[38;5;63m", snapshot.registry.items.items[other].accent);
        }
    };

    try tmp.dir.createDirPath(io, "profile/themes");
    try tmp.dir.createDirPath(io, "explicit");
    try Fixture.write(tmp.dir, "profile/themes/ambient.json", ambient);
    try Fixture.write(tmp.dir, "one.json", file_json);
    // Creation order is deliberately the reverse of the two same-name
    // directory leaves; the existing scanner's lexical order selects alpha.
    try Fixture.write(tmp.dir, "explicit/zulu.json", zulu);
    try Fixture.write(tmp.dir, "explicit/middle.json", distinct);
    try Fixture.write(tmp.dir, "explicit/alpha.json", alpha);
    const profile = try tmp.dir.realPathFileAlloc(io, "profile", a);
    const file = try tmp.dir.realPathFileAlloc(io, "one.json", a);
    const folder = try tmp.dir.realPathFileAlloc(io, "explicit", a);

    const orders = [_]struct {
        paths: [2][]const u8,
        winner: []const u8,
        later: []const u8,
        valid_later: []const u8,
    }{
        .{ .paths = .{ file, folder }, .winner = file_json, .later = "explicit/zulu.json", .valid_later = zulu },
        .{ .paths = .{ folder, file }, .winner = alpha, .later = "one.json", .valid_later = file_json },
    };
    for (orders) |order| {
        for ([_]bool{ false, true }) |rgb| {
            const opts: Snapshot.Options = .{
                .agent_dir = profile,
                .project_dir = null,
                .paths = &order.paths,
                .disabled = false,
                .rgb_enabled = rgb,
            };
            var current = try Snapshot.init(gpa, io, opts);
            defer current.deinit();
            try current.registry.select(name);
            try Fixture.expectWinner(a, &current, order.winner, rgb, 5);

            var staged = try current.reloadForOwnerDepth(io);
            defer staged.deinit();
            try staged.finishOwnerDepth(!rgb);
            try Fixture.expectWinner(a, &staged, order.winner, !rgb, 5);
            try Fixture.expectWinner(a, &current, order.winner, rgb, 5);

            try Fixture.write(tmp.dir, order.later, malformed);
            try t.expectError(error.InvalidColor, current.reload(io));
            try t.expectError(error.InvalidColor, current.reloadForOwnerDepth(io));
            try Fixture.expectWinner(a, &current, order.winner, rgb, 5);
            try Fixture.expectWinner(a, &staged, order.winner, !rgb, 5);

            try Fixture.write(tmp.dir, order.later, order.valid_later);
            var recovered = try current.reload(io);
            defer recovered.deinit();
            try Fixture.expectWinner(a, &recovered, order.winner, rgb, 5);
        }
    }

    // Even valid losing bodies consume ordinary file slots, including
    // siblings under the same single explicit directory argument.
    var filename: [64]u8 = undefined;
    for (0..max_files - 5) |i| {
        const path = try std.fmt.bufPrint(&filename, "explicit/filler-{d}.json", .{i});
        try Fixture.write(tmp.dir, path, zulu);
    }
    const at_limit: Snapshot.Options = .{
        .agent_dir = profile,
        .project_dir = null,
        .paths = &.{ file, folder },
        .disabled = false,
    };
    var limited = try Snapshot.init(gpa, io, at_limit);
    defer limited.deinit();
    try limited.registry.select(name);
    try Fixture.expectWinner(a, &limited, file_json, true, max_files);
    try Fixture.write(tmp.dir, "explicit/over-limit.json", zulu);
    try t.expectError(error.TooManyThemes, limited.reload(io));
    try Fixture.expectWinner(a, &limited, file_json, true, max_files);
}

test "declared and explicit palettes cannot replace the built-in system choice" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var mem = std.heap.ArenaAllocator.init(gpa);
    defer mem.deinit();
    const a = mem.allocator();

    try tmp.dir.createDirPath(io, "profile/declared");
    const leaves = [_]struct { path: []const u8, value: []const u8 }{
        .{ .path = "profile/settings.json", .value = "{\"themes\":[\"declared/owner.json\",\"declared/system.json\"]}" },
        .{ .path = "profile/declared/owner.json", .value = "{\"name\":\"owner-choice\",\"colors\":{\"accent\":25}}" },
        .{ .path = "profile/declared/system.json", .value = "{\"name\":\"system\",\"colors\":{\"accent\":26}}" },
        .{ .path = "system-cli.json", .value = "{\"name\":\"system\",\"colors\":{\"accent\":27}}" },
        .{ .path = "ordinary-cli.json", .value = "{\"name\":\"cli-choice\",\"colors\":{\"accent\":28}}" },
    };
    for (leaves) |leaf| try tmp.dir.writeFile(io, .{ .sub_path = leaf.path, .data = leaf.value });
    const profile = try tmp.dir.realPathFileAlloc(io, "profile", a);
    const loaded_paths = [_][]const u8{
        try tmp.dir.realPathFileAlloc(io, "system-cli.json", a),
        try tmp.dir.realPathFileAlloc(io, "ordinary-cli.json", a),
    };
    const opts: Snapshot.Options = .{
        .agent_dir = profile,
        .project_dir = null,
        .paths = &loaded_paths,
        .disabled = false,
        .appearance = .light,
    };
    var current = try Snapshot.init(gpa, io, opts);
    defer current.deinit();
    try t.expectEqualStrings("dark", current.registry.get().name);
    try t.expectEqual(@as(usize, 4), current.registry.attempts);
    try t.expectEqual(@as(usize, 5), current.registry.items.items.len);
    const owned_choices = try current.registry.profileChoices(a, false);
    try t.expectEqual(@as(usize, 1), owned_choices.len);
    try t.expectEqualStrings("owner-choice", owned_choices[0]);

    try current.registry.select("owner-choice");
    try t.expectEqualStrings("\x1b[38;5;25m", current.registry.get().accent);
    try current.registry.select("cli-choice");
    try t.expectEqualStrings("\x1b[38;5;28m", current.registry.get().accent);
    try current.registry.select("system");
    try t.expectEqual(Origin.builtin, current.registry.get().origin);
    try t.expectEqualStrings(light_palette.accent, current.registry.get().accent);

    try tmp.dir.writeFile(io, .{ .sub_path = "profile/declared/system.json", .data = "{\"name\":\"system\",\"colors\":{\"accent\":30}}" });
    var fresh = try current.reload(io);
    defer fresh.deinit();
    try t.expectEqualStrings("system", fresh.registry.get().name);
    try t.expectEqual(Origin.builtin, fresh.registry.get().origin);
    try t.expectEqualStrings(light_palette.accent, fresh.registry.get().accent);
    try t.expectEqual(@as(usize, 4), fresh.registry.attempts);

    var disabled = opts;
    disabled.disabled = true;
    var explicit_only = try Snapshot.init(gpa, io, disabled);
    defer explicit_only.deinit();
    try t.expectError(error.UnknownTheme, explicit_only.registry.select("owner-choice"));
    try explicit_only.registry.select("cli-choice");
    try t.expectEqualStrings("\x1b[38;5;28m", explicit_only.registry.get().accent);
    try explicit_only.registry.select("system");
    try t.expectEqual(Origin.builtin, explicit_only.registry.get().origin);
    try t.expectEqualStrings(light_palette.accent, explicit_only.registry.get().accent);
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

test "an explicit held palette directory accepts its exact documented byte limit" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    const configured = @import("../coding_agent/configured_files.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "explicit");
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const folder = try std.fs.path.join(a, &.{ root, "explicit" });
    defer a.free(folder);

    const bytes = try a.alloc(u8, max_file_size + 1);
    defer a.free(bytes);
    @memset(bytes, ' ');
    const json = "{\"name\":\"held-directory-boundary\",\"colors\":{\"accent\":54}}";
    @memcpy(bytes[0..json.len], json);
    try tmp.dir.writeFile(io, .{ .sub_path = "explicit/palette.json", .data = bytes[0..max_file_size] });

    // The same already held leaf retains the shared ordinary reader's cutoff.
    var ordinary = try tmp.dir.openDir(io, "explicit", .{ .follow_symlinks = false });
    defer ordinary.close(io);
    try t.expectError(error.StreamTooLong, configured.readOrdinaryChild(a, io, ordinary, "palette.json", max_file_size, false));

    const opts: Snapshot.Options = .{
        .agent_dir = null,
        .project_dir = null,
        .paths = &.{folder},
        .disabled = true,
    };
    var snapshot = try Snapshot.init(a, io, opts);
    defer snapshot.deinit();
    try t.expectEqual(@as(usize, 1), snapshot.registry.attempts);
    try snapshot.registry.select("held-directory-boundary");
    try t.expectEqualStrings("held-directory-boundary", snapshot.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;54m", snapshot.registry.get().accent);

    try tmp.dir.writeFile(io, .{ .sub_path = "explicit/palette.json", .data = bytes });
    try t.expectError(error.ConfiguredResourceTooLarge, snapshot.reload(io));
    try t.expectEqualStrings("held-directory-boundary", snapshot.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;54m", snapshot.registry.get().accent);
}

test "theme discovery off admits explicit palettes only and keeps that gate on reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var paths_arena = std.heap.ArenaAllocator.init(gpa);
    defer paths_arena.deinit();
    const a = paths_arena.allocator();
    var storage: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = storage[0..try tmp.dir.realPath(io, &storage)];
    const profile = try std.fs.path.join(a, &.{ cwd, "profile" });
    const single = try std.fs.path.join(a, &.{ cwd, "single.json" });
    const folder = try std.fs.path.join(a, &.{ cwd, "explicit" });
    const missing = try std.fs.path.join(a, &.{ cwd, "missing.json" });

    try tmp.dir.createDirPath(io, "profile/themes");
    try tmp.dir.createDirPath(io, "profile/selected");
    try tmp.dir.createDirPath(io, ".pi/themes");
    try tmp.dir.createDirPath(io, ".pi/selected");
    try tmp.dir.createDirPath(io, "explicit/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/themes/ambient.json", .data = "{\"name\":\"profile-ambient\",\"colors\":{\"accent\":12}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/selected/palette.json", .data = "{\"name\":\"profile-configured\",\"colors\":{\"accent\":13}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/settings.json", .data = "{\"themes\":[\"selected/palette.json\"]}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/themes/ambient.json", .data = "{\"name\":\"project-ambient\",\"colors\":{\"accent\":25}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/selected/palette.json", .data = "{\"name\":\"project-configured\",\"colors\":{\"accent\":26}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/settings.json", .data = "{\"themes\":[\"selected/palette.json\"]}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "single.json", .data = "{\"name\":\"file-choice\",\"colors\":{\"accent\":37}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "explicit/palette.json", .data = "{\"name\":\"directory-choice\",\"colors\":{\"accent\":54}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "explicit/nested/palette.json", .data = "{\"name\":\"not-recursive\",\"colors\":{\"accent\":55}}" });

    const ambient = [_][]const u8{ "profile-ambient", "profile-configured", "project-ambient", "project-configured" };
    var normal = try Snapshot.init(gpa, io, .{
        .agent_dir = profile,
        .project_dir = cwd,
        .paths = &.{ single, folder },
        .disabled = false,
    });
    defer normal.deinit();
    for (ambient) |name| try t.expect(normal.registry.index(name) != null);
    try t.expectError(error.FileNotFound, Snapshot.init(gpa, io, .{
        .agent_dir = profile,
        .project_dir = cwd,
        .paths = &.{missing},
        .disabled = false,
    }));

    // A bad configured selector would reject normal discovery. The same
    // owned settings are not consulted for palettes in the disabled registry.
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/settings.json", .data = "{\"themes\":[\"../not-a-palette.json\"]}" });
    const opts = Snapshot.Options{
        .agent_dir = profile,
        .project_dir = cwd,
        .paths = &.{ single, folder, missing },
        .disabled = true,
    };
    var disabled = try Snapshot.init(gpa, io, opts);
    defer disabled.deinit();
    try t.expectEqual(@as(usize, 5), disabled.registry.items.items.len);
    try t.expectEqual(@as(usize, 2), disabled.registry.attempts);
    for (ambient) |name| try t.expect(disabled.registry.index(name) == null);
    try t.expect(disabled.registry.index("not-recursive") == null);
    try disabled.registry.select("light");
    try t.expectEqualStrings(ansi.blue, disabled.registry.get().accent);
    try disabled.registry.select("directory-choice");
    try t.expectEqualStrings("\x1b[38;5;54m", disabled.registry.get().accent);
    try disabled.registry.select("file-choice");
    try t.expectEqualStrings("\x1b[38;5;37m", disabled.registry.get().accent);

    try tmp.dir.writeFile(io, .{ .sub_path = "single.json", .data = "{\"name\":\"file-choice\",\"colors\":{\"accent\":91,\"toolTitle\":92}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/themes/new.json", .data = "{\"name\":\"late-ambient\",\"colors\":{\"accent\":44}}" });
    var refreshed = try disabled.reload(io);
    defer refreshed.deinit();
    try t.expectEqualStrings("file-choice", refreshed.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;91m", refreshed.registry.get().accent);
    try t.expectEqualStrings("\x1b[38;5;92m", refreshed.registry.get().toolTitle);
    for (ambient) |name| try t.expect(refreshed.registry.index(name) == null);
    try t.expect(refreshed.registry.index("late-ambient") == null);

    try tmp.dir.writeFile(io, .{ .sub_path = "single.json", .data = "{\"name\":\"bad\\u001b[2J\",\"colors\":{\"accent\":91}}" });
    try t.expectError(error.InvalidThemeName, refreshed.reload(io));
    try t.expectEqualStrings("file-choice", refreshed.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;91m", refreshed.registry.get().accent);
}

test "opt-in package palettes preserve trust, owned precedence and transactional reload" {
    const t = std.testing;
    const io = t.io;
    const gpa = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var fixed: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = fixed[0..try tmp.dir.realPath(io, &fixed)];
    const profile = try std.fs.path.join(a, &.{ cwd, "profile" });
    const local = try std.fs.path.join(a, &.{ cwd, "project" });
    const shared = try std.fs.path.join(a, &.{ cwd, "shared" });
    const personal = try std.fs.path.join(a, &.{ cwd, "personal" });
    const project = try std.fs.path.join(a, &.{ cwd, "trusted" });
    const direct = try std.fs.path.join(a, &.{ cwd, "explicit.json" });
    for ([_][]const u8{ "profile", "project/.pi", "shared", "personal/palettes", "trusted/palettes" }) |folder|
        try tmp.dir.createDirPath(io, folder);
    const user_rows = [_]packages.Package{ .{ .name = "shared", .path = shared }, .{ .name = "equal", .path = personal } };
    const project_rows = [_]packages.Package{
        .{ .name = "shared", .path = shared, .skills_enabled = false, .prompts_enabled = false },
        .{ .name = "equal", .path = project },
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/packages.json", .data = try std.json.Stringify.valueAlloc(a, user_rows, .{ .emit_null_optional_fields = false }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "project/.pi/packages.json", .data = try std.json.Stringify.valueAlloc(a, project_rows, .{ .emit_null_optional_fields = false }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/package.json", .data = "{\"name\":\"shared\",\"pi\":{\"themes\":[\"shared.json\"]}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/shared.json", .data = "{\"name\":\"shared-palette\",\"colors\":{\"accent\":7}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "personal/package.json", .data = "{\"name\":\"equal\",\"pi\":{\"themes\":[\"palettes/choice.json\",\"palettes/personal.json\"]}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "personal/palettes/choice.json", .data = "{\"name\":\"same-title\",\"colors\":{\"accent\":25}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "personal/palettes/personal.json", .data = "{\"name\":\"personal-only\",\"colors\":{\"accent\":26}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "trusted/package.json", .data = "{\"name\":\"equal\",\"pi\":{\"themes\":[\"./palettes/choice.json\",\"palettes/project.json\",\"palettes/builtin.json\"]}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "trusted/palettes/choice.json", .data = "{\"name\":\"same-title\",\"colors\":{\"accent\":39}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "trusted/palettes/project.json", .data = "{\"name\":\"project-only\",\"colors\":{\"accent\":41}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "trusted/palettes/builtin.json", .data = "{\"name\":\"light\",\"colors\":{\"accent\":42}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "trusted/palettes/undeclared.json", .data = "this sibling must not be parsed" });
    try tmp.dir.writeFile(io, .{ .sub_path = "explicit.json", .data = "{\"name\":\"same-title\",\"colors\":{\"accent\":91}}" });

    var opts = Snapshot.Options{ .agent_dir = profile, .project_dir = null, .paths = &.{}, .disabled = false };
    var stock = try Snapshot.init(gpa, io, opts);
    defer stock.deinit();
    try t.expect(stock.registry.index("personal-only") == null);
    opts.package_themes = true;
    var untrusted = try Snapshot.init(gpa, io, opts);
    defer untrusted.deinit();
    try t.expect(untrusted.registry.index("shared-palette") != null);
    try t.expect(untrusted.registry.index("project-only") == null);
    try untrusted.registry.select("same-title");
    try t.expectEqualStrings("\x1b[38;5;25m", untrusted.registry.get().accent);

    // The same canonical ID is denied by the trusted project winner; neither
    // that row nor the formerly allowed personal row may open this manifest.
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/package.json", .data = "must not open this opted-out package" });
    opts.project_dir = local;
    var trusted = try Snapshot.init(gpa, io, opts);
    defer trusted.deinit();
    try t.expect(trusted.registry.index("shared-palette") == null);
    try t.expect(trusted.registry.index("personal-only") != null);
    try t.expect(trusted.registry.index("project-only") != null);
    try t.expect(!trusted.registry.canSaveProfileChoice("project-only"));
    try trusted.registry.select("light");
    try t.expectEqualStrings(ansi.blue, trusted.registry.get().accent);
    try trusted.registry.select("same-title");
    try t.expectEqualStrings("\x1b[38;5;39m", trusted.registry.get().accent);

    try tmp.dir.writeFile(io, .{ .sub_path = "trusted/palettes/choice.json", .data = "{\"name\":\"same-title\",\"colors\":{\"accent\":52}}" });
    var changed = try trusted.reload(io);
    defer changed.deinit();
    try t.expectEqualStrings("same-title", changed.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;52m", changed.registry.get().accent);
    opts.paths = &.{direct};
    var explicit = try Snapshot.init(gpa, io, opts);
    defer explicit.deinit();
    try explicit.registry.select("same-title");
    try t.expectEqualStrings("\x1b[38;5;91m", explicit.registry.get().accent);

    try tmp.dir.writeFile(io, .{ .sub_path = "trusted/palettes/choice.json", .data = "{\"name\":\"same-title\",\"colors\":{\"accent\":\"\\u001b[2J\"}}" });
    const last_good_count = changed.registry.items.items.len;
    try t.expectError(error.InvalidColor, changed.reload(io));
    try t.expectEqual(last_good_count, changed.registry.items.items.len);
    try t.expectEqualStrings("same-title", changed.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;52m", changed.registry.get().accent);
    try t.expect(changed.registry.index("personal-only") != null);
    try t.expect(changed.registry.index("project-only") != null);

    // Remove only the trusted "equal" row while retaining the independent
    // shared-ID tombstone. A now-unregistered manifest must not be opened.
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/.pi/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, project_rows[0..1], .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "trusted/package.json", .data = "withdrawn package must not open" });
    var replacement = try changed.reload(io);
    defer replacement.deinit();
    try t.expectEqualStrings("same-title", replacement.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;25m", replacement.registry.get().accent);
    try t.expect(replacement.registry.index("personal-only") != null);
    try t.expect(replacement.registry.index("project-only") == null);
    try t.expect(replacement.registry.index("shared-palette") == null);
    var matching: usize = 0;
    for (replacement.registry.items.items) |palette| {
        if (std.mem.eql(u8, palette.name, "same-title")) matching += 1;
    }
    try t.expectEqual(@as(usize, 1), matching);

    // Now remove the final declaration, but leave its owner and sibling
    // registered. The already loaded old selection cannot keep it visible.
    try tmp.dir.writeFile(io, .{
        .sub_path = "personal/package.json",
        .data = "{\"name\":\"equal\",\"pi\":{\"themes\":[\"palettes/personal.json\"]}}",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "personal/palettes/choice.json", .data = "undeclared choice must not open" });
    var withdrawn = try replacement.reload(io);
    defer withdrawn.deinit();
    try t.expect(withdrawn.registry.index("same-title") == null);
    try t.expect(withdrawn.registry.index("project-only") == null);
    try t.expect(withdrawn.registry.index("personal-only") != null);
    try t.expectEqualStrings("dark", withdrawn.registry.get().name);
    try t.expectEqualStrings(stock.registry.get().accent, withdrawn.registry.get().accent);

    var explicit_after = try explicit.reload(io);
    defer explicit_after.deinit();
    try t.expectEqualStrings("same-title", explicit_after.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;91m", explicit_after.registry.get().accent);

    try tmp.dir.writeFile(io, .{ .sub_path = "project/.pi/packages.json", .data = "discovery-off must skip this registry" });
    opts.disabled = true;
    var disabled = try Snapshot.init(gpa, io, opts);
    defer disabled.deinit();
    try disabled.registry.select("same-title");
    try t.expectEqualStrings("\x1b[38;5;91m", disabled.registry.get().accent);
    try t.expect(disabled.registry.index("personal-only") == null);
    try t.expect(disabled.registry.index("project-only") == null);
}

test "trusted project palettes narrow existing declarations only with both opt-ins" {
    const t = std.testing;
    const plain = t.io;
    const Fixture = struct {
        const Choice = struct {
            source: []const u8,
            themes: []const []const u8,
            prompts: ?[]const []const u8,
        };

        fn settings(a: Allocator, source: []const u8, theme_names: []const []const u8, prompt_names: ?[]const []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(a, .{
                .themes = [_][]const u8{"selected/local.json"},
                .packages = [_]Choice{.{ .source = source, .themes = theme_names, .prompts = prompt_names }},
            }, .{ .emit_null_optional_fields = false });
        }
    };
    const Probe = struct {
        threadlocal var scope_path: []const u8 = "";
        threadlocal var held: ?Io.Dir = null;
        threadlocal var scope_opens: usize = 0;
        threadlocal var settings_stats: usize = 0;
        threadlocal var manifests: usize = 0;
        threadlocal var project_roots: usize = 0;
        threadlocal var palette_stats: [3]usize = .{ 0, 0, 0 };

        fn reset(path: []const u8) void {
            scope_path = path;
            held = null;
            scope_opens = 0;
            settings_stats = 0;
            manifests = 0;
            project_roots = 0;
            palette_stats = .{ 0, 0, 0 };
        }
        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (std.mem.eql(u8, std.fs.path.basename(path), "owned-project")) project_roots += 1;
            const opened = try std.testing.io.vtable.dirOpenDir(userdata, dir, path, options);
            if (std.mem.eql(u8, path, scope_path)) {
                scope_opens += 1;
                held = opened;
            } else if (held) |old| {
                if (old.handle == opened.handle) held = null;
            }
            return opened;
        }
        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            const leaf = std.fs.path.basename(path);
            if (std.mem.eql(u8, leaf, "package.json")) manifests += 1;
            for ([_][]const u8{ "first.json", "second.json", "other.json" }, 0..) |name, index| {
                if (std.mem.eql(u8, name, leaf)) palette_stats[index] += 1;
            }
            if (held) |owner| {
                if (owner.handle == dir.handle and std.mem.eql(u8, path, "settings.json")) settings_stats += 1;
            }
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, options);
        }
        fn expectProjectSettings() !void {
            try std.testing.expectEqual(@as(usize, 1), scope_opens);
            try std.testing.expectEqual(@as(usize, 1), settings_stats);
        }
    };

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = std.heap.ArenaAllocator.init(t.allocator);
    defer fixture.deinit();
    const a = fixture.allocator();
    for ([_][]const u8{ "work/.pi/selected", "work/owned-project/palettes", "profile/owned-personal/palettes" }) |path|
        try tmp.dir.createDirPath(plain, path);
    const project = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const project_settings = try std.fs.path.join(a, &.{ project, ".pi" });
    const project_row: packages.Package = .{
        .name = "palette-project-fixture",
        .path = try tmp.dir.realPathFileAlloc(plain, "work/owned-project", a),
    };
    const personal_row: packages.Package = .{
        .name = "palette-personal-fixture",
        .path = try tmp.dir.realPathFileAlloc(plain, "profile/owned-personal", a),
    };
    try tmp.dir.writeFile(plain, .{
        .sub_path = "work/.pi/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{project_row}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{personal_row}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "work/owned-project/package.json",
        .data = "{\"name\":\"palette-project-fixture\",\"pi\":{\"themes\":[\"palettes/first.json\",\"palettes/second.json\",\"palettes/other.json\"]}}",
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/owned-personal/package.json",
        .data = "{\"name\":\"palette-personal-fixture\",\"pi\":{\"themes\":[\"palettes/personal.json\"]}}",
    });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/selected/local.json", .data = "{\"name\":\"local-choice\",\"colors\":{\"accent\":56}}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/owned-project/palettes/first.json", .data = "{\"name\":\"project-choice\",\"colors\":{\"accent\":27}}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/owned-project/palettes/second.json", .data = "{\"name\":\"project-choice\",\"colors\":{\"accent\":47}}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/owned-project/palettes/other.json", .data = "{\"name\":\"project-other\",\"colors\":{\"accent\":37}}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/owned-personal/palettes/personal.json", .data = "{\"name\":\"personal-choice\",\"colors\":{\"accent\":29}}" });

    const settings_path = "work/.pi/settings.json";
    const project_source = "./owned-project";
    const first = try Fixture.settings(a, project_source, &.{"palettes/first.json"}, null);
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = first });
    var table = plain.vtable.*;
    table.dirOpenDir = Probe.openDir;
    table.dirStatFile = Probe.stat;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer Probe.reset("");

    const options: Snapshot.Options = .{
        .agent_dir = profile,
        .project_dir = project,
        .paths = &.{},
        .disabled = false,
        .package_themes = true,
        .project_package_palette_filters = true,
    };
    Probe.reset(project_settings);
    var initial = try Snapshot.init(t.allocator, io, options);
    defer initial.deinit();
    try initial.registry.select("local-choice");
    try t.expectEqualStrings("\x1b[38;5;56m", initial.registry.get().accent);
    try t.expect(initial.registry.index("personal-choice") != null);
    try t.expect(initial.registry.index("project-other") == null);
    try initial.registry.select("project-choice");
    try t.expectEqualStrings("\x1b[38;5;27m", initial.registry.get().accent);
    try t.expect(Probe.palette_stats[0] > 0);
    try t.expectEqual(@as(usize, 0), Probe.palette_stats[1]);
    try t.expectEqual(@as(usize, 0), Probe.palette_stats[2]);
    try Probe.expectProjectSettings();

    const second = try Fixture.settings(a, project_source, &.{"palettes/second.json"}, null);
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = second });
    Probe.reset(project_settings);
    var refreshed = try initial.reload(io);
    defer refreshed.deinit();
    try t.expectEqualStrings("project-choice", refreshed.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;47m", refreshed.registry.get().accent);
    try t.expectEqual(@as(usize, 0), Probe.palette_stats[0]);
    try t.expect(Probe.palette_stats[1] > 0);
    try t.expectEqual(@as(usize, 0), Probe.palette_stats[2]);
    try Probe.expectProjectSettings();

    try tmp.dir.writeFile(plain, .{
        .sub_path = settings_path,
        .data = "{\"packages\":[{\"source\":\"./owned-project\",\"themes\":[false]}]}",
    });
    Probe.reset(project_settings);
    try t.expectError(error.InvalidPackagePaletteFilter, refreshed.reload(io));
    try t.expectEqual(@as(usize, 0), Probe.manifests);
    try t.expectEqualStrings("\x1b[38;5;47m", refreshed.registry.get().accent);

    const personal_source = try std.fmt.allocPrint(a, "path:{s}", .{personal_row.path});
    const outside = try Fixture.settings(a, personal_source, &.{"palettes/personal.json"}, null);
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = outside });
    Probe.reset(project_settings);
    try t.expectError(error.UnregisteredProjectPackageMemberSource, refreshed.reload(io));
    try t.expectEqual(@as(usize, 0), Probe.manifests);
    try t.expectEqualStrings("\x1b[38;5;47m", refreshed.registry.get().accent);

    const empty = try Fixture.settings(a, project_source, &.{}, null);
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = empty });
    Probe.reset(project_settings);
    var narrowed = try Snapshot.init(t.allocator, io, options);
    defer narrowed.deinit();
    try t.expect(narrowed.registry.index("project-choice") == null);
    try t.expect(narrowed.registry.index("local-choice") != null);
    try t.expect(narrowed.registry.index("personal-choice") != null);
    try t.expect(Probe.manifests > 0);
    try t.expectEqual(@as(usize, 0), Probe.project_roots);
    try t.expectEqual([3]usize{ 0, 0, 0 }, Probe.palette_stats);

    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = first });
    var limited = options;
    limited.project_package_palette_filters = false;
    Probe.reset(project_settings);
    var package_only = try Snapshot.init(t.allocator, io, limited);
    defer package_only.deinit();
    try t.expect(package_only.registry.index("project-other") != null);
    try t.expect(Probe.palette_stats[0] > 0 and Probe.palette_stats[1] > 0 and Probe.palette_stats[2] > 0);
    try Probe.expectProjectSettings();

    limited = options;
    limited.package_themes = false;
    Probe.reset(project_settings);
    var filters_only = try Snapshot.init(t.allocator, io, limited);
    defer filters_only.deinit();
    try t.expect(filters_only.registry.index("project-choice") == null);
    try t.expect(filters_only.registry.index("local-choice") != null);
    try t.expectEqual(@as(usize, 0), Probe.manifests);

    limited = options;
    limited.project_dir = null;
    Probe.reset(project_settings);
    var untrusted = try Snapshot.init(t.allocator, io, limited);
    defer untrusted.deinit();
    try t.expect(untrusted.registry.index("project-choice") == null);
    try t.expect(untrusted.registry.index("personal-choice") != null);
    try t.expectEqual(@as(usize, 0), Probe.scope_opens);

    limited = options;
    limited.disabled = true;
    Probe.reset(project_settings);
    var disabled = try Snapshot.init(t.allocator, io, limited);
    defer disabled.deinit();
    try t.expect(disabled.registry.index("project-choice") == null);
    try t.expectEqual(@as(usize, 0), Probe.scope_opens);
    try t.expectEqual(@as(usize, 0), Probe.manifests);

    const plan: package_selection.RegisteredPlan = .{ .project = &.{project_row}, .user = &.{personal_row} };
    const palette_only = try std.json.parseFromSlice(Value, a, first, .{});
    defer palette_only.deinit();
    try t.expectError(error.UnsupportedProjectPackageMemberField, package_selection.projectPoliciesFromSettings(a, palette_only.value, project, plan));
    const unchanged = try package_selection.projectPoliciesFromSettingsWithPalettes(a, palette_only.value, project, plan);
    try t.expectEqual(@as(usize, 0), unchanged.installed.len);
    const mixed = try Fixture.settings(a, project_source, &.{"palettes/first.json"}, &.{"prompts/picked.md"});
    const typed = try std.json.parseFromSlice(Value, a, mixed, .{});
    defer typed.deinit();
    const projected = try package_selection.projectPoliciesFromSettingsWithPalettes(a, typed.value, project, plan);
    try t.expectEqual(@as(usize, 1), projected.installed.len);
    try t.expectEqualStrings(project_row.path, projected.installed[0].path);
    try t.expect(projected.installed[0].filters.skills == null);
    try t.expectEqualStrings("prompts/picked.md", projected.installed[0].filters.prompts.?[0]);
}

test "profile package objects narrow only declared palettes before member I/O" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var fixed: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = fixed[0..try tmp.dir.realPath(io, &fixed)];
    const profile = try std.fs.path.join(a, &.{ cwd, "profile" });
    const project = try std.fs.path.join(a, &.{ cwd, "project" });
    const root = try std.fs.path.join(a, &.{ profile, "pkg" });
    try tmp.dir.createDirPath(io, "profile/pkg/palettes");
    try tmp.dir.createDirPath(io, "project/.pi");
    const registered = packages.Package{ .name = "fictional-package", .path = root };
    try tmp.dir.writeFile(io, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{registered}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "profile/pkg/package.json",
        .data = "{\"name\":\"fictional-package\",\"pi\":{\"themes\":[\"palettes/keep.json\",\"palettes/denied.json\"]}}",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/pkg/palettes/keep.json", .data = "{\"name\":\"owned-keep\",\"colors\":{\"accent\":23}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/pkg/palettes/denied.json", .data = "denied declaration must not be read" });
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/pkg/palettes/undeclared.json", .data = "not in manifest; never open" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "profile/settings.json",
        .data = "{\"packages\":[{\"source\":\"./pkg\",\"skills\":[],\"themes\":[\"./palettes/keep.json\",\"palettes/undeclared.json\"]}]}",
    });
    var opts = Snapshot.Options{ .agent_dir = profile, .project_dir = null, .paths = &.{}, .disabled = false, .package_themes = true };
    var filtered = try Snapshot.init(gpa, io, opts);
    defer filtered.deinit();
    try filtered.registry.select("owned-keep");
    try t.expectEqualStrings("\x1b[38;5;23m", filtered.registry.get().accent);
    try t.expect(filtered.registry.index("owned-legacy") == null);

    // An existing string entry still admits every declared palette.
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/pkg/palettes/denied.json", .data = "{\"name\":\"owned-legacy\",\"colors\":{\"accent\":24}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/settings.json", .data = "{\"packages\":[\"./pkg\"]}" });
    var legacy = try filtered.reload(io);
    defer legacy.deinit();
    try t.expect(legacy.registry.index("owned-legacy") != null);
    try t.expectEqualStrings("owned-keep", legacy.registry.get().name);

    try tmp.dir.writeFile(io, .{ .sub_path = "profile/pkg/package.json", .data = "manifest must not open for an empty filter" });
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/settings.json", .data = "{\"packages\":[{\"source\":\"./pkg\",\"themes\":[]}]}" });
    var empty = try filtered.reload(io);
    defer empty.deinit();
    try t.expect(empty.registry.index("owned-keep") == null);
    try t.expectEqualStrings("dark", empty.registry.get().name);

    // A trusted whole-identity tombstone wins before the personal filter.
    var tombstone = registered;
    tombstone.skills_enabled = false;
    tombstone.prompts_enabled = false;
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/.pi/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{tombstone}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "profile/settings.json",
        .data = "{\"packages\":[{\"source\":\"./pkg\",\"themes\":[\"palettes/keep.json\"]}]}",
    });
    opts.project_dir = project;
    var trusted = try Snapshot.init(gpa, io, opts);
    defer trusted.deinit();
    try t.expect(trusted.registry.index("owned-keep") == null);

    try t.expectError(error.InvalidPackagePalettePath, package_selection.parse(gpa, "{\"packages\":[{\"source\":\"./pkg\",\"themes\":[\"palettes/*.json\"]}]}", profile));
    try t.expectError(error.UnsupportedPackageSelectionField, package_selection.parse(gpa, "{\"packages\":[{\"source\":\"./pkg\",\"extensions\":[]}]}", profile));
}

test "registered empty pi conventional palette eligibility uses all held typed policies and reloads atomically" {
    const t = std.testing;
    const plain = t.io;
    const Probe = struct {
        threadlocal var project_stats: usize = 0;
        threadlocal var personal_stats: usize = 0;
        threadlocal var hidden_stats: usize = 0;
        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            const leaf = std.fs.path.basename(path);
            if (std.mem.eql(u8, leaf, "registered-project.json")) project_stats += 1;
            if (std.mem.eql(u8, leaf, "registered-personal.json")) personal_stats += 1;
            if (std.mem.eql(u8, leaf, ".hidden.json") or std.mem.eql(u8, leaf, "nested.json")) hidden_stats += 1;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, options);
        }
        fn reset() void {
            project_stats = 0;
            personal_stats = 0;
            hidden_stats = 0;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    for ([_][]const u8{ "work/.pi", "work/empty-project/themes/nested", "profile/empty-personal/themes" }) |path|
        try tmp.dir.createDirPath(plain, path);
    const project = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const project_rows = [_]packages.Package{.{
        .name = "empty-project",
        .path = try tmp.dir.realPathFileAlloc(plain, "work/empty-project", a),
    }};
    const personal_rows = [_]packages.Package{.{
        .name = "empty-personal",
        .path = try tmp.dir.realPathFileAlloc(plain, "profile/empty-personal", a),
    }};
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/packages.json", .data = try std.json.Stringify.valueAlloc(a, project_rows, .{ .emit_null_optional_fields = false }) });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/packages.json", .data = try std.json.Stringify.valueAlloc(a, personal_rows, .{ .emit_null_optional_fields = false }) });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/empty-project/package.json", .data = "{\"name\":\"empty-project\",\"pi\":{}}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/empty-personal/package.json", .data = "{\"name\":\"empty-personal\",\"pi\":{}}" });
    const project_file = "work/empty-project/themes/registered-project.json";
    const personal_file = "profile/empty-personal/themes/registered-personal.json";
    try tmp.dir.writeFile(plain, .{ .sub_path = project_file, .data = "{\"name\":\"discovered-project\",\"colors\":{\"accent\":29}}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = personal_file, .data = "{\"name\":\"discovered-personal\",\"colors\":{\"accent\":37}}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/empty-project/themes/.hidden.json", .data = "must not parse" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/empty-project/themes/nested/nested.json", .data = "must not parse" });
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer Probe.reset();
    var opts = Snapshot.Options{ .agent_dir = profile, .project_dir = project, .paths = &.{}, .disabled = false };
    Probe.reset();
    var off = try Snapshot.init(t.allocator, io, opts);
    defer off.deinit();
    try t.expect(off.registry.index("discovered-project") == null and off.registry.index("discovered-personal") == null);
    try t.expectEqual(@as(usize, 0), Probe.project_stats + Probe.personal_stats);
    opts.project_dir = null;
    opts.package_themes = true;
    Probe.reset();
    var untrusted = try Snapshot.init(t.allocator, io, opts);
    defer untrusted.deinit();
    try t.expect(untrusted.registry.index("discovered-project") == null);
    try t.expect(untrusted.registry.index("discovered-personal") != null);
    try t.expectEqual(@as(usize, 0), Probe.project_stats);
    opts.project_dir = project;
    opts.project_package_palette_filters = true;
    Probe.reset();
    var initial = try Snapshot.init(t.allocator, io, opts);
    defer initial.deinit();
    try initial.registry.select("discovered-project");
    try t.expectEqualStrings("\x1b[38;5;29m", initial.registry.get().accent);
    try t.expect(initial.registry.index("discovered-personal") != null);
    try t.expect(Probe.project_stats > 0 and Probe.personal_stats > 0);
    try t.expectEqual(@as(usize, 0), Probe.hidden_stats);

    try tmp.dir.writeFile(plain, .{ .sub_path = project_file, .data = "{\"name\":\"discovered-project\",\"colors\":{\"accent\":47}}" });
    var changed = try initial.reload(io);
    defer changed.deinit();
    try t.expectEqualStrings("discovered-project", changed.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;47m", changed.registry.get().accent);
    try tmp.dir.writeFile(plain, .{ .sub_path = project_file, .data = "{\"name\":\"discovered-project\",\"colors\":{\"accent\":\"\\u001b[2J\"}}" });
    try t.expectError(error.InvalidColor, changed.reload(io));
    try t.expectEqualStrings("discovered-project", changed.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;47m", changed.registry.get().accent);
    try tmp.dir.writeFile(plain, .{ .sub_path = personal_file, .data = "also must not parse when typed" });

    for ([_][]const u8{
        "{\"packages\":[{\"source\":\"./empty-project\",\"skills\":[]}]}",
        "{\"packages\":[{\"source\":\"./empty-project\",\"prompts\":[\"prompts/allowed.md\"]}]}",
        "{\"packages\":[{\"source\":\"./empty-project\",\"themes\":[]}]}",
    }, 0..) |project_policy, i| {
        try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/settings.json", .data = project_policy });
        const personal_policy = ([_][]const u8{
            "{\"packages\":[{\"source\":\"./empty-personal\",\"prompts\":[]}]}",
            "{\"packages\":[{\"source\":\"./empty-personal\",\"skills\":[\"skills/allowed.md\"]}]}",
            "{\"packages\":[{\"source\":\"./empty-personal\",\"themes\":[]}]}",
        })[i];
        try tmp.dir.writeFile(plain, .{ .sub_path = "profile/settings.json", .data = personal_policy });
        Probe.reset();
        var withheld = try changed.reload(io);
        defer withheld.deinit();
        try t.expect(withheld.registry.index("discovered-project") == null and withheld.registry.index("discovered-personal") == null);
        try t.expectEqual(@as(usize, 0), Probe.project_stats + Probe.personal_stats + Probe.hidden_stats);
    }

    // The same raw project declarations stay inert without the existing
    // project-filter opt-in. Personal typed policy remains independently active.
    var standalone_opts = opts;
    standalone_opts.project_package_palette_filters = false;
    try tmp.dir.writeFile(plain, .{ .sub_path = project_file, .data = "{\"name\":\"discovered-project\",\"colors\":{\"accent\":47}}" });
    for ([_][]const u8{
        "{\"packages\":[{\"source\":\"./empty-project\",\"skills\":[]}]}",
        "{\"packages\":[{\"source\":\"./empty-project\",\"prompts\":[\"prompts/allowed.md\"]}]}",
        "{\"packages\":[{\"source\":\"./empty-project\",\"themes\":[]}]}",
    }) |inactive_policy| {
        try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/settings.json", .data = inactive_policy });
        Probe.reset();
        var standalone = try Snapshot.init(t.allocator, io, standalone_opts);
        defer standalone.deinit();
        try standalone.registry.select("discovered-project");
        try t.expectEqualStrings("\x1b[38;5;47m", standalone.registry.get().accent);
        try t.expect(standalone.registry.index("discovered-personal") == null);
        try t.expect(Probe.project_stats > 0);
        try t.expectEqual(@as(usize, 0), Probe.personal_stats + Probe.hidden_stats);
    }
    try tmp.dir.writeFile(plain, .{ .sub_path = project_file, .data = "{\"name\":\"discovered-project\",\"colors\":{\"accent\":\"\\u001b[2J\"}}" });

    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/settings.json", .data = "{}" });
    const personal_key = try std.fmt.allocPrint(a, "path:{s}", .{personal_rows[0].path});
    const Delta = struct { source: []const u8, autoload: bool = false, prompts: []const []const u8 = &.{"-prompts/blocked.md"} };
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/settings.json", .data = try std.json.Stringify.valueAlloc(a, .{ .packages = [_]Delta{.{ .source = personal_key }} }, .{}) });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/empty-project/themes/.ignore", .data = "*" });
    Probe.reset();
    var held = try changed.reload(io);
    defer held.deinit();
    try t.expect(held.registry.index("discovered-project") == null and held.registry.index("discovered-personal") == null);
    try t.expectEqual(@as(usize, 0), Probe.project_stats + Probe.personal_stats + Probe.hidden_stats);
    try t.expectEqualStrings("\x1b[38;5;47m", changed.registry.get().accent);
}

test "retained personal palette subtraction preserves eligible limits and last good" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const package_dir = "profile/typed-personal-root";
    const manifest_path = package_dir ++ "/package.json";
    const removed_path = package_dir ++ "/palettes/delta-remove.json";
    const retained_path = package_dir ++ "/palettes/delta-keep.json";
    const owner_settings = "profile/settings.json";
    const project_settings = "work/.pi/settings.json";
    const project_registry = "work/.pi/packages.json";
    const manifest = "{\"name\":\"typed-personal-palette\",\"pi\":{\"themes\":[\"palettes/delta-remove.json\",\"palettes/delta-keep.json\"]}}";
    const removed = "{\"name\":\"delta-remove\",\"colors\":{\"accent\":45}}";
    const retained = "{\"name\":\"delta-keep\",\"colors\":{\"accent\":71}}";

    const Probe = struct {
        threadlocal var package_roots: usize = 0;
        threadlocal var manifests: usize = 0;
        threadlocal var removed_stats: usize = 0;
        threadlocal var retained_stats: usize = 0;

        fn reset() void {
            package_roots = 0;
            manifests = 0;
            removed_stats = 0;
            retained_stats = 0;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            const leaf = std.fs.path.basename(path);
            if (std.mem.eql(u8, leaf, "typed-personal-root")) package_roots += 1;
            if (std.mem.eql(u8, leaf, "package.json")) manifests += 1;
            if (std.mem.eql(u8, leaf, "delta-remove.json")) removed_stats += 1;
            if (std.mem.eql(u8, leaf, "delta-keep.json")) retained_stats += 1;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, options);
        }

        fn none() !void {
            try t.expectEqual(@as(usize, 0), package_roots);
            try t.expectEqual(@as(usize, 0), manifests);
            try t.expectEqual(@as(usize, 0), removed_stats);
            try t.expectEqual(@as(usize, 0), retained_stats);
        }
    };
    const Fixture = struct {
        fn delta(alloc: Allocator, key: []const u8, members: anytype) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .packages = .{.{ .source = key, .autoload = false, .themes = members }},
            }, .{});
        }
    };

    try tmp.dir.createDirPath(plain, package_dir ++ "/palettes");
    try tmp.dir.createDirPath(plain, "work/.pi");
    const owned_root = try tmp.dir.realPathFileAlloc(plain, package_dir, a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const project = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const source = try std.fmt.allocPrint(a, "path:{s}", .{owned_root});
    const reg: packages.Package = .{ .name = "typed-personal-palette", .path = owned_root };
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{reg}, .{ .emit_null_optional_fields = false });
    const inherited = try std.json.Stringify.valueAlloc(a, .{
        .packages = .{.{ .source = source, .themes = [_][]const u8{ "palettes/delta-remove.json", "palettes/delta-keep.json" } }},
    }, .{});
    const partial = try Fixture.delta(a, source, [_][]const u8{"-./palettes/delta-remove.json"});
    const complete = try Fixture.delta(a, source, [_][]const u8{ "-palettes/delta-remove.json", "-palettes/delta-keep.json" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/packages.json", .data = registry });
    try tmp.dir.writeFile(plain, .{ .sub_path = owner_settings, .data = inherited });
    try tmp.dir.writeFile(plain, .{ .sub_path = project_settings, .data = partial });
    try tmp.dir.writeFile(plain, .{ .sub_path = manifest_path, .data = manifest });
    try tmp.dir.writeFile(plain, .{ .sub_path = removed_path, .data = removed });
    try tmp.dir.writeFile(plain, .{ .sub_path = retained_path, .data = retained });

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer Probe.reset();
    var opts: Snapshot.Options = .{ .agent_dir = profile, .project_dir = project, .paths = &.{}, .disabled = false, .package_themes = true };

    // The new rule is still inactive without both old opt-ins or project trust.
    var package_only = try Snapshot.init(t.allocator, io, opts);
    defer package_only.deinit();
    try t.expect(package_only.registry.index("delta-remove") != null);
    try t.expect(package_only.registry.index("delta-keep") != null);
    opts.project_package_palette_filters = true;
    opts.project_dir = null;
    var untrusted = try Snapshot.init(t.allocator, io, opts);
    defer untrusted.deinit();
    try t.expect(untrusted.registry.index("delta-remove") != null);
    try t.expect(untrusted.registry.index("delta-keep") != null);
    opts.project_dir = project;
    opts.package_themes = false;
    Probe.reset();
    var filter_only = try Snapshot.init(t.allocator, io, opts);
    defer filter_only.deinit();
    try t.expect(filter_only.registry.index("delta-keep") == null);
    try Probe.none();
    opts.package_themes = true;

    try tmp.dir.writeFile(plain, .{ .sub_path = removed_path, .data = "A denied ordinary palette must not be read." });
    Probe.reset();
    var active = try Snapshot.init(t.allocator, io, opts);
    defer active.deinit();
    try active.registry.select("delta-keep");
    try t.expect(active.registry.index("delta-remove") == null);
    try t.expectEqualStrings("\x1b[38;5;71m", active.registry.get().accent);
    try t.expect(Probe.package_roots > 0 and Probe.manifests > 0 and Probe.retained_stats > 0);
    try t.expectEqual(@as(usize, 0), Probe.removed_stats);

    // Policy errors never replace the live colors or touch package contents.
    try tmp.dir.writeFile(plain, .{ .sub_path = project_settings, .data = try Fixture.delta(a, source, true) });
    Probe.reset();
    try t.expectError(error.InvalidPackagePaletteFilter, active.reloadForOwnerDepth(io));
    try Probe.none();
    try t.expectEqualStrings("delta-keep", active.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;71m", active.registry.get().accent);

    try tmp.dir.writeFile(plain, .{ .sub_path = project_settings, .data = complete });
    try tmp.dir.writeFile(plain, .{ .sub_path = manifest_path, .data = "A fully excluded package manifest must not be read." });
    Probe.reset();
    var exhausted = try active.reload(io);
    defer exhausted.deinit();
    try Probe.none();
    try t.expect(exhausted.registry.index("delta-keep") == null and exhausted.registry.index("delta-remove") == null);

    // A project registry winner shadows the whole personal row as before.
    var shadow = reg;
    shadow.skills_enabled = false;
    shadow.prompts_enabled = false;
    try tmp.dir.writeFile(plain, .{ .sub_path = project_registry, .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{shadow}, .{ .emit_null_optional_fields = false }) });
    Probe.reset();
    try t.expectError(error.UnsupportedProjectPackageMemberField, active.reload(io));
    try Probe.none();
    try tmp.dir.writeFile(plain, .{ .sub_path = project_registry, .data = "[]" });
    try tmp.dir.writeFile(plain, .{ .sub_path = owner_settings, .data = "{}" });
    Probe.reset();
    try t.expectError(error.ProjectPackageDeltaRequiresTypedMembers, active.reload(io));
    try Probe.none();
    try tmp.dir.writeFile(plain, .{ .sub_path = owner_settings, .data = "{\"packages\":[]}" });
    Probe.reset();
    try t.expectError(error.UnboundPersonalPackageDelta, active.reload(io));
    try Probe.none();
    try t.expectEqualStrings("delta-keep", active.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;71m", active.registry.get().accent);

    // At the existing source cap, only the narrowed allowlist can make all
    // eligible roots fit. These other roots have ordinary empty declarations.
    try tmp.dir.writeFile(plain, .{ .sub_path = owner_settings, .data = inherited });
    var other_packages: [32]packages.Package = undefined;
    for (&other_packages, 0..) |*row, index| {
        const name = try std.fmt.allocPrint(a, "capacity-palette-{d}", .{index});
        const relative = try std.fs.path.join(a, &.{ "work", name });
        try tmp.dir.createDirPath(plain, relative);
        row.* = .{ .name = name, .path = try tmp.dir.realPathFileAlloc(plain, relative, a) };
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fs.path.join(a, &.{ relative, "package.json" }),
            .data = try std.json.Stringify.valueAlloc(a, .{ .name = name, .pi = .{ .themes = [_][]const u8{} } }, .{}),
        });
    }
    try tmp.dir.writeFile(plain, .{ .sub_path = project_registry, .data = try std.json.Stringify.valueAlloc(a, other_packages, .{ .emit_null_optional_fields = false }) });
    Probe.reset();
    var at_cap = try active.reload(io);
    defer at_cap.deinit();
    try t.expect(Probe.manifests > 0);
    try t.expectEqual(@as(usize, 0), Probe.package_roots);
    try t.expectEqual(@as(usize, 0), Probe.removed_stats);
    try t.expectEqual(@as(usize, 0), Probe.retained_stats);
    try t.expect(at_cap.registry.index("delta-keep") == null);

    try tmp.dir.writeFile(plain, .{ .sub_path = project_settings, .data = try Fixture.delta(a, source, [_][]const u8{}) });
    Probe.reset();
    try t.expectError(error.TooManyPackagePaletteSources, active.reload(io));
    try Probe.none();
    try t.expectEqualStrings("delta-keep", active.registry.get().name);
}

test "configured and registered owner palettes reload from the same held settings generation" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Probe = struct {
        const CaptureMode = enum { captured, late_only };
        threadlocal var mode: CaptureMode = .captured;
        threadlocal var owner: ?Io.Dir = null;
        threadlocal var settings: usize = 0;
        threadlocal var held_registry: usize = 0;
        threadlocal var legacy_registry: usize = 0;
        threadlocal var member: []const u8 = "";

        fn begin(next: CaptureMode, named_member: []const u8) void {
            mode = next;
            owner = null;
            settings = 0;
            held_registry = 0;
            legacy_registry = 0;
            member = named_member;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            const leaf = std.fs.path.basename(path);
            if (std.mem.eql(u8, path, "settings.json")) {
                if (opts.follow_symlinks or dir.handle == Io.Dir.cwd().handle) return error.AccessDenied;
                settings += 1;
                if (mode == .captured) {
                    if (settings != 1) return error.AccessDenied;
                    owner = dir;
                } else if (settings == 1) return error.FileNotFound;
            }
            if (std.mem.eql(u8, leaf, "packages.json")) {
                if (opts.follow_symlinks) return error.AccessDenied;
                if (mode == .captured) {
                    const expected = owner orelse return error.AccessDenied;
                    if (dir.handle != expected.handle or !std.mem.eql(u8, path, "packages.json")) return error.AccessDenied;
                    held_registry += 1;
                } else {
                    if (dir.handle != Io.Dir.cwd().handle or !std.fs.path.isAbsolute(path)) return error.AccessDenied;
                    legacy_registry += 1;
                }
            }
            if ((std.mem.eql(u8, leaf, "pkg-first.json") or std.mem.eql(u8, leaf, "pkg-second.json")) and
                !std.mem.eql(u8, leaf, member)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn expectReads(owner_settings: usize, held: usize, legacy: usize) !void {
            try t.expectEqual(owner_settings, settings);
            try t.expectEqual(held, held_registry);
            try t.expectEqual(legacy, legacy_registry);
        }
    };

    try tmp.dir.createDirPath(plain, "profile/configured");
    try tmp.dir.createDirPath(plain, "profile/pkg/palettes");
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const root = try tmp.dir.realPathFileAlloc(plain, "profile/pkg", a);
    const row: packages.Package = .{ .name = "fictional-palette-owner", .path = root };
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{row}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/pkg/package.json",
        .data = "{\"name\":\"fictional-palette-owner\",\"pi\":{\"themes\":[\"palettes/pkg-first.json\",\"palettes/pkg-second.json\"]}}",
    });
    for ([_]struct { file: []const u8, name: []const u8, accent: u8 }{
        .{ .file = "profile/configured/local-first.json", .name = "captured-local", .accent = 31 },
        .{ .file = "profile/configured/local-second.json", .name = "captured-local", .accent = 32 },
        .{ .file = "profile/pkg/palettes/pkg-first.json", .name = "captured-package", .accent = 41 },
        .{ .file = "profile/pkg/palettes/pkg-second.json", .name = "captured-package", .accent = 42 },
    }) |entry| {
        const payload = try std.json.Stringify.valueAlloc(a, .{ .name = entry.name, .colors = .{ .accent = entry.accent } }, .{});
        try tmp.dir.writeFile(plain, .{ .sub_path = entry.file, .data = payload });
    }

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer Probe.begin(.captured, "");
    const opts: Snapshot.Options = .{ .agent_dir = profile, .project_dir = null, .paths = &.{}, .disabled = false, .package_themes = true };
    const settings = "profile/settings.json";
    const first = "{\"themes\":[\"configured/local-first.json\"],\"packages\":[{\"source\":\"./pkg\",\"themes\":[\"palettes/pkg-first.json\"]}]}";
    const second = "{\"themes\":[\"configured/local-second.json\"],\"packages\":[{\"source\":\"./pkg\",\"themes\":[\"palettes/pkg-second.json\"]}]}";
    try tmp.dir.writeFile(plain, .{ .sub_path = settings, .data = first });

    // An optional first absence still uses the old late personal policy, without a configured palette.
    Probe.begin(.late_only, "pkg-first.json");
    var legacy = try Snapshot.init(t.allocator, io, opts);
    defer legacy.deinit();
    try Probe.expectReads(2, 0, 1);
    try t.expect(legacy.registry.index("captured-local") == null);
    try legacy.registry.select("captured-package");
    try t.expectEqualStrings("\x1b[38;5;41m", legacy.registry.get().accent);

    // The observer refuses a duplicate settings request without changing any file mid-load.
    Probe.begin(.captured, "pkg-first.json");
    var current = try Snapshot.init(t.allocator, io, opts);
    defer current.deinit();
    try Probe.expectReads(1, 1, 0);
    try current.registry.select("captured-local");
    try t.expectEqualStrings("\x1b[38;5;31m", current.registry.get().accent);
    try current.registry.select("captured-package");
    try t.expectEqualStrings("\x1b[38;5;41m", current.registry.get().accent);

    try tmp.dir.writeFile(plain, .{ .sub_path = settings, .data = second });
    Probe.begin(.captured, "pkg-second.json");
    var next = try current.reload(io);
    defer next.deinit();
    try Probe.expectReads(1, 1, 0);
    try t.expectEqualStrings("captured-package", next.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;42m", next.registry.get().accent);
    const local_index = next.registry.index("captured-local") orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("\x1b[38;5;32m", next.registry.items.items[local_index].accent);

    try tmp.dir.writeFile(plain, .{
        .sub_path = settings,
        .data = "{\"themes\":[\"configured/local-first.json\"],\"packages\":[{\"source\":\"./pkg\",\"themes\":[\"palettes/*.json\"]}]}",
    });
    Probe.begin(.captured, "");
    try t.expectError(error.InvalidPackagePalettePath, next.reload(io));
    try Probe.expectReads(1, 1, 0);
    try t.expectEqualStrings("captured-package", next.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;42m", next.registry.get().accent);
    try t.expectEqualStrings("\x1b[38;5;32m", next.registry.items.items[local_index].accent);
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

test "top-level theme rules precede automatic payloads and keep batch limits and last good" {
    const t = std.testing;
    const plain = t.io;
    const Probe = struct {
        const leaves = [_][]const u8{
            "project-drop.json", "project-glob.json", "project-keep.json", "stable.json", "cap-0.json", "personal-denied.json",
        };
        threadlocal var stats: [leaves.len]usize = [_]usize{0} ** leaves.len;
        threadlocal var opens: [leaves.len]usize = [_]usize{0} ** leaves.len;
        threadlocal var profile_base: []const u8 = "";
        threadlocal var project_base: []const u8 = "";
        threadlocal var profile_dir: ?Io.Dir = null;
        threadlocal var project_dir: ?Io.Dir = null;
        threadlocal var profile_reads: usize = 0;
        threadlocal var project_reads: usize = 0;
        const ProfileMode = enum { normal, initially_absent, fail };
        threadlocal var profile_mode: ProfileMode = .normal;
        threadlocal var same_owner_registry: usize = 0;
        threadlocal var legacy_personal_registry: usize = 0;
        threadlocal var manifest_stats: usize = 0;
        threadlocal var settings_before_project_payloads: bool = true;

        fn reset(profile: []const u8, project: []const u8) void {
            @memset(&stats, 0);
            @memset(&opens, 0);
            profile_base = profile;
            project_base = project;
            profile_dir = null;
            project_dir = null;
            profile_reads = 0;
            project_reads = 0;
            profile_mode = .normal;
            same_owner_registry = 0;
            legacy_personal_registry = 0;
            manifest_stats = 0;
            settings_before_project_payloads = true;
        }

        fn slot(path: []const u8) ?usize {
            const leaf = std.fs.path.basename(path);
            for (leaves, 0..) |name, i| {
                if (std.mem.eql(u8, name, leaf)) return i;
            }
            return null;
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            const opened = try std.testing.io.vtable.dirOpenDir(userdata, dir, path, opts);
            if (profile_dir) |profile| {
                if (profile.handle == opened.handle) profile_dir = null;
            }
            if (project_dir) |project| {
                if (project.handle == opened.handle) project_dir = null;
            }
            if (std.mem.eql(u8, path, profile_base)) profile_dir = opened;
            if (std.mem.eql(u8, path, project_base)) project_dir = opened;
            return opened;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (slot(path)) |i| stats[i] += 1;
            const leaf = std.fs.path.basename(path);
            if (std.mem.eql(u8, leaf, "package.json")) manifest_stats += 1;
            if (std.mem.eql(u8, leaf, "packages.json")) {
                if (std.fs.path.dirname(path)) |parent| {
                    if (std.mem.eql(u8, parent, profile_base)) legacy_personal_registry += 1;
                }
            }
            if (profile_dir) |scope| {
                if (scope.handle == dir.handle) {
                    if (std.mem.eql(u8, path, "settings.json")) {
                        profile_reads += 1;
                        if (profile_reads == 1) switch (profile_mode) {
                            .initially_absent => return error.FileNotFound,
                            .fail => return error.AccessDenied,
                            .normal => {},
                        };
                    }
                    if (std.mem.eql(u8, path, "packages.json")) same_owner_registry += 1;
                }
            }
            if (project_dir) |scope| {
                if (scope.handle == dir.handle and std.mem.eql(u8, path, "settings.json")) project_reads += 1;
            }
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (slot(path)) |i| {
                opens[i] += 1;
                if (i < 4 and project_reads != 1) settings_before_project_payloads = false;
            }
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn unopened(i: usize) !void {
            try t.expectEqual(@as(usize, 0), stats[i]);
            try t.expectEqual(@as(usize, 0), opens[i]);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    for ([_][]const u8{
        "profile/themes", "profile/owned-package/palettes", "work/.pi/themes",   "work/.pi/declared-tints",
        "work/explicit",  "budget/.pi/themes",              "budget/.pi/extras",
    }) |path| try tmp.dir.createDirPath(plain, path);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const project = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const project_base = try std.fs.path.join(a, &.{ project, ".pi" });
    const project_settings = "work/.pi/settings.json";
    const package = packages.Package{
        .name = "personal-staged-palette",
        .path = try tmp.dir.realPathFileAlloc(plain, "profile/owned-package", a),
    };
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{package}, .{ .emit_null_optional_fields = false }),
    });
    const profile_settings = "profile/settings.json";
    const profile_filter = "{\"packages\":[{\"source\":\"./owned-package\",\"themes\":[\"palettes/personal-allowed.json\"]}]}";
    try tmp.dir.writeFile(plain, .{ .sub_path = profile_settings, .data = profile_filter });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/owned-package/package.json",
        .data = "{\"name\":\"personal-staged-palette\",\"pi\":{\"themes\":[\"palettes/personal-allowed.json\",\"palettes/personal-denied.json\"]}}",
    });
    const leaves = [_]struct { path: []const u8, title: []const u8, accent: u8 }{
        .{ .path = "profile/themes/profile-shared.json", .title = "shared-stage", .accent = 27 },
        .{ .path = "work/.pi/themes/project-drop.json", .title = "shared-stage", .accent = 47 },
        .{ .path = "work/.pi/themes/project-glob.json", .title = "glob-stage", .accent = 50 },
        .{ .path = "work/.pi/themes/project-keep.json", .title = "keep-stage", .accent = 52 },
        .{ .path = "work/.pi/themes/stable.json", .title = "stable-stage", .accent = 54 },
        .{ .path = "work/.pi/declared-tints/local.json", .title = "declared-stage", .accent = 55 },
        .{ .path = "work/explicit/manual.json", .title = "shared-stage", .accent = 89 },
        .{ .path = "profile/owned-package/palettes/personal-allowed.json", .title = "personal-stage", .accent = 43 },
        .{ .path = "profile/owned-package/palettes/personal-denied.json", .title = "personal-denied-stage", .accent = 45 },
    };
    for (leaves) |leaf| try tmp.dir.writeFile(plain, .{
        .sub_path = leaf.path,
        .data = try std.json.Stringify.valueAlloc(a, .{ .name = leaf.title, .colors = .{ .accent = leaf.accent } }, .{}),
    });
    try tmp.dir.writeFile(plain, .{ .sub_path = project_settings, .data = "{\"themes\":[\"declared-tints/local.json\"]}" });

    var observed_table = plain.vtable.*;
    observed_table.dirOpenDir = Probe.openDir;
    observed_table.dirStatFile = Probe.stat;
    // Keep the stock file open/read callbacks for the registered-package control.
    var ordinary_table = observed_table;
    ordinary_table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &ordinary_table };
    const registry_io: Io = .{ .userdata = plain.userdata, .vtable = &observed_table };
    defer Probe.reset("", "");
    const opts: Snapshot.Options = .{ .agent_dir = profile, .project_dir = project, .paths = &.{}, .disabled = false };

    Probe.reset(profile, project_base);
    var initial = try Snapshot.init(t.allocator, io, opts);
    defer initial.deinit();
    try initial.registry.select("shared-stage");
    try t.expectEqualStrings("\x1b[38;5;47m", initial.registry.get().accent);
    try t.expect(initial.registry.index("glob-stage") != null);
    try t.expectEqual(@as(usize, 1), Probe.profile_reads);
    try t.expectEqual(@as(usize, 1), Probe.project_reads);
    try t.expect(Probe.opens[0] > 0 and Probe.opens[1] > 0 and Probe.settings_before_project_payloads);

    // The same directory is also explicitly declared through settings (not
    // --theme). It must not be a second route to a denied palette.
    const deny_first =
        \\{"themes":["themes","declared-tints/local.json","!themes/project-*.json",
        \\ "-themes/project-drop.json","+themes/project-drop.json","+themes/project-keep.json","+themes/no-file.json"]}
    ;
    const include_first =
        \\{"themes":["themes","declared-tints/local.json","!themes/project-*.json",
        \\ "+themes/project-drop.json","-themes/project-drop.json","+themes/project-keep.json","+themes/no-file.json"]}
    ;
    for ([_][]const u8{ deny_first, include_first }) |generation| {
        try tmp.dir.writeFile(plain, .{ .sub_path = project_settings, .data = generation });
        Probe.reset(profile, project_base);
        var refreshed = try initial.reload(io);
        defer refreshed.deinit();
        try t.expectEqualStrings("shared-stage", refreshed.registry.get().name);
        try t.expectEqualStrings("\x1b[38;5;27m", refreshed.registry.get().accent);
        try t.expect(refreshed.registry.index("glob-stage") == null);
        try t.expect(refreshed.registry.index("keep-stage") != null);
        try t.expect(refreshed.registry.index("stable-stage") != null);
        try t.expect(refreshed.registry.index("declared-stage") != null);
        try Probe.unopened(0);
        try Probe.unopened(1);
        try t.expect(Probe.opens[2] > 0 and Probe.opens[3] > 0 and Probe.settings_before_project_payloads);
        try t.expectEqual(@as(usize, 1), Probe.profile_reads);
        try t.expectEqual(@as(usize, 1), Probe.project_reads);
    }

    var with_explicit = opts;
    with_explicit.paths = &.{try tmp.dir.realPathFileAlloc(plain, "work/explicit/manual.json", a)};
    Probe.reset(profile, project_base);
    var explicit = try Snapshot.init(t.allocator, io, with_explicit);
    defer explicit.deinit();
    try explicit.registry.select("shared-stage");
    try t.expectEqualStrings("\x1b[38;5;89m", explicit.registry.get().accent);
    try Probe.unopened(0);
    try Probe.unopened(1);

    var with_packages = opts;
    with_packages.package_themes = true;
    Probe.reset(profile, project_base);
    var current = try Snapshot.init(t.allocator, registry_io, with_packages);
    defer current.deinit();
    try current.registry.select("shared-stage");
    try t.expectEqualStrings("\x1b[38;5;27m", current.registry.get().accent);
    try t.expect(current.registry.index("personal-stage") != null);
    try t.expect(current.registry.index("personal-denied-stage") == null);
    try t.expectEqual(@as(usize, 1), Probe.profile_reads);
    try t.expectEqual(@as(usize, 1), Probe.project_reads);
    try t.expectEqual(@as(usize, 1), Probe.same_owner_registry);
    try Probe.unopened(0);
    try Probe.unopened(1);
    try Probe.unopened(5);

    // A successful empty object is still the owner capture. It does not
    // mean that later personal package policy may reopen settings.
    try tmp.dir.writeFile(plain, .{ .sub_path = profile_settings, .data = "{}" });
    Probe.reset(profile, project_base);
    var empty_owner = try current.reload(registry_io);
    defer empty_owner.deinit();
    try t.expect(empty_owner.registry.index("personal-stage") != null);
    try t.expect(empty_owner.registry.index("personal-denied-stage") != null);
    try t.expectEqual(@as(usize, 1), Probe.profile_reads);
    try t.expectEqual(@as(usize, 1), Probe.same_owner_registry);
    try t.expectEqual(@as(usize, 0), Probe.legacy_personal_registry);

    // The controlled first lookup sees absence; the existing late package
    // lookup sees restrictive bytes. No settings file is mutated in a call.
    try tmp.dir.writeFile(plain, .{ .sub_path = profile_settings, .data = "{\"packages\":[]}" });
    Probe.reset(profile, project_base);
    Probe.profile_mode = .initially_absent;
    var late = try current.reload(registry_io);
    defer late.deinit();
    try t.expect(late.registry.index("personal-stage") == null);
    try t.expect(late.registry.index("personal-denied-stage") == null);
    try t.expectEqual(@as(usize, 2), Probe.profile_reads);
    try t.expectEqual(@as(usize, 0), Probe.same_owner_registry);
    try t.expectEqual(@as(usize, 1), Probe.legacy_personal_registry);
    try t.expectEqual(@as(usize, 0), Probe.manifest_stats);
    try Probe.unopened(5);

    try tmp.dir.writeFile(plain, .{ .sub_path = profile_settings, .data = "!" });
    Probe.reset(profile, project_base);
    try t.expectError(error.SyntaxError, current.reload(registry_io));
    try t.expectEqual(@as(usize, 1), Probe.profile_reads);
    try t.expectEqual(@as(usize, 0), Probe.legacy_personal_registry);
    try t.expectEqual(@as(usize, 0), Probe.same_owner_registry);
    try t.expectEqual(@as(usize, 0), Probe.manifest_stats);

    try tmp.dir.writeFile(plain, .{ .sub_path = profile_settings, .data = profile_filter });
    Probe.reset(profile, project_base);
    Probe.profile_mode = .fail;
    try t.expectError(error.AccessDenied, current.reload(registry_io));
    try t.expectEqual(@as(usize, 1), Probe.profile_reads);
    try t.expectEqual(@as(usize, 0), Probe.legacy_personal_registry);
    try t.expectEqual(@as(usize, 0), Probe.same_owner_registry);
    try t.expectEqual(@as(usize, 0), Probe.manifest_stats);

    try tmp.dir.writeFile(plain, .{ .sub_path = project_settings, .data = "{\"themes\":[false]}" });
    Probe.reset(profile, project_base);
    try t.expectError(error.InvalidConfiguredThemePath, current.reload(io));
    for (0..4) |i| try Probe.unopened(i);
    try t.expectEqual(@as(usize, 1), Probe.project_reads);
    try t.expectEqualStrings("shared-stage", current.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;27m", current.registry.get().accent);
    try t.expect(current.registry.index("personal-stage") != null);

    const budget_project = try tmp.dir.realPathFileAlloc(plain, "budget", a);
    const budget_base = try std.fs.path.join(a, &.{ budget_project, ".pi" });
    const budget_file = "{\"name\":\"budget-stage\",\"colors\":{\"accent\":44}}";
    for (0..63) |i| try tmp.dir.writeFile(plain, .{
        .sub_path = try std.fmt.allocPrint(a, "budget/.pi/themes/cap-{d}.json", .{i}),
        .data = budget_file,
    });
    try tmp.dir.writeFile(plain, .{ .sub_path = "budget/.pi/extras/one.json", .data = budget_file });
    try tmp.dir.writeFile(plain, .{ .sub_path = "budget/.pi/extras/two.json", .data = budget_file });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "budget/.pi/settings.json",
        .data = "{\"themes\":[\"extras/one.json\",\"extras/two.json\",\"-themes/cap-0.json\"]}",
    });
    const bounded: Snapshot.Options = .{ .agent_dir = null, .project_dir = budget_project, .paths = &.{}, .disabled = false };
    Probe.reset("", budget_base);
    try t.expectError(error.InvalidConfiguredThemeList, Snapshot.init(t.allocator, io, bounded));
    try t.expectEqual(@as(usize, 1), Probe.project_reads);
    try Probe.unopened(4);
    for (63..65) |i| try tmp.dir.writeFile(plain, .{
        .sub_path = try std.fmt.allocPrint(a, "budget/.pi/themes/cap-{d}.json", .{i}),
        .data = budget_file,
    });
    Probe.reset("", budget_base);
    try t.expectError(error.TooManyThemes, Snapshot.init(t.allocator, io, bounded));
    try t.expectEqual(@as(usize, 0), Probe.project_reads);
    try Probe.unopened(4);
}

test "explicit OKLCH palettes retain gamut mapping at both terminal color depths" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const name = "cli031-oklch-fixture";
    const body = "{\"name\":\"" ++ name ++ "\",\"vars\":{\"mapped\":\"oklch(70% 0.35 30deg)\"},\"colors\":{" ++
        "\"accent\":\"mapped\",\"mdHeading\":\"oklch(100% 0.3 150)\",\"mdCode\":\"oklch(0 0.3 150)\"," ++
        "\"mdLink\":\"oklch(0.62 0.1 270)\",\"syntaxKeyword\":34}}";
    try tmp.dir.createDirPath(io, "palette-dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "gamut.json", .data = body });
    try tmp.dir.writeFile(io, .{ .sub_path = "palette-dir/gamut.json", .data = body });
    const file = try tmp.dir.realPathFileAlloc(io, "gamut.json", a);
    const directory = try tmp.dir.realPathFileAlloc(io, "palette-dir", a);

    const Fixture = struct {
        fn verify(alloc: Allocator, snapshot: *const Snapshot, rgb: bool) !void {
            const palette = snapshot.registry.get();
            try t.expectEqualStrings(name, palette.name);
            try t.expectEqual(Origin.explicit, palette.origin);
            try t.expectEqual(rgb, snapshot.options.rgb_enabled);
            try t.expectEqualStrings(try rgbCode(alloc, .{ 255, 101, 81 }, rgb), palette.accent);
            try t.expectEqualStrings(try rgbCode(alloc, .{ 255, 255, 255 }, rgb), palette.mdHeading);
            try t.expectEqualStrings(try rgbCode(alloc, .{ 0, 0, 0 }, rgb), palette.mdCode);
            try t.expectEqualStrings(try rgbCode(alloc, .{ 111, 131, 195 }, rgb), palette.mdLink);
            try t.expectEqualStrings(palette.accent, palette.toolTitle);
            try t.expectEqualStrings("\x1b[38;5;34m", palette.syntaxKeyword);
        }
    };

    for ([_][]const u8{ file, directory }) |path| {
        const paths = [_][]const u8{path};
        for ([_]bool{ false, true }) |rgb| {
            var current = try Snapshot.init(t.allocator, io, .{
                .agent_dir = null,
                .project_dir = null,
                .paths = &paths,
                .disabled = true,
                .rgb_enabled = rgb,
            });
            defer current.deinit();
            try current.registry.select(name);
            try Fixture.verify(a, &current, rgb);

            var staged = try current.reloadForOwnerDepth(io);
            defer staged.deinit();
            try staged.finishOwnerDepth(!rgb);
            try Fixture.verify(a, &staged, !rgb);
            try Fixture.verify(a, &current, rgb);
        }
    }
}

test "theme quote border is optional and uses existing color validation and depth" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const without = try parse(a, "{\"name\":\"old quote\",\"colors\":{\"mdQuote\":91}}");
    try t.expect(without.mdQuoteBorder == null);
    try t.expectEqualStrings("\x1b[38;5;91m", without.mdQuote);

    const data =
        \\{"name":"quote style","vars":{"border":"#123456"},
        \\ "colors":{"mdQuote":91,"mdQuoteBorder":"border"}}
    ;
    const rgb = try parseDepth(a, data, true);
    const indexed = try parseDepth(a, data, false);
    try t.expectEqualStrings("\x1b[38;2;18;52;86m", rgb.mdQuoteBorder.?);
    try t.expectEqualStrings("\x1b[38;5;23m", indexed.mdQuoteBorder.?);
    try t.expectEqualStrings(without.mdQuote, rgb.mdQuote);
    try t.expectEqualStrings(without.mdQuote, indexed.mdQuote);

    const blank = try parse(a, "{\"name\":\"plain border\",\"colors\":{\"mdQuoteBorder\":\"\"}}");
    try t.expectEqualStrings("", blank.mdQuoteBorder.?);
    try t.expectError(error.InvalidColor, parse(a,
        \\{"name":"bad border","colors":{"mdQuoteBorder":"\u001b[2J"}}
    ));
    try t.expectError(error.CyclicThemeColor, parse(a,
        \\{"name":"bad border","vars":{"a":"b","b":"a"},"colors":{"mdQuoteBorder":"a"}}
    ));
}

test "owner palette reload materializes only the winning typed colors at either depth" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var slots: PaletteDepthSlots = undefined;
    @memset(slots[0..], PaletteDepth{});
    var registry = try Registry.initDepth(a, t.io, null, null, &.{}, true, false, .light, null, false, &slots);
    try registry.select("system");
    const builtin = registry.get();
    const winner =
        \\{"name":"example","vars":{"ink":"#123456"},"colors":{"accent":"ink","mdCode":9,"mdQuoteBorder":"#0f8"}}
    ;
    const empty =
        \\{"name":"empty-border","colors":{"accent":"#246","mdQuoteBorder":""}}
    ;
    const absent =
        \\{"name":"absent-border","colors":{"muted":""}}
    ;
    try registry.applyFile("{\"name\":\"example\",\"colors\":{\"mdHeading\":\"#913\"}}", .user);
    try registry.applyFile(winner, .explicit);
    try registry.applyFile("{\"name\":\"example\",\"colors\":{\"accent\":\"#f20\"}}", .package);
    try registry.applyFile("{\"name\":\"system\",\"colors\":{\"accent\":\"#735\"}}", .explicit);
    try registry.applyFile(empty, .user);
    try registry.applyFile(absent, .project);
    try t.expectEqual(@as(usize, 6), registry.items.items.len);
    try t.expectEqualDeep(builtin, registry.get());
    try registry.select("example");

    for ([_]bool{ false, true, false }) |rgb_enabled| {
        try registry.materializeDepth(rgb_enabled);
        var selected = try parseDepth(a, winner, rgb_enabled);
        selected.origin = .explicit;
        try t.expectEqualDeep(selected, registry.get());
        try t.expectEqualStrings(if (rgb_enabled) "\x1b[38;2;18;52;86m" else "\x1b[38;5;23m", registry.get().accent);
        try t.expectEqualStrings("\x1b[38;5;9m", registry.get().mdCode);
        try t.expect(registry.get().toolTitle.ptr == registry.get().accent.ptr);
        try t.expectEqualDeep(builtin, registry.items.items[registry.index("system").?]);
        var with_empty = try parseDepth(a, empty, rgb_enabled);
        with_empty.origin = .user;
        try t.expectEqualDeep(with_empty, registry.items.items[registry.index("empty-border").?]);
        try t.expectEqualStrings("", registry.items.items[registry.index("empty-border").?].mdQuoteBorder.?);
        var with_absent = try parseDepth(a, absent, rgb_enabled);
        with_absent.origin = .project;
        try t.expectEqualDeep(with_absent, registry.items.items[registry.index("absent-border").?]);
        try t.expect(registry.items.items[registry.index("absent-border").?].mdQuoteBorder == null);
    }
}

test "repeated explicit theme spellings open once per snapshot within the existing file budget" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const first = "repeat-input.json";
    const peer = "later-input.json";
    const missing = "missing-input.json";
    const overflow = "overflow-input.json";
    const shared = "explicit-duplicate-shared";
    const fresh = "explicit-duplicate-fresh";

    const Probe = struct {
        threadlocal var file_stats: [6]usize = .{ 0, 0, 0, 0, 0, 0 };
        threadlocal var file_opens: [6]usize = .{ 0, 0, 0, 0, 0, 0 };
        threadlocal var directory_opens: [2]usize = .{ 0, 0 };

        fn reset() void {
            file_stats = .{ 0, 0, 0, 0, 0, 0 };
            file_opens = .{ 0, 0, 0, 0, 0, 0 };
            directory_opens = .{ 0, 0 };
        }

        fn fileSlot(path: []const u8) ?usize {
            const leaf = std.fs.path.basename(path);
            const named = [_][]const u8{ first, peer, missing, overflow };
            for (named, 0..) |candidate, i| {
                if (std.mem.eql(u8, leaf, candidate)) return i;
            }
            if (std.mem.startsWith(u8, leaf, "repeat-member-")) return 4;
            if (std.mem.startsWith(u8, leaf, "tail-member-")) return 5;
            return null;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (fileSlot(path)) |i| file_stats[i] += 1;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (fileSlot(path)) |i| file_opens[i] += 1;
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            const leaf = std.fs.path.basename(path);
            if (std.mem.eql(u8, leaf, "repeat-themes")) directory_opens[0] += 1;
            if (std.mem.eql(u8, leaf, "tail-themes")) directory_opens[1] += 1;
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }

        fn expect(files: [6]usize, directories: [2]usize) !void {
            try t.expectEqualSlices(usize, &files, &file_opens);
            try t.expectEqualSlices(usize, &directories, &directory_opens);
        }
    };

    const Fixture = struct {
        fn options(paths: []const []const u8, disabled: bool) Snapshot.Options {
            return .{ .agent_dir = null, .project_dir = null, .paths = paths, .disabled = disabled, .rgb_enabled = false };
        }

        fn members(alloc: Allocator, dir: Io.Dir, sub: []const u8, prefix: []const u8, count: usize) !void {
            try dir.createDirPath(t.io, sub);
            for (0..count) |i| {
                const name = try std.fmt.allocPrint(alloc, "{s}-{d}", .{ prefix, i });
                const leaf = try std.fmt.allocPrint(alloc, "{s}/{s}.json", .{ sub, name });
                const data = try std.fmt.allocPrint(alloc, "{{\"name\":\"{s}\",\"colors\":{{\"accent\":42}}}}", .{name});
                try dir.writeFile(t.io, .{ .sub_path = leaf, .data = data });
            }
        }
    };

    try tmp.dir.writeFile(plain, .{ .sub_path = first, .data = "{\"name\":\"" ++ shared ++ "\",\"colors\":{\"accent\":17}}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = peer, .data = "{\"name\":\"" ++ shared ++ "\",\"colors\":{\"accent\":31}}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = overflow, .data = "{\"name\":\"explicit-duplicate-overflow\",\"colors\":{\"accent\":24}}" });
    const one = try tmp.dir.realPathFileAlloc(plain, first, a);
    const later = try tmp.dir.realPathFileAlloc(plain, peer, a);
    const extra = try tmp.dir.realPathFileAlloc(plain, overflow, a);
    const parent = std.fs.path.dirname(one).?;
    const sep = std.fs.path.sep_str;
    const alias = try std.fmt.allocPrint(a, "{s}{s}.{s}{s}", .{ parent, sep, sep, first });
    const absent = try std.fs.path.join(a, &.{ parent, missing });
    try t.expect(!std.mem.eql(u8, one, alias));

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.openFile;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };

    // Same-name different files and different raw spellings still count.
    const small = [_][]const u8{ one, later, one, alias };
    Probe.reset();
    var current = try Snapshot.init(t.allocator, io, Fixture.options(&small, true));
    defer current.deinit();
    try Probe.expect(.{ 2, 1, 0, 0, 0, 0 }, .{ 0, 0 });
    try t.expectEqual(@as(usize, 3), current.registry.attempts);
    try current.registry.select(shared);
    const old_accent = current.registry.get().accent;

    // The next snapshot must open the first occurrence again.
    try tmp.dir.writeFile(plain, .{ .sub_path = first, .data = "{\"name\":\"" ++ fresh ++ "\",\"colors\":{\"accent\":71}}" });
    Probe.reset();
    var replacement = try current.reloadForOwnerDepth(io);
    defer replacement.deinit();
    try Probe.expect(.{ 2, 1, 0, 0, 0, 0 }, .{ 0, 0 });
    try replacement.finishOwnerDepth(true);
    try replacement.registry.select(fresh);
    try t.expectEqualStrings("\x1b[38;5;71m", replacement.registry.get().accent);

    // A different file cannot hide behind a matching parsed palette name.
    try tmp.dir.writeFile(plain, .{ .sub_path = peer, .data = "{\"name\":\"" ++ fresh ++ "\",\"colors\":{\"accent\":null}}" });
    Probe.reset();
    try t.expectError(error.InvalidColor, replacement.reload(io));
    try Probe.expect(.{ 1, 1, 0, 0, 0, 0 }, .{ 0, 0 });
    try t.expectEqualStrings(fresh, replacement.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;71m", replacement.registry.get().accent);
    try t.expectEqualStrings(shared, current.registry.get().name);
    try t.expectEqualStrings(old_accent, current.registry.get().accent);

    const failing = [_][]const u8{ later, one, later };
    Probe.reset();
    try t.expectError(error.InvalidColor, Snapshot.init(t.allocator, io, Fixture.options(&failing, true)));
    try Probe.expect(.{ 0, 1, 0, 0, 0, 0 }, .{ 0, 0 });

    const unseen = [_][]const u8{ absent, one, absent };
    Probe.reset();
    var optional = try Snapshot.init(t.allocator, io, Fixture.options(&unseen, true));
    defer optional.deinit();
    try Probe.expect(.{ 1, 0, 0, 0, 0, 0 }, .{ 0, 0 });
    try t.expectEqual(@as(usize, 2), Probe.file_stats[2]);
    Probe.reset();
    try t.expectError(error.FileNotFound, Snapshot.init(t.allocator, io, Fixture.options(&unseen, false)));
    try Probe.expect(.{ 0, 0, 0, 0, 0, 0 }, .{ 0, 0 });
    try t.expectEqual(@as(usize, 1), Probe.file_stats[2]);

    try Fixture.members(a, tmp.dir, "repeat-themes", "repeat-member", 33);
    try Fixture.members(a, tmp.dir, "tail-themes", "tail-member", 30);
    const directory = try tmp.dir.realPathFileAlloc(plain, "repeat-themes", a);
    const tail = try tmp.dir.realPathFileAlloc(plain, "tail-themes", a);
    const directory_alias = try std.fmt.allocPrint(a, "{s}{s}.{s}repeat-themes", .{ parent, sep, sep });

    const repeated = [_][]const u8{ directory, one, directory };
    Probe.reset();
    var once = try Snapshot.init(t.allocator, io, Fixture.options(&repeated, true));
    defer once.deinit();
    try Probe.expect(.{ 1, 0, 0, 0, 33, 0 }, .{ 1, 0 });
    try t.expectEqual(@as(usize, 34), once.registry.attempts);

    const at_limit = [_][]const u8{ directory, one, directory, tail };
    Probe.reset();
    var full = try Snapshot.init(t.allocator, io, Fixture.options(&at_limit, true));
    defer full.deinit();
    try Probe.expect(.{ 1, 0, 0, 0, 33, 30 }, .{ 1, 1 });
    try t.expectEqual(@as(usize, max_files), full.registry.attempts);

    Probe.reset();
    var reloaded_full = try full.reload(io);
    defer reloaded_full.deinit();
    try Probe.expect(.{ 1, 0, 0, 0, 33, 30 }, .{ 1, 1 });
    try t.expectEqual(@as(usize, max_files), reloaded_full.registry.attempts);

    const over_limit = [_][]const u8{ directory, one, directory, tail, extra };
    Probe.reset();
    try t.expectError(error.TooManyThemes, Snapshot.init(t.allocator, io, Fixture.options(&over_limit, true)));
    try Probe.expect(.{ 1, 0, 0, 0, 33, 30 }, .{ 1, 1 });
    try t.expectEqual(@as(usize, 1), Probe.file_stats[3]);

    // A different spelling of that directory does not receive the exemption.
    const distinct = [_][]const u8{ directory, one, directory_alias };
    Probe.reset();
    try t.expectError(error.TooManyThemes, Snapshot.init(t.allocator, io, Fixture.options(&distinct, true)));
    try Probe.expect(.{ 1, 0, 0, 0, 33, 0 }, .{ 2, 0 });

    // A partial directory load cannot make a later input run after failure.
    try tmp.dir.writeFile(plain, .{ .sub_path = "repeat-themes/repeat-member-0.json", .data = "{\"name\":\"repeat-member-0\",\"colors\":{\"accent\":null}}" });
    Probe.reset();
    try t.expectError(error.InvalidColor, once.reload(io));
    try Probe.expect(.{ 0, 0, 0, 0, 1, 0 }, .{ 1, 0 });
    try t.expectEqual(@as(usize, 34), once.registry.attempts);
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
