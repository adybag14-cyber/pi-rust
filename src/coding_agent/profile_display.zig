//! Explicitly confirmed startup choices for the owner-selected profile.
//! No choice can write credentials, an endpoint, tools or trust, or switch providers.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const models = @import("models.zig");
const resources = @import("resources.zig");
const theme_mod = @import("../tui/theme.zig");
const ScopeEntry = @import("live_state.zig").ScopeEntry;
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
    tree_initial_filter,
    collected_padding,
    hyperlink_targets,
    code_indent,
    mermaid_mode,
    cache_notice,
    compaction_notice,
    draft_copy,
    collapse_changelog,
    steer_policy,
    follow_up_policy,
    local_compaction,
    compaction_reserve,
    compaction_recent,
    compaction_context,
    resize_png,
    block_images,
    branch_summary_reserve,
    branch_summary_prompt,
    terminal_image_display,
    terminal_image_protocol,
    terminal_image_width,
};

pub const display_fields = std.meta.tags(Field)[0..@intFromEnum(Field.steer_policy)];
pub const conversation_fields = std.meta.tags(Field)[@intFromEnum(Field.steer_policy)..@intFromEnum(Field.resize_png)];
pub const image_fields = std.meta.tags(Field)[@intFromEnum(Field.resize_png)..@intFromEnum(Field.branch_summary_reserve)];
pub const branch_preview_fields = std.meta.tags(Field)[@intFromEnum(Field.branch_summary_reserve)..@intFromEnum(Field.terminal_image_display)];
pub const terminal_image_fields = std.meta.tags(Field)[@intFromEnum(Field.terminal_image_display)..];

pub const Choice = struct {
    label: []const u8,
    value: ?Value,
};

const Spec = struct {
    label: []const u8,
    key: []const u8,
    section: ?[]const u8 = null,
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

fn choiceRange(comptime first: usize, comptime count: usize, comptime prefix: []const Choice) [prefix.len + count]Choice {
    var result: [prefix.len + count]Choice = undefined;
    @memcpy(result[0..prefix.len], prefix);
    for (result[prefix.len..], first..) |*option, n| option.* = .{ .label = "", .value = .{ .integer = @intCast(n) } };
    return result;
}

const wheel_choices = choiceRange(1, 100, &.{ inherit, text("Automatic", "auto") });
const completion_choices = choiceRange(3, 18, &.{inherit});

pub fn choiceLabel(a: Allocator, value: Choice) ![]const u8 {
    if (value.label.len != 0) return value.label;
    return std.fmt.allocPrint(a, "{d} rows", .{value.value.?.integer});
}

pub fn spec(field: Field) Spec {
    // A runtime anonymous array in a switch arm would make choices point into
    // this call's stack. Materialize every descriptor before any menu can use it.
    return switch (field) {
        inline else => |tag| comptime fieldSpec(tag),
    };
}

fn fieldSpec(comptime field: Field) Spec {
    return switch (field) {
        .quiet_startup => .{ .label = "Startup detail", .key = "quietStartup", .choices = &.{ .{ .label = "Full", .value = .{ .bool = false } }, text("Header only", "header"), .{ .label = "Quiet", .value = .{ .bool = true } }, inherit } },
        .terminal_mode => .{ .label = "Startup terminal mode", .key = "tuiMode", .choices = &.{ text("Regular", "regular"), text("Fullscreen", "fullscreen"), inherit } },
        .hardware_cursor => .{ .label = "Terminal cursor", .key = "showHardwareCursor", .choices = &.{ .{ .label = "Software caret", .value = .{ .bool = false } }, .{ .label = "Hardware cursor", .value = .{ .bool = true } }, inherit } },
        .scrollbar => .{ .label = "Transcript scrollbar", .key = "fullscreenScrollbar", .choices = &.{ text("Automatic", "auto"), text("Always", "always"), text("Hidden", "hidden"), inherit } },
        .wheel => .{ .label = "Transcript mouse wheel", .key = "fullscreenWheelScrollLines", .choices = &wheel_choices },
        .clear_tail => .{ .label = "Clear shrinking fullscreen drafts", .key = "clearOnShrink", .section = "terminal", .choices = &on_off },
        .color => .{ .label = "Terminal true color", .key = "trueColor", .section = "terminal", .choices = &.{ inherit, .{ .label = "Enable", .value = .{ .bool = true } }, .{ .label = "Disable", .value = .{ .bool = false } } } },
        .progress => .{ .label = "Terminal progress indication", .key = "showTerminalProgress", .section = "terminal", .choices = &on_off },
        .exit_output => .{ .label = "Fullscreen exit output", .key = "fullscreenExitOutput", .choices = &.{ inherit, text("Resume hint", "resume-hint"), text("Print active transcript to normal scrollback", "transcript") } },
        .completion_rows => .{ .label = "Completion list rows", .key = "autocompleteMaxVisible", .choices = &completion_choices },
        .editor_padding => .{ .label = "Editor horizontal padding", .key = "editorPaddingX", .choices = &.{ inherit, number("None", 0), number("One column", 1), number("Two columns", 2), number("Three columns", 3) } },
        .double_escape => .{ .label = "Empty draft, double Escape", .key = "doubleEscapeAction", .choices = &.{ inherit, text("None", "none"), text("Session tree", "tree"), text("Fork picker", "fork") } },
        .tree_initial_filter => .{ .label = "Session tree initial filter", .key = "treeFilterMode", .choices = &.{
            inherit, text("Default view", "default"), text("Without tools", "no-tools"), text("User turns only", "user-only"), text("Labeled only", "labeled-only"), text("All visible rows", "all"),
        } },
        .collected_padding => .{ .label = "Collected output padding", .key = "outputPad", .choices = &.{ inherit, number("No padding", 0), number("One column", 1) } },
        .hyperlink_targets => .{ .label = "Visible terminal links", .key = "hyperlinks", .section = "terminal", .choices = &on_off },
        .code_indent => .{ .label = "Markdown code indentation", .key = "codeBlockIndent", .section = "markdown", .choices = &.{
            inherit, text("No indentation", ""), text("Two spaces", "  "), text("Four spaces", "    "), text("Vertical bar", "| "),
        } },
        .mermaid_mode => .{ .label = "Markdown Mermaid diagrams", .key = "mermaid", .section = "markdown", .choices = &.{
            text("Off", "off"), text("At the end of a collected answer", "final"), text("While streaming", "streaming"), inherit,
        } },
        .cache_notice => .{ .label = "Reported cache-drop notices", .key = "cacheMisses", .section = "notices", .choices = &on_off },
        .compaction_notice => .{ .label = "Local compaction notices", .key = "compactionCosts", .section = "notices", .choices = &on_off },
        .draft_copy => .{ .label = "Copy selected draft text (if clipboard enabled)", .key = "fullscreenCopyOnSelect", .choices = &on_off },
        .collapse_changelog => .{ .label = "Condensed changelog", .key = "collapseChangelog", .choices = &on_off },
        .steer_policy => .{ .label = "Steering queue", .key = "steeringMode", .choices = &.{
            inherit, text("One at a time", "one-at-a-time"), text("All pending", "all"),
        } },
        .follow_up_policy => .{ .label = "Follow-up queue", .key = "followUpMode", .choices = &.{
            inherit, text("One at a time", "one-at-a-time"), text("All pending", "all"),
        } },
        .local_compaction => .{ .label = "Local automatic compaction", .key = "enabled", .section = "compaction", .choices = &on_off },
        .compaction_reserve => .{ .label = "Compaction token reserve", .key = "reserveTokens", .section = "compaction", .choices = &.{
            inherit,                        number("No reserve", 0),        number("4,096 tokens", 4096), number("8,192 tokens", 8192),
            number("16,384 tokens", 16384), number("32,768 tokens", 32768),
        } },
        .compaction_recent => .{ .label = "Recent tokens to keep", .key = "keepRecentTokens", .section = "compaction", .choices = &.{
            inherit,                        number("4,096 tokens", 4096),   number("8,192 tokens", 8192), number("16,384 tokens", 16384),
            number("20,000 tokens", 20000), number("32,768 tokens", 32768),
        } },
        .compaction_context => .{ .label = "Compaction context window hint", .key = "contextWindow", .section = "compaction", .choices = &.{
            inherit,                        number("8,192 tokens", 8192),     number("16,384 tokens", 16384), number("32,768 tokens", 32768),
            number("65,536 tokens", 65536), number("131,072 tokens", 131072),
        } },
        .resize_png => .{ .label = "Resize explicit PNG attachments", .key = "autoResize", .section = "images", .choices = &on_off },
        .block_images => .{ .label = "Block outgoing image attachments", .key = "blockImages", .section = "images", .choices = &on_off },
        .branch_summary_reserve => .{ .label = "Local branch preview reserve", .key = "reserveTokens", .section = "branchSummary", .choices = &.{
            inherit, number("No reserve", 0), number("8,192 tokens", 8192), number("16,384 tokens", 16384), number("32,768 tokens", 32768),
        } },
        .branch_summary_prompt => .{ .label = "Branch preview confirmation", .key = "skipPrompt", .section = "branchSummary", .choices = &.{
            inherit,
            .{ .label = "Ask before showing an excerpt", .value = .{ .bool = false } },
            .{ .label = "Skip the excerpt prompt and show no excerpt", .value = .{ .bool = true } },
        } },
        .terminal_image_display => .{ .label = "Inline images in a verified local view", .key = "showImages", .section = "terminal", .choices = &.{
            inherit, .{ .label = "Allow in a verified local view", .value = .{ .bool = true } }, .{ .label = "Keep inline images off", .value = .{ .bool = false } },
        } },
        .terminal_image_protocol => .{ .label = "Inline image protocol preference", .key = "images", .section = "terminal", .choices = &.{
            inherit, .{ .label = "Off", .value = .{ .bool = false } }, text("Automatic (text fallback)", "auto"), text("Kitty (verified local view only)", "kitty"),
        } },
        .terminal_image_width => .{ .label = "Maximum preferred inline image width", .key = "imageWidthCells", .section = "terminal", .choices = &.{
            inherit, number("32 cells", 32), number("60 cells", 60), number("80 cells", 80), number("120 cells", 120),
        } },
    };
}

pub const StartupChoice = union(enum) {
    model: []const u8,
    scope: []const ScopeEntry,
    thinking: []const u8,
    model_thinking: struct { id: []const u8, level: ?[]const u8 },
    theme: ?[]const u8,
};

pub const Snapshot = struct {
    path: []const u8,
    original: ?[]const u8,

    pub fn open(a: Allocator, io: Io, profile_dir: []const u8) !Snapshot {
        const path = try std.fs.path.join(a, &.{ profile_dir, "settings.json" });
        return .{ .path = path, .original = try read(a, io, path) };
    }

    pub fn currentChoice(self: Snapshot, a: Allocator, field: Field) !usize {
        const details = spec(field);
        const document = try parse(a, self.original orelse "{}");
        const current: ?Value = if (details.section) |section| value: {
            const node = document.object.get(section) orelse break :value null;
            if (node != .object) return error.InvalidProfileDisplaySection;
            break :value node.object.get(details.key);
        } else document.object.get(details.key);
        var fallback: usize = 0;
        for (details.choices, 0..) |choice, index| {
            if (choice.value) |proposed| {
                if (current) |prior| if (equal(prior, proposed)) return index;
            } else fallback = index;
        }
        return fallback;
    }

    /// The caller supplies an explicit confirmed choice. Do not overwrite a
    /// profile if it changed since the menu opened, or if it has an invalid shape.
    pub fn save(self: Snapshot, a: Allocator, io: Io, field: Field, selection: usize) !bool {
        const details = spec(field);
        if (selection >= details.choices.len) return error.InvalidProfileDisplayChoice;
        const value = details.choices[selection].value;
        var document = try parse(a, self.original orelse "{}");
        var object = &document.object;
        if (details.section) |section| {
            if (object.getPtr(section)) |node| {
                if (node.* != .object) return error.InvalidProfileDisplaySection;
                object = &node.object;
            } else {
                if (value == null) return false;
                const entry = try object.getOrPut(a, section);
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

        return self.writeDocument(io, a, document);
    }

    /// Model and scope defaults are exact IDs from the current catalog. They
    /// never persist an override to the user's already pinned provider.
    pub fn saveStartup(self: Snapshot, a: Allocator, io: Io, provider: []const u8, available: []const models.Model, choice: StartupChoice) !bool {
        return self.saveStartupWithThemes(a, io, provider, available, null, choice);
    }

    pub fn saveStartupWithThemes(self: Snapshot, a: Allocator, io: Io, provider: []const u8, available: []const models.Model, theme_registry: ?*const theme_mod.Registry, choice: StartupChoice) !bool {
        var document = try parse(a, self.original orelse "{}");
        const object = &document.object;
        if (choice == .model or choice == .scope or choice == .model_thinking) {
            const pinned = object.get("defaultProvider") orelse object.get("provider") orelse return error.ProfileProviderNotPinned;
            if (pinned != .string or !std.mem.eql(u8, pinned.string, provider))
                return error.ProfileProviderNotPinned;
        }
        if (choice == .model_thinking) {
            const selected = choice.model_thinking;
            try checkModel(available, provider, selected.id);
            const name = try std.fmt.allocPrint(a, "{s}/{s}", .{ provider, selected.id });
            const existing = object.getPtr("modelThinkingLevels");
            const level = selected.level orelse {
                const node = existing orelse return false;
                if (node.* != .object) return error.InvalidProfileDisplaySection;
                if (!node.object.orderedRemove(name)) return false;
                return self.writeDocument(io, a, document);
            };
            const replacement: Value = .{ .string = try resources.thinkingLevel(level) };
            const node = existing orelse try sectionObject(a, object, "modelThinkingLevels");
            if (node.* != .object) return error.InvalidProfileDisplaySection;
            if (node.object.get(name)) |old| {
                if (equal(old, replacement)) return false;
            } else if (node.object.count() >= @import("settings.zig").max_model_preferences)
                return error.ProfileModelPreferenceLimit;
            try node.object.put(a, name, replacement);
            return self.writeDocument(io, a, document);
        }
        if (choice == .theme and choice.theme == null) {
            if (!object.orderedRemove("theme")) return false;
            return self.writeDocument(io, a, document);
        }
        const key: []const u8 = switch (choice) {
            .model => "defaultModel",
            .scope => "enabledModels",
            .thinking => "defaultThinkingLevel",
            .theme => "theme",
            .model_thinking => unreachable,
        };
        const replacement: Value = switch (choice) {
            .model_thinking => unreachable,
            .theme => |maybe| value: {
                const name = maybe orelse unreachable;
                const fixed = std.mem.eql(u8, name, "dark") or std.mem.eql(u8, name, "light") or
                    std.mem.eql(u8, name, "system") or std.mem.eql(u8, name, "light/dark");
                if (!fixed and !(if (theme_registry) |known| known.canSaveProfileChoice(name) else false))
                    return error.UnavailableStartupTheme;
                break :value .{ .string = name };
            },
            .model => |id| value: {
                try checkModel(available, provider, id);
                break :value .{ .string = id };
            },
            .thinking => |level| .{ .string = try resources.thinkingLevel(level) },
            .scope => |entries| value: {
                if (entries.len == 0 or entries.len > 256) return error.InvalidStartupScope;
                const patterns = try a.alloc([]const u8, entries.len);
                var list = std.json.Array.init(a);
                for (patterns, entries) |*pattern, entry| {
                    try checkModel(available, provider, entry.modelId);
                    pattern.* = if (entry.thinkingLevel) |level|
                        try std.fmt.allocPrint(a, "{s}:{s}", .{ entry.modelId, try resources.thinkingLevel(level) })
                    else
                        entry.modelId;
                    try list.append(.{ .string = pattern.* });
                }
                // Compare with the real startup resolver. Never turn a
                // selected literal model into a different or wider pattern.
                const chosen = models.scope(a, available, patterns) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return error.InvalidStartupScope,
                };
                if (chosen.len != entries.len) return error.InvalidStartupScope;
                for (chosen, entries) |actual, requested| {
                    if (!std.mem.eql(u8, actual.model.id, requested.modelId) or
                        !std.mem.eql(u8, actual.model.provider, provider) or
                        !std.mem.eql(u8, actual.thinking orelse "", requested.thinkingLevel orelse ""))
                        return error.InvalidStartupScope;
                }
                break :value .{ .array = list };
            },
        };
        if (object.get(key)) |prior| if (equal(prior, replacement)) return false;
        try object.put(a, key, replacement);
        return self.writeDocument(io, a, document);
    }

    fn writeDocument(self: Snapshot, io: Io, a: Allocator, document: Value) !bool {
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

fn sectionObject(a: Allocator, parent: *std.json.ObjectMap, section: []const u8) !*Value {
    const entry = try parent.getOrPut(a, section);
    if (!entry.found_existing) entry.value_ptr.* = .{ .object = .empty };
    return entry.value_ptr;
}

fn checkModel(available: []const models.Model, provider: []const u8, id: []const u8) !void {
    try models.validateId(id);
    // Compose only from the selected provider's existing in-memory catalog.
    const model = models.find(available, id) orelse return error.UnknownModel;
    if (!std.mem.eql(u8, model.provider, provider)) return error.ProfileProviderNotPinned;
}

fn stringArrayEqual(a: []const Value, b: []const Value) bool {
    if (a.len != b.len) return false;
    for (a, b) |lhs, rhs| {
        if (lhs != .string or rhs != .string or !std.mem.eql(u8, lhs.string, rhs.string)) return false;
    }
    return true;
}

fn equal(a: Value, b: Value) bool {
    return switch (a) {
        .bool => b == .bool and a.bool == b.bool,
        .integer => b == .integer and a.integer == b.integer,
        .number_string => b == .integer and (std.fmt.parseInt(i64, a.number_string, 10) catch return false) == b.integer,
        .string => b == .string and std.mem.eql(u8, a.string, b.string),
        .array => b == .array and stringArrayEqual(a.array.items, b.array.items),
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
        .{ .wheel, 7 },
        .{ .clear_tail, 1 },
        .{ .color, 1 },
        .{ .progress, 1 },
        .{ .exit_output, 2 },
        .{ .completion_rows, 6 },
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

test "local branch preview preferences are saved as individual confirmed policy fields" {
    const t = std.testing;
    const config = @import("settings.zig");
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    try tmp.dir.writeFile(io, .{
        .sub_path = "settings.json",
        .data = "{\"branchSummary\":{\"other\":31},\"compaction\":{\"reserveTokens\":40}}",
    });
    var profile = try Snapshot.open(a, io, root);
    try t.expectEqual(@as(usize, 0), try profile.currentChoice(a, .branch_summary_reserve));
    try t.expect(try profile.save(a, io, .branch_summary_reserve, 2));
    profile = try Snapshot.open(a, io, root);
    try t.expect(try profile.save(a, io, .branch_summary_prompt, 2));
    profile = try Snapshot.open(a, io, root);
    var configured = try config.parse(a, profile.original.?);
    defer configured.deinit(a);
    try t.expectEqual(@as(usize, 8_192), configured.branch_summary.reserve_tokens);
    try t.expect(configured.branch_summary.skip_prompt);
    try t.expectEqual(@as(usize, 40), configured.compaction.reserve_tokens);
    try t.expectEqual(@as(i64, 31), (try parse(a, profile.original.?)).object.get("branchSummary").?.object.get("other").?.integer);
}

test "inline image profile choices preserve attachment and terminal sibling fields" {
    const t = std.testing;
    const config = @import("settings.zig");
    const p = config.TerminalImageSettings;
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    try tmp.dir.writeFile(io, .{
        .sub_path = "settings.json",
        .data = "{\"terminal\":{\"hyperlinks\":false,\"other\":31},\"images\":{\"blockImages\":true},\"branchSummary\":{\"reserveTokens\":40}}",
    });
    var profile = try Snapshot.open(a, io, root);
    try t.expectEqual(@as(usize, 0), try profile.currentChoice(a, .terminal_image_protocol));
    try t.expect(try profile.save(a, io, .terminal_image_display, 1));
    profile = try Snapshot.open(a, io, root);
    try t.expect(try profile.save(a, io, .terminal_image_protocol, 3));
    profile = try Snapshot.open(a, io, root);
    try t.expect(try profile.save(a, io, .terminal_image_width, 3));
    profile = try Snapshot.open(a, io, root);
    try t.expectEqual(@as(usize, 3), try profile.currentChoice(a, .terminal_image_protocol));
    try t.expectEqual(@as(usize, 3), try profile.currentChoice(a, .terminal_image_width));
    var selected = try config.parse(a, profile.original.?);
    defer selected.deinit(a);
    try t.expectEqual(p{ .show_images = true, .protocol = .kitty, .width_cells = 80 }, selected.terminal_images);
    try t.expectEqual(@as(?usize, null), selected.terminal_images.kittyColumns(.regular_text, .kitty_direct_rgba, 80));
    try t.expect(selected.block_images);
    try t.expect(selected.terminal_links_explicit and !selected.terminal_links);
    try t.expectEqual(@as(usize, 40), selected.branch_summary.reserve_tokens);
    try t.expectEqual(@as(i64, 31), (try parse(a, profile.original.?)).object.get("terminal").?.object.get("other").?.integer);

    try t.expect(try profile.save(a, io, .terminal_image_protocol, 0));
    profile = try Snapshot.open(a, io, root);
    var reset = try config.parse(a, profile.original.?);
    defer reset.deinit(a);
    try t.expectEqual(p{ .show_images = true, .protocol = .auto, .width_cells = 80 }, reset.terminal_images);
    try t.expectEqual(@as(?usize, null), reset.terminal_images.kittyColumns(.owned_local_view, .kitty_direct_rgba, 80));
}

test "confirmed Mermaid and image preferences preserve sibling leaves independently" {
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
    try tmp.dir.writeFile(io, .{
        .sub_path = "settings.json",
        .data = "{\"markdown\":{\"mermaid\":\"final\",\"codeBlockIndent\":\"| \"},\"images\":{\"blockImages\":true,\"retained\":42}}",
    });
    var snapshot = try Snapshot.open(a, io, root);
    try t.expectEqual(@as(usize, 1), try snapshot.currentChoice(a, .mermaid_mode));
    try t.expect(try snapshot.save(a, io, .mermaid_mode, 2));
    snapshot = try Snapshot.open(a, io, root);
    try t.expect(try snapshot.save(a, io, .resize_png, 1));
    snapshot = try Snapshot.open(a, io, root);
    try t.expectEqual(@as(usize, 1), try snapshot.currentChoice(a, .block_images));
    var configured = try config.parse(a, snapshot.original.?);
    defer configured.deinit(a);
    try t.expect(configured.markdown_mermaid_streaming and !configured.markdown_mermaid_final);
    try t.expect(configured.resize_explicit_png and configured.block_images);
    const parsed = try parse(a, snapshot.original.?);
    try t.expectEqualStrings("| ", parsed.object.get("markdown").?.object.get("codeBlockIndent").?.string);
    try t.expectEqual(@as(i64, 42), parsed.object.get("images").?.object.get("retained").?.integer);

    try t.expect(try snapshot.save(a, io, .resize_png, 2));
    snapshot = try Snapshot.open(a, io, root);
    const inherited = try parse(a, snapshot.original.?);
    try t.expect(inherited.object.get("images").?.object.get("autoResize") == null);
    try t.expect(inherited.object.get("images").?.object.get("blockImages").?.bool);
    try t.expectEqualStrings("streaming", inherited.object.get("markdown").?.object.get("mermaid").?.string);
}

test "profile presets support full numeric ranges and reflect the saved value without changing inherited keys" {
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
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"fullscreenWheelScrollLines\":6,\"terminal\":{\"keep\":\"original\"}}" });
    const original = try Snapshot.open(a, io, root);
    try t.expectEqual(@as(usize, 102), spec(.wheel).choices.len);
    try t.expectEqual(@as(usize, 19), spec(.completion_rows).choices.len);
    try t.expectEqual(@as(usize, 7), try original.currentChoice(a, .wheel));
    try t.expectEqualStrings("100 rows", try choiceLabel(a, spec(.wheel).choices[101]));
    try t.expectEqualStrings("3 rows", try choiceLabel(a, spec(.completion_rows).choices[1]));
    try t.expectError(error.InvalidProfileDisplayChoice, original.save(a, io, .wheel, 102));
    for ([_]struct { Field, usize }{
        .{ .wheel, 101 },
        .{ .completion_rows, 18 },
        .{ .tree_initial_filter, 4 },
        .{ .collected_padding, 2 },
        .{ .hyperlink_targets, 1 },
        .{ .code_indent, 4 },
        .{ .cache_notice, 1 },
        .{ .compaction_notice, 1 },
    }) |entry| {
        const before = try Snapshot.open(a, io, root);
        try t.expect(try before.save(a, io, entry[0], entry[1]));
        const after = try Snapshot.open(a, io, root);
        try t.expectEqual(entry[1], try after.currentChoice(a, entry[0]));
    }
    const persisted = (try Snapshot.open(a, io, root)).original.?;
    var settings = try config.parse(a, persisted);
    defer settings.deinit(a);
    try t.expectEqual(@as(u8, 100), settings.transcript_wheel.?.lines);
    try t.expectEqual(@as(usize, 20), settings.autocomplete_max_visible);
    try t.expect(settings.tree_filter.? == .labeled);
    try t.expect(settings.output_pad and settings.terminal_links and settings.terminal_links_explicit);
    try t.expectEqualStrings("| ", settings.markdown_code_indent.text());
    try t.expect(settings.notices.cache_misses and settings.notices.compaction_costs);
    try t.expectEqualStrings("original", (try parse(a, persisted)).object.get("terminal").?.object.get("keep").?.string);
    const current = try Snapshot.open(a, io, root);
    try t.expect(!(try current.save(a, io, .wheel, 101)));
    try t.expect(try current.save(a, io, .wheel, 0));
    const cleared = try Snapshot.open(a, io, root);
    try t.expectEqual(@as(usize, 0), try cleared.currentChoice(a, .wheel));
    try t.expect((try parse(a, cleared.original.?)).object.get("fullscreenWheelScrollLines") == null);
}

test "preset choice slices survive looking up other settings" {
    const t = std.testing;
    const fields = [_]Field{ .steer_policy, .follow_up_policy, .compaction_reserve };
    var held: [fields.len]Spec = undefined;
    for (fields, &held) |field, *slot| slot.* = spec(field);
    for (display_fields) |field| try t.expect(spec(field).choices.len != 0);
    try t.expectEqualStrings("One at a time", held[0].choices[1].label);
    try t.expectEqualStrings("one-at-a-time", held[0].choices[1].value.?.string);
    try t.expectEqualStrings("All pending", held[1].choices[2].label);
    try t.expectEqualStrings("all", held[1].choices[2].value.?.string);
    try t.expectEqualStrings("8,192 tokens", held[2].choices[3].label);
    try t.expectEqual(@as(i64, 8192), held[2].choices[3].value.?.integer);
}

test "explicit profile conversation presets preserve queue and compaction policy boundaries" {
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
    try tmp.dir.writeFile(io, .{
        .sub_path = "settings.json",
        .data = "{\"queueMode\":\"one-at-a-time\",\"compaction\":{\"retain\":\"unchanged\"},\"defaultProvider\":\"mock\"}",
    });
    try t.expectEqual(@as(usize, 6), conversation_fields.len);
    try t.expectEqual(Field.collapse_changelog, display_fields[display_fields.len - 1]);
    for ([_]struct { Field, usize }{
        .{ .steer_policy, 1 },       .{ .follow_up_policy, 2 },  .{ .local_compaction, 1 },
        .{ .compaction_reserve, 3 }, .{ .compaction_recent, 4 }, .{ .compaction_context, 4 },
    }) |entry| {
        const before = try Snapshot.open(a, io, root);
        try t.expect(try before.save(a, io, entry[0], entry[1]));
        const after = try Snapshot.open(a, io, root);
        try t.expectEqual(entry[1], try after.currentChoice(a, entry[0]));
        try t.expect(!(try after.save(a, io, entry[0], entry[1])));
    }
    const saved = try Snapshot.open(a, io, root);
    var settings = try config.parse(a, saved.original.?);
    defer settings.deinit(a);
    try t.expectEqual(@as(usize, 8192), settings.compaction.reserve_tokens);
    try t.expectEqual(@as(usize, 20000), settings.compaction.keep_recent_tokens);
    try t.expectEqual(@as(?usize, 65536), settings.compaction.context_window);
    try t.expect(settings.auto_compaction);
    try t.expectEqualStrings("one-at-a-time", @tagName(settings.steering_mode));
    try t.expectEqualStrings("all", @tagName(settings.follow_up_mode));
    const tree = (try parse(a, saved.original.?)).object;
    try t.expectEqualStrings("mock", tree.get("defaultProvider").?.string);
    try t.expectEqualStrings("unchanged", tree.get("compaction").?.object.get("retain").?.string);
    try t.expect(try saved.save(a, io, .follow_up_policy, 0));
    const reset = try Snapshot.open(a, io, root);
    try t.expectEqualStrings("one-at-a-time", (try parse(a, reset.original.?)).object.get("queueMode").?.string);
    try t.expect((try parse(a, reset.original.?)).object.get("followUpMode") == null);
}

test "model-specific thinking and built-in startup theme save and reset independently" {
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
    const catalog: []const models.Model = &.{
        .{ .provider = "mock", .id = "a", .name = "A" },
        .{ .provider = "mock", .id = "b", .name = "B" },
    };
    const initial = "{\"defaultProvider\":\"mock\",\"defaultThinkingLevel\":\"medium\",\"modelThinkingLevels\":{\"mock/b\":\"low\",\"elsewhere/a\":\"off\"}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = initial });
    const before = try Snapshot.open(a, io, root);
    try t.expectError(error.UnavailableStartupTheme, before.saveStartup(a, io, "", &.{}, .{ .theme = "../external" }));
    try t.expectError(error.InvalidThinkingLevel, before.saveStartup(a, io, "mock", catalog, .{ .model_thinking = .{ .id = "a", .level = "bogus" } }));
    try t.expectError(error.ProfileProviderNotPinned, before.saveStartup(a, io, "other", catalog, .{ .model_thinking = .{ .id = "a", .level = "off" } }));
    try t.expectEqualStrings(initial, (try Snapshot.open(a, io, root)).original.?);
    try t.expect(try before.saveStartup(a, io, "mock", catalog, .{ .model_thinking = .{ .id = "a", .level = "high" } }));
    const chosen = try Snapshot.open(a, io, root);
    try t.expect(!(try chosen.saveStartup(a, io, "mock", catalog, .{ .model_thinking = .{ .id = "a", .level = "high" } })));
    try t.expect(try chosen.saveStartup(a, io, "", &.{}, .{ .theme = "light" }));
    const saved = try Snapshot.open(a, io, root);
    var s = try config.parse(a, saved.original.?);
    defer s.deinit(a);
    try t.expectEqualStrings("high", s.preference("mock", "a").thinking.?);
    try t.expectEqualStrings("low", s.preference("mock", "b").thinking.?);
    try t.expectEqualStrings("off", s.preference("elsewhere", "a").thinking.?);
    try t.expectEqualStrings("medium", s.thinking.?);
    try t.expectEqualStrings("light", s.theme.?);
    try t.expect(try saved.saveStartup(a, io, "mock", catalog, .{ .model_thinking = .{ .id = "a", .level = null } }));
    for ([_][]const u8{ "system", "light/dark" }) |theme| {
        const previous = try Snapshot.open(a, io, root);
        try t.expect(try previous.saveStartup(a, io, "", &.{}, .{ .theme = theme }));
        const updated = try Snapshot.open(a, io, root);
        try t.expectEqualStrings(theme, (try parse(a, updated.original.?)).object.get("theme").?.string);
        try t.expect(!(try updated.saveStartup(a, io, "", &.{}, .{ .theme = theme })));
    }
    const reset = try Snapshot.open(a, io, root);
    try t.expect(try reset.saveStartup(a, io, "", &.{}, .{ .theme = null }));
    var final = try config.parse(a, (try Snapshot.open(a, io, root)).original.?);
    defer final.deinit(a);
    try t.expect(final.preference("mock", "a").thinking == null);
    try t.expect(final.theme == null);
    try t.expectEqualStrings("low", final.preference("mock", "b").thinking.?);
    try t.expectEqualStrings("medium", final.thinking.?);
}

test "startup choices store an exact ordered scope without changing the provider or settings boundaries" {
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
    const catalog: []const models.Model = &.{
        .{ .provider = "mock", .id = "mock-alpha", .name = "Alpha" },
        .{ .provider = "mock", .id = "mock-beta", .name = "Beta" },
        .{ .provider = "mock", .id = "mock-gamma:high", .name = "Gamma literal" },
    };
    const initial = "{\"defaultProvider\":\"mock\",\"defaultTools\":[\"read\"],\"unknown\":{\"n\":9007199254740993}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = initial });
    const before = try Snapshot.open(a, io, root);
    try t.expectError(error.ProfileProviderNotPinned, before.saveStartup(a, io, "unknown", catalog, .{ .model = "mock-beta" }));
    try t.expectError(error.UnknownModel, before.saveStartup(a, io, "mock", catalog, .{ .model = "not-listed" }));
    try t.expectError(error.InvalidModel, before.saveStartup(a, io, "mock", catalog, .{ .model = "mock-*" }));
    try t.expectError(error.InvalidStartupScope, before.saveStartup(a, io, "mock", catalog, .{ .scope = &.{} }));
    try t.expectError(error.InvalidStartupScope, before.saveStartup(a, io, "mock", catalog, .{ .scope = &.{
        .{ .modelId = "mock-alpha" }, .{ .modelId = "mock-alpha" },
    } }));
    try t.expectError(error.InvalidStartupScope, before.saveStartup(a, io, "mock", catalog, .{ .scope = &.{
        .{ .modelId = "mock-gamma:high" },
    } }));
    try t.expectEqualStrings(initial, (try Snapshot.open(a, io, root)).original.?);
    try t.expect(try before.saveStartup(a, io, "mock", catalog, .{ .model = "mock-beta" }));
    const ordered: []const ScopeEntry = &.{
        .{ .modelId = "mock-beta", .thinkingLevel = "medium" },
        .{ .modelId = "mock-alpha", .thinkingLevel = "off" },
    };
    try t.expectError(error.ProfileDisplayFileChanged, before.saveStartup(a, io, "mock", catalog, .{ .scope = ordered }));
    try t.expect(try (try Snapshot.open(a, io, root)).saveStartup(a, io, "mock", catalog, .{ .scope = ordered }));
    const current = try Snapshot.open(a, io, root);
    try t.expect(!(try current.saveStartup(a, io, "mock", catalog, .{ .scope = ordered })));
    const saved = current.original.?;
    var settings = try config.parse(a, saved);
    defer settings.deinit(a);
    try t.expectEqualStrings("mock", settings.provider.?);
    try t.expectEqualStrings("mock-beta", settings.model.?);
    try t.expectEqualStrings("read", settings.tools.?[0]);
    const parsed = try models.scope(a, catalog, settings.enabled_models);
    try t.expectEqual(@as(usize, 2), parsed.len);
    try t.expectEqualStrings("mock-beta", parsed[0].model.id);
    try t.expectEqualStrings("medium", parsed[0].thinking.?);
    try t.expectEqualStrings("mock-alpha", parsed[1].model.id);
    try t.expectEqualStrings("off", parsed[1].thinking.?);
    const doc = try parse(a, saved);
    try t.expectEqualStrings("9007199254740993", doc.object.get("unknown").?.object.get("n").?.number_string);
}
