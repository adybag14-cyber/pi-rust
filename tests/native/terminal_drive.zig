//! Scripted, in-memory terminal key sequencing for local test fixtures.
const std = @import("std");
const proc = @import("process.zig");
const Io = std.Io;

pub const Condition = union(enum) { initial, prompt, saw: []const u8 };
pub const Size = struct { columns: u16, rows: u16 };
pub const Stage = struct {
    wait_for: Condition = .initial,
    keys: []const u8,
    release: ?*std.atomic.Value(bool) = null,
    resize: ?Size = null,
    confirm_windows_resize: bool = false,
};

pub const MappedThinkingFixture = enum { runtime, saved };

pub const mapped_thinking_catalogue_path = "mapped-thinking-fixture.json";
pub const mapped_thinking_provider = "fixture-thinking";
pub const mapped_thinking_model = "fixture-gpt5-map";
pub const mapped_thinking_catalogue = "{\"providers\":{\"fixture-thinking\":{\"baseUrl\":\"http://127.0.0.1:1\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"fixture-gpt5-map\",\"name\":\"Fictional mapped thinking\",\"input\":[\"text\"],\"reasoning\":true,\"thinkingLevelMap\":{\"off\":null,\"minimal\":\"minimal\",\"low\":\"low\",\"medium\":\"medium\",\"high\":\"high\",\"xhigh\":null,\"max\":null}}]}}}";
pub const mapped_thinking_profile = "{\"defaultProvider\":\"fixture-thinking\",\"defaultThinkingLevel\":\"off\",\"unchanged\":true}";
pub const mapped_thinking_bindings = "{\"app.thinking.save\":\"f6\",\"app.thinking.cycle\":\"f7\"}";

pub const Options = struct {
    keys: []const u8 = "",
    stages: []const Stage = &.{},
    resume_mode: bool = false,
    force_stream: bool = false,
    fixture_url: ?[]const u8 = null,
    mapped_thinking_fixture: ?MappedThinkingFixture = null,
    windows_fork_escape: bool = false,
    owned_tree_escape: bool = false,
    owned_tree_label_escape: bool = false,
    owned_tree_summary_keys: bool = false,
    session: []const u8 = "windows.jsonl",
    no_session: bool = false,
    flags: []const []const u8 = &.{},
    timeout_ms: i64 = 8000,
    stage_timeout_ms: i64 = 5000,
    report_timeout_state: bool = false,
};

pub const windows_fork_archive = "fork-windows-escape-owner.jsonl";
pub const windows_fork_query = "FORK-WIN-ESC-8C3D";
pub const windows_fork_filter = "[1/1] Filter: " ++ windows_fork_query;
const windows_fork_escape_stages = [_]Stage{
    .{ .keys = "/fork\r" },
    .{ .wait_for = .{ .saw = "[2/2] Filter:" }, .keys = "\x1b[A" },
    .{ .wait_for = .{ .saw = "[1/2] Filter:" }, .keys = "\x1b[B" },
    .{ .wait_for = .{ .saw = "[2/2] Filter:" }, .keys = "\x1b[B" },
    .{ .wait_for = .{ .saw = "[1/2] Filter:" }, .keys = windows_fork_query },
    .{ .wait_for = .{ .saw = windows_fork_filter }, .keys = "\x1b" },
    .{ .wait_for = .prompt, .keys = "/session\r" },
    .{ .wait_for = .prompt, .keys = "/quit\r" },
};

pub fn windowsForkEscapeStages() []const Stage {
    return &windows_fork_escape_stages;
}

// The additional Windows observer is restricted to this fictional tape.
pub fn isWindowsForkEscapeFixture(options: Options) bool {
    const tape = windowsForkEscapeStages();
    return options.windows_fork_escape and options.stages.len == tape.len and options.stages.ptr == tape.ptr and
        options.keys.len == 0 and !options.resume_mode and !options.force_stream and !options.no_session and
        options.fixture_url != null and options.mapped_thinking_fixture == null and
        std.mem.eql(u8, options.session, windows_fork_archive) and
        options.flags.len == 2 and std.mem.eql(u8, options.flags[0], "--no-tools") and
        std.mem.eql(u8, options.flags[1], "--no-mcp") and options.timeout_ms == 20000 and
        options.stage_timeout_ms == 5000 and options.report_timeout_state;
}

pub const owned_tree_escape_archive = "owned-tree-escape-fixture.jsonl";
pub const owned_tree_escape_query = "TREE-ESC-NEEDLE-421";
const owned_tree_escape_tape = [_]Stage{
    .{ .keys = "/tree\r" },
    .{ .wait_for = .{ .saw = "[4/4] default Filter:" }, .keys = "\x1b[A" },
    .{ .wait_for = .{ .saw = "[3/4] default Filter:" }, .keys = "\x1b[B" },
    // The following focus-restoration keeper preserves the actual selected
    // original through the query, so deliberately start from m2 for this
    // independent parent-fold and Escape witness.
    .{ .wait_for = .{ .saw = "[4/4] default Filter:" }, .keys = "\x1b[A\x1b[A" ++ owned_tree_escape_query },
    .{ .wait_for = .{ .saw = "[1/2] default Filter: " ++ owned_tree_escape_query }, .keys = "\x1b[1;5D" },
    .{ .wait_for = .{ .saw = "[1/1] default Filter: " ++ owned_tree_escape_query }, .keys = "\x1b[200~/quit\nignored paste\x1b[201~" },
    .{ .wait_for = .{ .saw = "[1/1] default Filter: " ++ owned_tree_escape_query }, .keys = "\x1b" },
    // The first standalone Escape clears the query and folds and retains
    // the exact selected original row. Only the second closes the picker.
    .{ .wait_for = .{ .saw = "[2/4] default Filter:" }, .keys = "\x1b" },
    .{ .wait_for = .prompt, .keys = "/tree\r" },
    .{ .wait_for = .{ .saw = "[4/4] default Filter:" }, .keys = owned_tree_escape_query },
    .{ .wait_for = .{ .saw = "[2/2] default Filter: " ++ owned_tree_escape_query }, .keys = "\x03" },
    .{ .wait_for = .prompt, .keys = "/quit\r" },
};

pub fn ownedTreeEscapeStages() []const Stage {
    return &owned_tree_escape_tape;
}

/// Both native harnesses can split a single fixed CSI sequence and prove
/// post-Escape raw composer ownership only for this exact scratch tape.
pub fn isOwnedTreeEscapeFixture(options: Options) bool {
    const tape = ownedTreeEscapeStages();
    return options.owned_tree_escape and options.stages.len == tape.len and options.stages.ptr == tape.ptr and
        options.keys.len == 0 and !options.resume_mode and !options.force_stream and !options.no_session and
        options.fixture_url == null and options.mapped_thinking_fixture == null and !options.windows_fork_escape and
        std.mem.eql(u8, options.session, owned_tree_escape_archive) and
        options.flags.len == 2 and std.mem.eql(u8, options.flags[0], "--no-tools") and std.mem.eql(u8, options.flags[1], "--no-mcp") and
        options.timeout_ms == 20_000 and options.stage_timeout_ms == 5_000 and options.report_timeout_state;
}

pub const owned_tree_label_escape_archive = "owned-tree-label-escape.jsonl";
pub const owned_tree_label_escape_query = "TREE-LABEL-ESC-421";
pub const owned_tree_label_escape_focus = "[1/1] all Filter: " ++ owned_tree_label_escape_query;
pub const owned_tree_label_escape_bindings = "{\"app.tree.editLabel\":\"f5\",\"tui.select.confirm\":\"f6\",\"tui.select.cancel\":\"f7\"}";
pub const owned_tree_label_split_stage = 4;
pub const owned_tree_label_return_stage = 15;
pub const owned_tree_label_split_keys = "\x1b[Dy\x05";
const label_edit = "\x1b[15~";
const label_save = "\x1b[17~";
const label_cancel = "\x1b[18~";
const owned_tree_label_escape_tape = [_]Stage{
    .{ .keys = "/tree\r" },
    .{ .wait_for = .{ .saw = "[3/3] all Filter:" }, .keys = owned_tree_label_escape_query },
    .{ .wait_for = .{ .saw = owned_tree_label_escape_focus }, .keys = label_edit },
    // Complete CSI moves the caret before the final punctuation. The
    // next stage's private held CSI must do the same before its literal y.
    .{ .wait_for = .{ .saw = "Esc/Ctrl+C cancel" }, .keys = "\x15LABEL-ESC-ONE!\x1b[Dx\x05" },
    .{ .wait_for = .{ .saw = "LABEL-ESC-ONEx!" }, .keys = owned_tree_label_split_keys },
    .{ .wait_for = .{ .saw = "LABEL-ESC-ONExy!" }, .keys = "\x1b" },
    .{ .wait_for = .{ .saw = owned_tree_label_escape_focus }, .keys = label_edit },
    // Raw Escape, Enter, F6 and Ctrl+C inside a paste cannot cancel or save.
    .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x1b[200~/quit\r\x1b" ++ label_save ++ "\x03\x1b[201~\x15LBL-ESC-POST" },
    .{ .wait_for = .{ .saw = "LBL-ESC-POST" }, .keys = "\x1b" },
    .{ .wait_for = .{ .saw = owned_tree_label_escape_focus }, .keys = label_edit },
    .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x15discarded alias" ++ label_cancel },
    .{ .wait_for = .{ .saw = owned_tree_label_escape_focus }, .keys = label_edit },
    .{ .wait_for = .{ .saw = "Edit row label" }, .keys = label_save },
    .{ .wait_for = .{ .saw = owned_tree_label_escape_focus }, .keys = "\x1b" },
    .{ .wait_for = .{ .saw = "[2/3] all Filter:" }, .keys = "\x03" },
    .{ .wait_for = .prompt, .keys = "/session\r" },
    .{ .wait_for = .prompt, .keys = "/quit\r" },
};

pub fn ownedTreeLabelEscapeStages() []const Stage {
    return &owned_tree_label_escape_tape;
}

// No general-purpose split-input capability: only this immutable fictional
// label tape and exact ordinary terminal invocation may use the held prefix.
pub fn isOwnedTreeLabelEscapeFixture(options: Options) bool {
    const tape = ownedTreeLabelEscapeStages();
    return options.owned_tree_label_escape and !options.owned_tree_escape and !options.windows_fork_escape and
        options.stages.len == tape.len and options.stages.ptr == tape.ptr and
        options.keys.len == 0 and !options.resume_mode and !options.force_stream and !options.no_session and
        options.fixture_url == null and options.mapped_thinking_fixture == null and
        std.mem.eql(u8, options.session, owned_tree_label_escape_archive) and
        options.flags.len == 2 and std.mem.eql(u8, options.flags[0], "--no-tools") and std.mem.eql(u8, options.flags[1], "--no-mcp") and
        options.timeout_ms == 20_000 and options.stage_timeout_ms == 5_000 and options.report_timeout_state;
}

pub const SummaryKeysArm = enum {
    summary_keys_default_cancel,
    summary_keys_override_cancel,
    summary_keys_default_save,
    summary_keys_override_save,

    pub fn saves(self: SummaryKeysArm) bool {
        return self == .summary_keys_default_save or self == .summary_keys_override_save;
    }

    pub fn timeout(self: SummaryKeysArm) u16 {
        return if (self == .summary_keys_default_cancel or self == .summary_keys_default_save) 10 else 35;
    }
};

pub const summary_keys_bindings = "{\"tui.select.confirm\":\"f6\",\"tui.select.cancel\":\"f7\"}";
const summary_keys_target = "target-user-fixture-prompt";
const summary_keys_modal = "Summarize branch? (configured callback)";
const summary_keys_custom = "Custom summarization instructions (256 bytes max; Ctrl+C cancels)";
const summary_keys_open_custom = "\x1b[B\x1b[B\x1b[17~";
const summary_keys_select_target = [_]Stage{
    .{ .wait_for = .{ .saw = "Select branch tip" }, .keys = summary_keys_target },
    .{ .wait_for = .{ .saw = "[1/1] all Filter: " ++ summary_keys_target }, .keys = "\r" },
};
const summary_keys_cancel_tape = summary_keys_select_target ++ [_]Stage{
    .{ .wait_for = .{ .saw = summary_keys_modal }, .keys = "\x1b" },
    .{ .wait_for = .{ .saw = "[6/6] all Filter:" }, .keys = "\r" },
    .{ .wait_for = .{ .saw = summary_keys_modal }, .keys = summary_keys_open_custom },
    .{ .wait_for = .{ .saw = summary_keys_custom }, .keys = "DROP" },
    .{ .wait_for = .{ .saw = "DROP" }, .keys = "\x1b" },
    .{ .wait_for = .{ .saw = summary_keys_modal }, .keys = "\x1b[18~" },
    .{ .wait_for = .{ .saw = "[6/6] all Filter:" }, .keys = "\x03" },
};
const summary_keys_save_tape = summary_keys_select_target ++ [_]Stage{
    // Only the following exact static prefix can be held by the private
    // driver. The modal must move to option two after the complete CSI.
    .{ .wait_for = .{ .saw = summary_keys_modal }, .keys = "\x1b[B" },
    .{ .wait_for = .{ .saw = "[2/3] Filter:" }, .keys = "\x1b[B" },
    .{ .wait_for = .{ .saw = "[3/3] Filter:" }, .keys = "\x1b[17~" },
    .{ .wait_for = .{ .saw = summary_keys_custom }, .keys = "SUM!\x1b[Dx\x05" },
    // Complete and split Left both insert immediately before punctuation.
    .{ .wait_for = .{ .saw = "SUMx!" }, .keys = "\x1b[Dy\x05" },
    .{ .wait_for = .{ .saw = "SUMxy!" }, .keys = "\x1b" },
    .{ .wait_for = .{ .saw = summary_keys_modal }, .keys = summary_keys_open_custom },
    // A tainted paste contains Escape, Enter, F6/F7, and Ctrl+C. Only the
    // following genuine F6 submits the tainted edit and returns to the modal.
    .{ .wait_for = .{ .saw = summary_keys_custom }, .keys = "\x1b[200~/quit\r\x1b\x1b[17~\x1b[18~\x03\x1b[201~\x1b[17~" },
    .{ .wait_for = .{ .saw = summary_keys_modal }, .keys = summary_keys_open_custom },
    .{ .wait_for = .{ .saw = summary_keys_custom }, .keys = "discarded alias\x1b[18~" },
    .{ .wait_for = .{ .saw = summary_keys_modal }, .keys = summary_keys_open_custom },
    .{ .wait_for = .{ .saw = summary_keys_custom }, .keys = "focus on synthetic facts\x1b[17~" },
};

pub fn ownedTreeSummaryKeysStages(arm: SummaryKeysArm) []const Stage {
    return if (arm.saves()) &summary_keys_save_tape else &summary_keys_cancel_tape;
}

pub fn isOwnedTreeSummaryKeysFixture(options: Options) bool {
    if (!options.owned_tree_summary_keys or options.owned_tree_escape or options.owned_tree_label_escape or options.windows_fork_escape or
        options.flags.len != 2 or !std.mem.eql(u8, options.flags[0], "--fixture-tree-summary-host")) return false;
    const arm = std.meta.stringToEnum(SummaryKeysArm, options.flags[1]) orelse return false;
    const tape = ownedTreeSummaryKeysStages(arm);
    return options.stages.len == tape.len and options.stages.ptr == tape.ptr and
        options.keys.len == 0 and !options.resume_mode and !options.force_stream and options.no_session and
        std.mem.eql(u8, options.session, "windows.jsonl") and options.fixture_url == null and options.mapped_thinking_fixture == null and
        options.timeout_ms == 20_000 and options.stage_timeout_ms == 5_000 and options.report_timeout_state;
}

pub const tree_ascii_archive = "owned-tree-printable-keys.jsonl";
pub const tree_ascii_draft = "/quit KEEP-TREE-TEXT";
const tree_ascii_tape = [_]Stage{
    .{ .keys = tree_ascii_draft ++ "\x1b[20~" },
    .{ .wait_for = .{ .saw = "Follow-up draft held locally; not sent." }, .keys = "/tree\r" },
    .{ .wait_for = .{ .saw = "[3/3] default Filter:" }, .keys = "\x1b[122u" },
    .{ .wait_for = .{ .saw = "[2/2] default Filter: z" }, .keys = "\x1b[122;1:2u\x1b[126;1:1u\x1b[32;1utip" },
    .{ .wait_for = .{ .saw = "[1/1] default Filter: zz~ tip" }, .keys = "\x1b[122;1:3u\x1b[122;9u\x1b[31u\x1b[159u\x1b[57344u\x1b[0122u\x1b[200~/quit\r\x1b[201~!" },
    .{ .wait_for = .{ .saw = "[0/0] default Filter: zz~ tip!" }, .keys = "\x7f" },
    .{ .wait_for = .{ .saw = "[1/1] default Filter: zz~ tip" }, .keys = "\x03" },
    .{ .wait_for = .prompt, .keys = "\x1b[21~" },
    .{ .wait_for = .{ .saw = "| " ++ tree_ascii_draft }, .keys = "\x15\r" },
    .{ .wait_for = .prompt, .keys = "/quit\r" },
};

pub fn treeAsciiStages() []const Stage {
    return &tree_ascii_tape;
}

pub fn treeAsciiSplit(options: Options, index: usize) ?SummaryKeysSplit {
    const tape = treeAsciiStages();
    if (index != 2 or options.stages.len != tape.len or options.stages.ptr != tape.ptr or
        options.keys.len != 0 or !std.mem.eql(u8, options.session, tree_ascii_archive) or
        options.resume_mode or options.force_stream or options.no_session or options.fixture_url != null or
        options.mapped_thinking_fixture != null or options.windows_fork_escape or options.owned_tree_escape or
        options.owned_tree_label_escape or options.owned_tree_summary_keys or options.flags.len != 2 or
        !std.mem.eql(u8, options.flags[0], "--no-tools") or !std.mem.eql(u8, options.flags[1], "--no-mcp") or
        options.timeout_ms != 20_000 or options.stage_timeout_ms != 5_000 or !options.report_timeout_state) return null;
    return .{ .keys = tape[index].keys, .forbidden_frame = "[2/2] default Filter: z" };
}

pub const SummaryKeysSplit = struct { keys: []const u8, forbidden_frame: []const u8 };

pub fn ownedTreeSummaryKeysSplit(options: Options, index: usize) ?SummaryKeysSplit {
    const save_tape: []const Stage = &summary_keys_save_tape;
    if (!isOwnedTreeSummaryKeysFixture(options) or options.stages.ptr != save_tape.ptr) return null;
    return switch (index) {
        2 => .{ .keys = "\x1b[B", .forbidden_frame = "[2/3] Filter:" },
        6 => .{ .keys = "\x1b[Dy\x05", .forbidden_frame = summary_keys_modal },
        else => null,
    };
}

const mapped_thinking_runtime = [_]Stage{
    .{ .keys = "/thinking\r" },
    .{ .wait_for = .{ .saw = "f6 review startup save" }, .keys = "\x03" },
    .{ .wait_for = .prompt, .keys = "/thinking next\r" },
    .{ .wait_for = .{ .saw = "Thinking (prompt guidance): minimal" }, .keys = "/thinking LoW\r" },
    .{ .wait_for = .{ .saw = "Thinking (prompt guidance): low" }, .keys = "/thinking\r" },
    .{ .wait_for = .{ .saw = "f6 review startup save" }, .keys = "off" },
    .{ .wait_for = .{ .saw = "[0/0] Filter: off" }, .keys = "\r\x03" },
    .{ .wait_for = .prompt, .keys = "/thinking off\r" },
    .{ .wait_for = .{ .saw = "InvalidThinkingLevel" }, .keys = "/thinking XHIGH\r" },
    .{ .wait_for = .{ .saw = "InvalidThinkingLevel" }, .keys = "/thinking next\r" },
    .{ .wait_for = .{ .saw = "Thinking (prompt guidance): medium" }, .keys = "\x1b[18~" },
    .{ .wait_for = .{ .saw = "Thinking (prompt guidance): high" }, .keys = "/thinking next\r" },
    .{ .wait_for = .{ .saw = "Thinking (prompt guidance): minimal" }, .keys = "/thinking\r" },
    .{ .wait_for = .{ .saw = "f6 review startup save" }, .keys = "high" },
    .{ .wait_for = .{ .saw = "[1/1] Filter: high" }, .keys = "\r" },
    .{ .wait_for = .{ .saw = "Thinking (prompt guidance): high" }, .keys = "/thinking\r" },
    .{ .wait_for = .{ .saw = "f6 review startup save" }, .keys = "medium" },
    .{ .wait_for = .{ .saw = "Filter: medium" }, .keys = "\x1b[17~" },
    .{ .wait_for = .{ .saw = "Save startup thinking guidance: medium?" }, .keys = "\r" },
    .{ .wait_for = .{ .saw = "Profile unchanged." }, .keys = "/thinking next\r" },
    .{ .wait_for = .{ .saw = "Thinking (prompt guidance): minimal" }, .keys = "/quit\r" },
};

const mapped_thinking_saved = [_]Stage{
    .{ .keys = "/thinking\r" },
    .{ .wait_for = .{ .saw = "f6 review startup save" }, .keys = "\r" },
    .{ .wait_for = .{ .saw = "Thinking (prompt guidance): minimal" }, .keys = "/thinking\r" },
    .{ .wait_for = .{ .saw = "f6 review startup save" }, .keys = "medium" },
    .{ .wait_for = .{ .saw = "Filter: medium" }, .keys = "\x1b[17~" },
    .{ .wait_for = .{ .saw = "Save startup thinking guidance: medium?" }, .keys = "\x1b[A\r" },
    .{ .wait_for = .{ .saw = "Startup choice saved to your user profile." }, .keys = "/thinking next\r" },
    .{ .wait_for = .{ .saw = "Thinking (prompt guidance): low" }, .keys = "/quit\r" },
};

pub fn mappedThinkingStages(mode: MappedThinkingFixture) []const Stage {
    return switch (mode) {
        .runtime => &mapped_thinking_runtime,
        .saved => &mapped_thinking_saved,
    };
}

// Only the pre-existing synthetic mapped-thinking runtime tape may require
// the additional Windows owned-composer receipt. The saved tape is unchanged.
pub fn isMappedThinkingRuntimeFixture(options: Options) bool {
    const tape = mappedThinkingStages(.runtime);
    return options.mapped_thinking_fixture == .runtime and
        options.stages.len == tape.len and options.stages.ptr == tape.ptr and
        !options.resume_mode and !options.force_stream and options.fixture_url == null and
        options.keys.len == 0 and options.no_session and
        std.mem.eql(u8, options.session, "windows.jsonl") and options.flags.len == 0 and
        options.timeout_ms == 20000 and options.stage_timeout_ms == 5000 and options.report_timeout_state;
}

pub fn mappedThinkingMediumReady(drive: Drive, output: []const u8) bool {
    return drive.index == 10 and drive.started and drive.offset == 0 and
        isMappedThinkingRuntimeFixture(drive.options) and drive.cursor <= output.len and
        std.mem.indexOf(u8, output[drive.cursor..], "Thinking (prompt guidance): medium") != null;
}

// Exercise the real Drive predicates on this exact runtime fixture before
// launching the child. These controls do not send input or attest a screen.
pub fn checkMappedThinkingReadinessControls(io: Io, options: Options) !void {
    const testing = std.testing;
    try testing.expect(isMappedThinkingRuntimeFixture(options));
    var other = options;
    other.mapped_thinking_fixture = .saved;
    try testing.expect(!isMappedThinkingRuntimeFixture(other));
    other = options;
    other.stages = mappedThinkingStages(.saved);
    try testing.expect(!isMappedThinkingRuntimeFixture(other));

    const medium = "Thinking (prompt guidance): medium";
    const high = "Thinking (prompt guidance): high";
    const stale = medium ++ " " ++ high;
    const capture = stale ++ medium;
    var drive = try Drive.init(io, options);
    drive.index = 10;
    drive.cursor = stale.len;
    for (0..medium.len) |end| {
        const partial = capture[0 .. stale.len + end];
        try testing.expect((try drive.next(io, partial, true, true)) == null);
        try testing.expect(!mappedThinkingMediumReady(drive, partial));
        try testing.expect(!drive.started);
    }
    try testing.expect(!mappedThinkingMediumReady(drive, capture));
    try testing.expectEqualStrings("\x1b[18~", (try drive.next(io, capture, true, true)).?);
    try testing.expect(mappedThinkingMediumReady(drive, capture));

    // The actual Windows observer is a separate pass/fail receipt before the
    // original F7 write. Advance only the in-memory Drive here.
    try drive.written(io, 5, capture.len);
    try testing.expect(!mappedThinkingMediumReady(drive, capture));
    const next = capture ++ high;
    for (0..high.len) |end| {
        try testing.expect((try drive.next(io, next[0 .. capture.len + end], true, true)) == null);
        try testing.expect(!drive.started);
    }
    try testing.expectEqualStrings("/thinking next\r", (try drive.next(io, next, true, true)).?);
    std.debug.print("ConPTY mapped thinking readiness controls: stale and partial medium/high refused\n", .{});
}

// This test-only launch is not a general way to bypass mock mode. The
// exact two local command/picker tapes and one owned catalogue are fixed.
pub fn mappedThinkingArgs(ctx: *const @import("case.zig"), options: Options) !?[]const []const u8 {
    const mode = options.mapped_thinking_fixture orelse return null;
    const stages = mappedThinkingStages(mode);
    const timeout: i64 = switch (mode) {
        .runtime => 20000,
        .saved => 16000,
    };
    if (options.keys.len != 0 or options.stages.len != stages.len or options.stages.ptr != stages.ptr or
        options.resume_mode or options.force_stream or options.fixture_url != null or !options.no_session or
        !std.mem.eql(u8, options.session, "windows.jsonl") or options.flags.len != 0 or
        options.timeout_ms != timeout or options.stage_timeout_ms != 5000 or !options.report_timeout_state)
        return error.InvalidMappedThinkingFixture;

    if (!std.mem.eql(u8, try ctx.read(mapped_thinking_catalogue_path), mapped_thinking_catalogue) or
        !std.mem.eql(u8, try ctx.read("agent/settings.json"), mapped_thinking_profile) or
        !std.mem.eql(u8, try ctx.read("agent/keybindings.json"), mapped_thinking_bindings))
        return error.InvalidMappedThinkingFixture;

    return try ctx.a.dupe([]const u8, &.{
        "--models-file",
        try ctx.path(mapped_thinking_catalogue_path),
        "--provider",
        mapped_thinking_provider,
        "--model",
        mapped_thinking_model,
        "--api-key",
        "dummy",
        "--thinking",
        "off",
        "--no-tools",
        "--no-mcp",
    });
}

pub const Drive = struct {
    options: Options,
    index: usize = 0,
    offset: usize = 0,
    cursor: usize = 0,
    started: bool = false,
    resized: bool = false,
    deadline: Io.Clock.Timestamp,

    pub fn init(io: Io, options: Options) !Drive {
        if (options.keys.len > 4096 or (options.keys.len != 0 and options.stages.len != 0))
            return error.UnboundedConsoleInput;
        if (options.keys.len == 0 and options.stages.len == 0) return error.EmptyTerminalFixture;
        if (options.stages.len > 32) return error.UnboundedConsoleInput;
        for (options.stages) |stage| {
            if (stage.keys.len == 0 or stage.keys.len > 4096) return error.UnboundedConsoleInput;
            if (stage.confirm_windows_resize and stage.resize == null) return error.MissingConsoleSizeConfirmationTarget;
            if (stage.resize) |s| if (s.columns == 0 or s.columns > 200 or s.rows == 0 or s.rows > 80) return error.UnboundedConsoleSize;
        }
        if (comptime @import("builtin").os.tag == .linux or @import("builtin").os.tag == .macos) {
            if (isFollowUpChordFixture(options)) try checkFollowUpPromptReadinessControls(io, options);
        }
        return .{ .options = options, .deadline = proc.now(io, options.timeout_ms) };
    }

    pub fn complete(self: Drive) bool {
        return self.index >= if (self.options.stages.len != 0) self.options.stages.len else 1;
    }

    fn current(self: Drive) Stage {
        return if (self.options.stages.len != 0) self.options.stages[self.index] else .{ .keys = self.options.keys };
    }

    pub fn next(self: *Drive, io: Io, output: []const u8, raw: bool, windows: bool) !?[]const u8 {
        if (self.complete()) return null;
        if (proc.expired(io, self.deadline)) {
            if (self.options.report_timeout_state) std.debug.print(
                "PtyStepTimeout state: stage={d} cursor={d} captured={d} started={d} resized={d} offset={d}\n",
                .{ self.index, self.cursor, output.len, @intFromBool(self.started), @intFromBool(self.resized), self.offset },
            );
            return error.PtyStepTimeout;
        }
        const stage = self.current();
        if (self.started) return stage.keys[self.offset..];
        const view = output[self.cursor..];
        const ready = switch (stage.wait_for) {
            .initial, .prompt => blk: {
                if (!raw) break :blk false;
                if (stage.wait_for == .initial and self.options.resume_mode)
                    break :blk std.mem.indexOf(u8, view, "Filter:") != null;
                break :blk completePrompt(view, raw, windows);
            },
            .saw => |pattern| blk: {
                if (std.mem.indexOf(u8, view, pattern) == null) break :blk false;
                // Only this fixed POSIX fixture's second hold sends Ctrl+Q
                // after a reply. Do not send it until the next composer owns
                // raw input and has painted the complete fresh prompt.
                if (!windows and self.index == 3 and isFollowUpChordFixture(self.options))
                    break :blk completePrompt(view, raw, false);
                break :blk true;
            },
        };
        if (!ready) return null;
        self.started = true;
        if (stage.release) |gate| gate.store(true, .release);
        return stage.keys;
    }

    /// The per-OS driver applies a size at most once just before writing
    /// the first keyboard bytes for that stage, even after a partial write.
    pub fn takeResize(self: *Drive) ?Size {
        if (!self.started or self.resized or self.complete()) return null;
        self.resized = true;
        return self.current().resize;
    }

    pub fn requiresWindowsResizeConfirmation(self: Drive) bool {
        return !self.complete() and self.current().confirm_windows_resize;
    }

    pub fn written(self: *Drive, io: Io, sent: usize, cursor: usize) !void {
        if (self.complete() or !self.started) return error.TerminalUnexpectedWrite;
        self.offset += sent;
        if (self.offset < self.current().keys.len) return;
        if (self.offset != self.current().keys.len) return error.TerminalUnexpectedWrite;
        self.offset = 0;
        self.index += 1;
        self.cursor = cursor;
        self.started = false;
        self.resized = false;
        self.deadline = proc.now(io, self.options.stage_timeout_ms);
    }
};

// The ordinary prompt receipt is unchanged. The fixed follow-up fixture
// can require the same receipt in addition to its original reply marker.
fn completePrompt(view: []const u8, raw: bool, windows: bool) bool {
    if (!raw or std.mem.indexOf(u8, view, "session entries") == null) return false;
    // Truecolor wraps the rendered prompt in start and reset SGR.
    // Wait for the complete prompt, not just a marker earlier in
    // the status screen or an incomplete escape sequence.
    const software_caret = "\x1b7\x1b[7m \x1b[27m\x1b8";
    if (windows) return std.mem.indexOfScalar(u8, view, '>') != null;
    if (std.mem.endsWith(u8, view, "> " ++ software_caret) or
        std.mem.endsWith(u8, view, "> \x1b[0m" ++ software_caret))
        return true;

    // The owned software composer hides the real cursor before
    // its bare prompt and restores it when it leaves. A read
    // can stop between this prompt and the complete caret.
    const hidden = std.mem.lastIndexOf(u8, view, "\x1b[?25l");
    const shown = std.mem.lastIndexOf(u8, view, "\x1b[?25h");
    const software = if (hidden) |at| shown == null or at > shown.? else false;
    return !software and (std.mem.endsWith(u8, view, "> ") or
        std.mem.endsWith(u8, view, "> \x1b[0m"));
}

// Restrict this extra receipt to the complete original offline fixture
// tape and options, never an arbitrary reply marker or another fixture.
fn isFollowUpChordFixture(options: Options) bool {
    if (options.keys.len != 0 or options.resume_mode or options.force_stream or
        options.fixture_url != null or options.mapped_thinking_fixture != null or options.no_session or
        options.flags.len != 0 or !options.report_timeout_state or
        options.timeout_ms != 16000 or options.stage_timeout_ms != 5000 or
        !std.mem.eql(u8, options.session, "follow-up-compatibility.jsonl")) return false;
    const needles = [_]?[]const u8{
        null,
        "Follow-up draft held locally; not sent.",
        "| first chord",
        "first literal reply",
        "Follow-up draft held locally; not sent.",
        "| /tree",
        "second literal reply",
    };
    const tape = [_][]const u8{
        "first chord\x1b\r",
        "\x1b[1;3A",
        "\r",
        "/tree\x11",
        "\x1bq",
        "\r",
        "/quit\r",
    };
    if (options.stages.len != tape.len) return false;
    for (options.stages, needles, tape) |stage, needle, keys| {
        if (stage.release != null or stage.resize != null or stage.confirm_windows_resize or
            !std.mem.eql(u8, stage.keys, keys)) return false;
        switch (stage.wait_for) {
            .initial => if (needle != null) return false,
            .saw => |actual| if (needle == null or !std.mem.eql(u8, actual, needle.?)) return false,
            .prompt => return false,
        }
    }
    return true;
}

// Run these deterministic controls in the exact stock POSIX fixture,
// before its real deadline starts. No input or terminal is opened here.
fn checkFollowUpPromptReadinessControls(io: Io, options: Options) !void {
    const testing = std.testing;
    const marker = "first literal reply";
    const status = "\r\nmock / mock  |  2 session entries\r\n";
    const prompt = "\x1b[?25l> ";
    const caret = "\x1b7\x1b[7m \x1b[27m\x1b8";
    const old = marker ++ status ++ prompt ++ caret;
    var drive: Drive = .{
        .options = options,
        .index = 3,
        .cursor = old.len,
        .deadline = proc.now(io, options.stage_timeout_ms),
    };
    // A complete *stale* reply and caret cannot count; even a fresh
    // complete prompt without the fresh reply cannot release keys.
    try testing.expect((try drive.next(io, old, true, false)) == null);
    try testing.expect((try drive.next(io, old ++ status ++ prompt ++ caret, true, false)) == null);
    // Every incomplete fresh reply fails even with a complete prompt.
    for (0..marker.len) |end| {
        var parts: [old.len + marker.len + status.len + prompt.len + caret.len]u8 = undefined;
        var used: usize = 0;
        for ([_][]const u8{ old, marker[0..end], status, prompt, caret }) |part| {
            @memcpy(parts[used..][0..part.len], part);
            used += part.len;
        }
        try testing.expect((try drive.next(io, parts[0..used], true, false)) == null);
        try testing.expect(!drive.started);
    }
    // A fresh reply alone, or any split of the software caret, must wait.
    try testing.expect((try drive.next(io, old ++ marker, true, false)) == null);
    const complete = old ++ marker ++ status ++ prompt ++ caret;
    for (0..caret.len) |end| {
        try testing.expect((try drive.next(io, complete[0 .. complete.len - caret.len + end], true, false)) == null);
        try testing.expect(!drive.started);
    }
    try testing.expect((try drive.next(io, complete, false, false)) == null);
    try testing.expect(!drive.started);
    // Windows and an unrelated fixture keep the old marker-only path.
    var windows_drive = drive;
    try testing.expectEqualStrings("/tree\x11", (try windows_drive.next(io, old ++ marker, false, true)).?);
    var unrelated = drive;
    unrelated.options.session = "other-followup-fixture.jsonl";
    try testing.expectEqualStrings("/tree\x11", (try unrelated.next(io, old ++ marker, false, false)).?);
    // Only the original complete fresh marker plus real raw prompt may
    // release the unchanged /tree + Ctrl+Q bytes.
    try testing.expectEqualStrings("/tree\x11", (try drive.next(io, complete, true, false)).?);
    try drive.written(io, "/tree\x11".len, complete.len);
    try testing.expectEqual(@as(usize, 4), drive.index);
    try testing.expect((try drive.next(io, complete, true, false)) == null);
    try testing.expectEqualStrings("\x1bq", (try drive.next(io, complete ++ "Follow-up draft held locally; not sent.", false, false)).?);
}

// Only the fixed, offline transcript-motion fixture needs the extra Windows
// returned-composer receipt. Match the original entire tape and options; no
// other fixture may gain the observer or change its input sequencing.
pub fn isTranscriptMotionFixture(options: Options) bool {
    if (options.keys.len != 0 or options.resume_mode or options.force_stream or
        options.fixture_url != null or options.mapped_thinking_fixture != null or options.no_session or
        !options.report_timeout_state or options.timeout_ms != 16000 or options.stage_timeout_ms != 5000 or
        !std.mem.eql(u8, options.session, "transcript-motion-archive.jsonl") or options.flags.len != 2 or
        !std.mem.eql(u8, options.flags[0], "--keybindings") or
        !std.mem.eql(u8, options.flags[1], "transcript-motion.json")) return false;
    const needles = [_]?[]const u8{
        null,
        "[1/16] Filter:",
        "[9/16] Filter:",
        "[13/16] Filter:",
        "[12/16] Filter:",
        "[4/16] Filter:",
        "[5/16] Filter:",
        "[1/16] Filter:",
        "[16/16] Filter:",
        "[1/16] Filter:",
        "[16/16] Filter:",
        "M1-DETAIL-7C1A",
        "/session [models|history|browse|usage]",
    };
    const tape = [_][]const u8{
        "/session browse\r",
        "\x1b[13~",
        "\x1b[15~",
        "\x1b[17~",
        "\x1b[12~",
        "\x1b[18~",
        "\x1b[14~",
        "\x1b[20~",
        "\x1b[19~",
        "\x1b[20~",
        "\r",
        "\x1b[19~",
        "/quit\r",
    };
    if (options.stages.len != tape.len) return false;
    for (options.stages, needles, tape, 0..) |stage, needle, keys, index| {
        if (stage.release != null or !std.mem.eql(u8, stage.keys, keys)) return false;
        if (index == 0) {
            const size = stage.resize orelse return false;
            if (size.columns != 85 or size.rows != 12 or !stage.confirm_windows_resize) return false;
        } else if (stage.resize != null or stage.confirm_windows_resize) return false;
        switch (stage.wait_for) {
            .initial => if (needle != null) return false,
            .saw => |actual| if (needle == null or !std.mem.eql(u8, actual, needle.?)) return false,
            .prompt => return false,
        }
    }
    return true;
}

// The screen observer is additional to the existing fresh detail receipt,
// never a substitute for it. A prior frame or partial marker cannot qualify.
pub fn transcriptMotionDetailReady(drive: Drive, output: []const u8) bool {
    return drive.index == 11 and drive.started and drive.offset == 0 and
        isTranscriptMotionFixture(drive.options) and drive.cursor <= output.len and
        std.mem.indexOf(u8, output[drive.cursor..], "M1-DETAIL-7C1A") != null;
}

// Exercise the exact fixture's real Drive predicate in the stock Windows
// fixture itself, before starting its child. The observer remains a separate
// real pass/fail receipt, not a wire-text inference.
pub fn checkTranscriptMotionReadinessControls(io: Io, options: Options) !void {
    const testing = std.testing;
    try testing.expect(isTranscriptMotionFixture(options));
    var other = options;
    other.session = "other-fixture.jsonl";
    try testing.expect(!isTranscriptMotionFixture(other));
    const old = "M1-DETAIL-7C1A > /session [models|history|browse|usage]";
    const marker = "M1-DETAIL-7C1A";
    const help = "/session [models|history|browse|usage]";
    const capture = old ++ marker;
    var drive = try Drive.init(io, options);
    // Stand at the original post-Enter cursor. Reuse a complete stale marker,
    // then split the fresh marker at every possible byte boundary.
    drive.index = 11;
    drive.cursor = old.len;
    for (0..marker.len) |end| {
        const partial = capture[0 .. old.len + end];
        try testing.expect((try drive.next(io, partial, true, true)) == null);
        try testing.expect(!transcriptMotionDetailReady(drive, partial));
        try testing.expect(!drive.started);
    }
    // A complete marker alone still is not a receipt before Drive accepts it.
    try testing.expect(!transcriptMotionDetailReady(drive, capture));
    try testing.expectEqualStrings("\x1b[19~", (try drive.next(io, capture, true, true)).?);
    try testing.expect(transcriptMotionDetailReady(drive, capture));

    // This synthetic control does not send keys or attest a screen. The real
    // Windows path must independently prove the owned empty composer first.
    try drive.written(io, 5, capture.len);
    try testing.expect(!transcriptMotionDetailReady(drive, capture));
    const next = capture ++ help;
    for (0..help.len) |end| {
        try testing.expect((try drive.next(io, next[0 .. capture.len + end], true, true)) == null);
        try testing.expect(!drive.started);
    }
    try testing.expectEqualStrings("/quit\r", (try drive.next(io, next, true, true)).?);
}

test "POSIX drive waits for a complete fresh composer even when tested on Windows" {
    const testing = std.testing;
    const io = testing.io;
    const status = "\x1b[?2004h\x1b[?1049h\x1b[Hpi (pi-zig)\r\nmock / mock  |  0 session entries\r\n";
    const clear = "\r\x1b[2K";
    const hide = "\x1b[?25l";
    const caret = "\x1b7\x1b[7m \x1b[27m\x1b8";
    const color = "\x1b[38;2;170;187;204m";
    const reset = "\x1b[0m";
    const plain = status ++ hide ++ "> " ++ clear ++ "> " ++ caret;
    const colored = status ++ hide ++ clear ++ color ++ "> " ++ reset ++ caret;
    const padded = status ++ hide ++ clear ++ "   > " ++ caret;
    const first: Options = .{ .keys = "fixture keys" };

    for ([_][]const u8{
        status ++ "> ",
        status ++ color ++ "> " ++ reset,
        plain,
        colored,
        padded,
        status ++ hide ++ clear ++ "   " ++ color ++ "> " ++ reset ++ caret,
    }) |capture| {
        var d = try Drive.init(io, first);
        try testing.expectEqualStrings("fixture keys", (try d.next(io, capture, true, false)).?);
    }

    for ([_][]const u8{
        plain[0 .. plain.len - 1],
        colored[0 .. colored.len - 2],
        status ++ hide ++ clear ++ "> \x1b7\x1b[7m \x1b[28m\x1b8",
        padded ++ "trailing",
        clear ++ "> " ++ caret,
    }) |capture| {
        var d = try Drive.init(io, first);
        try testing.expect((try d.next(io, capture, true, false)) == null);
        try testing.expect(!d.started);
    }
    var nonraw = try Drive.init(io, first);
    try testing.expect((try nonraw.next(io, plain, false, false)) == null);

    var later = try Drive.init(io, .{ .stages = &.{
        .{ .keys = "A" },
        .{ .wait_for = .prompt, .keys = "B" },
    } });
    try testing.expectEqualStrings("A", (try later.next(io, plain, true, false)).?);
    try later.written(io, 1, plain.len);
    try testing.expect((try later.next(io, plain, true, false)) == null);
    try testing.expect((try later.next(io, plain ++ clear ++ "> " ++ caret, true, false)) == null);
    try testing.expect((try later.next(io, plain ++ colored[0 .. colored.len - 1], true, false)) == null);
    try testing.expectEqualStrings("B", (try later.next(io, plain ++ colored, true, false)).?);
}

test "POSIX driving waits through a fragmented known software caret" {
    const testing = std.testing;
    const io = testing.io;
    const status = "\x1b[?2004h\x1b[?1049h\x1b[Hpi (pi-zig)\r\nmock / mock  |  0 session entries\r\n";
    const hide = "\x1b[?25l";
    const show = "\x1b[?25h";
    const redraw = "\r\x1b[2K";
    const soft = "\x1b7\x1b[7m \x1b[27m\x1b8";
    const color = "\x1b[38;2;170;187;204m";
    const reset = "\x1b[0m";
    const opts: Options = .{ .keys = "send one owned stage" };

    var d = try Drive.init(io, opts);
    try testing.expect((try d.next(io, status ++ hide ++ "> ", true, false)) == null);
    for ([_][]const u8{
        status ++ hide ++ "> " ++ redraw ++ "> ",
        status ++ show ++ hide ++ redraw ++ "  " ++ color ++ "> " ++ reset,
    }) |prefix| {
        d = try Drive.init(io, opts);
        for (0..soft.len) |end| {
            const partial = try std.mem.concat(testing.allocator, u8, &.{ prefix, soft[0..end] });
            defer testing.allocator.free(partial);
            try testing.expect((try d.next(io, partial, true, false)) == null);
            try testing.expect(!d.started);
        }
        const complete = try std.mem.concat(testing.allocator, u8, &.{ prefix, soft });
        defer testing.allocator.free(complete);
        try testing.expectEqualStrings("send one owned stage", (try d.next(io, complete, true, false)).?);
    }

    for ([_][]const u8{
        status ++ "> ",
        status ++ color ++ "> " ++ reset,
        status ++ hide ++ show ++ "> ",
        status ++ hide ++ show ++ redraw ++ color ++ "> " ++ reset,
    }) |complete| {
        d = try Drive.init(io, opts);
        try testing.expectEqualStrings("send one owned stage", (try d.next(io, complete, true, false)).?);
    }

    var later = try Drive.init(io, .{ .stages = &.{
        .{ .keys = "A" },
        .{ .wait_for = .prompt, .keys = "B" },
    } });
    const old_capture = status ++ hide ++ redraw ++ "> " ++ soft;
    try testing.expectEqualStrings("A", (try later.next(io, old_capture, true, false)).?);
    try later.written(io, 1, old_capture.len);
    try testing.expect((try later.next(io, old_capture ++ redraw ++ "> ", true, false)) == null);
    try testing.expectEqualStrings("B", (try later.next(io, old_capture ++ status ++ redraw ++ "> ", true, false)).?);
}
