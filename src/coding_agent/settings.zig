//! settings.json global + project merge.
const std = @import("std");
const Io = std.Io;

const Allocator = std.mem.Allocator;
const tools_mod = @import("../agent/tools.zig");
const resources = @import("resources.zig");
const Value = std.json.Value;
const QueueMode = @import("../agent/inbox.zig").Mode;
const CodeIndent = @import("../tui/markdown.zig").CodeIndent;

/// Earendil Pi's startup list; --tools '*' opts into all native tools.
pub const default_tools = [_][]const u8{ "read", "bash", "edit", "write" };
/// Data-only model preferences keyed by the exact Pi provider/model ID.
pub const ModelPreference = struct {
    thinking: ?[]const u8 = null,
    reserve_tokens: ?usize = null,
    keep_recent_tokens: ?usize = null,
};

pub const max_model_preferences = 512;

/// Trusted user-profile preferences, not request replay admission. The
/// provider transport must still enforce its separate effect and wait rules.
pub const ProviderRetryPreferences = struct {
    pub const max_allowed_retries = 5;
    pub const default_server_delay_ms = 60_000;
    pub const max_configured_delay_ms = 3_600_000;

    max_retries: usize = 0,
    max_retry_delay_ms: usize = default_server_delay_ms,

    fn layer(self: ProviderRetryPreferences, object: std.json.ObjectMap) !ProviderRetryPreferences {
        var next = self;
        if (object.get("maxRetries")) |value| {
            if (value != .integer or value.integer < 0 or value.integer > max_allowed_retries)
                return error.InvalidProviderRetryCount;
            next.max_retries = @intCast(value.integer);
        }
        if (object.get("maxRetryDelayMs")) |value| {
            if (value != .integer or value.integer < 0 or value.integer > max_configured_delay_ms)
                return error.InvalidProviderRetryServerDelay;
            next.max_retry_delay_ms = @intCast(value.integer);
        }
        return next;
    }

    /// Zero removes only the optional per-server delay limit, never a
    /// transport-wide wait/deadline. Max retries of zero is still one shot.
    pub fn serverDelayLimit(self: ProviderRetryPreferences) ?usize {
        return if (self.max_retry_delay_ms == 0) null else self.max_retry_delay_ms;
    }

    pub const max_total_wait_ms = 300_000;

    /// Produced from trusted local request state, not by a provider, an
    /// extension, a project file, or a protocol request. Unset facts deny.
    pub const OneShotRequest = struct {
        origin: enum { other, explicit_cli_single_text } = .other,
        route: enum { unqualified, exact_builtin_stateless_text } = .unqualified,
        history: enum { unknown, fresh_no_session, existing_or_continuation } = .unknown,
        media: enum { unknown, text_only, attached } = .unknown,
        tools: enum { unknown, explicitly_disabled, admitted } = .unknown,
        agent_retry: enum { unknown, disabled, active } = .unknown,
        handling: enum { before_request, committed_output, aborted } = .aborted,
    };

    pub const Admission = union(enum) {
        not_requested,
        unsupported_request,
        agent_retries_enabled,
        one_shot: Budget,

        pub const Budget = struct {
            max_retries: usize,
            server_delay_limit_ms: ?usize,
            total_wait_limit_ms: usize,
        };
    };

    /// Pure candidate admission for future controlled wiring. A permitted
    /// attempt can still consume provider usage; this only excludes tool,
    /// session and continuation effects. The transport must independently
    /// reject unapproved statuses, nonterminal or partial streams, and waits
    /// exceeding actual deadline/total budget. No I/O or activation here.
    pub fn admit(self: ProviderRetryPreferences, request: OneShotRequest) Admission {
        if (self.max_retries == 0) return .not_requested;
        if (self.max_retries > max_allowed_retries or self.max_retry_delay_ms > max_configured_delay_ms)
            return .unsupported_request;
        if (request.origin != .explicit_cli_single_text or request.route != .exact_builtin_stateless_text or
            request.history != .fresh_no_session or request.media != .text_only or request.tools != .explicitly_disabled or
            request.handling != .before_request) return .unsupported_request;
        if (request.agent_retry != .disabled) return .agent_retries_enabled;
        return .{ .one_shot = .{
            .max_retries = self.max_retries,
            .server_delay_limit_ms = self.serverDelayLimit(),
            .total_wait_limit_ms = max_total_wait_ms,
        } };
    }
};

pub const ProviderTransport = enum {
    auto,
    sse,
    websocket,
    @"websocket-cached",

    fn parse(value: std.json.Value) !ProviderTransport {
        if (value != .string) return error.InvalidProviderTransport;
        return std.meta.stringToEnum(ProviderTransport, value.string) orelse error.InvalidProviderTransport;
    }

    // Other native endpoints and explicit overrides retain their current
    // wire behavior. Do not silently substitute SSE for a requested socket.
    pub fn useNativeResponsesSse(self: ProviderTransport, canonical_responses: bool, tools_disabled: bool) !bool {
        if (!canonical_responses or self == .auto) return false;
        return switch (self) {
            .auto => false,
            .sse => if (tools_disabled) true else error.ProviderTransportRequiresNoTools,
            .websocket, .@"websocket-cached" => error.ProviderWebSocketTransportUnavailable,
        };
    }
};

// Profile preference for a future connect phase; it cannot open or prolong
// any connection, change HTTP inactivity or disable an outer request timer.
pub const WebSocketConnectBudget = struct {
    pub const default_ms: usize = 15_000;
    pub const max_ms: usize = 3_600_000;

    timeout_ms: ?usize = default_ms,

    fn parse(value: std.json.Value) !WebSocketConnectBudget {
        const ms: ?usize = switch (value) {
            .integer => if (value.integer == 0)
                null
            else if (value.integer > 0 and value.integer <= max_ms)
                @intCast(value.integer)
            else
                return error.InvalidWebSocketConnectTimeout,
            .string => if (std.mem.eql(u8, value.string, "disabled")) null else return error.InvalidWebSocketConnectTimeout,
            else => return error.InvalidWebSocketConnectTimeout,
        };
        return .{ .timeout_ms = ms };
    }

    pub fn remaining(self: WebSocketConnectBudget, outer_ms: ?usize) !?usize {
        if (outer_ms) |outer| {
            if (outer == 0) return error.ProviderConnectionDeadlineElapsed;
            return @min(self.timeout_ms orelse outer, outer);
        }
        return self.timeout_ms;
    }
};

pub const QuietStartup = enum { full, header, quiet };
pub const NoticeSettings = @import("notices.zig").Preferences;

pub const FullscreenExitOutput = enum { unchanged, transcript, @"resume-hint" };

const default_autocomplete_limit: usize = 4;
const default_terminal_progress = false;
const default_collapse_changelog = false;

fn parseAutocompleteLimit(value: Value) error{InvalidAutocompleteSize}!usize {
    const bounded: usize = switch (value) {
        .integer => |n| @intCast(@min(@max(n, 3), 20)),
        .float => |n| if (std.math.isFinite(n)) @intFromFloat(@min(@max(@floor(n), 3.0), 20.0)) else return error.InvalidAutocompleteSize,
        else => return error.InvalidAutocompleteSize,
    };
    return bounded;
}

fn parseOutputPad(value: Value) ?bool {
    if (value != .integer or (value.integer != 0 and value.integer != 1)) return null;
    return value.integer == 1;
}

fn parseEditorPadding(value: Value) ?usize {
    return switch (value) {
        .integer => @as(usize, @intCast(std.math.clamp(value.integer, 0, 3))),
        .float => if (std.math.isFinite(value.float)) @as(usize, @intFromFloat(std.math.clamp(value.float, 0, 3))) else null,
        else => null,
    };
}

const WheelPreference = @import("../tui/wheel.zig").Preference;

fn parseTranscriptWheel(value: Value) ?WheelPreference {
    return switch (value) {
        .string => |mode| if (std.mem.eql(u8, mode, "auto")) .auto else null,
        .integer => |lines| if (lines >= 1 and lines <= 100) .{ .lines = @intCast(lines) } else null,
        else => null,
    };
}

fn parseCodeBlockIndent(value: Value) ?CodeIndent {
    if (value != .string) return null;
    return CodeIndent.parse(value.string);
}

fn parseTerminalProgress(value: Value) ?bool {
    return if (value == .bool) value.bool else null;
}

fn parseCollapseChangelog(value: Value) ?bool {
    return if (value == .bool) value.bool else null;
}

const TranscriptScrollbar = @import("../tui/picker.zig").Scrollbar;

fn parseFullscreenScrollbar(value: Value) ?TranscriptScrollbar {
    if (value != .string) return null;
    return std.meta.stringToEnum(TranscriptScrollbar, value.string);
}

const PaletteDepthPreference = enum {
    automatic,
    indexed,
    rgb,

    fn parse(value: Value) ?PaletteDepthPreference {
        return switch (value) {
            .bool => if (value.bool) .rgb else .indexed,
            .string => if (std.mem.eql(u8, value.string, "auto")) .automatic else null,
            else => null,
        };
    }

    fn fromSetting(value: ?bool) PaletteDepthPreference {
        return if (value) |enabled| (if (enabled) .rgb else .indexed) else .automatic;
    }

    fn setting(self: PaletteDepthPreference) ?bool {
        return switch (self) {
            .automatic => null,
            .indexed => false,
            .rgb => true,
        };
    }
};

/// Reloadable local presentation only. Never carries a provider, a path,
/// terminal clipboard/image permission, tools or an endpoint.
pub const LocalPresentation = struct {
    pub const Escape = @import("../tui/editor.zig").DoubleEscapeAction;
    pub const Mermaid = enum { off, final, streaming };
    const TreeFilter = @import("../tui/picker.zig").Filter;

    double_escape: Escape = .none,
    double_escape_explicit_none: bool = false,
    tree_filter: ?TreeFilter = null,
    tree_filter_rejected: bool = false,
    // A malformed owner preference does not replace the last committed choice.
    show_hardware_cursor: ?bool = false,
    clear_on_shrink: ?bool = null,
    transcript_wheel: ?WheelPreference = null,
    mermaid: Mermaid = .off,
    // A staged malformed hint holds the previous committed padding.
    output_pad: ?bool = false,
    output_pad_omitted: bool = true,
    autocomplete_max_visible: usize = default_autocomplete_limit,
    // Malformed present padding retains the last committed editor inset.
    editor_padding_x: ?usize = 0,
    // A present malformed indent leaves the last good decoration in place.
    code_block_indent: ?CodeIndent = CodeIndent.standard,
    // A present malformed exit preference holds the last good owner choice.
    fullscreen_exit_output: ?FullscreenExitOutput = .unchanged,
    terminal_links: ?bool = null,
    terminal_progress: ?bool = default_terminal_progress,
    collapse_changelog: ?bool = default_collapse_changelog,
    // A malformed present setting holds the last good owner depth.
    palette_depth: ?PaletteDepthPreference = .automatic,
    // Malformed owner input keeps the last committed scrollbar.
    transcript_scrollbar: ?TranscriptScrollbar = .auto,

    pub fn ownerPaletteReloadAllowed(s: *const Settings, color_output: bool, local_fullscreen: bool, has_owner: bool) bool {
        return color_output and local_fullscreen and has_owner and s.project_palette_depth == null;
    }

    pub fn fromStartup(s: Settings) LocalPresentation {
        return .{
            .double_escape = s.double_escape,
            .double_escape_explicit_none = s.double_escape_explicit_none,
            .tree_filter = s.tree_filter,
            .show_hardware_cursor = s.show_hardware_cursor,
            .clear_on_shrink = s.terminal_clear_on_shrink,
            .transcript_wheel = s.transcript_wheel,
            .mermaid = if (s.markdown_mermaid_final) .final else if (s.markdown_mermaid_streaming) .streaming else .off,
            .output_pad = s.output_pad,
            .output_pad_omitted = !s.output_pad_explicit,
            .autocomplete_max_visible = s.autocomplete_max_visible,
            .code_block_indent = s.markdown_code_indent,
            .editor_padding_x = s.editor_padding_x,
            .fullscreen_exit_output = s.fullscreen_exit_output,
            .terminal_links = if (s.terminal_links_explicit) s.terminal_links else null,
            .terminal_progress = s.terminal_progress,
            .collapse_changelog = s.collapse_changelog,
            .palette_depth = PaletteDepthPreference.fromSetting(s.true_color),
            .transcript_scrollbar = s.transcript_scrollbar,
        };
    }

    pub fn composerDoubleEscape(self: LocalPresentation, owned_local_fullscreen: bool) Escape {
        if (owned_local_fullscreen and self.double_escape == .none and !self.double_escape_explicit_none) return .tree;
        return self.double_escape;
    }

    /// The automatic depth is captured once from the launcher's existing hints.
    pub fn stagedPaletteRgb(self: LocalPresentation, staged: LocalPresentation, automatic_rgb: bool) bool {
        const choice = staged.palette_depth orelse (self.palette_depth orelse .automatic);
        return choice.setting() orelse automatic_rgb;
    }

    /// Only a later local fullscreen chooser observes a committed owner
    /// value. A trusted project limit admitted at startup stays in force.
    pub fn autocompleteLimit(self: *const LocalPresentation, startup: *const Settings, local_fullscreen: bool) usize {
        if (!local_fullscreen) return startup.autocomplete_max_visible;
        return startup.project_autocomplete_max_visible orelse self.autocomplete_max_visible;
    }

    pub fn composerPadding(self: LocalPresentation, startup: *const Settings, owned_local_fullscreen: bool) usize {
        if (!owned_local_fullscreen) return startup.editor_padding_x;
        return startup.project_editor_padding_x orelse (self.editor_padding_x orelse startup.editor_padding_x);
    }

    pub fn codeBlockIndent(self: LocalPresentation, startup_project: ?CodeIndent) CodeIndent {
        return startup_project orelse (self.code_block_indent orelse CodeIndent.standard);
    }

    /// Only normal exit from an owned local fullscreen may use the committed
    /// choice. Trusted launches keep their original startup-effective value.
    pub fn exitOutput(self: LocalPresentation, startup: FullscreenExitOutput, owner_reload_allowed: bool) FullscreenExitOutput {
        if (!owner_reload_allowed) return startup;
        return self.fullscreen_exit_output orelse startup;
    }

    /// A later owned local picker may change its cadence, never whether it
    /// requests or consumes wheel reports.
    pub fn transcriptWheel(self: LocalPresentation, startup: ?WheelPreference, owned_local_fullscreen: bool) ?WheelPreference {
        const admitted = startup orelse return null;
        if (!owned_local_fullscreen) return admitted;
        return self.transcript_wheel orelse admitted;
    }

    /// A committed owner preference can only tune a previously admitted
    /// progress channel for a later turn; it cannot create one.
    pub fn laterTurnProgress(self: LocalPresentation, startup_enabled: bool, owner_reload_allowed: bool) bool {
        if (!startup_enabled or !owner_reload_allowed) return startup_enabled;
        return self.terminal_progress orelse startup_enabled;
    }

    /// Later owned local output can change its presentation only within
    /// the launcher's already established hyperlink allowance.
    pub fn laterTurnLinks(self: LocalPresentation, startup_enabled: bool, owner_reload_allowed: bool) bool {
        if (!startup_enabled or !owner_reload_allowed) return startup_enabled;
        return self.terminal_links orelse startup_enabled;
    }

    /// Only the owner preference for the next admitted local /changelog.
    /// Everywhere else retains the startup renderer choice.
    pub fn collapseChangelog(self: LocalPresentation, startup: bool, owner_reload_allowed: bool) bool {
        if (!owner_reload_allowed) return startup;
        return self.collapse_changelog orelse startup;
    }

    pub fn transcriptScrollbar(self: LocalPresentation, startup: *const Settings, owned_local_fullscreen: bool) TranscriptScrollbar {
        if (!owned_local_fullscreen) return startup.transcript_scrollbar;
        return startup.project_transcript_scrollbar orelse (self.transcript_scrollbar orelse startup.transcript_scrollbar);
    }

    pub fn treeFilter(self: LocalPresentation, startup: *const Settings) ?TreeFilter {
        return startup.project_tree_filter orelse self.tree_filter orelse .default;
    }

    pub fn composerHardwareCursor(self: LocalPresentation, startup: *const Settings, owned_local_fullscreen: bool) bool {
        if (!owned_local_fullscreen) return startup.show_hardware_cursor;
        return startup.project_show_hardware_cursor orelse (self.show_hardware_cursor orelse startup.show_hardware_cursor);
    }

    pub fn collectedAssistantOutputPad(self: LocalPresentation, startup: *const Settings, owned_collected: bool, fallback: bool) bool {
        if (!owned_collected) return fallback;
        if (startup.project_output_pad) |explicit| return explicit;
        // Match the default one cell only here; the separate report policy stays opt-in.
        return self.output_pad_omitted or (self.output_pad orelse false);
    }

    fn merged(self: LocalPresentation, obj: std.json.ObjectMap) !LocalPresentation {
        var out = self;
        if (obj.get("fullscreenScrollbar")) |value| out.transcript_scrollbar = parseFullscreenScrollbar(value);
        if (obj.get("collapseChangelog")) |value| out.collapse_changelog = parseCollapseChangelog(value);
        if (obj.get("treeFilterMode")) |value| {
            out.tree_filter = if (value == .string) (TreeFilter.fromConfig(value.string) catch null) else null;
            out.tree_filter_rejected = out.tree_filter == null;
        }
        if (obj.get("showHardwareCursor")) |value| out.show_hardware_cursor = if (value == .bool) value.bool else null;
        if (obj.get("outputPad")) |value| {
            out.output_pad = parseOutputPad(value);
            out.output_pad_omitted = false;
        }
        if (obj.get("fullscreenWheelScrollLines")) |value| out.transcript_wheel = parseTranscriptWheel(value);
        if (obj.get("editorPaddingX")) |value| out.editor_padding_x = parseEditorPadding(value);
        if (obj.get("fullscreenExitOutput")) |value| {
            out.fullscreen_exit_output = if (value == .string)
                std.meta.stringToEnum(FullscreenExitOutput, value.string)
            else
                null;
        }
        if (obj.get("doubleEscapeAction")) |value| {
            if (value != .string) return error.InvalidDoubleEscapeAction;
            out.double_escape = std.meta.stringToEnum(Escape, value.string) orelse return error.InvalidDoubleEscapeAction;
            out.double_escape_explicit_none = out.double_escape == .none;
        }
        if (obj.get("terminal")) |terminal| {
            if (terminal == .object) if (terminal.object.get("clearOnShrink")) |value| {
                if (value != .bool) return error.InvalidTerminalClearOnShrink;
                out.clear_on_shrink = value.bool;
            };
            if (terminal == .object) {
                if (terminal.object.get("showTerminalProgress")) |value| out.terminal_progress = parseTerminalProgress(value);
                if (terminal.object.get("hyperlinks")) |value| out.terminal_links = value == .bool and value.bool;
                if (terminal.object.get("trueColor")) |value| out.palette_depth = PaletteDepthPreference.parse(value);
            } else {
                out.terminal_progress = null;
                out.palette_depth = null;
            }
        }
        if (obj.get("markdown")) |markdown| {
            if (markdown == .object) {
                if (markdown.object.get("codeBlockIndent")) |value| out.code_block_indent = parseCodeBlockIndent(value);
            } else {
                out.code_block_indent = null;
            }
            if (markdown == .object) if (markdown.object.get("mermaid")) |value| {
                out.mermaid = if (value == .string and std.mem.eql(u8, value.string, "final"))
                    .final
                else if (value == .string and std.mem.eql(u8, value.string, "streaming"))
                    .streaming
                else
                    .off;
            };
        }
        return out;
    }

    pub fn commit(self: *LocalPresentation, staged: LocalPresentation) void {
        const last_good_pad = self.output_pad orelse false;
        const last_good_pad_omitted = self.output_pad_omitted;
        const last_good_cursor = self.show_hardware_cursor orelse true;
        const last_good_wheel = self.transcript_wheel;
        const last_good_indent = self.code_block_indent orelse CodeIndent.standard;
        const last_good_editor_padding = self.editor_padding_x orelse 0;
        const last_good_exit = self.fullscreen_exit_output orelse .unchanged;
        const last_good_links = self.terminal_links;
        const last_good_progress = self.terminal_progress orelse default_terminal_progress;
        const last_good_changelog = self.collapse_changelog orelse default_collapse_changelog;
        const last_good_depth = self.palette_depth orelse .automatic;
        const last_good_tree_filter = self.tree_filter;
        const last_good_scrollbar = self.transcript_scrollbar orelse .auto;
        self.* = staged;
        if (self.tree_filter_rejected) self.tree_filter = last_good_tree_filter;
        self.tree_filter_rejected = false;
        if (self.transcript_scrollbar == null) self.transcript_scrollbar = last_good_scrollbar;
        if (self.palette_depth == null) self.palette_depth = last_good_depth;
        if (self.output_pad == null) {
            self.output_pad = last_good_pad;
            self.output_pad_omitted = last_good_pad_omitted;
        }
        if (self.code_block_indent == null) self.code_block_indent = last_good_indent;
        if (self.editor_padding_x == null) self.editor_padding_x = last_good_editor_padding;
        if (self.fullscreen_exit_output == null) self.fullscreen_exit_output = last_good_exit;
        if (self.terminal_progress == null) self.terminal_progress = last_good_progress;
        if (self.terminal_links == null) self.terminal_links = last_good_links;
        if (self.collapse_changelog == null) self.collapse_changelog = last_good_changelog;
        self.transcript_wheel = if (last_good_wheel) |admitted| self.transcript_wheel orelse admitted else null;
        if (self.show_hardware_cursor == null) self.show_hardware_cursor = last_good_cursor;
    }

    /// Stage the exact owner-selected user profile only. A malformed or
    /// nonordinary file refuses the reload; absence means defaults.
    pub fn stage(gpa: Allocator, io: Io, user_dir: []const u8) !LocalPresentation {
        const dir = Io.Dir.cwd().openDir(io, user_dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        defer dir.close(io);
        const raw = (@import("configured_files.zig").readOrdinaryChild(gpa, io, dir, "settings.json", 1024 * 1024, false) catch |err| switch (err) {
            error.ConfiguredResourceMissing => return .{},
            else => return err,
        }) orelse unreachable;
        defer gpa.free(raw);
        const bom = "\xef\xbb\xbf";
        const document = if (std.mem.startsWith(u8, raw, bom)) raw[bom.len..] else raw;
        const parsed = try std.json.parseFromSlice(Value, gpa, document, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidSettings;
        var staged = try (LocalPresentation{}).merged(parsed.value.object);
        if (parsed.value.object.get("autocompleteMaxVisible")) |value| {
            staged.autocomplete_max_visible = try parseAutocompleteLimit(value);
        }
        return staged;
    }
};

/// Preferences for a future explicitly owned local image view. They do not
/// control provider attachments, detect a terminal, or authorize escape bytes.
pub const TerminalImageSettings = struct {
    pub const Protocol = enum { disabled, auto, kitty, iterm2 };
    pub const Destination = enum { owned_local_view, regular_text, redirected, jsonl, rpc };
    pub const Capability = enum { unverified, kitty_direct_rgba };

    pub const max_width_cells = 160;
    show_images: bool = false,
    protocol: Protocol = .auto,
    width_cells: usize = 60,

    pub fn kittyColumns(self: TerminalImageSettings, destination: Destination, capability: Capability, available: usize) ?usize {
        if (!self.show_images or self.protocol != .kitty or destination != .owned_local_view or
            capability != .kitty_direct_rgba or available == 0 or
            self.width_cells == 0 or self.width_cells > max_width_cells) return null;
        return @min(self.width_cells, available);
    }

    fn layer(self: TerminalImageSettings, terminal: std.json.ObjectMap) !TerminalImageSettings {
        var result = self;
        if (terminal.get("showImages")) |value| {
            if (value != .bool) return error.InvalidTerminalShowImages;
            result.show_images = value.bool;
        }
        if (terminal.get("images")) |value| {
            result.protocol = switch (value) {
                .bool => if (!value.bool) .disabled else return error.InvalidTerminalImageProtocol,
                .string => if (std.mem.eql(u8, value.string, "auto")) .auto else if (std.mem.eql(u8, value.string, "kitty")) .kitty else if (std.mem.eql(u8, value.string, "iterm2")) .iterm2 else return error.InvalidTerminalImageProtocol,
                else => return error.InvalidTerminalImageProtocol,
            };
        }
        if (terminal.get("imageWidthCells")) |value| {
            if (value != .integer or value.integer < 1 or value.integer > max_width_cells) return error.InvalidTerminalImageWidth;
            result.width_cells = @intCast(value.integer);
        }
        return result;
    }
};

/// Local branch-summary preview policy. Neither setting is consent to run
/// a provider, carry content to another branch, or generate a summary.
pub const BranchSummarySettings = struct {
    reserve_tokens: usize = 16_384,
    skip_prompt: bool = false,

    pub fn available(self: BranchSummarySettings, known_window: ?usize) ?usize {
        const window = known_window orelse return null;
        if (window <= self.reserve_tokens) return null;
        return window - self.reserve_tokens;
    }

    fn layer(self: BranchSummarySettings, value: Value) !BranchSummarySettings {
        if (value != .object) return error.InvalidBranchSummary;
        var next = self;
        if (value.object.get("reserveTokens")) |reserve| {
            if (reserve != .integer or reserve.integer < 0 or reserve.integer > 1_000_000_000)
                return error.InvalidBranchSummary;
            next.reserve_tokens = @intCast(reserve.integer);
        }
        if (value.object.get("skipPrompt")) |skip| {
            if (skip != .bool) return error.InvalidBranchSummary;
            next.skip_prompt = skip.bool;
        }
        return next;
    }
};

test "branch summary settings layer independently and invalid pairs do not partially apply" {
    const t = std.testing;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try t.expectEqual(BranchSummarySettings{}, s.branch_summary);
    try t.expect(s.branch_summary.available(null) == null);
    try t.expect(s.branch_summary.available(16_384) == null);
    try t.expectEqual(@as(?usize, 1), s.branch_summary.available(16_385));

    try layer(t.allocator, &s, "{\"branchSummary\":{\"reserveTokens\":2,\"skipPrompt\":true}}");
    try layerScoped(t.allocator, &s, "{\"branchSummary\":{\"reserveTokens\":3}}", false);
    try t.expectEqual(BranchSummarySettings{ .reserve_tokens = 3, .skip_prompt = true }, s.branch_summary);
    try t.expectEqual(@as(?usize, 7), s.branch_summary.available(10));
    try layerScoped(t.allocator, &s, "{\"branchSummary\":{\"skipPrompt\":false}}", false);
    try t.expectEqual(BranchSummarySettings{ .reserve_tokens = 3 }, s.branch_summary);
    for ([_][]const u8{
        "{\"branchSummary\":null}",
        "{\"branchSummary\":{\"reserveTokens\":-1}}",
        "{\"branchSummary\":{\"reserveTokens\":1.5}}",
        "{\"branchSummary\":{\"reserveTokens\":1000000001}}",
        "{\"branchSummary\":{\"reserveTokens\":4,\"skipPrompt\":1}}",
    }) |bad| {
        try t.expectError(error.InvalidBranchSummary, layer(t.allocator, &s, bad));
        try t.expectEqual(BranchSummarySettings{ .reserve_tokens = 3 }, s.branch_summary);
    }
    try layer(t.allocator, &s, "{\"branchSummary\":{\"reserveTokens\":0}}");
    try t.expectEqual(@as(?usize, 20), s.branch_summary.available(20));
    try t.expect(s.branch_summary.available(0) == null);
}

test "an external editor is opt-in and trusted projects cannot select it" {
    const t = std.testing;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    const absolute = if (@import("builtin").os.tag == .windows) "C:\\\\Apps\\\\editor.exe" else "/opt/apps/editor";
    const document = try std.fmt.allocPrint(t.allocator, "{{\"externalEditor\":\"{s}\"}}", .{absolute});
    defer t.allocator.free(document);
    try layerScoped(t.allocator, &s, document, false);
    try t.expect(s.external_editor == null);
    try layerScoped(t.allocator, &s, document, true);
    try t.expect(s.external_editor != null);
    try layerScoped(t.allocator, &s, "{\"externalEditor\":null}", false);
    try t.expect(s.external_editor != null);
    try layerScoped(t.allocator, &s, "{\"externalEditor\":\"editor --wait\"}", true);
    try t.expect(s.external_editor == null);
}

test "fullscreen copy on select is profile-owned and uses a strict boolean" {
    const t = std.testing;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try t.expect(!s.draft_copy_on_select);
    try layerScoped(t.allocator, &s, "{\"fullscreenCopyOnSelect\":true}", false);
    try t.expect(!s.draft_copy_on_select);
    try layerScoped(t.allocator, &s, "{\"fullscreenCopyOnSelect\":true}", true);
    try layerScoped(t.allocator, &s, "{\"fullscreenCopyOnSelect\":false}", false);
    try t.expect(s.draft_copy_on_select);
    try t.expectError(error.InvalidFullscreenCopyOnSelect, layerScoped(t.allocator, &s, "{\"fullscreenCopyOnSelect\":\"yes\"}", true));
}

pub const Settings = struct {
    model: ?[]const u8 = null,
    session_dir: ?[]const u8 = null,
    theme: ?[]const u8 = null,
    external_editor: ?[]const u8 = null,
    true_color: ?bool = null,
    // An admitted project choice remains fixed at startup, including explicit auto.
    project_palette_depth: ?PaletteDepthPreference = null,
    terminal_progress: bool = default_terminal_progress,
    terminal_images: TerminalImageSettings = .{},
    notices: NoticeSettings = .{},
    // Only a user's profile may explicitly opt into terminal link targets.
    terminal_links: bool = false,
    terminal_links_explicit: bool = false,
    markdown_code_indent: CodeIndent = CodeIndent.standard,
    // A valid admitted project decoration, including an explicit empty string.
    project_markdown_code_indent: ?CodeIndent = null,
    markdown_mermaid_final: bool = false,
    markdown_mermaid_streaming: bool = false,
    output_pad: bool = false,
    output_pad_explicit: bool = false,
    // Preserve a valid startup project override, including an explicit zero.
    project_output_pad: ?bool = null,
    quiet_startup: QuietStartup = .full,
    tui_mode: @import("../tui/theme.zig").Mode = .regular,
    fullscreen_exit_output: FullscreenExitOutput = .unchanged,
    transcript_scrollbar: @import("../tui/picker.zig").Scrollbar = .auto,
    project_transcript_scrollbar: ?TranscriptScrollbar = null,
    transcript_wheel: ?@import("../tui/wheel.zig").Preference = null,
    draft_copy_on_select: bool = false,
    terminal_clear_on_shrink: ?bool = null,
    collapse_changelog: bool = default_collapse_changelog,
    autocomplete_max_visible: usize = default_autocomplete_limit,
    project_autocomplete_max_visible: ?usize = null,
    editor_padding_x: usize = 0,
    project_editor_padding_x: ?usize = null,
    double_escape: @import("../tui/editor.zig").DoubleEscapeAction = .none,
    double_escape_explicit_none: bool = false,
    show_hardware_cursor: bool = false,
    project_show_hardware_cursor: ?bool = null,
    tree_filter: ?LocalPresentation.TreeFilter = null,
    project_tree_filter: ?LocalPresentation.TreeFilter = null,
    enable_skill_commands: bool = true,
    steering_mode: QueueMode = .@"one-at-a-time",
    follow_up_mode: QueueMode = .@"one-at-a-time",
    provider: ?[]const u8 = null,
    thinking: ?[]const u8 = null,
    model_preferences: std.StringArrayHashMapUnmanaged(ModelPreference) = .empty,
    // The outer slice is owned; individual entries refer to static tool names.
    tools: ?[]const []const u8 = null,
    enabled_models: ?[]const []const u8 = null,
    max_turns: usize = 16,
    max_output_tokens: ?usize = null,
    retry: @import("../agent/loop.zig").RetryPolicy = .{},
    provider_timeout_ms: ?usize = null,
    provider_retry: ProviderRetryPreferences = .{},
    provider_transport: ProviderTransport = .auto,
    websocket_connect: WebSocketConnectBudget = .{},
    http_idle_timeout_ms: ?usize = @import("../ai/transport.zig").default_http_idle_timeout_ms,
    auto_compaction: bool = false,
    compaction: @import("../agent/budget.zig").Policy = .{},
    branch_summary: BranchSummarySettings = .{},
    block_images: bool = false,
    resize_explicit_png: bool = false,

    pub fn preference(self: *const Settings, provider: []const u8, id: []const u8) ModelPreference {
        // Model IDs may contain another slash; split at the provider boundary.
        for (self.model_preferences.keys(), self.model_preferences.values()) |key, value| {
            if (key.len <= provider.len or key[provider.len] != '/' or
                !std.mem.eql(u8, key[0..provider.len], provider) or
                !std.mem.eql(u8, key[provider.len + 1 ..], id)) continue;
            return value;
        }
        return .{};
    }

    fn editPreference(self: *Settings, gpa: Allocator, key: []const u8) !*ModelPreference {
        const boundary = std.mem.indexOfScalar(u8, key, '/') orelse return error.InvalidModelPreference;
        const model_config = @import("models.zig");
        model_config.validateId(key[0..boundary]) catch return error.InvalidModelPreference;
        model_config.validateId(key[boundary + 1 ..]) catch return error.InvalidModelPreference;
        if (self.model_preferences.getPtr(key)) |existing| return existing;
        if (self.model_preferences.count() >= max_model_preferences) return error.TooManyModelPreferences;
        const owned = try gpa.dupe(u8, key);
        errdefer gpa.free(owned);
        const entry = try self.model_preferences.getOrPut(gpa, owned);
        std.debug.assert(!entry.found_existing);
        entry.value_ptr.* = .{};
        return entry.value_ptr;
    }

    /// Keep the caller's explicit window separately. A per-model overlay
    /// must not leave stale values in a session after moving to another model.
    pub fn compactionFor(self: *const Settings, provider: []const u8, id: []const u8, context_window: ?usize) @TypeOf(self.compaction) {
        const preference_value = self.preference(provider, id);
        var effective = self.compaction;
        effective.context_window = context_window orelse effective.context_window;
        effective.reserve_tokens = preference_value.reserve_tokens orelse effective.reserve_tokens;
        effective.keep_recent_tokens = preference_value.keep_recent_tokens orelse effective.keep_recent_tokens;
        return effective;
    }

    pub fn deinit(self: *Settings, gpa: Allocator) void {
        if (self.model) |m| gpa.free(m);
        if (self.theme) |n| gpa.free(n);
        if (self.external_editor) |path| gpa.free(path);
        if (self.session_dir) |d| gpa.free(d);
        if (self.provider) |p| gpa.free(p);
        if (self.tools) |t| gpa.free(t);
        if (self.enabled_models) |patterns| freePatterns(gpa, patterns);
        for (self.model_preferences.keys()) |key| gpa.free(key);
        self.model_preferences.deinit(gpa);
        self.* = undefined;
    }
};

fn isModifier(name: []const u8) bool {
    return name.len > 0 and (name[0] == '+' or name[0] == '-');
}

/// Resolve modifiers against the actual inherited selection, not the universe
/// of native tools. A malformed filter is an error, never implicit full access.
pub fn resolveTools(gpa: Allocator, base: []const []const u8, entries: []const []const u8) ![]const []const u8 {
    const modify = entries.len > 0 and isModifier(entries[0]);
    for (entries) |name| {
        if (name.len == 0 or std.mem.indexOfAny(u8, name, " ,\r\n\t") != null) return error.InvalidToolSelection;
        if (isModifier(name) != modify) return error.MixedToolSelection;
        if (modify and tools_mod.ToolName.fromString(name[1..]) == null) return error.InvalidToolModifier;
    }
    if (!modify) return (tools_mod.ToolFilter{ .allow = entries }).enabledNames(gpa);
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);
    try list.appendSlice(gpa, base);
    for (entries) |entry| {
        const name = tools_mod.ToolName.fromString(entry[1..]).?.asString();
        for (list.items, 0..) |existing, i| {
            if (!std.mem.eql(u8, existing, name)) continue;
            if (entry[0] == '-') _ = list.orderedRemove(i);
            break;
        } else if (entry[0] == '+') try list.append(gpa, name);
    }
    return list.toOwnedSlice(gpa);
}

fn string(v: Value) ![]const u8 {
    if (v != .string or v.string.len == 0 or std.mem.indexOfAny(u8, v.string, "\r\n\x00") != null) return error.InvalidSetting;
    return v.string;
}
fn freePatterns(gpa: Allocator, items: []const []const u8) void {
    for (items) |item| gpa.free(item);
    gpa.free(items);
}

fn copyPatterns(gpa: Allocator, v: Value) ![]const []const u8 {
    if (v != .array or v.array.items.len > 256) return error.InvalidModelPattern;
    const patterns = try gpa.alloc([]const u8, v.array.items.len);
    var count: usize = 0;
    errdefer {
        for (patterns[0..count]) |owned| gpa.free(owned);
        gpa.free(patterns);
    }
    for (v.array.items, 0..) |item, idx| {
        const label = try string(item);
        if (label.len > 384) return error.InvalidModelPattern;
        patterns[idx] = try gpa.dupe(u8, label);
        count += 1;
    }
    return patterns;
}

fn layer(gpa: Allocator, s: *Settings, raw: []const u8) !void {
    return layerScoped(gpa, s, raw, true);
}

/// Project display and content preferences cannot impose or relax the
/// user's provider request deadline or HTTP idle limit, even when trusted.
fn layerScoped(gpa: Allocator, s: *Settings, raw: []const u8, profile_deadline: bool) !void {
    const bom = "\xef\xbb\xbf";
    const document = if (std.mem.startsWith(u8, raw, bom)) raw[bom.len..] else raw;
    var parsed = try std.json.parseFromSlice(Value, gpa, document, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSettings;
    const obj = parsed.value.object;
    if (profile_deadline) {
        const presentation = try LocalPresentation.fromStartup(s.*).merged(obj);
        s.double_escape = presentation.double_escape;
        s.double_escape_explicit_none = presentation.double_escape_explicit_none;
        s.terminal_clear_on_shrink = presentation.clear_on_shrink;
        s.markdown_mermaid_final = presentation.mermaid == .final;
        s.markdown_mermaid_streaming = presentation.mermaid == .streaming;
    }
    if (obj.get("fullscreenScrollbar")) |visibility| {
        const scrollbar = parseFullscreenScrollbar(visibility) orelse return error.InvalidFullscreenScrollbar;
        s.transcript_scrollbar = scrollbar;
        if (!profile_deadline) s.project_transcript_scrollbar = scrollbar;
    }
    if (profile_deadline) {
        // Capturing terminal mouse reports and erase-to-end controls belong
        // to the user's profile; even a trusted project cannot turn them on.
        if (obj.get("fullscreenWheelScrollLines")) |value| {
            s.transcript_wheel = parseTranscriptWheel(value) orelse return error.InvalidFullscreenWheelLines;
        }
        if (obj.get("fullscreenCopyOnSelect")) |value| {
            if (value != .bool) return error.InvalidFullscreenCopyOnSelect;
            s.draft_copy_on_select = value.bool;
        }
        if (obj.get("collapseChangelog")) |value| {
            s.collapse_changelog = parseCollapseChangelog(value) orelse return error.InvalidCollapseChangelog;
        }
    }
    if (profile_deadline) if (obj.get("notices")) |value| {
        if (value != .object) return error.InvalidNoticeSettings;
        if (value.object.get("cacheMisses")) |flag| {
            if (flag != .bool) return error.InvalidNoticeSettings;
            s.notices.cache_misses = flag.bool;
        }
        if (value.object.get("compactionCosts")) |flag| {
            if (flag != .bool) return error.InvalidNoticeSettings;
            s.notices.compaction_costs = flag.bool;
        }
    };
    if (obj.get("showHardwareCursor")) |value| {
        if (value != .bool) return error.InvalidHardwareCursorSetting;
        s.show_hardware_cursor = value.bool;
        if (!profile_deadline) s.project_show_hardware_cursor = value.bool;
    }
    if (obj.get("terminal")) |terminal| {
        if (terminal == .object) {
            if (profile_deadline) s.terminal_images = try s.terminal_images.layer(terminal.object);
            if (terminal.object.get("showTerminalProgress")) |value| {
                s.terminal_progress = parseTerminalProgress(value) orelse return error.InvalidTerminalProgress;
            }
            if (terminal.object.get("hyperlinks")) |value| {
                // Detection is not implemented. "auto" and malformed hints
                // remain inert; only the exact boolean opt-in can add OSC 8.
                s.terminal_links = value == .bool and value.bool;
                s.terminal_links_explicit = true;
            }
            if (terminal.object.get("trueColor")) |value| {
                // "auto" removes a lower-layer preference; an invalid
                // optional hint is inert, not permission for RGB escapes.
                if (PaletteDepthPreference.parse(value)) |choice| {
                    s.true_color = choice.setting();
                    if (!profile_deadline) s.project_palette_depth = choice;
                }
            }
        }
    }
    if (obj.get("quietStartup")) |value| {
        switch (value) {
            .bool => s.quiet_startup = if (value.bool) .quiet else .full,
            .string => if (std.mem.eql(u8, value.string, "header")) {
                s.quiet_startup = .header;
            },
            else => {},
        }
    }
    if (obj.get("outputPad")) |v| {
        if (parseOutputPad(v)) |padding| {
            s.output_pad = padding;
            s.output_pad_explicit = true;
            if (!profile_deadline) s.project_output_pad = padding;
        }
    }
    if (obj.get("markdown")) |markdown| {
        if (markdown == .object) {
            if (markdown.object.get("codeBlockIndent")) |value| {
                // A malformed display hint must not affect a working profile.
                if (parseCodeBlockIndent(value)) |indent| {
                    s.markdown_code_indent = indent;
                    if (!profile_deadline) s.project_markdown_code_indent = indent;
                }
            }
        }
    }
    if (profile_deadline) if (obj.get("externalEditor")) |value| {
        if (value != .string and value != .null) return error.InvalidExternalEditorSetting;
        // An unsupported command string never becomes a shell invocation.
        const name = if (value == .string and @import("../tui/draft_exchange.zig").validProgram(value.string))
            try gpa.dupe(u8, value.string)
        else
            null;
        if (s.external_editor) |old| gpa.free(old);
        s.external_editor = name;
    };
    if (obj.get("theme")) |v| {
        const name = try gpa.dupe(u8, try string(v));
        if (s.theme) |old| gpa.free(old);
        s.theme = name;
    }
    if (obj.get("tuiMode")) |v| s.tui_mode = std.meta.stringToEnum(@TypeOf(s.tui_mode), try string(v)) orelse return error.InvalidTuiMode;
    if (obj.get("fullscreenExitOutput")) |v| {
        if (v == .string) {
            if (std.mem.eql(u8, v.string, "transcript")) s.fullscreen_exit_output = .transcript;
            if (std.mem.eql(u8, v.string, "resume-hint")) s.fullscreen_exit_output = .@"resume-hint";
        }
    }
    const queue_modes = try @import("queue_profile.zig").Modes.parse(obj);
    if (queue_modes.steering) |mode| s.steering_mode = mode;
    if (queue_modes.follow_up) |mode| s.follow_up_mode = mode;
    if (obj.get("autocompleteMaxVisible")) |value| {
        const limit = try parseAutocompleteLimit(value);
        s.autocomplete_max_visible = limit;
        if (!profile_deadline) s.project_autocomplete_max_visible = limit;
    }
    if (obj.get("editorPaddingX")) |value| {
        const padding = parseEditorPadding(value);
        s.editor_padding_x = padding orelse 0;
        if (!profile_deadline) s.project_editor_padding_x = padding;
    }
    if (obj.get("treeFilterMode")) |v| {
        const mode = try LocalPresentation.TreeFilter.fromConfig(try string(v));
        s.tree_filter = mode;
        if (!profile_deadline) s.project_tree_filter = mode;
    }
    if (obj.get("enableSkillCommands") orelse blk: {
        const legacy = obj.get("skills") orelse break :blk null;
        if (legacy != .object) break :blk null;
        break :blk legacy.object.get("enableSkillCommands");
    }) |value| {
        if (value != .bool) return error.InvalidSkillCommandSetting;
        s.enable_skill_commands = value.bool;
    }
    if (obj.get("sessionDir")) |v| {
        const path = try gpa.dupe(u8, try string(v));
        if (s.session_dir) |old| gpa.free(old);
        s.session_dir = path;
    }
    if (obj.get("defaultModel") orelse obj.get("model")) |v| {
        const m = try gpa.dupe(u8, try string(v));
        if (s.model) |prev| gpa.free(prev);
        s.model = m;
    }
    if (obj.get("defaultProvider") orelse obj.get("provider")) |v| {
        const p = try gpa.dupe(u8, try string(v));
        if (s.provider) |prev| gpa.free(prev);
        s.provider = p;
    }
    if (obj.get("enabledModels")) |v| {
        const patterns = try copyPatterns(gpa, v);
        if (s.enabled_models) |old| freePatterns(gpa, old);
        s.enabled_models = patterns;
    }
    if (obj.get("defaultThinkingLevel") orelse obj.get("thinking")) |v| s.thinking = try resources.thinkingLevel(try string(v));
    if (obj.get("modelThinkingLevels")) |v| {
        if (v != .object or v.object.count() > max_model_preferences) return error.InvalidModelPreference;
        for (v.object.keys(), v.object.values()) |key, item| {
            const level = try resources.thinkingLevel(try string(item));
            (try s.editPreference(gpa, key)).thinking = level;
        }
    }
    if (obj.get("maxTurns") orelse obj.get("max_turns")) |v| {
        if (v != .integer or v.integer <= 0 or v.integer > 10000) return error.InvalidTurnLimit;
        s.max_turns = @intCast(v.integer);
    }
    if (obj.get("maxOutputTokens")) |v| {
        if (v != .integer or v.integer <= 0 or v.integer > 1_000_000_000) return error.InvalidOutputLimit;
        s.max_output_tokens = @intCast(v.integer);
    }
    if (profile_deadline) if (obj.get("transport")) |transport| {
        s.provider_transport = try ProviderTransport.parse(transport);
    };
    if (profile_deadline) if (obj.get("websocketConnectTimeoutMs")) |connect| {
        s.websocket_connect = try WebSocketConnectBudget.parse(connect);
    };
    if (profile_deadline) if (obj.get("httpIdleTimeoutMs")) |idle| {
        s.http_idle_timeout_ms = switch (idle) {
            .integer => if (idle.integer == 0) null else if (idle.integer > 0 and idle.integer <= @import("../ai/transport.zig").max_http_idle_timeout_ms)
                @intCast(idle.integer)
            else
                return error.InvalidHttpIdleTimeout,
            .string => if (std.mem.eql(u8, idle.string, "disabled")) null else return error.InvalidHttpIdleTimeout,
            else => return error.InvalidHttpIdleTimeout,
        };
    };
    if (obj.get("retry")) |v| {
        if (v != .object) return error.InvalidRetryPolicy;
        var policy = s.retry;
        if (v.object.get("enabled")) |enabled| {
            if (enabled != .bool) return error.InvalidRetryPolicy;
            policy.enabled = enabled.bool;
        }
        if (v.object.get("maxRetries")) |maximum| {
            if (maximum != .integer or maximum.integer < 0 or maximum.integer > 5) return error.InvalidRetryPolicy;
            policy.max_retries = @intCast(maximum.integer);
        }
        if (v.object.get("baseDelayMs")) |delay| {
            if (delay != .integer or delay.integer < 10 or delay.integer > 60000) return error.InvalidRetryPolicy;
            policy.base_delay_ms = @intCast(delay.integer);
        }
        if (v.object.get("maxAgentDelayMs")) |limit| {
            if (limit != .integer or limit.integer < 10 or limit.integer > 60_000) return error.InvalidRetryPolicy;
            policy.max_agent_delay_ms = @intCast(limit.integer);
        }
        if (profile_deadline) if (v.object.get("provider")) |provider| {
            if (provider != .object) return error.InvalidRetryProviderTimeout;
            const staged = try s.provider_retry.layer(provider.object);
            const deadline_ms = if (provider.object.get("timeoutMs")) |deadline| timeout: {
                if (deadline != .integer or deadline.integer < 1 or deadline.integer > 3_600_000)
                    return error.InvalidRetryProviderTimeout;
                break :timeout @as(?usize, @intCast(deadline.integer));
            } else s.provider_timeout_ms;
            s.provider_retry = staged;
            s.provider_timeout_ms = deadline_ms;
        };
        if (policy.max_retries == 0) policy.enabled = false;
        s.retry = policy;
    }
    if (obj.get("images")) |v| {
        if (v != .object) return error.InvalidImagesSetting;
        if (profile_deadline) if (v.object.get("autoResize")) |choice| {
            if (choice != .bool) return error.InvalidImagesSetting;
            s.resize_explicit_png = choice.bool;
        };
        if (v.object.get("blockImages")) |item| {
            if (item != .bool) return error.InvalidImagesSetting;
            // A project cannot undo a global no-images rule.
            s.block_images = s.block_images or item.bool;
        }
    }
    if (obj.get("branchSummary")) |value| s.branch_summary = try s.branch_summary.layer(value);
    if (obj.get("compaction")) |v| {
        if (v != .object) return error.InvalidCompaction;
        if (v.object.get("enabled")) |enabled| {
            if (enabled != .bool) return error.InvalidCompaction;
            s.auto_compaction = enabled.bool;
        }
        inline for (.{ .{ "contextWindow", "context_window", 1 }, .{ "reserveTokens", "reserve_tokens", 0 }, .{ "keepRecentTokens", "keep_recent_tokens", 1 } }) |pair| {
            if (v.object.get(pair[0])) |limit| {
                if (limit != .integer or limit.integer < pair[2] or limit.integer > 1_000_000_000) return error.InvalidCompaction;
                @field(s.compaction, pair[1]) = @intCast(limit.integer);
            }
        }
        if (v.object.get("modelOverrides")) |overrides| {
            if (overrides != .object or overrides.object.count() > max_model_preferences) return error.InvalidModelCompaction;
            for (overrides.object.keys(), overrides.object.values()) |key, values| {
                if (values != .object) return error.InvalidModelCompaction;
                const target = try s.editPreference(gpa, key);
                inline for (.{ .{ "reserveTokens", "reserve_tokens", 0 }, .{ "keepRecentTokens", "keep_recent_tokens", 1 } }) |pair| {
                    if (values.object.get(pair[0])) |limit| {
                        if (limit != .integer or limit.integer < 0 or limit.integer > 1_000_000_000) return error.InvalidModelCompaction;
                        // Native compaction still applies its safety floor; zero
                        // is valid input in Pi, not a bypass of that floor.
                        @field(target.*, pair[1]) = @intCast(@max(pair[2], limit.integer));
                    }
                }
            }
        }
    }
    if (obj.get("defaultTools") orelse obj.get("tools")) |v| {
        if (v != .array or v.array.items.len > 512) return error.InvalidToolSelection;
        var items: std.ArrayList([]const u8) = .empty;
        defer items.deinit(gpa);
        for (v.array.items) |item| try items.append(gpa, try string(item));
        const names = try resolveTools(gpa, s.tools orelse &default_tools, items.items);
        if (s.tools) |old| gpa.free(old);
        s.tools = names;
    }
}

fn fileLayer(gpa: Allocator, io: Io, s: *Settings, path: []const u8, profile_deadline: bool) !void {
    const raw = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer gpa.free(raw);
    try layerScoped(gpa, s, raw, profile_deadline);
}
test "quiet startup preserves the default unless a valid display override is present" {
    const a = std.testing.allocator;
    var profile = try parse(a, "{}");
    defer profile.deinit(a);
    try std.testing.expectEqual(QuietStartup.full, profile.quiet_startup);
    try layer(a, &profile, "{\"quietStartup\":true}");
    try std.testing.expectEqual(QuietStartup.quiet, profile.quiet_startup);
    try layer(a, &profile, "{\"quietStartup\":\"header\"}");
    try std.testing.expectEqual(QuietStartup.header, profile.quiet_startup);
    try layer(a, &profile, "{\"quietStartup\":\"typo\"}");
    try std.testing.expectEqual(QuietStartup.header, profile.quiet_startup);
    try layer(a, &profile, "{\"quietStartup\":false}");
    try std.testing.expectEqual(QuietStartup.full, profile.quiet_startup);
}

test "code block indent starts at two spaces and layers only validated data" {
    const a = std.testing.allocator;
    var settings = try parse(a, "{}");
    defer settings.deinit(a);
    try std.testing.expectEqualStrings("  ", settings.markdown_code_indent.text());
    try layer(a, &settings, "{\"markdown\":{\"codeBlockIndent\":\"|> \"}}");
    try std.testing.expectEqualStrings("|> ", settings.markdown_code_indent.text());
    for ([_][]const u8{
        "{\"markdown\":{\"codeBlockIndent\":false}}",
        "{\"markdown\":{\"codeBlockIndent\":\"A\\u001b[2J\"}}",
        "{\"markdown\":{\"codeBlockIndent\":\"A\\u202eB\"}}",
        "{\"markdown\":{\"codeBlockIndent\":\"a\\tb\"}}",
        "{\"markdown\":{\"codeBlockIndent\":\"a\\nb\"}}",
        "{\"markdown\":{\"codeBlockIndent\":\"1234567890123456789012345\"}}",
        "{\"markdown\":{\"differentProperty\":true}}",
    }) |value| {
        try layer(a, &settings, value);
        try std.testing.expectEqualStrings("|> ", settings.markdown_code_indent.text());
    }
    try layer(a, &settings, "{\"markdown\":{\"codeBlockIndent\":\"\"}}");
    try std.testing.expectEqualStrings("", settings.markdown_code_indent.text());
}

test "local Markdown code block indentation keeps the last good owner value and explicit project empty" {
    const t = std.testing;
    const a = t.allocator;
    const Fixture = struct {
        fn staged(raw: []const u8) !LocalPresentation {
            const doc = try std.json.parseFromSlice(Value, std.testing.allocator, raw, .{});
            defer doc.deinit();
            return (LocalPresentation{}).merged(doc.value.object);
        }

        fn expectIndent(state: LocalPresentation, project: ?CodeIndent, expected: []const u8) !void {
            const actual = state.codeBlockIndent(project);
            try std.testing.expectEqualStrings(expected, actual.text());
        }
    };

    var s = try parse(a, "{}");
    defer s.deinit(a);
    try Fixture.expectIndent(LocalPresentation.fromStartup(s), null, "  ");
    try layer(a, &s, "{\"markdown\":{\"codeBlockIndent\":\"old| \"}}");
    try t.expect(s.project_markdown_code_indent == null);
    var active = LocalPresentation.fromStartup(s);
    const changed = try Fixture.staged("{\"markdown\":{\"codeBlockIndent\":\"next| \"}}");
    try Fixture.expectIndent(active, null, "old| ");
    active.commit(changed);
    try Fixture.expectIndent(active, null, "next| ");
    for ([_][]const u8{
        "{\"markdown\":{\"codeBlockIndent\":false}}",
        "{\"markdown\":{\"codeBlockIndent\":\"\\t\"}}",
        "{\"markdown\":{\"codeBlockIndent\":\"a\\u001b\"}}",
        "{\"markdown\":{\"codeBlockIndent\":\"abcdefghijklmnopqrstuvwxy\"}}",
        "{\"markdown\":false}",
    }) |malformed| {
        active.commit(try Fixture.staged(malformed));
        try Fixture.expectIndent(active, null, "next| ");
    }

    try layerScoped(a, &s, "{\"markdown\":{\"codeBlockIndent\":\"\"}}", false);
    try layerScoped(a, &s, "{\"markdown\":{\"codeBlockIndent\":false}}", false);
    try t.expect(s.project_markdown_code_indent != null);
    try Fixture.expectIndent(LocalPresentation.fromStartup(s), s.project_markdown_code_indent, "");
    try Fixture.expectIndent(active, s.project_markdown_code_indent, "");
    active.commit(try Fixture.staged("{}"));
    try Fixture.expectIndent(active, null, "  ");
    try Fixture.expectIndent(active, s.project_markdown_code_indent, "");
}

test "only an explicit user profile opts into native Mermaid text presentation" {
    const t = std.testing;
    var settings: Settings = .{};
    defer settings.deinit(t.allocator);
    try t.expect(!settings.markdown_mermaid_final);
    try layerScoped(t.allocator, &settings, "{\"markdown\":{\"mermaid\":\"final\"}}", false);
    try t.expect(!settings.markdown_mermaid_final);
    try layer(t.allocator, &settings, "{\"markdown\":{\"mermaid\":\"final\"}}");
    try t.expect(settings.markdown_mermaid_final);
    try layerScoped(t.allocator, &settings, "{\"markdown\":{\"mermaid\":\"off\"}}", false);
    try t.expect(settings.markdown_mermaid_final);
    try layerScoped(t.allocator, &settings, "{\"markdown\":{\"mermaid\":\"streaming\"}}", false);
    try t.expect(settings.markdown_mermaid_final);
    try t.expect(!settings.markdown_mermaid_streaming);
    try layer(t.allocator, &settings, "{\"markdown\":{\"mermaid\":\"streaming\"}}");
    try t.expect(!settings.markdown_mermaid_final);
    try t.expect(settings.markdown_mermaid_streaming);
    try layerScoped(t.allocator, &settings, "{\"markdown\":{\"mermaid\":\"off\"}}", false);
    try t.expect(settings.markdown_mermaid_streaming);
    try layer(t.allocator, &settings, "{\"markdown\":{\"mermaid\":\"off\"}}");
    try t.expect(!settings.markdown_mermaid_final and !settings.markdown_mermaid_streaming);
}

test "local fullscreen exit reload keeps the last good owner choice" {
    const t = std.testing;
    const startup: FullscreenExitOutput = .@"resume-hint";
    var committed = LocalPresentation.fromStartup(.{ .fullscreen_exit_output = startup });
    try t.expectEqual(startup, committed.exitOutput(startup, true));
    try t.expectEqual(FullscreenExitOutput.unchanged, (LocalPresentation{}).exitOutput(.unchanged, true));

    const scenarios = [_]struct {
        document: []const u8,
        staged: ?FullscreenExitOutput,
        after: FullscreenExitOutput,
    }{
        .{ .document = "{\"fullscreenExitOutput\":\"transcript\"}", .staged = .transcript, .after = .transcript },
        .{ .document = "{\"fullscreenExitOutput\":true}", .staged = null, .after = .transcript },
        .{ .document = "{\"fullscreenExitOutput\":\"off\"}", .staged = null, .after = .transcript },
        .{ .document = "{\"fullscreenExitOutput\":\"resume-hint\"}", .staged = .@"resume-hint", .after = .@"resume-hint" },
        .{ .document = "{\"fullscreenExitOutput\":\"unchanged\"}", .staged = .unchanged, .after = .unchanged },
        .{ .document = "{\"fullscreenExitOutput\":\"transcript\"}", .staged = .transcript, .after = .transcript },
        .{ .document = "{}", .staged = .unchanged, .after = .unchanged },
    };
    for (scenarios) |scenario| {
        const before = committed.exitOutput(startup, true);
        const parsed = try std.json.parseFromSlice(Value, t.allocator, scenario.document, .{});
        defer parsed.deinit();
        const staged = try (LocalPresentation{}).merged(parsed.value.object);
        try t.expectEqual(scenario.staged, staged.fullscreen_exit_output);
        try t.expectEqual(before, committed.exitOutput(startup, true));
        committed.commit(staged);
        try t.expectEqual(scenario.after, committed.exitOutput(startup, true));
        try t.expectEqual(startup, committed.exitOutput(startup, false));
    }
}

test "fullscreen terminal progress reload stages only the strict owner bool and keeps last good" {
    const t = std.testing;
    var committed = LocalPresentation.fromStartup(.{ .terminal_progress = true });
    try t.expect(committed.laterTurnProgress(true, true));

    const scenarios = [_]struct {
        document: []const u8,
        staged: ?bool,
        after: bool,
    }{
        .{ .document = "{\"terminal\":{\"showTerminalProgress\":false}}", .staged = false, .after = false },
        .{ .document = "{\"terminal\":{\"showTerminalProgress\":\"true\"}}", .staged = null, .after = false },
        .{ .document = "{\"terminal\":{\"showTerminalProgress\":1}}", .staged = null, .after = false },
        .{ .document = "{\"terminal\":{\"showTerminalProgress\":true}}", .staged = true, .after = true },
        .{ .document = "{\"terminal\":{\"showTerminalProgress\":null}}", .staged = null, .after = true },
        .{ .document = "{\"terminal\":[]}", .staged = null, .after = true },
        .{ .document = "{\"terminal\":{}}", .staged = false, .after = false },
        .{ .document = "{\"terminal\":{\"showTerminalProgress\":true}}", .staged = true, .after = true },
        .{ .document = "{}", .staged = false, .after = false },
    };
    for (scenarios) |scenario| {
        const before = committed.laterTurnProgress(true, true);
        const parsed = try std.json.parseFromSlice(Value, t.allocator, scenario.document, .{});
        defer parsed.deinit();
        const staged = try (LocalPresentation{}).merged(parsed.value.object);
        try t.expectEqual(scenario.staged, staged.terminal_progress);
        try t.expectEqual(before, committed.laterTurnProgress(true, true));
        committed.commit(staged);
        try t.expectEqual(scenario.after, committed.laterTurnProgress(true, true));
        try t.expect(committed.laterTurnProgress(true, false));
        try t.expect(!committed.laterTurnProgress(false, true));
    }

    var strict: Settings = .{};
    defer strict.deinit(t.allocator);
    try t.expect(!strict.terminal_progress);
    try t.expectError(error.InvalidTerminalProgress, layer(t.allocator, &strict, "{\"terminal\":{\"showTerminalProgress\":1}}"));
    try layer(t.allocator, &strict, "{\"terminal\":{\"showTerminalProgress\":true}}");
    try t.expect(strict.terminal_progress);
}

test "later terminal progress changes only a startup enabled owned fullscreen turn" {
    const t = std.testing;
    const on: LocalPresentation = .{ .terminal_progress = true };
    const off: LocalPresentation = .{ .terminal_progress = false };
    const malformed: LocalPresentation = .{ .terminal_progress = null };
    try t.expect(on.laterTurnProgress(true, true));
    try t.expect(!off.laterTurnProgress(true, true));
    try t.expect(malformed.laterTurnProgress(true, true));
    try t.expect(!on.laterTurnProgress(false, true));
    try t.expect(!on.laterTurnProgress(false, false));
    try t.expect(off.laterTurnProgress(true, false));
    try t.expect(!off.laterTurnProgress(false, false));
}

test "local changelog reload stages owner booleans and retains the last good value" {
    const t = std.testing;
    var committed = LocalPresentation.fromStartup(.{});
    try t.expect(!committed.collapseChangelog(false, true));

    const scenarios = [_]struct {
        document: []const u8,
        staged: ?bool,
        after: bool,
    }{
        .{ .document = "{\"collapseChangelog\":true}", .staged = true, .after = true },
        .{ .document = "{\"collapseChangelog\":\"false\"}", .staged = null, .after = true },
        .{ .document = "{\"collapseChangelog\":0}", .staged = null, .after = true },
        .{ .document = "{\"collapseChangelog\":null}", .staged = null, .after = true },
        .{ .document = "{\"collapseChangelog\":false}", .staged = false, .after = false },
        .{ .document = "{\"collapseChangelog\":[]}", .staged = null, .after = false },
        .{ .document = "{\"collapseChangelog\":true}", .staged = true, .after = true },
        .{ .document = "{}", .staged = false, .after = false },
    };
    for (scenarios) |scenario| {
        const before = committed.collapseChangelog(false, true);
        const parsed = try std.json.parseFromSlice(Value, t.allocator, scenario.document, .{});
        defer parsed.deinit();
        const staged = try (LocalPresentation{}).merged(parsed.value.object);
        try t.expectEqual(scenario.staged, staged.collapse_changelog);
        try t.expectEqual(before, committed.collapseChangelog(false, true));
        committed.commit(staged);
        try t.expectEqual(scenario.after, committed.collapseChangelog(false, true));
        try t.expect(!committed.collapseChangelog(false, false));
    }
}

test "changelog reload cannot change unowned or trusted startup choices" {
    const t = std.testing;
    var startup: Settings = .{};
    defer startup.deinit(t.allocator);
    try t.expect(!startup.collapse_changelog);
    try t.expectError(error.InvalidCollapseChangelog, layer(t.allocator, &startup, "{\"collapseChangelog\":1}"));
    try layer(t.allocator, &startup, "{\"collapseChangelog\":true}");
    try layerScoped(t.allocator, &startup, "{\"collapseChangelog\":false}", false);
    try t.expect(startup.collapse_changelog);

    var owner = LocalPresentation.fromStartup(startup);
    try t.expect(owner.collapseChangelog(startup.collapse_changelog, true));
    owner.commit(.{ .collapse_changelog = false });
    try t.expect(!owner.collapseChangelog(startup.collapse_changelog, true));
    try t.expect(owner.collapseChangelog(startup.collapse_changelog, false));
    const collapsed: LocalPresentation = .{ .collapse_changelog = true };
    try t.expect(!collapsed.collapseChangelog(false, false));
    const malformed: LocalPresentation = .{ .collapse_changelog = null };
    try t.expect(malformed.collapseChangelog(startup.collapse_changelog, true));
}

test "local presentation reload stages only approved scalar settings" {
    const t = std.testing;
    const io = t.io;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    try t.expectEqual(LocalPresentation{}, try LocalPresentation.stage(a, io, root));
    try tmp.dir.writeFile(io, .{
        .sub_path = "settings.json",
        .data = "\xef\xbb\xbf{\"doubleEscapeAction\":\"tree\",\"terminal\":{\"clearOnShrink\":true,\"images\":42},\"markdown\":{\"mermaid\":\"final\"},\"provider\":false,\"defaultTools\":\"irrelevant\"}",
    });
    const old = try LocalPresentation.stage(a, io, root);
    try t.expectEqual(LocalPresentation{ .double_escape = .tree, .clear_on_shrink = true, .mermaid = .final }, old);
    try tmp.dir.writeFile(io, .{
        .sub_path = "settings.json",
        .data = "{\"doubleEscapeAction\":\"submit\",\"markdown\":{\"mermaid\":\"streaming\"}}",
    });
    try t.expectError(error.InvalidDoubleEscapeAction, LocalPresentation.stage(a, io, root));
    try t.expectEqual(LocalPresentation.Mermaid.final, old.mermaid);
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"terminal\":{\"clearOnShrink\":\"1\"}}" });
    try t.expectError(error.InvalidTerminalClearOnShrink, LocalPresentation.stage(a, io, root));
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"markdown\":{\"mermaid\":\"streaming\"}}" });
    try t.expectEqual(LocalPresentation{ .mermaid = .streaming }, try LocalPresentation.stage(a, io, root));
}

test "terminal image preferences are profile only and never infer capability" {
    const t = std.testing;
    const p = TerminalImageSettings;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try t.expectEqual(p{}, s.terminal_images);
    try t.expectEqual(@as(?usize, null), s.terminal_images.kittyColumns(.owned_local_view, .kitty_direct_rgba, 80));
    try layerScoped(t.allocator, &s, "{\"terminal\":{\"showImages\":true,\"images\":\"kitty\",\"imageWidthCells\":33}}", false);
    try t.expectEqual(p{}, s.terminal_images);
    try layer(t.allocator, &s, "{\"terminal\":{\"showImages\":true,\"images\":\"kitty\",\"imageWidthCells\":33}}");
    try t.expectEqual(p{ .show_images = true, .protocol = .kitty, .width_cells = 33 }, s.terminal_images);
    try t.expectEqual(@as(?usize, 33), s.terminal_images.kittyColumns(.owned_local_view, .kitty_direct_rgba, 80));
    try t.expectEqual(@as(?usize, 4), s.terminal_images.kittyColumns(.owned_local_view, .kitty_direct_rgba, 4));
    try t.expectEqual(@as(?usize, null), s.terminal_images.kittyColumns(.owned_local_view, .unverified, 80));
    try t.expectEqual(@as(?usize, null), s.terminal_images.kittyColumns(.owned_local_view, .kitty_direct_rgba, 0));
    for ([_]p.Destination{ .regular_text, .redirected, .jsonl, .rpc }) |destination| {
        try t.expectEqual(@as(?usize, null), s.terminal_images.kittyColumns(destination, .kitty_direct_rgba, 80));
    }
    try layerScoped(t.allocator, &s, "{\"terminal\":{\"showImages\":false,\"images\":null,\"imageWidthCells\":0}}", false);
    try t.expectEqual(p{ .show_images = true, .protocol = .kitty, .width_cells = 33 }, s.terminal_images);

    try t.expectError(error.InvalidTerminalShowImages, layer(t.allocator, &s, "{\"terminal\":{\"showImages\":\"true\"}}"));
    try t.expectError(error.InvalidTerminalImageProtocol, layer(t.allocator, &s, "{\"terminal\":{\"showImages\":false,\"images\":true}}"));
    try t.expectError(error.InvalidTerminalImageWidth, layer(t.allocator, &s, "{\"terminal\":{\"images\":false,\"imageWidthCells\":0}}"));
    try t.expectError(error.InvalidTerminalImageWidth, layer(t.allocator, &s, "{\"terminal\":{\"imageWidthCells\":161}}"));
    try t.expectError(error.InvalidTerminalImageWidth, layer(t.allocator, &s, "{\"terminal\":{\"imageWidthCells\":1.5}}"));
    try t.expectEqual(p{ .show_images = true, .protocol = .kitty, .width_cells = 33 }, s.terminal_images);

    try layer(t.allocator, &s, "{\"terminal\":{\"imageWidthCells\":160}}");
    try t.expectEqual(@as(?usize, 160), s.terminal_images.kittyColumns(.owned_local_view, .kitty_direct_rgba, 200));
    try layer(t.allocator, &s, "{\"terminal\":{\"images\":\"iterm2\"}}");
    try t.expectEqual(p.Protocol.iterm2, s.terminal_images.protocol);
    try t.expectEqual(@as(?usize, null), s.terminal_images.kittyColumns(.owned_local_view, .kitty_direct_rgba, 80));
    try layer(t.allocator, &s, "{\"terminal\":{\"images\":\"auto\"}}");
    try t.expectEqual(p.Protocol.auto, s.terminal_images.protocol);
    try t.expectEqual(@as(?usize, null), s.terminal_images.kittyColumns(.owned_local_view, .kitty_direct_rgba, 80));
    try layer(t.allocator, &s, "{\"terminal\":{\"images\":false}}");
    try t.expectEqual(p.Protocol.disabled, s.terminal_images.protocol);
    try t.expectEqual(@as(?usize, null), s.terminal_images.kittyColumns(.owned_local_view, .kitty_direct_rgba, 80));
}

test "owner hyperlink reload keeps startup permission and fails closed on a present nontrue value" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    const allowed_profile = "{\"terminal\":{\"hyperlinks\":true}}";
    var startup = try parse(a, allowed_profile);
    defer startup.deinit(a);
    var owner = LocalPresentation.fromStartup(startup);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const profile = "settings.json";
    const absent_file = try LocalPresentation.stage(a, io, home);

    try tmp.dir.writeFile(io, .{ .sub_path = profile, .data = "{\"terminal\":{\"hyperlinks\":false}}" });
    const suppression = try LocalPresentation.stage(a, io, home);
    try t.expect(owner.laterTurnLinks(true, true));
    owner.commit(suppression);
    try t.expect(!owner.laterTurnLinks(true, true));
    try t.expect(owner.laterTurnLinks(true, false));

    try tmp.dir.writeFile(io, .{ .sub_path = profile, .data = "{\"terminal\":{}}" });
    owner.commit(try LocalPresentation.stage(a, io, home));
    owner.commit(absent_file);
    try t.expect(!owner.laterTurnLinks(true, true));

    try tmp.dir.writeFile(io, .{ .sub_path = profile, .data = allowed_profile });
    const explicit_true = try LocalPresentation.stage(a, io, home);
    owner.commit(explicit_true);
    try t.expect(owner.laterTurnLinks(true, true));
    try t.expect(!owner.laterTurnLinks(false, true));
    try t.expect(!owner.laterTurnLinks(false, false));

    for ([_][]const u8{ "\"auto\"", "\"true\"", "null", "1", "{}" }) |value| {
        owner.commit(explicit_true);
        const invalid = try std.fmt.allocPrint(a, "{{\"terminal\":{{\"hyperlinks\":{s}}}}}", .{value});
        defer a.free(invalid);
        try tmp.dir.writeFile(io, .{ .sub_path = profile, .data = invalid });
        owner.commit(try LocalPresentation.stage(a, io, home));
        try t.expect(!owner.laterTurnLinks(true, true));
        owner.commit(absent_file);
        try t.expect(!owner.laterTurnLinks(true, true));
    }
}

test "terminal hyperlinks require a deliberate boolean profile value" {
    const t = std.testing;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try t.expect(!s.terminal_links);
    try layer(t.allocator, &s, "{\"terminal\":{\"hyperlinks\":true}}");
    try t.expect(s.terminal_links);
    try layer(t.allocator, &s, "{\"terminal\":{\"trueColor\":false}}");
    try t.expect(s.terminal_links);
    for ([_][]const u8{ "false", "\"auto\"", "\"true\"", "null", "1", "{}" }) |value| {
        try layer(t.allocator, &s, "{\"terminal\":{\"hyperlinks\":true}}");
        const fixture = try std.fmt.allocPrint(t.allocator, "{{\"terminal\":{{\"hyperlinks\":{s}}}}}", .{value});
        defer t.allocator.free(fixture);
        try layer(t.allocator, &s, fixture);
        try t.expect(!s.terminal_links);
    }
}

test "provider retry profile defaults remain one shot and project input grants nothing" {
    const t = std.testing;
    const p = ProviderRetryPreferences;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try t.expectEqual(p{}, s.provider_retry);
    try t.expectEqual(@as(?usize, 60_000), s.provider_retry.serverDelayLimit());
    try layerScoped(t.allocator, &s, "{\"retry\":{\"provider\":{\"maxRetries\":5,\"maxRetryDelayMs\":0}}}", false);
    try t.expectEqual(p{}, s.provider_retry);
    try layer(t.allocator, &s, "{\"retry\":{\"provider\":{\"maxRetries\":2,\"timeoutMs\":1250}}}");
    try t.expectEqual(p{ .max_retries = 2 }, s.provider_retry);
    try t.expectEqual(@as(?usize, 1250), s.provider_timeout_ms);

    try layer(t.allocator, &s, "{\"retry\":{\"provider\":{\"maxRetryDelayMs\":0}}}");
    try t.expectEqual(p{ .max_retries = 2, .max_retry_delay_ms = 0 }, s.provider_retry);
    try t.expectEqual(@as(?usize, null), s.provider_retry.serverDelayLimit());
    try layerScoped(t.allocator, &s, "{\"retry\":{\"provider\":{\"maxRetries\":false,\"timeoutMs\":0,\"maxRetryDelayMs\":\"garbage\"}}}", false);
    try t.expectEqual(p{ .max_retries = 2, .max_retry_delay_ms = 0 }, s.provider_retry);
    try t.expectEqual(@as(?usize, 1250), s.provider_timeout_ms);

    try layer(t.allocator, &s, "{\"retry\":{\"provider\":{\"maxRetries\":5,\"maxRetryDelayMs\":3600000}}}");
    try t.expectEqual(p{ .max_retries = 5, .max_retry_delay_ms = 3_600_000 }, s.provider_retry);
    try layer(t.allocator, &s, "{\"retry\":{\"provider\":{\"maxRetries\":0}}}");
    try t.expectEqual(p{ .max_retries = 0, .max_retry_delay_ms = 3_600_000 }, s.provider_retry);
}

test "provider retry pure admission permits only an explicitly selected fresh text request" {
    const t = std.testing;
    const p = ProviderRetryPreferences;
    const base: p.OneShotRequest = .{
        .origin = .explicit_cli_single_text,
        .route = .exact_builtin_stateless_text,
        .history = .fresh_no_session,
        .media = .text_only,
        .tools = .explicitly_disabled,
        .agent_retry = .disabled,
        .handling = .before_request,
    };
    try t.expectEqual(p.Admission.not_requested, (p{}).admit(base));
    const selected = p{ .max_retries = 2 };
    try t.expectEqual(p.Admission{ .one_shot = .{
        .max_retries = 2,
        .server_delay_limit_ms = 60_000,
        .total_wait_limit_ms = 300_000,
    } }, selected.admit(base));
    const uncapped_server_delay = p{ .max_retries = 1, .max_retry_delay_ms = 0 };
    try t.expectEqual(p.Admission{ .one_shot = .{
        .max_retries = 1,
        .server_delay_limit_ms = null,
        .total_wait_limit_ms = 300_000,
    } }, uncapped_server_delay.admit(base));
    try t.expectEqual(p.Admission.unsupported_request, (p{ .max_retries = 6 }).admit(base));
    try t.expectEqual(p.Admission.unsupported_request, (p{ .max_retries = 2, .max_retry_delay_ms = 3_600_001 }).admit(base));
    try t.expectEqual(p.Admission.unsupported_request, selected.admit(.{}));
    var unsafe = base;
    unsafe.origin = .other;
    try t.expectEqual(p.Admission.unsupported_request, selected.admit(unsafe));
    unsafe = base;
    unsafe.route = .unqualified;
    try t.expectEqual(p.Admission.unsupported_request, selected.admit(unsafe));
    unsafe = base;
    unsafe.history = .existing_or_continuation;
    try t.expectEqual(p.Admission.unsupported_request, selected.admit(unsafe));
    unsafe = base;
    unsafe.media = .attached;
    try t.expectEqual(p.Admission.unsupported_request, selected.admit(unsafe));
    unsafe = base;
    unsafe.tools = .admitted;
    try t.expectEqual(p.Admission.unsupported_request, selected.admit(unsafe));
    unsafe = base;
    unsafe.handling = .committed_output;
    try t.expectEqual(p.Admission.unsupported_request, selected.admit(unsafe));
    unsafe.handling = .aborted;
    try t.expectEqual(p.Admission.unsupported_request, selected.admit(unsafe));
    unsafe = base;
    unsafe.agent_retry = .active;
    try t.expectEqual(p.Admission.agent_retries_enabled, selected.admit(unsafe));
    unsafe.agent_retry = .unknown;
    try t.expectEqual(p.Admission.agent_retries_enabled, selected.admit(unsafe));
}

test "provider retry and timeout updates refuse malformed input without partial mutation" {
    const t = std.testing;
    const p = ProviderRetryPreferences;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try layer(t.allocator, &s, "{\"retry\":{\"provider\":{\"maxRetries\":1,\"maxRetryDelayMs\":80,\"timeoutMs\":2410}}}");
    const prior = p{ .max_retries = 1, .max_retry_delay_ms = 80 };
    for ([_][]const u8{ "6", "-1", "1.5", "\"2\"", "true", "null" }) |bad| {
        const raw = try std.fmt.allocPrint(t.allocator, "{{\"retry\":{{\"provider\":{{\"maxRetries\":{s},\"timeoutMs\":900}}}}}}", .{bad});
        defer t.allocator.free(raw);
        try t.expectError(error.InvalidProviderRetryCount, layer(t.allocator, &s, raw));
        try t.expectEqual(prior, s.provider_retry);
        try t.expectEqual(@as(?usize, 2410), s.provider_timeout_ms);
    }
    for ([_][]const u8{ "3600001", "-1", "0.5", "\"60\"", "false", "[]", "null" }) |bad| {
        const raw = try std.fmt.allocPrint(t.allocator, "{{\"retry\":{{\"provider\":{{\"maxRetries\":4,\"maxRetryDelayMs\":{s}}}}}}}", .{bad});
        defer t.allocator.free(raw);
        try t.expectError(error.InvalidProviderRetryServerDelay, layer(t.allocator, &s, raw));
        try t.expectEqual(prior, s.provider_retry);
        try t.expectEqual(@as(?usize, 2410), s.provider_timeout_ms);
    }
    try t.expectError(error.InvalidRetryProviderTimeout, layer(t.allocator, &s, "{\"retry\":{\"provider\":{\"maxRetries\":4,\"timeoutMs\":0}}}"));
    try t.expectEqual(prior, s.provider_retry);
    try t.expectEqual(@as(?usize, 2410), s.provider_timeout_ms);
}

test "bounded provider timeout comes only from the profile deadline layer" {
    const t = std.testing;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try t.expectEqual(@as(?usize, null), s.provider_timeout_ms);
    try layer(t.allocator, &s, "{\"retry\":{\"provider\":{\"timeoutMs\":1250}}}");
    try t.expectEqual(@as(?usize, 1250), s.provider_timeout_ms);
    try layerScoped(t.allocator, &s, "{\"retry\":{\"provider\":{\"timeoutMs\":9000}}}", false);
    try layerScoped(t.allocator, &s, "{\"retry\":{\"provider\":{\"timeoutMs\":\"malformed project-only hint\"}}}", false);
    try t.expectEqual(@as(?usize, 1250), s.provider_timeout_ms);
    for ([_][]const u8{ "-1", "0", "3600001", "\"10\"", "null", "4.5", "true" }) |raw| {
        const fixture = try std.fmt.allocPrint(t.allocator, "{{\"retry\":{{\"provider\":{{\"timeoutMs\":{s}}}}}}}", .{raw});
        defer t.allocator.free(fixture);
        try t.expectError(error.InvalidRetryProviderTimeout, layer(t.allocator, &s, fixture));
        try t.expectEqual(@as(?usize, 1250), s.provider_timeout_ms);
    }
    for ([_][]const u8{ "1", "3600000" }, [_]usize{ 1, 3_600_000 }) |raw, expected| {
        const fixture = try std.fmt.allocPrint(t.allocator, "{{\"retry\":{{\"provider\":{{\"timeoutMs\":{s}}}}}}}", .{raw});
        defer t.allocator.free(fixture);
        try layer(t.allocator, &s, fixture);
        try t.expectEqual(@as(?usize, expected), s.provider_timeout_ms);
    }
}

test "terminal progress is an explicit boolean display preference" {
    const t = std.testing;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try t.expect(!s.terminal_progress);
    try layer(t.allocator, &s, "{\"terminal\":{\"showTerminalProgress\":true}}");
    try t.expect(s.terminal_progress);
    try layer(t.allocator, &s, "{\"terminal\":{\"trueColor\":false}}");
    try t.expect(s.terminal_progress);
    try layer(t.allocator, &s, "{\"terminal\":{\"showTerminalProgress\":false}}");
    try t.expect(!s.terminal_progress);
    try t.expectError(error.InvalidTerminalProgress, layer(t.allocator, &s, "{\"terminal\":{\"showTerminalProgress\":\"true\"}}"));
    try t.expect(!s.terminal_progress);
}

test "owned composer padding reload keeps a last good inset and the startup project mask" {
    const t = std.testing;
    const Fixture = struct {
        fn staged(raw: []const u8) !LocalPresentation {
            const doc = try std.json.parseFromSlice(Value, std.testing.allocator, raw, .{});
            defer doc.deinit();
            return (LocalPresentation{}).merged(doc.value.object);
        }
    };

    var startup = try parse(t.allocator, "{\"editorPaddingX\":1}");
    defer startup.deinit(t.allocator);
    try t.expect(startup.project_editor_padding_x == null);
    var current = LocalPresentation.fromStartup(startup);
    const next = try Fixture.staged("{\"editorPaddingX\":2.9}");
    try t.expectEqual(@as(?usize, 2), next.editor_padding_x);
    try t.expectEqual(@as(usize, 1), current.composerPadding(&startup, true));
    current.commit(next);
    try t.expectEqual(@as(usize, 2), current.composerPadding(&startup, true));
    try t.expectEqual(@as(usize, 1), current.composerPadding(&startup, false));
    for ([_][]const u8{
        "{\"editorPaddingX\":\"2\"}",
        "{\"editorPaddingX\":false}",
        "{\"editorPaddingX\":null}",
    }) |malformed| {
        const refused = try Fixture.staged(malformed);
        try t.expect(refused.editor_padding_x == null);
        current.commit(refused);
        try t.expectEqual(@as(usize, 2), current.composerPadding(&startup, true));
    }
    current.commit(try Fixture.staged("{\"editorPaddingX\":99}"));
    try t.expectEqual(@as(usize, 3), current.composerPadding(&startup, true));
    current.commit(try Fixture.staged("{\"editorPaddingX\":-2}"));
    try t.expectEqual(@as(usize, 0), current.composerPadding(&startup, true));
    current.commit(next);
    current.commit(try Fixture.staged("{}"));
    try t.expectEqual(@as(usize, 0), current.composerPadding(&startup, true));

    try layerScoped(t.allocator, &startup, "{\"editorPaddingX\":0}", false);
    try t.expectEqual(@as(?usize, 0), startup.project_editor_padding_x);
    current.commit(next);
    try t.expectEqual(@as(usize, 0), current.composerPadding(&startup, true));
    try t.expectEqual(@as(usize, 0), current.composerPadding(&startup, false));
    try layerScoped(t.allocator, &startup, "{\"editorPaddingX\":3}", false);
    try t.expectEqual(@as(?usize, 3), startup.project_editor_padding_x);
    current.commit(try Fixture.staged("{}"));
    try t.expectEqual(@as(usize, 3), current.composerPadding(&startup, true));
    try layerScoped(t.allocator, &startup, "{\"editorPaddingX\":\"bad\"}", false);
    try t.expectEqual(@as(usize, 0), startup.editor_padding_x);
    try t.expect(startup.project_editor_padding_x == null);
    current.commit(next);
    try t.expectEqual(@as(usize, 2), current.composerPadding(&startup, true));
    try t.expectEqual(@as(usize, 0), current.composerPadding(&startup, false));
}

test "editor padding is normalized to the native zero through three cells" {
    const t = std.testing;
    const Pair = struct { raw: []const u8, expected: usize };
    for ([_]Pair{
        .{ .raw = "{}", .expected = 0 },
        .{ .raw = "{\"editorPaddingX\":-2}", .expected = 0 },
        .{ .raw = "{\"editorPaddingX\":2.9}", .expected = 2 },
        .{ .raw = "{\"editorPaddingX\":99}", .expected = 3 },
        .{ .raw = "{\"editorPaddingX\":\"2\"}", .expected = 0 },
    }) |row| {
        var parsed = try parse(t.allocator, row.raw);
        defer parsed.deinit(t.allocator);
        try t.expectEqual(row.expected, parsed.editor_padding_x);
    }
}

test "settings allow exactly one initial UTF-8 byte order mark" {
    const t = std.testing;
    const bom = "\xef\xbb\xbf";
    var settings = try parse(t.allocator, bom ++ "{\"enableSkillCommands\":false}");
    defer settings.deinit(t.allocator);
    try t.expect(!settings.enable_skill_commands);
    try t.expectError(error.SyntaxError, parse(t.allocator, bom ++ bom ++ "{}"));
}

pub fn loadFile(gpa: Allocator, io: Io, path: []const u8) !Settings {
    var s: Settings = .{};
    errdefer s.deinit(gpa);
    try fileLayer(gpa, io, &s, path, true);
    return s;
}
pub fn parse(gpa: Allocator, raw: []const u8) !Settings {
    var s: Settings = .{};
    errdefer s.deinit(gpa);
    try layer(gpa, &s, raw);
    return s;
}
pub fn loadMerge(gpa: Allocator, io: Io, agent_dir: ?[]const u8, cwd: []const u8) !Settings {
    return loadMergeTrusted(gpa, io, agent_dir, cwd, true);
}
pub fn loadMergeTrusted(gpa: Allocator, io: Io, agent_dir: ?[]const u8, cwd: []const u8, trust_project: bool) !Settings {
    var settings: Settings = .{};
    errdefer settings.deinit(gpa);
    if (agent_dir) |dir| {
        const path = try std.fs.path.join(gpa, &.{ dir, "settings.json" });
        defer gpa.free(path);
        try fileLayer(gpa, io, &settings, path, true);
    }
    if (trust_project) {
        const path = try std.fs.path.join(gpa, &.{ cwd, ".pi", "settings.json" });
        defer gpa.free(path);
        // Project trust does not grant permission for extra provider calls.
        const global_retry = settings.retry;
        const global_output = settings.max_output_tokens;
        // Putting old conversations into ordinary terminal scrollback is an
        // explicit profile choice, not an implication of project trust.
        const exit_output = settings.fullscreen_exit_output;
        // Changing delivery can split a batch into many provider requests.
        // Only the global profile and explicit RPC controls may choose it.
        // Even a trusted project cannot opt its user into clickable output.
        const links = settings.terminal_links;
        const links_explicit = settings.terminal_links_explicit;
        const steering = settings.steering_mode;
        const follow_up = settings.follow_up_mode;
        try fileLayer(gpa, io, &settings, path, false);
        settings.retry = global_retry;
        settings.max_output_tokens = global_output;
        settings.fullscreen_exit_output = exit_output;
        settings.steering_mode = steering;
        settings.follow_up_mode = follow_up;
        settings.terminal_links = links;
        settings.terminal_links_explicit = links_explicit;
    }
    return settings;
}

pub fn formatSettings(gpa: std.mem.Allocator, s: Settings) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const header = try std.fmt.allocPrint(gpa, "model={s}\nprovider={s}\nmax_turns={d}\n", .{
        s.model orelse "(default)",
        s.provider orelse "(default)",
        s.max_turns,
    });
    defer gpa.free(header);
    try out.appendSlice(gpa, header);
    if (s.enabled_models) |patterns| {
        try out.appendSlice(gpa, "enabledModels=");
        for (patterns, 0..) |name, i| {
            if (i != 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, name);
        }
        try out.append(gpa, '\n');
    }
    try out.print(gpa, "retry={} max_retries={d} base_delay_ms={d}\n", .{ s.retry.enabled, s.retry.max_retries, s.retry.base_delay_ms });
    try out.print(gpa, "thinking={s}\nauto_compaction={}\n", .{ s.thinking orelse "off", s.auto_compaction });
    if (s.transcript_wheel) |wheel| switch (wheel) {
        .auto => try out.appendSlice(gpa, "fullscreenWheelScrollLines=auto\n"),
        .lines => |n| try out.print(gpa, "fullscreenWheelScrollLines={d}\n", .{n}),
    };
    if (s.terminal_clear_on_shrink) |enabled|
        try out.print(gpa, "terminal.clearOnShrink={}\n", .{enabled});
    if (s.collapse_changelog) try out.appendSlice(gpa, "collapseChangelog=true\n");
    {
        const t = s.tools orelse &default_tools;
        try out.appendSlice(gpa, "tools=");
        for (t, 0..) |name, i| {
            if (i > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, name);
        }
        try out.append(gpa, '\n');
    }
    return try out.toOwnedSlice(gpa);
}

/// Local plaintext fallback; never silently overwrite an unreadable file.
pub fn credentialsPath(gpa: Allocator, agent_dir: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ agent_dir, "credentials" });
}
pub fn credentialKey(provider: []const u8) ![]const u8 {
    if (std.mem.eql(u8, provider, "openai")) return "OPENAI_API_KEY";
    if (std.mem.eql(u8, provider, "anthropic")) return "ANTHROPIC_API_KEY";
    if (std.mem.eql(u8, provider, "google")) return "GOOGLE_API_KEY";
    if (std.mem.eql(u8, provider, "deepseek")) return "DEEPSEEK_API_KEY";
    if (std.mem.eql(u8, provider, "cerebras")) return "CEREBRAS_API_KEY";
    if (std.mem.eql(u8, provider, "nvidia")) return "NVIDIA_API_KEY";
    if (std.mem.eql(u8, provider, "openrouter")) return "OPENROUTER_API_KEY";
    if (std.mem.eql(u8, provider, "xai")) return "XAI_API_KEY";
    if (std.mem.eql(u8, provider, "huggingface")) return "HF_TOKEN";
    if (std.mem.eql(u8, provider, "fireworks")) return "FIREWORKS_API_KEY";
    if (std.mem.eql(u8, provider, "together")) return "TOGETHER_API_KEY";
    if (std.mem.eql(u8, provider, "vercel-ai-gateway")) return "AI_GATEWAY_API_KEY";
    if (std.mem.eql(u8, provider, "opencode")) return "OPENCODE_API_KEY";
    if (std.mem.eql(u8, provider, "xiaomi")) return "XIAOMI_API_KEY";
    if (std.mem.eql(u8, provider, "baseten")) return "BASETEN_API_KEY";
    if (std.mem.eql(u8, provider, "minimax")) return "MINIMAX_API_KEY";
    return error.UnknownProvider;
}

const credential_limit = 64 * 1024;
fn readCredentials(gpa: Allocator, io: Io, path: []const u8) !?[]u8 {
    const dir = Io.Dir.cwd();
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .file) return error.ExpectedCredentialFile;
    return try dir.readFileAlloc(io, path, gpa, .limited(credential_limit));
}

fn checkedKey(key: []const u8) !void {
    if (key.len == 0) return error.InvalidCredential;
    for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidCredential;
}
pub fn checkedValue(value: []const u8) !void {
    if (value.len == 0) return error.InvalidCredential;
    for (value) |c| if (c < 0x21 or c > 0x7e) return error.InvalidCredential;
}

fn updateCredential(gpa: Allocator, io: Io, dir: []const u8, key: []const u8, value: ?[]const u8) !bool {
    try checkedKey(key);
    if (value) |v| try checkedValue(v);
    const path = try credentialsPath(gpa, dir);
    defer gpa.free(path);
    const old = try readCredentials(gpa, io, path);
    defer if (old) |bytes| {
        std.crypto.secureZero(u8, bytes);
        gpa.free(bytes);
    };
    if (old == null and value == null) return false;
    var out: std.ArrayList(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, out.items);
        out.deinit(gpa);
    }
    try out.ensureTotalCapacityPrecise(gpa, credential_limit);
    var found = false;
    var it = std.mem.splitScalar(u8, old orelse "", '\n');
    while (it.next()) |ln| {
        const line = std.mem.trimEnd(u8, ln, "\r");
        if (line.len == 0) continue;
        if (line[0] != '#') {
            const pos = std.mem.indexOfScalar(u8, line, '=') orelse return error.MalformedCredentialFile;
            try checkedKey(line[0..pos]);
            if (std.mem.eql(u8, line[0..pos], key)) {
                found = true;
                continue;
            }
        }
        if (out.items.len + line.len + 1 > credential_limit) return error.CredentialFileTooLarge;
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    if (value) |v| {
        if (out.items.len + key.len + v.len + 2 > credential_limit) return error.CredentialFileTooLarge;
        try out.print(gpa, "{s}={s}\n", .{ key, v });
    } else if (!found) return false;
    var tmp = try Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = old != null, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
    defer tmp.deinit(io);
    try tmp.file.writePositionalAll(io, out.items, 0);
    try tmp.file.sync(io);
    if (old) |source| {
        const current = try readCredentials(gpa, io, path) orelse return error.CredentialFileChanged;
        defer {
            std.crypto.secureZero(u8, current);
            gpa.free(current);
        }
        if (!std.mem.eql(u8, source, current)) return error.CredentialFileChanged;
        try tmp.replace(io);
    } else try tmp.link(io);
    return true;
}

pub fn saveCredential(gpa: Allocator, io: Io, dir: []const u8, key: []const u8, value: []const u8) !void {
    _ = try updateCredential(gpa, io, dir, key, value);
}
pub fn removeCredential(gpa: Allocator, io: Io, dir: []const u8, key: []const u8) !bool {
    return updateCredential(gpa, io, dir, key, null);
}
pub fn loadCredential(gpa: Allocator, io: Io, dir: []const u8, key: []const u8) !?[]u8 {
    try checkedKey(key);
    const path = try credentialsPath(gpa, dir);
    defer gpa.free(path);
    const data = try readCredentials(gpa, io, path) orelse return null;
    defer {
        std.crypto.secureZero(u8, data);
        gpa.free(data);
    }
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |ln| {
        const line = std.mem.trimEnd(u8, ln, "\r");
        const pos = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, line[0..pos], key)) continue;
        const token = line[pos + 1 ..];
        try checkedValue(token);
        return try gpa.dupe(u8, token);
    }
    return null;
}

test "local plaintext fixture updates only the selected provider" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try saveCredential(gpa, io, root, "TEST_A", "dummy");
    try saveCredential(gpa, io, root, "TEST_B", "example==");
    try std.testing.expectError(error.InvalidCredential, saveCredential(gpa, io, root, "TEST_A", "bad\r\nOTHER=x"));
    try std.testing.expect(try removeCredential(gpa, io, root, "TEST_A"));
    try std.testing.expect(!try removeCredential(gpa, io, root, "TEST_A"));
    try std.testing.expect(try loadCredential(gpa, io, root, "TEST_A") == null);
    const retained = (try loadCredential(gpa, io, root, "TEST_B")).?;
    defer gpa.free(retained);
    try std.testing.expectEqualStrings("example==", retained);
    try tmp.dir.writeFile(io, .{ .sub_path = "credentials", .data = "not a key" });
    try std.testing.expectError(error.MalformedCredentialFile, saveCredential(gpa, io, root, "TEST_A", "dummy"));
}

test "settings layers distinguish omitted tools, empty lists, and explicit defaults" {
    const gpa = std.testing.allocator;
    var s = try parse(gpa,
        \\{"defaultProvider":"mock","defaultModel":"first","maxTurns":2,"defaultTools":["read","ls"]}
    );
    defer s.deinit(gpa);
    try layer(gpa, &s,
        \\{"defaultModel":"second","defaultThinkingLevel":"high","maxTurns":16,"defaultTools":["+find","-read","-ls","+grep"]}
    );
    try std.testing.expectEqualStrings("second", s.model.?);
    try std.testing.expectEqualStrings("high", s.thinking.?);
    try std.testing.expectEqual(@as(usize, 16), s.max_turns);
    try std.testing.expectEqual(@as(usize, 2), s.tools.?.len);
    try std.testing.expectEqualStrings("find", s.tools.?[0]);
    try layer(gpa, &s, "{\"defaultTools\":[]}");
    try std.testing.expectEqual(@as(usize, 0), s.tools.?.len);
    try std.testing.expectError(error.InvalidTurnLimit, parse(gpa, "{\"maxTurns\":-3}"));
    try std.testing.expectError(error.InvalidToolSelection, parse(gpa, "{\"tools\":true}"));
    try std.testing.expectError(error.MixedToolSelection, resolveTools(gpa, &default_tools, &.{ "read", "+grep" }));
    try std.testing.expectError(error.InvalidToolModifier, resolveTools(gpa, &default_tools, &.{"-r*"}));
}

test "nested terminal color preferences honor explicit booleans and auto" {
    const a = std.testing.allocator;
    var s: Settings = .{};
    defer s.deinit(a);
    try layer(a, &s, "{\"terminal\":{\"trueColor\":false}}");
    try layer(a, &s, "{\"terminal\":{\"other\":true}}");
    try layer(a, &s, "{\"terminal\":{\"trueColor\":\"1\"}}");
    try std.testing.expectEqual(@as(?bool, false), s.true_color);
    try layer(a, &s, "{\"terminal\":{\"trueColor\":true}}");
    try std.testing.expectEqual(@as(?bool, true), s.true_color);
    try layer(a, &s, "{\"terminal\":{\"trueColor\":\"auto\"}}");
    try std.testing.expect(s.true_color == null);
}

test "owner palette depth reload honors last good values and pins explicit project choices" {
    const t = std.testing;
    const a = t.allocator;
    const Fixture = struct {
        fn stage(raw: []const u8) !LocalPresentation {
            const parsed = try std.json.parseFromSlice(Value, std.testing.allocator, raw, .{});
            defer parsed.deinit();
            return (LocalPresentation{}).merged(parsed.value.object);
        }
    };
    var startup = try parse(a, "{\"terminal\":{\"trueColor\":false}}");
    defer startup.deinit(a);
    try t.expect(LocalPresentation.ownerPaletteReloadAllowed(&startup, true, true, true));
    try t.expect(!LocalPresentation.ownerPaletteReloadAllowed(&startup, false, true, true));
    try t.expect(!LocalPresentation.ownerPaletteReloadAllowed(&startup, true, false, true));
    try t.expect(!LocalPresentation.ownerPaletteReloadAllowed(&startup, true, true, false));

    var live = LocalPresentation.fromStartup(startup);
    try t.expect(!live.stagedPaletteRgb(live, true));
    const yes = try Fixture.stage("{\"terminal\":{\"trueColor\":true}}");
    try t.expect(live.stagedPaletteRgb(yes, false));
    live.commit(yes);
    for ([_][]const u8{
        "{\"terminal\":{\"trueColor\":\"True\"}}",
        "{\"terminal\":{\"trueColor\":null}}",
        "{\"terminal\":42}",
    }) |raw| {
        const invalid = try Fixture.stage(raw);
        try t.expect(live.stagedPaletteRgb(invalid, false));
        live.commit(invalid);
        try t.expect(live.stagedPaletteRgb(live, false));
    }
    const automatic = try Fixture.stage("{\"terminal\":{\"trueColor\":\"auto\"}}");
    try t.expect(!live.stagedPaletteRgb(automatic, false));
    try t.expect(live.stagedPaletteRgb(automatic, true));
    const absent = try Fixture.stage("{\"terminal\":{\"unrelated\":true}}");
    try t.expect(!live.stagedPaletteRgb(absent, false));
    try t.expect(live.stagedPaletteRgb(absent, true));
    live.commit(automatic);
    try t.expect(!live.stagedPaletteRgb(live, false));
    const no = try Fixture.stage("{\"terminal\":{\"trueColor\":false}}");
    try t.expect(!live.stagedPaletteRgb(no, true));

    const Project = struct { document: []const u8, effective: ?bool, pins_depth: bool };
    for ([_]Project{
        .{ .document = "{\"terminal\":{\"trueColor\":false}}", .effective = false, .pins_depth = true },
        .{ .document = "{\"terminal\":{\"trueColor\":true}}", .effective = true, .pins_depth = true },
        .{ .document = "{\"terminal\":{\"trueColor\":\"auto\"}}", .effective = null, .pins_depth = true },
        .{ .document = "{\"terminal\":{\"trueColor\":260}}", .effective = false, .pins_depth = false },
    }) |project| {
        var trial = try parse(a, "{\"terminal\":{\"trueColor\":false}}");
        defer trial.deinit(a);
        try layerScoped(a, &trial, project.document, false);
        try t.expectEqual(project.effective, trial.true_color);
        try t.expectEqual(!project.pins_depth, LocalPresentation.ownerPaletteReloadAllowed(&trial, true, true, true));
    }
}

test "loadMergeTrusted skips project when untrusted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..n];

    const pi_dir = try std.fs.path.join(gpa, &.{ root, ".pi" });
    defer gpa.free(pi_dir);
    try std.Io.Dir.cwd().createDirPath(io, pi_dir);
    const proj_settings = try std.fs.path.join(gpa, &.{ pi_dir, "settings.json" });
    defer gpa.free(proj_settings);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = proj_settings,
        .data =
        \\{"model":"project-only-model","max_turns":3}
        ,
    });

    var untrusted = try loadMergeTrusted(gpa, io, null, root, false);
    defer untrusted.deinit(gpa);
    try std.testing.expect(untrusted.model == null);

    var trusted = try loadMergeTrusted(gpa, io, null, root, true);
    defer trusted.deinit(gpa);
    try std.testing.expectEqualStrings("project-only-model", trusted.model.?);
    try std.testing.expectEqual(@as(usize, 3), trusted.max_turns);
}

test "parse and merge settings" {
    const gpa = std.testing.allocator;
    var s = try parse(gpa,
        \\{"model":"gpt-4o","provider":"openai","max_turns":8,"tools":["read","bash"]}
    );
    defer s.deinit(gpa);
    try std.testing.expectEqualStrings("gpt-4o", s.model.?);
    try std.testing.expectEqual(@as(usize, 8), s.max_turns);
    try std.testing.expectEqual(@as(usize, 2), s.tools.?.len);
}

test "enabledModels settings replace rather than extend ordered scopes" {
    const gpa = std.testing.allocator;
    var s = try parse(gpa,
        \\{"enabledModels":["gpt-*","mock/mock:low"]}
    );
    defer s.deinit(gpa);
    try layer(gpa, &s,
        \\{"enabledModels":["x"]}
    );
    try std.testing.expectEqualStrings("x", s.enabled_models.?[0]);
    try std.testing.expectError(error.InvalidSetting, layer(gpa, &s,
        \\{"enabledModels":["test",1]}
    ));
    try std.testing.expectEqualStrings("x", s.enabled_models.?[0]);
}

test "per-model defaults merge by exact provider and ID, preserving fallback fields" {
    const t = std.testing;
    var s = try parse(t.allocator,
        \\{"defaultThinkingLevel":"medium","compaction":{"contextWindow":16384,"reserveTokens":3000,"keepRecentTokens":500,"modelOverrides":{"lab/vendor/small:latest":{"reserveTokens":100,"keepRecentTokens":40}}},"modelThinkingLevels":{"lab/vendor/small:latest":"high","other/vendor/small:latest":"max"}}
    );
    defer s.deinit(t.allocator);
    try layer(t.allocator, &s,
        \\{"compaction":{"modelOverrides":{"lab/vendor/small:latest":{"keepRecentTokens":20},"lab/big":{"reserveTokens":0},"lab/zero":{"keepRecentTokens":0}}},"modelThinkingLevels":{"lab/vendor/small:latest":"low"}}
    );
    try t.expectEqualStrings("low", s.preference("lab", "vendor/small:latest").thinking.?);
    try t.expectEqualStrings("max", s.preference("other", "vendor/small:latest").thinking.?);
    try t.expect(s.preference("Lab", "vendor/small:latest").thinking == null);
    try t.expect(s.preference("lab", "vendor/small:LATEST").thinking == null);
    const selected = s.compactionFor("lab", "vendor/small:latest", 4096);
    try t.expectEqual(@as(?usize, 4096), selected.context_window);
    try t.expectEqual(@as(?usize, 100), selected.reserve_tokens);
    try t.expectEqual(@as(?usize, 20), selected.keep_recent_tokens);
    const fallback = s.compactionFor("other", "vendor/small:latest", null);
    try t.expectEqual(@as(?usize, 16384), fallback.context_window);
    try t.expectEqual(@as(?usize, 3000), fallback.reserve_tokens);
    try t.expectEqual(@as(?usize, 500), fallback.keep_recent_tokens);
    try t.expectEqual(@as(?usize, 0), s.compactionFor("lab", "big", null).reserve_tokens);
    try t.expectEqual(@as(?usize, 1), s.compactionFor("lab", "zero", null).keep_recent_tokens);
    try t.expect(!s.auto_compaction);
}

test "mis-shaped or excessive per-model preference inputs fail closed" {
    const t = std.testing;
    try t.expectError(error.InvalidModelPreference, parse(t.allocator, "{\"modelThinkingLevels\":[]}"));
    try t.expectError(error.InvalidModelPreference, parse(t.allocator, "{\"modelThinkingLevels\":{\"no-provider\":\"high\"}}"));
    try t.expectError(error.InvalidThinkingLevel, parse(t.allocator, "{\"modelThinkingLevels\":{\"lab/model\":\"ship-it\"}}"));
    try t.expectError(error.InvalidModelCompaction, parse(t.allocator, "{\"compaction\":{\"modelOverrides\":{\"lab/model\":true}}}"));
    try t.expectError(error.InvalidModelCompaction, parse(t.allocator, "{\"compaction\":{\"modelOverrides\":{\"lab/model\":{\"reserveTokens\":-1}}}}"));
    try t.expectError(error.InvalidModelCompaction, parse(t.allocator, "{\"compaction\":{\"modelOverrides\":{\"lab/model\":{\"keepRecentTokens\":1000000001}}}}"));
}

test "later settings can amend a full preference table but not expand it" {
    const t = std.testing;
    const a = t.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.appendSlice(a, "{\"modelThinkingLevels\":{");
    for (0..max_model_preferences) |i| {
        if (i != 0) try text.append(a, ',');
        try text.print(a, "\"fixture/model-{d}\":\"low\"", .{i});
    }
    try text.appendSlice(a, "}}");
    var settings = try parse(a, text.items);
    defer settings.deinit(a);
    try layer(a, &settings, "{\"compaction\":{\"modelOverrides\":{\"fixture/model-0\":{\"reserveTokens\":17}}}}");
    try t.expectEqualStrings("low", settings.preference("fixture", "model-0").thinking.?);
    try t.expectEqual(@as(?usize, 17), settings.preference("fixture", "model-0").reserve_tokens);
    try t.expectError(error.TooManyModelPreferences, layer(
        a,
        &settings,
        "{\"compaction\":{\"modelOverrides\":{\"fixture/new\":{\"reserveTokens\":1}}}}",
    ));
    try t.expectEqual(max_model_preferences, settings.model_preferences.count());
    try t.expect(settings.preference("fixture", "new").reserve_tokens == null);
}

test "modern skill completion setting takes precedence over the old profile alias" {
    const t = std.testing;
    var legacy = try parse(t.allocator, "{\"skills\":{\"enableSkillCommands\":false}}");
    defer legacy.deinit(t.allocator);
    try t.expect(!legacy.enable_skill_commands);
    var modern = try parse(t.allocator, "{\"skills\":{\"enableSkillCommands\":false},\"enableSkillCommands\":true}");
    defer modern.deinit(t.allocator);
    try t.expect(modern.enable_skill_commands);
    try t.expectError(error.InvalidSkillCommandSetting, parse(t.allocator, "{\"enableSkillCommands\":\"sometimes\"}"));
}

test "RPC delivery modes are independent and migrate only the missing steering key" {
    const t = std.testing;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try t.expectEqual(QueueMode.@"one-at-a-time", s.steering_mode);
    try t.expectEqual(QueueMode.@"one-at-a-time", s.follow_up_mode);
    try layer(t.allocator, &s,
        \\{"queueMode":"all"}
    );
    try t.expectEqual(QueueMode.all, s.steering_mode);
    try t.expectEqual(QueueMode.@"one-at-a-time", s.follow_up_mode);
    try layer(t.allocator, &s,
        \\{"queueMode":"invalid","steeringMode":"one-at-a-time","followUpMode":"all"}
    );
    try t.expectEqual(QueueMode.@"one-at-a-time", s.steering_mode);
    try t.expectEqual(QueueMode.all, s.follow_up_mode);
    try t.expectError(error.InvalidQueueMode, parse(t.allocator, "{\"steeringMode\":\"invalid\",\"queueMode\":\"all\"}"));
    try t.expectError(error.InvalidQueueMode, parse(t.allocator, "{\"followUpMode\":\"ALL\"}"));
    try t.expectError(error.InvalidSetting, parse(t.allocator, "{\"queueMode\":false}"));
    try t.expectError(error.InvalidSetting, parse(t.allocator, "{\"followUpMode\":null}"));
}

test "autocomplete preference only accepts a bounded numeric display size" {
    const t = std.testing;
    for ([_]struct { json: []const u8, wanted: usize }{
        .{ .json = "{}", .wanted = 4 },
        .{ .json = "{\"autocompleteMaxVisible\":1}", .wanted = 3 },
        .{ .json = "{\"autocompleteMaxVisible\":6.9}", .wanted = 6 },
        .{ .json = "{\"autocompleteMaxVisible\":400}", .wanted = 20 },
    }) |c| {
        var s = try parse(t.allocator, c.json);
        defer s.deinit(t.allocator);
        try t.expectEqual(c.wanted, s.autocomplete_max_visible);
    }
    try t.expectError(error.InvalidAutocompleteSize, parse(t.allocator, "{\"autocompleteMaxVisible\":\"six\"}"));
}

test "local autocomplete reload commits owner bounds and keeps the startup project limit" {
    const t = std.testing;
    const io = t.io;
    const a = t.allocator;
    const initial = "{\"autocompleteMaxVisible\":3}";
    var startup = try parse(a, initial);
    defer startup.deinit(a);
    var project = try parse(a, initial);
    defer project.deinit(a);
    try layerScoped(a, &project, "{\"autocompleteMaxVisible\":4.9}", false);
    try t.expectEqual(@as(?usize, null), startup.project_autocomplete_max_visible);
    try t.expectEqual(@as(?usize, 4), project.project_autocomplete_max_visible);
    var live = LocalPresentation.fromStartup(startup);
    try t.expectEqual(@as(usize, 3), live.autocompleteLimit(&startup, true));

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const defaulted = try LocalPresentation.stage(a, io, root);
    try t.expectEqual(@as(usize, 4), defaulted.autocomplete_max_visible);
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"autocompleteMaxVisible\":5.9}" });
    const changed = try LocalPresentation.stage(a, io, root);
    try t.expectEqual(@as(usize, 3), live.autocompleteLimit(&startup, true));
    live.commit(changed);
    try t.expectEqual(@as(usize, 5), live.autocompleteLimit(&startup, true));
    try t.expectEqual(@as(usize, 3), live.autocompleteLimit(&startup, false));
    try t.expectEqual(@as(usize, 4), live.autocompleteLimit(&project, true));
    try t.expectEqual(@as(usize, 4), live.autocompleteLimit(&project, false));

    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"autocompleteMaxVisible\":true,\"doubleEscapeAction\":\"tree\"}" });
    try t.expectError(error.InvalidAutocompleteSize, LocalPresentation.stage(a, io, root));
    try t.expectEqual(@as(usize, 5), live.autocompleteLimit(&startup, true));
    try t.expectEqual(LocalPresentation.Escape.none, live.double_escape);

    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"autocompleteMaxVisible\":400}" });
    try t.expectEqual(@as(usize, 20), (try LocalPresentation.stage(a, io, root)).autocomplete_max_visible);
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"autocompleteMaxVisible\":1}" });
    try t.expectEqual(@as(usize, 3), (try LocalPresentation.stage(a, io, root)).autocomplete_max_visible);
}

test "HTTP idle time limit is bounded, independent and user-profile only" {
    const t = std.testing;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try t.expectEqual(@as(?usize, 300_000), s.http_idle_timeout_ms);
    try layer(t.allocator, &s, "{\"httpIdleTimeoutMs\":1450,\"retry\":{\"provider\":{\"timeoutMs\":8125}}}");
    try t.expectEqual(@as(?usize, 1450), s.http_idle_timeout_ms);
    try t.expectEqual(@as(?usize, 8125), s.provider_timeout_ms);
    try layerScoped(t.allocator, &s, "{\"httpIdleTimeoutMs\":\"wrong\"}", false);
    try layerScoped(t.allocator, &s, "{\"httpIdleTimeoutMs\":0}", false);
    try t.expectEqual(@as(?usize, 1450), s.http_idle_timeout_ms);
    for ([_][]const u8{ "null", "true", "-1", "1.5", "3600001", "\"1\"", "\"off\"" }) |raw| {
        const json = try std.fmt.allocPrint(t.allocator, "{{\"httpIdleTimeoutMs\":{s}}}", .{raw});
        defer t.allocator.free(json);
        try t.expectError(error.InvalidHttpIdleTimeout, layer(t.allocator, &s, json));
        try t.expectEqual(@as(?usize, 1450), s.http_idle_timeout_ms);
    }
    try layer(t.allocator, &s, "{\"httpIdleTimeoutMs\":0}");
    try t.expectEqual(@as(?usize, null), s.http_idle_timeout_ms);
    try layer(t.allocator, &s, "{\"httpIdleTimeoutMs\":3600000}");
    try t.expectEqual(@as(?usize, 3_600_000), s.http_idle_timeout_ms);
    try layer(t.allocator, &s, "{\"httpIdleTimeoutMs\":\"disabled\"}");
    try t.expectEqual(@as(?usize, null), s.http_idle_timeout_ms);
    try t.expectEqual(@as(?usize, 8125), s.provider_timeout_ms);
}

test "owned composer alone defaults to tree and reload keeps explicit double Escape choices" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var startup = try parse(a, "{}");
    defer startup.deinit(a);
    try layerScoped(a, &startup, "{\"doubleEscapeAction\":\"fork\"}", false);
    const omitted = LocalPresentation.fromStartup(startup);
    try t.expectEqual(LocalPresentation.Escape.tree, omitted.composerDoubleEscape(true));
    try t.expectEqual(LocalPresentation.Escape.none, omitted.composerDoubleEscape(false));

    try layer(a, &startup, "{\"doubleEscapeAction\":\"none\"}");
    try layerScoped(a, &startup, "{\"doubleEscapeAction\":\"tree\"}", false);
    var live = LocalPresentation.fromStartup(startup);
    try t.expectEqual(LocalPresentation.Escape.none, live.composerDoubleEscape(true));

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const missing = try LocalPresentation.stage(a, io, root);
    try t.expectEqual(LocalPresentation.Escape.tree, missing.composerDoubleEscape(true));
    try t.expectEqual(LocalPresentation.Escape.none, live.composerDoubleEscape(true));
    for ([_]struct {
        raw: []const u8,
        before: LocalPresentation.Escape,
        owned: LocalPresentation.Escape,
        unowned: LocalPresentation.Escape,
        valid: bool = true,
    }{
        .{ .raw = "{\"doubleEscapeAction\":\"fork\"}", .before = .none, .owned = .fork, .unowned = .fork },
        .{ .raw = "{\"doubleEscapeAction\":true}", .before = .fork, .owned = .fork, .unowned = .fork, .valid = false },
        .{ .raw = "{\"doubleEscapeAction\":\"tree\"}", .before = .fork, .owned = .tree, .unowned = .tree },
        .{ .raw = "{\"doubleEscapeAction\":\"none\"}", .before = .tree, .owned = .none, .unowned = .none },
        .{ .raw = "{\"doubleEscapeAction\":\"unknown\"}", .before = .none, .owned = .none, .unowned = .none, .valid = false },
        .{ .raw = "{}", .before = .none, .owned = .tree, .unowned = .none },
    }) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = case.raw });
        const stage = LocalPresentation.stage(a, io, root);
        try t.expectEqual(case.before, live.composerDoubleEscape(true));
        if (case.valid) {
            live.commit(try stage);
        } else {
            try t.expectError(error.InvalidDoubleEscapeAction, stage);
        }
        try t.expectEqual(case.owned, live.composerDoubleEscape(true));
        try t.expectEqual(case.unowned, live.composerDoubleEscape(false));
    }
}

test "standalone double Escape is explicitly controlled by the user profile" {
    const t = std.testing;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try t.expectEqual(@as(@TypeOf(s.double_escape), .none), s.double_escape);
    try layer(t.allocator, &s, "{\"doubleEscapeAction\":\"fork\"}");
    try layerScoped(t.allocator, &s, "{\"doubleEscapeAction\":\"tree\"}", false);
    try t.expectEqual(@as(@TypeOf(s.double_escape), .fork), s.double_escape);
    try t.expectError(error.InvalidDoubleEscapeAction, layer(t.allocator, &s, "{\"doubleEscapeAction\":true}"));
    try t.expectError(error.InvalidDoubleEscapeAction, layer(t.allocator, &s, "{\"doubleEscapeAction\":\"submit\"}"));
    try t.expectEqual(@as(@TypeOf(s.double_escape), .fork), s.double_escape);
    try layer(t.allocator, &s, "{\"doubleEscapeAction\":\"none\"}");
    try t.expectEqual(@as(@TypeOf(s.double_escape), .none), s.double_escape);
}

test "only profile settings can opt into transcript mouse, tail erase or condensed changelog" {
    const t = std.testing;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try t.expect(s.transcript_wheel == null and s.terminal_clear_on_shrink == null and !s.collapse_changelog);
    const local =
        \\{"fullscreenWheelScrollLines":4,"terminal":{"clearOnShrink":false},"collapseChangelog":true}
    ;
    try layer(t.allocator, &s, local);
    try t.expectEqual(@as(u8, 4), s.transcript_wheel.?.lines);
    try t.expectEqual(@as(?bool, false), s.terminal_clear_on_shrink);
    try t.expect(s.collapse_changelog);
    try layerScoped(t.allocator, &s,
        \\{"fullscreenWheelScrollLines":99,"terminal":{"clearOnShrink":true},"collapseChangelog":false}
    , false);
    try t.expectEqual(@as(u8, 4), s.transcript_wheel.?.lines);
    try t.expectEqual(@as(?bool, false), s.terminal_clear_on_shrink);
    try t.expect(s.collapse_changelog);
    try layer(t.allocator, &s, "{\"fullscreenWheelScrollLines\":\"auto\"}");
    try t.expect(s.transcript_wheel.? == .auto);
    for ([_][]const u8{
        "{\"fullscreenWheelScrollLines\":0}",
        "{\"fullscreenWheelScrollLines\":101}",
        "{\"fullscreenWheelScrollLines\":\"2\"}",
        "{\"fullscreenWheelScrollLines\":false}",
    }) |invalid| try t.expectError(error.InvalidFullscreenWheelLines, layer(t.allocator, &s, invalid));
    try t.expectError(error.InvalidTerminalClearOnShrink, layer(t.allocator, &s, "{\"terminal\":{\"clearOnShrink\":\"yes\"}}"));
    try t.expectError(error.InvalidCollapseChangelog, layer(t.allocator, &s, "{\"collapseChangelog\":1}"));
}

test "owner wheel reload tunes only an already admitted transcript picker" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var startup = try parse(a, "{\"fullscreenWheelScrollLines\":6}");
    defer startup.deinit(a);
    var disabled = try parse(a, "{}");
    defer disabled.deinit(a);
    try layerScoped(a, &startup, "{\"fullscreenWheelScrollLines\":100}", false);
    try layerScoped(a, &disabled, "{\"fullscreenWheelScrollLines\":\"auto\"}", false);
    try t.expectEqual(@as(u8, 6), startup.transcript_wheel.?.lines);
    try t.expect(disabled.transcript_wheel == null);

    var owner = LocalPresentation.fromStartup(startup);
    var unopened = LocalPresentation.fromStartup(disabled);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const profile = "settings.json";
    const absent_file = try LocalPresentation.stage(a, io, home);

    try tmp.dir.writeFile(io, .{ .sub_path = profile, .data = "{\"fullscreenWheelScrollLines\":100}" });
    const staged = try LocalPresentation.stage(a, io, home);
    try t.expectEqual(@as(u8, 6), owner.transcriptWheel(startup.transcript_wheel, true).?.lines);
    owner.commit(staged);
    unopened.commit(staged);
    try t.expectEqual(@as(u8, 100), owner.transcriptWheel(startup.transcript_wheel, true).?.lines);
    try t.expectEqual(@as(u8, 6), owner.transcriptWheel(startup.transcript_wheel, false).?.lines);
    try t.expect(unopened.transcript_wheel == null);
    try t.expect(unopened.transcriptWheel(disabled.transcript_wheel, true) == null);
    try t.expect(owner.transcriptWheel(null, true) == null);

    try tmp.dir.writeFile(io, .{ .sub_path = profile, .data = "{\"fullscreenWheelScrollLines\":\"auto\"}" });
    owner.commit(try LocalPresentation.stage(a, io, home));
    try t.expect(owner.transcriptWheel(startup.transcript_wheel, true).? == .auto);
    for ([_][]const u8{ "{\"fullscreenWheelScrollLines\":101}", "{\"fullscreenWheelScrollLines\":\"AUTO\"}", "{}" }) |bad_or_missing| {
        try tmp.dir.writeFile(io, .{ .sub_path = profile, .data = bad_or_missing });
        owner.commit(try LocalPresentation.stage(a, io, home));
        try t.expect(owner.transcriptWheel(startup.transcript_wheel, true).? == .auto);
    }
    owner.commit(absent_file);
    try t.expect(owner.transcriptWheel(startup.transcript_wheel, true).? == .auto);
    try t.expectEqual(@as(u8, 6), startup.transcript_wheel.?.lines);
}

test "fullscreen scrollbar accepts only the three configured modes" {
    const t = std.testing;
    var s: Settings = .{};
    defer s.deinit(t.allocator);
    try t.expectEqual(@as(@TypeOf(s.transcript_scrollbar), .auto), s.transcript_scrollbar);
    try layer(t.allocator, &s, "{\"fullscreenScrollbar\":\"always\"}");
    try t.expectEqual(@as(@TypeOf(s.transcript_scrollbar), .always), s.transcript_scrollbar);
    try t.expectError(error.InvalidFullscreenScrollbar, layer(t.allocator, &s, "{\"fullscreenScrollbar\":true}"));
    try t.expectError(error.InvalidFullscreenScrollbar, layer(t.allocator, &s, "{\"fullscreenScrollbar\":\"never\"}"));
    try layer(t.allocator, &s, "{\"fullscreenScrollbar\":\"hidden\"}");
    try t.expectEqual(@as(@TypeOf(s.transcript_scrollbar), .hidden), s.transcript_scrollbar);
}

test "owner transcript scrollbar reload keeps the last good mode and project precedence" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    const profile = "{\"fullscreenScrollbar\":\"hidden\"}";
    var startup = try parse(a, profile);
    defer startup.deinit(a);
    var trusted = try parse(a, profile);
    defer trusted.deinit(a);
    try layerScoped(a, &trusted, "{\"fullscreenScrollbar\":\"auto\"}", false);
    try t.expectEqual(@as(?TranscriptScrollbar, null), startup.project_transcript_scrollbar);
    try t.expectEqual(@as(?TranscriptScrollbar, .auto), trusted.project_transcript_scrollbar);

    var owner = LocalPresentation.fromStartup(startup);
    try t.expectEqual(TranscriptScrollbar.hidden, owner.transcriptScrollbar(&startup, true));

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const name = "settings.json";
    const absent_file = try LocalPresentation.stage(a, io, home);
    try t.expectEqual(@as(?TranscriptScrollbar, .auto), absent_file.transcript_scrollbar);

    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "{\"fullscreenScrollbar\":\"always\"}" });
    const pending = try LocalPresentation.stage(a, io, home);
    try t.expectEqual(@as(?TranscriptScrollbar, .always), pending.transcript_scrollbar);
    try t.expectEqual(TranscriptScrollbar.hidden, owner.transcriptScrollbar(&startup, true));
    owner.commit(pending);
    try t.expectEqual(TranscriptScrollbar.always, owner.transcriptScrollbar(&startup, true));
    try t.expectEqual(TranscriptScrollbar.hidden, owner.transcriptScrollbar(&startup, false));
    try t.expectEqual(TranscriptScrollbar.auto, owner.transcriptScrollbar(&trusted, true));
    try t.expectEqual(TranscriptScrollbar.auto, owner.transcriptScrollbar(&trusted, false));

    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "{\"fullscreenScrollbar\":\"never\"}" });
    const malformed = try LocalPresentation.stage(a, io, home);
    try t.expectEqual(@as(?TranscriptScrollbar, null), malformed.transcript_scrollbar);
    owner.commit(malformed);
    try t.expectEqual(TranscriptScrollbar.always, owner.transcriptScrollbar(&startup, true));

    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = profile });
    owner.commit(try LocalPresentation.stage(a, io, home));
    try t.expectEqual(TranscriptScrollbar.hidden, owner.transcriptScrollbar(&startup, true));
    try t.expectEqual(TranscriptScrollbar.auto, owner.transcriptScrollbar(&trusted, true));

    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "{}" });
    owner.commit(try LocalPresentation.stage(a, io, home));
    try t.expectEqual(TranscriptScrollbar.auto, owner.transcriptScrollbar(&startup, true));
    try t.expectEqual(TranscriptScrollbar.hidden, owner.transcriptScrollbar(&startup, false));
}

test "provider transport preference layers only from the user profile and refuses unsupported modes" {
    const t = std.testing;
    var profile: Settings = .{};
    defer profile.deinit(t.allocator);
    try t.expectEqual(ProviderTransport.auto, profile.provider_transport);
    try t.expect(!try profile.provider_transport.useNativeResponsesSse(true, false));
    try layer(t.allocator, &profile, "{\"transport\":\"sse\"}");
    try t.expect(try profile.provider_transport.useNativeResponsesSse(true, true));
    try t.expect(!try profile.provider_transport.useNativeResponsesSse(false, false));
    try t.expectError(error.ProviderTransportRequiresNoTools, profile.provider_transport.useNativeResponsesSse(true, false));

    try layerScoped(t.allocator, &profile, "{\"transport\":\"websocket\"}", false);
    try layerScoped(t.allocator, &profile, "{\"transport\":[\"project-only\"]}", false);
    try t.expectEqual(ProviderTransport.sse, profile.provider_transport);
    for ([_][]const u8{ "null", "false", "1", "\"SSE\"", "\"http\"" }) |raw| {
        const setting = try std.fmt.allocPrint(t.allocator, "{{\"transport\":{s}}}", .{raw});
        defer t.allocator.free(setting);
        try t.expectError(error.InvalidProviderTransport, layer(t.allocator, &profile, setting));
        try t.expectEqual(ProviderTransport.sse, profile.provider_transport);
    }
    try layer(t.allocator, &profile, "{\"transport\":\"websocket\"}");
    try t.expectError(error.ProviderWebSocketTransportUnavailable, profile.provider_transport.useNativeResponsesSse(true, true));
    try layer(t.allocator, &profile, "{\"transport\":\"websocket-cached\"}");
    try t.expectError(error.ProviderWebSocketTransportUnavailable, profile.provider_transport.useNativeResponsesSse(true, true));
    try t.expect(!try profile.provider_transport.useNativeResponsesSse(false, true));
    try layer(t.allocator, &profile, "{\"transport\":\"auto\"}");
    try t.expectEqual(ProviderTransport.auto, profile.provider_transport);
}

test "profile WebSocket connect budget cannot remove an independent request deadline" {
    const t = std.testing;
    var profile: Settings = .{};
    defer profile.deinit(t.allocator);
    try t.expectEqual(@as(?usize, 15_000), try profile.websocket_connect.remaining(null));
    try t.expectEqual(@as(?usize, 600), try profile.websocket_connect.remaining(600));
    try t.expectEqual(@as(?usize, 15_000), try profile.websocket_connect.remaining(20_000));
    try layer(t.allocator, &profile, "{\"websocketConnectTimeoutMs\":2400,\"httpIdleTimeoutMs\":7900}");
    try t.expectEqual(@as(?usize, 2400), try profile.websocket_connect.remaining(3000));
    try t.expectEqual(@as(?usize, 7900), profile.http_idle_timeout_ms);
    try layerScoped(t.allocator, &profile, "{\"websocketConnectTimeoutMs\":0}", false);
    try layerScoped(t.allocator, &profile, "{\"websocketConnectTimeoutMs\":\"bad project input\"}", false);
    try t.expectEqual(@as(?usize, 2400), try profile.websocket_connect.remaining(null));
    for ([_][]const u8{ "-1", "1.2", "3600001", "\"2400\"", "\"off\"", "true", "null" }) |bad| {
        const json = try std.fmt.allocPrint(t.allocator, "{{\"websocketConnectTimeoutMs\":{s}}}", .{bad});
        defer t.allocator.free(json);
        try t.expectError(error.InvalidWebSocketConnectTimeout, layer(t.allocator, &profile, json));
        try t.expectEqual(@as(?usize, 2400), try profile.websocket_connect.remaining(null));
    }
    for ([_][]const u8{ "0", "\"disabled\"" }) |raw| {
        const json = try std.fmt.allocPrint(t.allocator, "{{\"websocketConnectTimeoutMs\":{s}}}", .{raw});
        defer t.allocator.free(json);
        try layer(t.allocator, &profile, json);
        try t.expectEqual(@as(?usize, null), try profile.websocket_connect.remaining(null));
        try t.expectEqual(@as(?usize, 600), try profile.websocket_connect.remaining(600));
        try t.expectError(error.ProviderConnectionDeadlineElapsed, profile.websocket_connect.remaining(0));
        try t.expectEqual(@as(?usize, 7900), profile.http_idle_timeout_ms);
    }
}

test "owner tree filter stages only supported values and keeps project precedence" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    const Filter = LocalPresentation.TreeFilter;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try temp.dir.realPath(io, &path_buf)];

    var startup = try parse(a, "{\"treeFilterMode\":\"labeled-only\"}");
    defer startup.deinit(a);
    var owner = LocalPresentation.fromStartup(startup);
    try t.expectEqual(@as(?Filter, .labeled), owner.treeFilter(&startup));

    for ([_]struct { []const u8, Filter }{
        .{ "{\"treeFilterMode\":\"all\"}", .all },
        .{ "{\"treeFilterMode\":\"default\"}", .default },
        .{ "{\"treeFilterMode\":\"no-tools\"}", .no_tools },
        .{ "{\"treeFilterMode\":\"labeled-only\"}", .labeled },
        .{ "{\"treeFilterMode\":\"user-only\"}", .users },
    }) |item| {
        const old = owner.treeFilter(&startup);
        try temp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = item[0] });
        const staged = try LocalPresentation.stage(a, io, dir);
        try t.expectEqual(@as(?Filter, item[1]), staged.tree_filter);
        try t.expectEqual(old, owner.treeFilter(&startup));
        owner.commit(staged);
        try t.expectEqual(@as(?Filter, item[1]), owner.treeFilter(&startup));
    }
    for ([_][]const u8{ "{\"treeFilterMode\":false}", "{\"treeFilterMode\":\"bad\"}", "{\"treeFilterMode\":null}" }) |bad| {
        try temp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = bad });
        const staged = try LocalPresentation.stage(a, io, dir);
        try t.expect(staged.tree_filter == null and staged.tree_filter_rejected);
        owner.commit(staged);
        try t.expectEqual(@as(?Filter, .users), owner.treeFilter(&startup));
    }
    try temp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}" });
    const omitted = try LocalPresentation.stage(a, io, dir);
    try t.expect(omitted.tree_filter == null and !omitted.tree_filter_rejected);
    try t.expectEqual(@as(?Filter, .users), owner.treeFilter(&startup));
    owner.commit(omitted);
    try t.expectEqual(@as(?Filter, .default), owner.treeFilter(&startup));
    try temp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"treeFilterMode\":\"all\"}" });
    owner.commit(try LocalPresentation.stage(a, io, dir));
    try t.expectEqual(@as(?Filter, .all), owner.treeFilter(&startup));
    try temp.dir.deleteFile(io, "settings.json");
    owner.commit(try LocalPresentation.stage(a, io, dir));
    try t.expectEqual(@as(?Filter, .default), owner.treeFilter(&startup));
    try t.expectEqual(@as(?Filter, .labeled), startup.tree_filter);

    try layerScoped(a, &startup, "{\"treeFilterMode\":\"no-tools\"}", false);
    try t.expectEqual(@as(?Filter, .no_tools), startup.project_tree_filter);
    try t.expectEqual(@as(?Filter, .no_tools), owner.treeFilter(&startup));
}

test "owned composer hardware cursor reload keeps the last good value and startup overrides" {
    const t = std.testing;
    const cursor_capabilities = @import("../tui/capabilities.zig");
    const Fixture = struct {
        fn staged(raw: []const u8) !LocalPresentation {
            const doc = try std.json.parseFromSlice(Value, std.testing.allocator, raw, .{});
            defer doc.deinit();
            return (LocalPresentation{}).merged(doc.value.object);
        }
    };

    var startup = try parse(t.allocator, "{}");
    defer startup.deinit(t.allocator);
    var committed = LocalPresentation.fromStartup(startup);
    try t.expect(!committed.composerHardwareCursor(&startup, true));
    try t.expect(!committed.composerHardwareCursor(&startup, false));
    try t.expect(startup.project_show_hardware_cursor == null);
    try t.expectError(error.InvalidHardwareCursorSetting, layer(t.allocator, &startup, "{\"showHardwareCursor\":\"false\"}"));

    const on = try Fixture.staged("{\"showHardwareCursor\":true}");
    const off = try Fixture.staged("{\"showHardwareCursor\":false}");
    try t.expectEqual(@as(?bool, true), on.show_hardware_cursor);
    try t.expectEqual(@as(?bool, false), off.show_hardware_cursor);
    try t.expect(!committed.composerHardwareCursor(&startup, true));
    committed.commit(on);
    try t.expect(committed.composerHardwareCursor(&startup, true));
    try t.expect(!committed.composerHardwareCursor(&startup, false));
    for ([_][]const u8{ "null", "0", "\"false\"" }) |invalid| {
        const raw = try std.fmt.allocPrint(t.allocator, "{{\"showHardwareCursor\":{s}}}", .{invalid});
        defer t.allocator.free(raw);
        const refused = try Fixture.staged(raw);
        try t.expect(refused.show_hardware_cursor == null);
        committed.commit(refused);
        try t.expect(committed.composerHardwareCursor(&startup, true));
    }

    for ([_]LocalPresentation{ on, off }) |staged| {
        committed.commit(staged);
        const effective = committed.composerHardwareCursor(&startup, true);
        try t.expectEqual(staged.show_hardware_cursor.?, effective);
        try t.expect(cursor_capabilities.hardwareCursor(effective, "1"));
        try t.expect(!cursor_capabilities.hardwareCursor(effective, "0"));
        try t.expectEqual(effective, cursor_capabilities.hardwareCursor(effective, "auto"));
    }
    const omitted = try Fixture.staged("{}");
    try t.expectEqual(@as(?bool, false), omitted.show_hardware_cursor);
    committed.commit(on);
    try t.expect(committed.composerHardwareCursor(&startup, true));
    committed.commit(omitted);
    try t.expect(!committed.composerHardwareCursor(&startup, true));

    var explicit_startup = try parse(t.allocator, "{\"showHardwareCursor\":true}");
    defer explicit_startup.deinit(t.allocator);
    var explicit_committed = LocalPresentation.fromStartup(explicit_startup);
    try t.expect(explicit_committed.composerHardwareCursor(&explicit_startup, true));
    explicit_committed.commit(omitted);
    try t.expect(!explicit_committed.composerHardwareCursor(&explicit_startup, true));
    try t.expect(explicit_committed.composerHardwareCursor(&explicit_startup, false));

    try layerScoped(t.allocator, &startup, "{\"showHardwareCursor\":false}", false);
    try t.expectEqual(@as(?bool, false), startup.project_show_hardware_cursor);
    try t.expect(!committed.composerHardwareCursor(&startup, true));
    try t.expect(!committed.composerHardwareCursor(&startup, false));
    try layerScoped(t.allocator, &startup, "{\"showHardwareCursor\":true}", false);
    try t.expectEqual(@as(?bool, true), startup.project_show_hardware_cursor);
    committed.commit(off);
    try t.expect(committed.composerHardwareCursor(&startup, true));
}
