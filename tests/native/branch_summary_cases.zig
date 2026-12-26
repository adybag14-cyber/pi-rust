//! Real picker dispatch under the native runner's private terminal, using a
//! test-only injected callback. The shipped Pi executable has no such binding.
const std = @import("std");
const builtin = @import("builtin");
const pi = @import("pi_zig");
const Case = @import("case.zig");
const terminal = if (builtin.os.tag == .windows) @import("windows_pty.zig") else @import("posix_pty.zig");
const Stage = @import("terminal_drive.zig").Stage;
const tree_factory = @import("tree_summary_factory.zig");
const tree_consent = @import("tree_summary_confirmation.zig");
const Io = std.Io;
const marker_name = "branch-summary-host-marker.txt";
const marker_content = "private synthetic branch summary terminal fixture\n";
const marker_arg = "--fixture-tree-summary-host";
const target_text = "target-user-fixture-prompt";
const consent_literal_draft = "/quit literal " ++ target_text;
const callback_text = "offline fixture generated result";
const custom_text = "focus on synthetic facts";
const modal = "Summarize branch? (configured callback)";
const custom_title = "Custom summarization instructions (256 bytes max; Ctrl+C cancels)";
const Arm = enum { plain, skip_prompt, custom_after_cancel, default_after_back, abort };

// Private decoder arms exercise actual strict summary wire rejection through
// the adapter, rather than simulating a provider error with a callback.
const DecoderArm = enum {
    decoder_chat_refusal,
    decoder_chat_truncated,
    decoder_responses_refusal,
    decoder_responses_truncated,
    decoder_rejected_envelope,

    const chat_usage = ",\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4,\"total_tokens\":16,\"prompt_tokens_details\":{\"cached_tokens\":3},\"completion_tokens_details\":{\"reasoning_tokens\":1}}}";
    const responses_usage = ",\"usage\":{\"input_tokens\":12,\"output_tokens\":4,\"total_tokens\":16,\"input_tokens_details\":{\"cached_tokens\":3},\"output_tokens_details\":{\"reasoning_tokens\":1}}}";

    fn raw(self: DecoderArm) []const u8 {
        return switch (self) {
            .decoder_chat_refusal => "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"PRIVATE-REJECTED-BODY-chat-mixed\",\"refusal\":\"PRIVATE-REJECTED-BODY-chat-refusal\"}}]" ++ chat_usage,
            .decoder_chat_truncated => "{\"choices\":[{\"index\":0,\"finish_reason\":\"length\",\"message\":{\"role\":\"assistant\",\"content\":\"PRIVATE-REJECTED-BODY-chat-partial\"}}]" ++ chat_usage,
            .decoder_responses_refusal => "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"PRIVATE-REJECTED-BODY-responses-mixed\"},{\"type\":\"refusal\",\"refusal\":\"PRIVATE-REJECTED-BODY-responses-refusal\"}]}]" ++ responses_usage,
            .decoder_responses_truncated => "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"incomplete\",\"content\":[{\"type\":\"output_text\",\"text\":\"PRIVATE-REJECTED-BODY-responses-partial\"}]}]" ++ responses_usage,
            .decoder_rejected_envelope => "{\"error\":{\"message\":\"PRIVATE-REJECTED-BODY-envelope\"}" ++ chat_usage,
        };
    }

    fn expectedError(self: DecoderArm) anyerror {
        return switch (self) {
            .decoder_chat_refusal, .decoder_responses_refusal => error.SummaryProviderRefused,
            .decoder_chat_truncated, .decoder_responses_truncated => error.OutputTruncated,
            .decoder_rejected_envelope => error.ProviderStopped,
        };
    }

    fn isResponses(self: DecoderArm) bool {
        return self == .decoder_responses_refusal or self == .decoder_responses_truncated;
    }
};

const next_key_text = "NEXT-KEY-SETTLED-51-A";
const decoder_not_saved = "Branch summary not saved. Navigation cancelled.";
const RestoreArm = enum { restore_failed, restore_failed_with_cancel };
const restore_partial = "PRIVATE-FAILED-RESTORE-PARTIAL";

const Filter = pi.tui.picker.Filter;
const FilterConfiguration = struct {
    owner: ?Filter = null,
    project: ?Filter = null,
    expected: Filter = .default,
    visible_count: usize = 6,
    abort: bool = false,
};

// Separate follow-on case; the original five-arm fixture above/below keeps
// its exact unconfigured host behavior and historical terminal tapes.
const FilterArm = enum {
    filter_omitted_cancel,
    filter_omitted_abort,
    filter_explicit_default_cancel,
    filter_explicit_default_abort,
    filter_users_cancel,
    filter_users_abort,
    filter_labeled_cancel,
    filter_labeled_abort,
    filter_project_no_tools_cancel,
    filter_project_no_tools_abort,

    fn configuration(self: FilterArm) FilterConfiguration {
        var config: FilterConfiguration = switch (self) {
            .filter_omitted_cancel, .filter_omitted_abort => .{},
            .filter_explicit_default_cancel, .filter_explicit_default_abort => .{ .owner = .default },
            .filter_users_cancel, .filter_users_abort => .{ .owner = .users, .expected = .users, .visible_count = 3 },
            .filter_labeled_cancel, .filter_labeled_abort => .{ .owner = .labeled, .expected = .labeled, .visible_count = 2 },
            .filter_project_no_tools_cancel, .filter_project_no_tools_abort => .{
                .owner = .users,
                .project = .no_tools,
                .expected = .no_tools,
                .visible_count = 5,
            },
        };
        config.abort = switch (self) {
            .filter_omitted_abort, .filter_explicit_default_abort, .filter_users_abort, .filter_labeled_abort, .filter_project_no_tools_abort => true,
            else => false,
        };
        return config;
    }
};

const HiddenArm = enum {
    hidden_ancestor_cancel,
    hidden_ancestor_abort,
    hidden_ancestor_confirm,
    hidden_ancestor_abort_confirm,
    hidden_fallback_cancel,
    hidden_fallback_abort,
    hidden_fallback_confirm,
    hidden_fallback_abort_confirm,

    fn ancestor(self: HiddenArm) bool {
        return switch (self) {
            .hidden_ancestor_cancel, .hidden_ancestor_abort, .hidden_ancestor_confirm, .hidden_ancestor_abort_confirm => true,
            else => false,
        };
    }

    fn aborts(self: HiddenArm) bool {
        return switch (self) {
            .hidden_ancestor_abort, .hidden_ancestor_abort_confirm, .hidden_fallback_abort, .hidden_fallback_abort_confirm => true,
            else => false,
        };
    }

    fn confirms(self: HiddenArm) bool {
        return switch (self) {
            .hidden_ancestor_confirm, .hidden_ancestor_abort_confirm, .hidden_fallback_confirm, .hidden_fallback_abort_confirm => true,
            else => false,
        };
    }

    fn configuration(self: HiddenArm) FilterConfiguration {
        return if (self.ancestor())
            .{ .owner = .users, .expected = .users, .visible_count = 3, .abort = self.aborts() }
        else
            .{ .owner = .labeled, .expected = .labeled, .visible_count = 2, .abort = self.aborts() };
    }
};

pub const cases = .{
    .{ "test_offline_injected_tree_summary_real_terminal_dispatch", realTerminalDispatch },
    .{ "test_offline_injected_tree_summary_restores_configured_filter", restoresConfiguredFilter },
    .{ "test_offline_injected_tree_summary_hidden_selection_restores_ancestor_or_last", restoresHiddenSelection },
    .{ "test_owned_tree_ctrl_b_f_pages_respect_editor_bindings", treeCtrlBFPages },
    .{ "test_offline_injected_tree_summary_rejected_truncated_next_key", rejectedTruncatedNextKey },
    .{ "test_offline_injected_tree_summary_restore_failure_fatal", restoreFailureFatal },
    .{ "test_offline_injected_tree_summary_factory_fresh_retries", factoryTerminal },
    .{ "test_offline_injected_tree_summary_one_shot_confirmation", confirmationTerminal },
    .{ "test_owned_tree_typed_confirmation_binds_review_before_one_shot", typedTerminal },
    .{ "test_owned_tree_summary_question_and_instruction_escape_aliases", summaryKeysTerminal },
    .{ "test_owned_tree_standalone_escape_clears_query_then_closes", ownedTreeEscape },
    .{ "test_owned_tree_live_filter_focus_and_fold_reset", ownedTreeLiveFocus },
    .{ "test_owned_tree_initial_focus_nearest_or_last", ownedTreeInitialFocus },
    .{ "test_owned_tree_effective_backward_query_delete", ownedTreeQueryDeletion },
    .{ "test_owned_tree_printable_ascii_csi_u_search_preserves_draft", ownedTreeAsciiSearch },
    .{ "test_owned_tree_label_confirm_cancel_aliases", ownedTreeLabelAliases },
    .{ "test_owned_tree_label_standalone_escape_retains_original", ownedTreeLabelEscape },
    .{ "test_posix_owned_tree_copy_retains_query_filter_folds", ownedTreeCopyFocus },
};

fn realTerminalDispatch(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    try ctx.write(marker_name, marker_content);
    const binary = ctx.binary;
    ctx.binary = ctx.runner;
    defer ctx.binary = binary;
    try ctx.env.put("TERM", "xterm-256color");

    const select_target = [_]Stage{
        .{ .wait_for = .{ .saw = "Select branch tip" }, .keys = target_text },
        .{ .wait_for = .{ .saw = "[1/1] all Filter: " ++ target_text }, .keys = "\r" },
    };
    const plain = select_target ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\r" },
    };
    const custom_after_cancel = select_target ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\x1b[B\r" },
        .{ .wait_for = .{ .saw = custom_title }, .keys = "discarded fixture prompt\x03" },
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\x1b[B\r" },
        .{ .wait_for = .{ .saw = custom_title }, .keys = custom_text ++ "\r" },
    };
    const default_after_back = select_target ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x03" },
        // The selected original is last in the six-row active-first outline;
        // do not search or move again after cancelling the summary modal.
        .{ .wait_for = .{ .saw = "[6/6] all Filter:" }, .keys = "\r" },
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" },
    };
    const abort = select_target ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" },
        .{ .wait_for = .{ .saw = "[6/6] all Filter:" }, .keys = "\x03" },
    };

    for (std.meta.tags(Arm)) |arm| {
        const stages: []const Stage = switch (arm) {
            .plain => &plain,
            .skip_prompt => &select_target,
            .custom_after_cancel => &custom_after_cancel,
            .default_after_back => &default_after_back,
            .abort => &abort,
        };
        const result = try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ marker_arg, @tagName(arm) },
            .stages = stages,
            .timeout_ms = 12_000,
            .stage_timeout_ms = 5_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        const output = result.output;
        try Case.contains(output, try std.fmt.allocPrint(ctx.a, "tree-summary-host verified {s}", .{@tagName(arm)}));
        switch (arm) {
            .plain => {
                try Case.contains(output, modal);
                try Case.absent(output, "Branch summary saved.");
            },
            .skip_prompt => {
                try Case.absent(output, modal);
                try Case.absent(output, "Branch summary saved.");
            },
            .custom_after_cancel => {
                try Case.contains(output, custom_title);
                try Case.contains(output, "Branch summary saved.");
            },
            .default_after_back => {
                try Case.contains(output, "[6/6] all Filter:");
                try Case.contains(output, "Branch summary saved.");
                try Case.absent(output, custom_title);
            },
            .abort => {
                try Case.contains(output, "Branch summarization cancelled.");
                try Case.contains(output, "[6/6] all Filter:");
                try Case.absent(output, "Branch summary saved.");
            },
        }
    }
}

fn restoresConfiguredFilter(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    try ctx.write(marker_name, marker_content);
    const binary = ctx.binary;
    ctx.binary = ctx.runner;
    defer ctx.binary = binary;
    try ctx.env.put("TERM", "xterm-256color");

    for (std.meta.tags(FilterArm)) |arm| {
        const config = arm.configuration();
        const initial = try std.fmt.allocPrint(ctx.a, " {s} Filter:", .{@tagName(config.expected)});
        const queried = try std.fmt.allocPrint(ctx.a, "[1/1] {s} Filter: {s}", .{ @tagName(config.expected), target_text });
        // In each configured view the selected original is the last visible
        // row; the header is an exact fresh focus witness after reopening.
        const restored = try std.fmt.allocPrint(ctx.a, "[{d}/{d}] {s} Filter:", .{ config.visible_count, config.visible_count, @tagName(config.expected) });
        const select_target = [_]Stage{
            .{ .wait_for = .{ .saw = initial }, .keys = target_text },
            .{ .wait_for = .{ .saw = queried }, .keys = "\r" },
        };
        const cancel = select_target ++ [_]Stage{
            .{ .wait_for = .{ .saw = modal }, .keys = "\x03" },
            .{ .wait_for = .{ .saw = restored }, .keys = "\r" },
            .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" },
        };
        const abort = select_target ++ [_]Stage{
            .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" },
            .{ .wait_for = .{ .saw = restored }, .keys = "\x03" },
        };
        const stages: []const Stage = if (config.abort) &abort else &cancel;
        const result = try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ marker_arg, @tagName(arm) },
            .stages = stages,
            .timeout_ms = 12_000,
            .stage_timeout_ms = 5_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        try Case.contains(result.output, restored);
        try Case.absent(result.output, " all Filter:");
        try Case.contains(result.output, try std.fmt.allocPrint(ctx.a, "tree-summary-host verified {s}", .{@tagName(arm)}));
        if (config.abort) {
            try Case.contains(result.output, "Branch summarization cancelled.");
            try Case.absent(result.output, "Branch summary saved.");
        } else {
            // Enter after the restored header does not repeat the query or
            // move selection. Child checks exact original draft/parent.
            try Case.contains(result.output, "Branch summary saved.");
        }
    }
}

fn restoresHiddenSelection(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    try ctx.write(marker_name, marker_content);
    const binary = ctx.binary;
    ctx.binary = ctx.runner;
    defer ctx.binary = binary;
    try ctx.env.put("TERM", "xterm-256color");

    for (std.meta.tags(HiddenArm)) |arm| {
        const config = arm.configuration();
        const initial = try std.fmt.allocPrint(ctx.a, " {s} Filter:", .{@tagName(config.expected)});
        const hidden_text: []const u8 = if (arm.ancestor()) "inactive-parent-fixture" else "shared-fixture-root";
        const queried = try std.fmt.allocPrint(ctx.a, "[1/1] all Filter: {s}", .{hidden_text});
        // Users: the hidden inactive assistant's parent is the first visible
        // root, not its later visible child. Labeled: the hidden root has no
        // visible ancestor; last visible target, not first labeled outgoing.
        const restored: []const u8 = if (arm.ancestor()) "[1/3] users Filter:" else "[2/2] labeled Filter:";
        const select_hidden = [_]Stage{
            .{ .wait_for = .{ .saw = initial }, .keys = "\x01" },
            .{ .wait_for = .{ .saw = " all Filter:" }, .keys = hidden_text },
            .{ .wait_for = .{ .saw = queried }, .keys = "\r" },
            .{ .wait_for = .{ .saw = modal }, .keys = if (arm.aborts()) "\x1b[B\r" else "\x03" },
        };
        const leave = select_hidden ++ [_]Stage{
            .{ .wait_for = .{ .saw = restored }, .keys = "\x03" },
        };
        const confirm = select_hidden ++ [_]Stage{
            .{ .wait_for = .{ .saw = restored }, .keys = "\r" },
            // The restored row's summary modal must be newly confirmed.
            .{ .wait_for = .{ .saw = modal }, .keys = "\r" },
        };
        const stages: []const Stage = if (arm.confirms()) &confirm else &leave;
        const result = try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ marker_arg, @tagName(arm) },
            .stages = stages,
            .timeout_ms = 12_000,
            .stage_timeout_ms = 5_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        try Case.contains(result.output, queried);
        try Case.contains(result.output, restored);
        try Case.contains(result.output, try std.fmt.allocPrint(ctx.a, "tree-summary-host verified {s}", .{@tagName(arm)}));
        try Case.absent(result.output, "Branch summary saved.");
        if (arm.aborts()) try Case.contains(result.output, "Branch summarization cancelled.");
        if (arm.confirms()) {
            try Case.contains(result.output, "Branch selected.");
        } else {
            try Case.absent(result.output, "Branch selected.");
        }
    }
}

fn treeCtrlBFPages(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    // This fixture launches the shipped Pi CLI, not the injected summary
    // host. Only navigation/cancellation is exercised; no callback binding.
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.answers(&.{});
    const archive = "fixture-tree-editor-pages.jsonl";
    var source: Io.Writer.Allocating = .init(ctx.a);
    defer source.deinit();
    try source.writer.writeAll(try std.json.Stringify.valueAlloc(ctx.a, .{
        .type = "header",
        .id = "fictional-tree-editor-pages",
        .cwd = ".",
        .tipId = "m30",
        .next_seq = 31,
    }, .{}));
    try source.writer.writeByte('\n');
    for (1..31) |i| {
        const id = try std.fmt.allocPrint(ctx.a, "m{d}", .{i});
        const parent: ?[]const u8 = if (i == 1) null else try std.fmt.allocPrint(ctx.a, "m{d}", .{i - 1});
        const text = try std.fmt.allocPrint(ctx.a, "{s} fixture row {d}", .{ if (i % 2 == 1) "needle" else "other", i });
        try source.writer.writeAll(try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "message",
            .id = id,
            .parentId = parent,
            .role = if (i == 1) @as([]const u8, "user") else "assistant",
            .content = text,
        }, .{}));
        try source.writer.writeByte('\n');
    }
    try ctx.write(archive, source.written());
    const schema = "\"$schema\":\"https://pi.dev/schemas/keybindings.schema.json\",";
    const swapped_path = "tree-editor-pages-swapped.json";
    const unbound_path = "tree-editor-pages-unbound.json";
    try ctx.write(swapped_path, "{" ++ schema ++ "\"tui.editor.cursorLeft\":\"ctrl+f\",\"tui.editor.cursorRight\":\"ctrl+b\"}");
    try ctx.write(unbound_path, "{" ++ schema ++ "\"tui.editor.cursorLeft\":[],\"tui.editor.cursorRight\":[]}");

    // The owned 24-row POSIX PTY and 30-row ConPTY both use the native
    // nine-row page cap. Every key waits for a fresh exact header.
    const normal = [_]Stage{
        .{ .keys = "/tree\r" },
        .{ .wait_for = .{ .saw = "[30/30] default Filter:" }, .keys = "\x02" },
        .{ .wait_for = .{ .saw = "[21/30] default Filter:" }, .keys = "\x06" },
        .{ .wait_for = .{ .saw = "[30/30] default Filter:" }, .keys = "\x1b[H" },
        .{ .wait_for = .{ .saw = "[1/30] default Filter:" }, .keys = "needle" },
        .{ .wait_for = .{ .saw = "[1/15] default Filter: needle" }, .keys = "\x1b[102;5u" },
        .{ .wait_for = .{ .saw = "[10/15] default Filter: needle" }, .keys = "\x7f" ** 6 },
        // Clearing the query keeps the moved original row (m19), not the
        // filtered index or the original m1. Encoded Ctrl+B pages to m10.
        .{ .wait_for = .{ .saw = "[19/30] default Filter:" }, .keys = "\x1b[98;5u" },
        .{ .wait_for = .{ .saw = "[10/30] default Filter:" }, .keys = "\x1b[D" },
        // Plain left/right still fold/expand the same native hierarchy row.
        .{ .wait_for = .{ .saw = "[10/10] default Filter:" }, .keys = "\x1b[C" },
        .{ .wait_for = .{ .saw = "[10/30] default Filter:" }, .keys = "\x03" },
        .{ .wait_for = .prompt, .keys = "/quit\r" },
    };
    const swapped = [_]Stage{
        .{ .keys = "/tree\r" },
        .{ .wait_for = .{ .saw = "[30/30] default Filter:" }, .keys = "\x06" },
        .{ .wait_for = .{ .saw = "[21/30] default Filter:" }, .keys = "\x02" },
        .{ .wait_for = .{ .saw = "[30/30] default Filter:" }, .keys = "\x1b[102;5u" },
        .{ .wait_for = .{ .saw = "[21/30] default Filter:" }, .keys = "\x1b[98;5u" },
        .{ .wait_for = .{ .saw = "[30/30] default Filter:" }, .keys = "\x03" },
        .{ .wait_for = .prompt, .keys = "/quit\r" },
    };
    const unbound = [_]Stage{
        .{ .keys = "/tree\r" },
        .{ .wait_for = .{ .saw = "[30/30] default Filter:" }, .keys = "\x1b[H" },
        .{ .wait_for = .{ .saw = "[1/30] default Filter:" }, .keys = "\x1b[6~" },
        // Mid-list so both otherwise-active directions would visibly move.
        .{ .wait_for = .{ .saw = "[10/30] default Filter:" }, .keys = "\x02" },
        .{ .wait_for = .{ .saw = "[10/30] default Filter:" }, .keys = "\x06" },
        .{ .wait_for = .{ .saw = "[10/30] default Filter:" }, .keys = "\x1b[98;5u" },
        .{ .wait_for = .{ .saw = "[10/30] default Filter:" }, .keys = "\x1b[102;5u" },
        .{ .wait_for = .{ .saw = "[10/30] default Filter:" }, .keys = "\x03" },
        .{ .wait_for = .prompt, .keys = "/quit\r" },
    };
    for ([_]struct { flags: []const []const u8, stages: []const Stage }{
        .{ .flags = &.{}, .stages = &normal },
        .{ .flags = &.{ "--keybindings", swapped_path }, .stages = &swapped },
        .{ .flags = &.{ "--keybindings", unbound_path }, .stages = &unbound },
    }) |arm| {
        const result = try terminal.run(ctx, .{
            .session = archive,
            .flags = arm.flags,
            .stages = arm.stages,
            .timeout_ms = 15_000,
            .stage_timeout_ms = 5_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        try Case.absent(result.output, "Branch selected.");
        try Case.absent(result.output, modal);
        try std.testing.expectEqualStrings(source.written(), try ctx.read(archive));
    }
}

fn rejectedTruncatedNextKey(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    try ctx.write(marker_name, marker_content);
    const binary = ctx.binary;
    ctx.binary = ctx.runner;
    defer ctx.binary = binary;
    try ctx.env.put("TERM", "xterm-256color");

    const stages = [_]Stage{
        .{ .wait_for = .{ .saw = "Select branch tip" }, .keys = target_text },
        .{ .wait_for = .{ .saw = "[1/1] all Filter: " ++ target_text }, .keys = "\r" },
        // Submit summary selection and the next editor input in a single
        // burst: no wait or retry can hide a consumed, duplicated or leaked key.
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" ++ next_key_text ++ "\r" },
    };
    for (std.meta.tags(DecoderArm)) |arm| {
        const result = try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ marker_arg, @tagName(arm) },
            .stages = &stages,
            .timeout_ms = 12_000,
            .stage_timeout_ms = 5_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        try Case.contains(result.output, decoder_not_saved);
        try Case.contains(result.output, try std.fmt.allocPrint(ctx.a, "tree-summary-host verified {s}", .{@tagName(arm)}));
        try Case.absent(result.output, "PRIVATE-REJECTED-BODY-");
        try Case.absent(result.output, "Branch selected");
        try Case.absent(result.output, "Branch summary saved.");
    }
}

fn restoreFailureFatal(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    try ctx.write(marker_name, marker_content);
    const binary = ctx.binary;
    ctx.binary = ctx.runner;
    defer ctx.binary = binary;
    try ctx.env.put("TERM", "xterm-256color");

    const stages = [_]Stage{
        .{ .wait_for = .{ .saw = "Select branch tip" }, .keys = target_text },
        .{ .wait_for = .{ .saw = "[1/1] all Filter: " ++ target_text }, .keys = "\r" },
        // Same queued next editor input as the normal refusal control;
        // fatal restoration loss must not allow entry into another editor.
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" ++ next_key_text ++ "\r" },
    };
    for (std.meta.tags(RestoreArm)) |arm| {
        const result = try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ marker_arg, @tagName(arm) },
            .stages = &stages,
            .timeout_ms = 12_000,
            .stage_timeout_ms = 5_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        try Case.contains(result.output, try std.fmt.allocPrint(ctx.a, "tree-summary-host verified {s}", .{@tagName(arm)}));
        try Case.absent(result.output, restore_partial);
        try Case.absent(result.output, decoder_not_saved);
        try Case.absent(result.output, "Branch summarization cancelled.");
        try Case.absent(result.output, "Branch selected");
        try Case.absent(result.output, "Branch summary saved.");
    }
}

fn factoryTerminal(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    try ctx.write(marker_name, marker_content);
    const binary = ctx.binary;
    ctx.binary = ctx.runner;
    defer ctx.binary = binary;
    try ctx.env.put("TERM", "xterm-256color");

    const select_target = [_]Stage{
        .{ .wait_for = .{ .saw = "Select branch tip" }, .keys = target_text },
        .{ .wait_for = .{ .saw = "[1/1] all Filter: " ++ target_text }, .keys = "\r" },
    };
    const generate = select_target ++ [_]Stage{.{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" }};
    const custom = [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\x1b[B\r" },
        .{ .wait_for = .{ .saw = custom_title }, .keys = tree_factory.focus ++ "\r" },
    };
    const restored = "[6/6] all Filter:";
    const reopen = [_]Stage{.{ .wait_for = .{ .saw = restored }, .keys = "\r" }} ++ custom;
    const leave = [_]Stage{.{ .wait_for = .{ .saw = restored }, .keys = "\x03" }};
    const wait_cancel = generate ++ [_]Stage{.{ .wait_for = .{ .saw = tree_factory.waiting }, .keys = "\x03" }};
    const mapped_cancel = generate ++ [_]Stage{.{ .wait_for = .{ .saw = tree_factory.waiting }, .keys = "\x1b[18~" }};
    const active_leave = wait_cancel ++ leave;
    const active_retry = wait_cancel ++ reopen;
    const mapped_retry = mapped_cancel ++ reopen;
    const pre_leave = generate ++ leave;
    const pre_retry = generate ++ reopen;
    const plain = select_target ++ [_]Stage{.{ .wait_for = .{ .saw = modal }, .keys = "\r" }};
    const tree_cancel = [_]Stage{.{ .wait_for = .{ .saw = "Select branch tip" }, .keys = "\x03" }};
    const modal_cancel = select_target ++ [_]Stage{.{ .wait_for = .{ .saw = modal }, .keys = "\x03" }} ++ leave;
    const custom_cancel = select_target ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\x1b[B\r" },
        .{ .wait_for = .{ .saw = custom_title }, .keys = "discarded instructions\x03" },
        .{ .wait_for = .{ .saw = modal }, .keys = "\x03" },
    } ++ leave;
    // User must explicitly submit another /tree in the ordinary editor.
    // Deliver that next input in the same burst as generation confirmation
    // to exercise the monitor's typed-ahead boundary, not a later retry.
    const refusal_retry = select_target ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r/tree\r" },
    } ++ select_target ++ custom;
    const refusal_paste = select_target ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r\x1b[200~" ++ tree_factory.pasted ++ "\x1b[201~\r" },
    };
    const open_failure = select_target ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" ++ next_key_text ++ "\r" },
    };

    for (std.meta.tags(tree_factory.Arm)) |arm| {
        const stages: []const Stage = switch (arm) {
            .factory_plain => &plain,
            .factory_skip_prompt => &select_target,
            .factory_tree_cancel => &tree_cancel,
            .factory_modal_cancel => &modal_cancel,
            .factory_custom_cancel => &custom_cancel,
            .factory_active_cancel_leave => &active_leave,
            .factory_active_cancel_retry => &active_retry,
            .factory_mapped_cancel_retry => &mapped_retry,
            .factory_pre_cancel_leave => &pre_leave,
            .factory_pre_cancel_retry => &pre_retry,
            .factory_refusal_retry => &refusal_retry,
            .factory_refusal_paste => &refusal_paste,
            .factory_open_failure => &open_failure,
        };
        const result = try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ marker_arg, @tagName(arm) },
            .stages = stages,
            .timeout_ms = 16_000,
            .stage_timeout_ms = 5_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        try Case.contains(result.output, try std.fmt.allocPrint(ctx.a, "tree-summary-host verified {s}", .{@tagName(arm)}));
        try Case.absent(result.output, tree_factory.withheld);
        if (arm.waits() or arm.preCancels()) try Case.contains(result.output, "Branch summarization cancelled.");
        if (arm == .factory_refusal_retry or arm == .factory_refusal_paste or arm == .factory_open_failure)
            try Case.contains(result.output, decoder_not_saved);
        if (arm.succeeds()) {
            try Case.contains(result.output, "Branch summary saved.");
        } else {
            try Case.absent(result.output, "Branch summary saved.");
            if (!arm.plain()) try Case.absent(result.output, "Branch selected");
        }
        if (arm == .factory_skip_prompt or arm == .factory_tree_cancel) try Case.absent(result.output, modal);
    }
}

const TypedArm = enum { typed_success, typed_decline, typed_paste, typed_archive, typed_model, typed_revoke, typed_generation, typed_refusal, typed_cancel_retry };

const TypedInput = struct {
    interface: Io.Reader,
    source: *Io.Reader,
    fixture: *tree_consent.Fixture,
    probe: *ConsentArchiveProbe,
    generation: *u64,
    arm: TypedArm,
    changed: bool = false,

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *@This() = @fieldParentPtr("interface", r);
        if (limit == .nothing) return 0;
        const byte = try self.source.takeByte();
        // This uppercase sentinel occurs only in the terminal driver's SEND,
        // after it has observed the separate disclosure and confirmation.
        if (byte == 'S' and !self.changed) {
            switch (self.arm) {
                .typed_archive => {
                    const fresh = std.mem.concat(self.probe.allocator, u8, &.{ " ", self.probe.original }) catch return error.ReadFailed;
                    Io.Dir.cwd().writeFile(self.probe.io, .{ .sub_path = self.probe.path, .data = fresh }) catch return error.ReadFailed;
                    self.probe.original = fresh;
                },
                .typed_generation => self.generation.* += 1,
                .typed_revoke => self.fixture.owner.revoke() catch return error.ReadFailed,
                .typed_model => {
                    self.fixture.select(tree_consent.physical_b);
                    self.fixture.select(tree_consent.physical_a);
                },
                else => unreachable,
            }
            self.changed = true;
        }
        return w.write(&.{byte});
    }
};

fn typedTerminal(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    try ctx.write(marker_name, marker_content);
    const binary = ctx.binary;
    ctx.binary = ctx.runner;
    defer ctx.binary = binary;
    try ctx.env.put("TERM", "xterm-256color");
    const start = [_]Stage{
        .{ .wait_for = .{ .saw = "Select branch tip" }, .keys = target_text },
        .{ .wait_for = .{ .saw = "[1/1] all Filter: " ++ target_text }, .keys = "\r" },
    };
    const custom = [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\x1b[B\r" },
        .{ .wait_for = .{ .saw = custom_title }, .keys = tree_consent.focus ++ "\r" },
    };
    const consent_text = "Type SEND and confirm";
    const send = [_]Stage{.{ .wait_for = .{ .saw = consent_text }, .keys = "SEND\r" }};
    const def = start ++ custom ++ [_]Stage{.{ .wait_for = .{ .saw = consent_text }, .keys = "\r" }};
    const pasted = start ++ custom ++ [_]Stage{.{ .wait_for = .{ .saw = consent_text }, .keys = "\x1b[200~SEND\x1b[201~\r" }};
    const yes = start ++ custom ++ send;
    const retry = start ++ [_]Stage{.{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" }} ++ send ++ [_]Stage{
        .{ .wait_for = .{ .saw = tree_consent.waiting }, .keys = "\x03" },
        .{ .wait_for = .{ .saw = "[6/6] all Filter:" }, .keys = "\r" },
    } ++ custom ++ send;
    for (std.meta.tags(TypedArm)) |arm| {
        const result = try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ marker_arg, @tagName(arm) },
            .stages = switch (arm) {
                .typed_decline => &def,
                .typed_paste => &pasted,
                .typed_cancel_retry => &retry,
                else => &yes,
            },
            .timeout_ms = 20_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        const t = std.testing;
        try Case.contains(result.output, try std.fmt.allocPrint(ctx.a, "tree-summary-host verified {s}", .{@tagName(arm)}));
        try Case.contains(result.output, "model: " ++ tree_consent.physical_a);
        try Case.contains(result.output, "API: openai-completions");
        const begin = std.mem.indexOf(u8, result.output, "Confirm branch summary | model:") orelse return error.MissingConfirmationMetadata;
        const after = result.output[begin..];
        const end = std.mem.indexOf(u8, after, consent_text) orelse return error.MissingConfirmationMetadata;
        for ([_][]const u8{ tree_consent.focus, consent_literal_draft, "outgoing-visible-question", "outgoing-visible-answer", "withheld-custom-fixture" }) |private_text|
            try Case.absent(after[0..end], private_text);
        try Case.contains(result.output, "2 eligible rows, 48 bytes; 1 rows withheld");
        try Case.contains(result.output, "4096 input bytes, 64 output tokens, 2048 response bytes, 8000 ms");
        try Case.absent(result.output, "fixture-private-refusal");
        try Case.absent(result.output, tree_consent.withheld);
        const yes_result = arm == .typed_success or arm == .typed_cancel_retry;
        try t.expectEqual(@as(usize, @intFromBool(yes_result)), std.mem.count(u8, result.output, "Branch summary saved."));
        if (arm == .typed_decline or arm == .typed_paste) try Case.contains(result.output, "Branch summary declined.");
        if (arm == .typed_cancel_retry) {
            try Case.contains(result.output, "Branch summarization cancelled.");
            try t.expectEqual(@as(usize, 2), std.mem.count(u8, result.output, consent_text));
        }
    }
}

fn confirmationTerminal(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    try ctx.write(marker_name, marker_content);
    const binary = ctx.binary;
    ctx.binary = ctx.runner;
    defer ctx.binary = binary;
    try ctx.env.put("TERM", "xterm-256color");
    const select_target = [_]Stage{
        .{ .wait_for = .{ .saw = "Select branch tip" }, .keys = target_text },
        .{ .wait_for = .{ .saw = "[1/1] all Filter: " ++ target_text }, .keys = "\r" },
    };
    const custom = [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\x1b[B\r" },
        .{ .wait_for = .{ .saw = custom_title }, .keys = tree_consent.focus ++ "\r" },
    };
    const success = select_target ++ custom;
    const rejected = select_target ++ [_]Stage{
        // The next owner-side editor input is deliberately typed ahead in
        // the same write as confirmation. No failed attempt may eat it.
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" ++ next_key_text ++ "\r" },
    };
    const cancelled = select_target ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" },
        .{ .wait_for = .{ .saw = tree_consent.waiting }, .keys = "\x03" },
        .{ .wait_for = .{ .saw = "[6/6] all Filter:" }, .keys = "\r" },
    };
    const fresh = cancelled ++ custom;
    const consumed = cancelled ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" ++ next_key_text ++ "\r" },
    };
    const modal_cancel = select_target ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x03" },
        .{ .wait_for = .{ .saw = "[6/6] all Filter:" }, .keys = "\x03" },
    };
    const tree_cancel = [_]Stage{.{ .wait_for = .{ .saw = "Select branch tip" }, .keys = "\x03" }};
    const custom_cancel = select_target ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\x1b[B\r" },
        .{ .wait_for = .{ .saw = custom_title }, .keys = "discarded confirmation instructions\x03" },
        .{ .wait_for = .{ .saw = modal }, .keys = "\x03" },
        .{ .wait_for = .{ .saw = "[6/6] all Filter:" }, .keys = "\x03" },
    };
    const plain = select_target ++ [_]Stage{.{ .wait_for = .{ .saw = modal }, .keys = "\r" }};
    const abandoned = select_target ++ [_]Stage{
        .{ .wait_for = .{ .saw = modal }, .keys = "\x1b[B\r" },
        .{ .wait_for = .{ .saw = "[6/6] all Filter:" }, .keys = "\x03" },
    };
    for (std.meta.tags(tree_consent.Arm)) |arm| {
        const stages: []const Stage = switch (arm) {
            .consent_success => &success,
            .consent_stale_selection, .consent_revoked, .consent_wrong_purpose, .consent_prepare_allocation_failure, .consent_open_allocation_failure => &rejected,
            .consent_consumed => &consumed,
            .consent_cancel_retry => &fresh,
            .consent_abandoned_before_open => &abandoned,
            .consent_tree_cancel => &tree_cancel,
            .consent_modal_cancel => &modal_cancel,
            .consent_custom_cancel => &custom_cancel,
            .consent_plain => &plain,
            .consent_skip => &select_target,
        };
        const result = try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ marker_arg, @tagName(arm) },
            .stages = stages,
            .timeout_ms = 16_000,
            .stage_timeout_ms = 5_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        try Case.contains(result.output, try std.fmt.allocPrint(ctx.a, "tree-summary-host verified {s}", .{@tagName(arm)}));
        try Case.absent(result.output, tree_consent.withheld);
        if (arm.waits() or arm == .consent_abandoned_before_open) try Case.contains(result.output, "Branch summarization cancelled.");
        if (arm.rejected()) try Case.contains(result.output, decoder_not_saved) else try Case.absent(result.output, decoder_not_saved);
        if (arm.succeeds()) {
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "Branch summary saved."));
        } else {
            try Case.absent(result.output, "Branch summary saved.");
            if (!arm.plain()) try Case.absent(result.output, "Branch selected");
        }
        if (arm == .consent_skip or arm == .consent_tree_cancel) try Case.absent(result.output, modal);
    }
}

fn summaryKeysTerminal(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    const drive = @import("terminal_drive.zig");
    try ctx.write(marker_name, marker_content);
    const binary = ctx.binary;
    ctx.binary = ctx.runner;
    defer ctx.binary = binary;
    try ctx.env.put("TERM", "xterm-256color");
    for (std.meta.tags(drive.SummaryKeysArm)) |arm| {
        const result = try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ marker_arg, @tagName(arm) },
            .owned_tree_summary_keys = true,
            .stages = drive.ownedTreeSummaryKeysStages(arm),
            .timeout_ms = 20_000,
            .stage_timeout_ms = 5_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        try Case.contains(result.output, try std.fmt.allocPrint(ctx.a, "tree-summary-host verified {s}", .{@tagName(arm)}));
        try Case.absent(result.output, decoder_not_saved);
        if (arm.saves()) {
            try Case.contains(result.output, "SUMx!");
            try Case.contains(result.output, "SUMxy!");
            try Case.contains(result.output, "Branch summary saved.");
        } else {
            try Case.contains(result.output, "DROP");
            try Case.absent(result.output, "Branch summary saved.");
            try Case.absent(result.output, "Branch selected");
        }
    }
}

fn ownedTreeEscape(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    const drive = @import("terminal_drive.zig");
    const archive = drive.owned_tree_escape_archive;
    const source = "{\"type\":\"header\",\"id\":\"fictional-tree-escape\",\"cwd\":\".\",\"tipId\":\"m4\",\"next_seq\":5}\n" ++
        "{\"type\":\"message\",\"id\":\"m1\",\"role\":\"user\",\"content\":\"fictional root\"}\n" ++
        "{\"type\":\"message\",\"id\":\"m2\",\"parentId\":\"m1\",\"role\":\"assistant\",\"content\":\"" ++ drive.owned_tree_escape_query ++ " parent\"}\n" ++
        "{\"type\":\"message\",\"id\":\"m3\",\"parentId\":\"m2\",\"role\":\"user\",\"content\":\"" ++ drive.owned_tree_escape_query ++ " child\"}\n" ++
        "{\"type\":\"message\",\"id\":\"m4\",\"parentId\":\"m3\",\"role\":\"assistant\",\"content\":\"fictional active reply\"}\n";
    try ctx.write(archive, source);
    try ctx.answers(&.{});
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "0");
    for ([_][]const u8{ "PI_TUI_ESC_TIMEOUT", "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "TMUX", "STY" }) |key|
        try std.testing.expect(ctx.env.get(key) == null);
    const before_files = (try ctx.sessionFiles()).len;
    // Both the missing setting (10 ms) and the admitted 35 ms override
    // exercise the same real, separately held terminal tape.
    for ([_]?[]const u8{ null, "35" }) |timeout| {
        if (timeout) |ms| try ctx.env.put("PI_TUI_ESC_TIMEOUT", ms);
        const result = try terminal.run(ctx, .{
            .session = archive,
            .flags = &.{ "--no-tools", "--no-mcp" },
            .owned_tree_escape = true,
            .stages = drive.ownedTreeEscapeStages(),
            .timeout_ms = 20_000,
            .stage_timeout_ms = 5_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        try Case.contains(result.output, "[1/2] default Filter: " ++ drive.owned_tree_escape_query);
        try Case.contains(result.output, "[1/1] default Filter: " ++ drive.owned_tree_escape_query);
        try Case.contains(result.output, "[2/4] default Filter:");
        try Case.absent(result.output, "Branch selected");
        try Case.absent(result.output, "Turn failed:");
        try std.testing.expectEqualStrings(source, try ctx.read(archive));
        try std.testing.expectEqual(before_files, (try ctx.sessionFiles()).len);
    }
}

fn ownedTreeLiveFocus(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    const archive = "owned-tree-live-focus.jsonl";
    const source =
        \\{"type":"header","id":"fictional-tree-live-focus","cwd":".","tipId":"m4","next_seq":7}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"fixture-common root"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"fixture-common parent"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"user","content":"fixture-common @ chosen","piZigLabel":"first-label"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"assistant","content":"fixture-common ~ active tip"}
        \\{"type":"message","id":"m5","parentId":null,"role":"user","content":"fixture-common other root"}
        \\{"type":"message","id":"m6","parentId":"m5","role":"assistant","content":"fixture-common @ fallback","piZigLabel":"last-label"}
        \\
    ;
    try ctx.write(archive, source);
    try ctx.answers(&.{});
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const before_files = (try ctx.sessionFiles()).len;
    const home = "\x1b[H";
    const fold = "\x1b[1;5D";
    const result = try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--no-tools", "--no-mcp" },
        .timeout_ms = 20_000,
        .report_timeout_state = true,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[4/6] default Filter:" }, .keys = "~" },
            .{ .wait_for = .{ .saw = "[1/1] default Filter: ~" }, .keys = "\x15" },
            .{ .wait_for = .{ .saw = "[0/0] users Filter: ~" }, .keys = "\x7f" },
            // m4 was hidden by both the mode and query. Clearing that
            // query must take its nearest visible parent m3, not m5/last.
            .{ .wait_for = .{ .saw = "[2/3] users Filter:" }, .keys = "\x04" },
            .{ .wait_for = .{ .saw = "[3/6] default Filter:" }, .keys = home },
            .{ .wait_for = .{ .saw = "[1/6] default Filter:" }, .keys = "\x0c" },
            // m1 has no labeled ancestor. Its fallback is m6, not m3.
            .{ .wait_for = .{ .saw = "[2/2] labeled Filter:" }, .keys = "\x0c" },
            .{ .wait_for = .{ .saw = "[6/6] default Filter:" }, .keys = home ++ "@" },
            .{ .wait_for = .{ .saw = "[2/2] default Filter: @" }, .keys = "z" },
            .{ .wait_for = .{ .saw = "[0/0] default Filter: @z" }, .keys = "\x7f" },
            .{ .wait_for = .{ .saw = "[2/2] default Filter: @" }, .keys = "\x7f" },
            .{ .wait_for = .{ .saw = "[6/6] default Filter:" }, .keys = home },
            .{ .wait_for = .{ .saw = "[1/6] default Filter:" }, .keys = fold },
            .{ .wait_for = .{ .saw = "[1/3] default Filter:" }, .keys = "\x01" },
            // All and both cycles unfold the actual original topology.
            .{ .wait_for = .{ .saw = "[1/6] all Filter:" }, .keys = fold },
            .{ .wait_for = .{ .saw = "[1/3] all Filter:" }, .keys = "\x0f" },
            .{ .wait_for = .{ .saw = "[1/6] default Filter:" }, .keys = fold },
            .{ .wait_for = .{ .saw = "[1/3] default Filter:" }, .keys = "\x1b[111;6u" },
            .{ .wait_for = .{ .saw = "[1/6] all Filter:" }, .keys = fold },
            .{ .wait_for = .{ .saw = "[1/3] all Filter:" }, .keys = "fixture-common" },
            // Typing clears raw folds. Folding within the query produces
            // a projected fold, which must also clear on an empty edit.
            .{ .wait_for = .{ .saw = "[1/6] all Filter: fixture-common" }, .keys = fold },
            .{ .wait_for = .{ .saw = "[1/3] all Filter: fixture-common" }, .keys = "x" },
            .{ .wait_for = .{ .saw = "[0/0] all Filter: fixture-commonx" }, .keys = "\x7f" },
            .{ .wait_for = .{ .saw = "[1/6] all Filter: fixture-common" }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/session\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    });
    if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
    try Case.contains(result.output, "session id=fictional-tree-live-focus");
    try Case.contains(result.output, "tip=m4");
    try Case.absent(result.output, "Branch selected");
    try Case.absent(result.output, "Turn failed:");
    try std.testing.expectEqualStrings(source, try ctx.read(archive));
    try std.testing.expectEqual(before_files, (try ctx.sessionFiles()).len);
}

fn ownedTreeInitialFocus(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    const archive = "owned-tree-initial-focus.jsonl";
    const common =
        \\{"type":"header","id":"fictional-tree-initial-focus","cwd":".","tipId":"m3","next_seq":6}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"original root"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"user","content":"nearest visible parent"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"assistant","content":"original hidden active tip"}
        \\
    ;
    const labeled = common ++
        "{\"type\":\"message\",\"id\":\"m4\",\"parentId\":null,\"role\":\"user\",\"content\":\"inactive first visible candidate\",\"piZigLabel\":\"first\"}\n" ++
        "{\"type\":\"message\",\"id\":\"m5\",\"parentId\":\"m4\",\"role\":\"assistant\",\"content\":\"inactive last visible candidate\",\"piZigLabel\":\"last\"}\n";
    const empty = common ++
        "{\"type\":\"message\",\"id\":\"m4\",\"parentId\":null,\"role\":\"user\",\"content\":\"inactive first visible candidate\"}\n" ++
        "{\"type\":\"message\",\"id\":\"m5\",\"parentId\":\"m4\",\"role\":\"assistant\",\"content\":\"inactive last visible candidate\"}\n";
    const finish = [_]Stage{
        .{ .wait_for = .prompt, .keys = "/session\r" },
        .{ .wait_for = .prompt, .keys = "/quit\r" },
    };
    const users = "{\"treeFilterMode\":\"user-only\"}";
    const labels = "{\"treeFilterMode\":\"labeled-only\"}";
    try ctx.answers(&.{});
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const before_files = (try ctx.sessionFiles()).len;
    for ([_]struct { source: []const u8, profile: []const u8, steps: []const Stage }{
        .{
            .source = labeled,
            .profile = users,
            .steps = &.{
                .{ .keys = "/tree\r" },
                // m3 is hidden; adjacent preorder candidate m4 is not its ancestor.
                .{ .wait_for = .{ .saw = "[2/3] users Filter:" }, .keys = "\x03" },
            },
        },
        .{
            .source = labeled,
            .profile = labels,
            .steps = &.{
                .{ .keys = "/tree\r" },
                // Neither m4 nor m5 is an ancestor. Pick the last, m5.
                .{ .wait_for = .{ .saw = "[2/2] labeled Filter:" }, .keys = "\x03" },
            },
        },
        .{
            .source = empty,
            .profile = labels,
            .steps = &.{
                .{ .keys = "/tree\r" },
                .{ .wait_for = .{ .saw = "[0/0] labeled Filter:" }, .keys = "\x0c" },
                // Restored default must recover the actual original m3.
                .{ .wait_for = .{ .saw = "[3/5] default Filter:" }, .keys = "\x03" },
            },
        },
        .{ .source = empty, .profile = labels, .steps = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[0/0] labeled Filter:" }, .keys = "\x15" },
            .{ .wait_for = .{ .saw = "[2/3] users Filter:" }, .keys = "\x03" },
        } },
    }) |arm| {
        try ctx.write(archive, arm.source);
        try ctx.write("agent/settings.json", arm.profile);
        const stages = try std.mem.concat(ctx.a, Stage, &.{ arm.steps, &finish });
        const result = try terminal.run(ctx, .{
            .session = archive,
            .flags = &.{ "--no-tools", "--no-mcp" },
            .stages = stages,
            .timeout_ms = 12_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        try Case.contains(result.output, "session id=fictional-tree-initial-focus");
        try Case.contains(result.output, "tip=m3");
        try Case.absent(result.output, "Branch selected");
        try Case.absent(result.output, "Edit the literal draft");
        try std.testing.expectEqualStrings(arm.source, try ctx.read(archive));
        try std.testing.expectEqualStrings(arm.profile, try ctx.read("agent/settings.json"));
        try std.testing.expectEqual(before_files, (try ctx.sessionFiles()).len);
    }
}

fn ownedTreeAsciiSearch(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    const drive = @import("terminal_drive.zig");
    const source =
        \\{"type":"header","id":"fictional-tree-ascii","cwd":".","tipId":"m3","next_seq":4}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"fictional root"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"user","content":"zz~ second"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"assistant","content":"zz~ tip"}
        \\
    ;
    const bindings = "{\"app.message.followUp\":\"f9\",\"app.message.dequeue\":\"f10\"}";
    try ctx.write(drive.tree_ascii_archive, source);
    try ctx.write("agent/keybindings.json", bindings);
    try ctx.answers(&.{});
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const before_files = (try ctx.sessionFiles()).len;
    const result = try terminal.run(ctx, .{
        .session = drive.tree_ascii_archive,
        .flags = &.{ "--no-tools", "--no-mcp" },
        .stages = drive.treeAsciiStages(),
        .timeout_ms = 20_000,
        .stage_timeout_ms = 5_000,
        .report_timeout_state = true,
    });
    if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
    try Case.contains(result.output, "Recovered follow-up draft for review.");
    try Case.absent(result.output, "Branch selected");
    try Case.absent(result.output, "Turn failed:");
    try std.testing.expectEqualStrings(source, try ctx.read(drive.tree_ascii_archive));
    try std.testing.expectEqualStrings(bindings, try ctx.read("agent/keybindings.json"));
    try std.testing.expectEqual(before_files, (try ctx.sessionFiles()).len);
}

fn ownedTreeQueryDeletion(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    const archive = "owned-tree-query-delete.jsonl";
    const source =
        \\{"type":"header","id":"fictional-tree-query-delete","cwd":".","tipId":"m3","next_seq":4}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"needle-x original"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"user","content":"needle-y original"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"assistant","content":"needle-z active"}
        \\
    ;
    try ctx.write(archive, source);
    try ctx.answers(&.{});
    try ctx.env.put("TERM", "xterm-256color");
    const schema = "\"$schema\":\"https://pi.dev/schemas/keybindings.schema.json\",";
    const replacement = "tree-delete-replacement.json";
    const unbound = "tree-delete-unbound.json";
    const replacement_bytes = "{" ++ schema ++ "\"tui.editor.deleteCharBackward\":[\"f6\",\"ctrl+r\",\"ctrl+b\"]}";
    const unbound_bytes = "{" ++ schema ++ "\"tui.editor.deleteCharBackward\":[]}";
    try ctx.write(replacement, replacement_bytes);
    try ctx.write(unbound, unbound_bytes);
    const before_files = (try ctx.sessionFiles()).len;
    const cluster = "e\u{301}";
    const shift = "\x1b[127;2u";
    const f6 = "\x1b[17~";
    const normal = [_]Stage{
        .{ .keys = "/tree\r" },
        // The next key after deleting the decomposed cluster is a distinct
        // letter. The target only matches if the entire cluster was removed.
        .{ .wait_for = .{ .saw = "[3/3] default Filter:" }, .keys = "needle-" ++ cluster ++ shift ++ "x" },
        .{ .wait_for = .{ .saw = "[1/1] default Filter: needle-x" }, .keys = "\x7fy" },
        .{ .wait_for = .{ .saw = "[1/1] default Filter: needle-y" }, .keys = "\x08z" },
        .{ .wait_for = .{ .saw = "[1/1] default Filter: needle-z" }, .keys = "\x1b[127;2:3u!" },
        .{ .wait_for = .{ .saw = "[0/0] default Filter: needle-z!" }, .keys = "\x1b[127;2:2u" },
        .{ .wait_for = .{ .saw = "[1/1] default Filter: needle-z" }, .keys = "\x1b[200~/quit\nignored paste\x1b[201~\x7fx" },
        .{ .wait_for = .{ .saw = "[1/1] default Filter: needle-x" }, .keys = "\x03" },
        .{ .wait_for = .prompt, .keys = "/quit\r" },
    };
    const rebound = [_]Stage{
        .{ .keys = "/tree\r" },
        .{ .wait_for = .{ .saw = "[3/3] default Filter:" }, .keys = "needle-x" },
        // All displaced defaults, including encoded Shift+Backspace, are
        // inert. The appended punctuation proves the query stayed intact.
        .{ .wait_for = .{ .saw = "[1/1] default Filter: needle-x" }, .keys = "\x08\x7f" ++ shift ++ "!" },
        .{ .wait_for = .{ .saw = "[0/0] default Filter: needle-x!" }, .keys = f6 },
        .{ .wait_for = .{ .saw = "[1/1] default Filter: needle-x" }, .keys = "\x12y" },
        .{ .wait_for = .{ .saw = "[1/1] default Filter: needle-y" }, .keys = f6 ++ cluster ++ f6 ++ "z" },
        // An explicitly rebound Ctrl+B now deletes rather than paging.
        .{ .wait_for = .{ .saw = "[1/1] default Filter: needle-z" }, .keys = "\x02x" },
        .{ .wait_for = .{ .saw = "[1/1] default Filter: needle-x" }, .keys = "\x03" },
        .{ .wait_for = .prompt, .keys = "/quit\r" },
    };
    const disabled = [_]Stage{
        .{ .keys = "/tree\r" },
        .{ .wait_for = .{ .saw = "[3/3] default Filter:" }, .keys = "needle-x" },
        .{ .wait_for = .{ .saw = "[1/1] default Filter: needle-x" }, .keys = "\x08\x7f" ++ shift ++ "!" },
        .{ .wait_for = .{ .saw = "[0/0] default Filter: needle-x!" }, .keys = f6 ++ "\x12?" },
        .{ .wait_for = .{ .saw = "[0/0] default Filter: needle-x!?" }, .keys = "\x03" },
        .{ .wait_for = .prompt, .keys = "/quit\r" },
    };
    for ([_]struct { flags: []const []const u8, stages: []const Stage }{
        .{ .flags = &.{}, .stages = &normal },
        .{ .flags = &.{ "--keybindings", replacement }, .stages = &rebound },
        .{ .flags = &.{ "--keybindings", unbound }, .stages = &disabled },
    }) |arm| {
        const result = try terminal.run(ctx, .{
            .session = archive,
            .stages = arm.stages,
            .flags = arm.flags,
            .timeout_ms = 15_000,
            .stage_timeout_ms = 5_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        try Case.absent(result.output, "Branch selected");
        try Case.absent(result.output, "Turn failed:");
        try std.testing.expectEqualStrings(source, try ctx.read(archive));
        try std.testing.expectEqual(before_files, (try ctx.sessionFiles()).len);
        try std.testing.expectEqualStrings(replacement_bytes, try ctx.read(replacement));
        try std.testing.expectEqualStrings(unbound_bytes, try ctx.read(unbound));
    }
}

fn expectTreeLabelAliasArchive(ctx: *Case, path: []const u8, expected_label: []const u8) !void {
    const t = std.testing;
    var lines = std.mem.tokenizeScalar(u8, try ctx.read(path), '\n');
    const header = try std.json.parseFromSlice(std.json.Value, ctx.a, lines.next() orelse return error.MissingFixture, .{});
    try t.expectEqualStrings("fictional-tree-label-alias", header.value.object.get("id").?.string);
    try t.expectEqualStrings("m3", header.value.object.get("tipId").?.string);
    for ([_]struct { id: []const u8, parent: ?[]const u8, role: []const u8, body: []const u8, label: []const u8 }{
        .{ .id = "m1", .parent = null, .role = "user", .body = "unique root", .label = "root-old" },
        .{ .id = "m2", .parent = "m1", .role = "assistant", .body = "target editable row", .label = expected_label },
        .{ .id = "m3", .parent = "m2", .role = "assistant", .body = "active ending", .label = "tip-stable" },
    }) |row| {
        const parsed = try std.json.parseFromSlice(std.json.Value, ctx.a, lines.next() orelse return error.MissingFixture, .{});
        const entry = parsed.value.object;
        try t.expectEqualStrings(row.id, entry.get("id").?.string);
        try t.expectEqualStrings(row.role, entry.get("role").?.string);
        try t.expectEqualStrings(row.body, entry.get("content").?.string);
        try t.expectEqualStrings(row.label, entry.get("piZigLabel").?.string);
        const parent = entry.get("parentId") orelse return error.MissingFixture;
        if (row.parent) |id| try t.expectEqualStrings(id, parent.string) else try t.expect(parent == .null);
        const stamp = entry.get("piZigLabelTimestamp");
        if (Case.eql(row.id, "m2")) try t.expectEqual(@as(usize, 24), stamp.?.string.len) else try t.expect(stamp == null);
    }
    try t.expect(lines.next() == null);
}

fn ownedTreeLabelAliases(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    const archive = "owned-tree-label-alias.jsonl";
    const source =
        \\{"type":"header","id":"fictional-tree-label-alias","cwd":".","tipId":"m3","next_seq":4}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"unique root","piZigLabel":"root-old"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"target editable row","piZigLabel":"old-label"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"assistant","content":"active ending","piZigLabel":"tip-stable"}
        \\
    ;
    const aliases = "{\"app.tree.editLabel\":\"f5\",\"tui.select.confirm\":\"f6\",\"tui.select.cancel\":\"f7\"}";
    const disabled = "{\"app.tree.editLabel\":\"f5\",\"tui.select.confirm\":[],\"tui.select.cancel\":[]}";
    const profile = "{\"treeFilterMode\":\"all\"}";
    try ctx.write(archive, source);
    try ctx.write("agent/settings.json", profile);
    try ctx.write("tree-label-confirm-alias.json", aliases);
    try ctx.write("tree-label-confirm-disabled.json", disabled);
    try ctx.answers(&.{});
    try ctx.env.put("TERM", "xterm-256color");
    const before_files = (try ctx.sessionFiles()).len;
    const query = "target editable row";
    const focused = "[1/1] all Filter: " ++ query;
    const f5 = "\x1b[15~";
    const f6 = "\x1b[17~";
    const f7 = "\x1b[18~";
    const start = [_]Stage{
        .{ .keys = "/tree\r" },
        .{ .wait_for = .{ .saw = "[3/3] all Filter:" }, .keys = query },
        .{ .wait_for = .{ .saw = focused }, .keys = f5 },
    };
    const finish = [_]Stage{.{ .wait_for = .prompt, .keys = "/quit\r" }};
    const cancel = start ++ [_]Stage{
        .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x15discarded alias draft" ++ f7 },
        .{ .wait_for = .{ .saw = focused }, .keys = f5 },
        .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x15\x1b[200~/quit\r" ++ f6 ++ "\x03\x1b[201~" ++ f6 },
        .{ .wait_for = .{ .saw = focused }, .keys = "\x03" },
    } ++ finish;
    const save = start ++ [_]Stage{
        .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x15/quit" ++ f6 },
        // Success leaves the same query and selected original in the tree.
        .{ .wait_for = .{ .saw = focused }, .keys = f5 },
        .{ .wait_for = .{ .saw = "Edit row label" }, .keys = f7 },
        .{ .wait_for = .{ .saw = focused }, .keys = f7 },
        .{ .wait_for = .{ .saw = "[2/3] all Filter:" }, .keys = f7 },
    } ++ finish;
    const raw = start ++ [_]Stage{
        .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x15discard" ++ f6 ++ f7 ++ "\x03" },
        .{ .wait_for = .{ .saw = focused }, .keys = f5 },
        .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x15raw literal" ++ f6 ++ f7 ++ "\r" },
        .{ .wait_for = .{ .saw = focused }, .keys = "\x03" },
    } ++ finish;
    for ([_]struct { flags: []const []const u8, stages: []const Stage, label: ?[]const u8 }{
        .{ .flags = &.{ "--no-tools", "--no-mcp", "--keybindings", "tree-label-confirm-alias.json" }, .stages = &cancel, .label = null },
        .{ .flags = &.{ "--no-tools", "--no-mcp", "--keybindings", "tree-label-confirm-alias.json" }, .stages = &save, .label = "/quit" },
        .{ .flags = &.{ "--no-tools", "--no-mcp", "--keybindings", "tree-label-confirm-disabled.json" }, .stages = &raw, .label = "raw literal" },
    }) |arm| {
        try ctx.write(archive, source);
        const result = try terminal.run(ctx, .{
            .session = archive,
            .flags = arm.flags,
            .stages = arm.stages,
            .timeout_ms = 12_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        if (arm.label) |label| {
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "Label saved."));
            try expectTreeLabelAliasArchive(ctx, archive, label);
        } else {
            try Case.contains(result.output, "Label not changed: invalid");
            try Case.absent(result.output, "Label saved.");
            try std.testing.expectEqualStrings(source, try ctx.read(archive));
        }
        try Case.absent(result.output, "Branch selected");
        try std.testing.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
        try std.testing.expectEqualStrings(aliases, try ctx.read("tree-label-confirm-alias.json"));
        try std.testing.expectEqualStrings(disabled, try ctx.read("tree-label-confirm-disabled.json"));
        try std.testing.expectEqual(before_files, (try ctx.sessionFiles()).len);
    }
}

fn ownedTreeLabelEscape(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    const drive = @import("terminal_drive.zig");
    const archive = drive.owned_tree_label_escape_archive;
    const source = "{\"type\":\"header\",\"id\":\"fictional-tree-label-escape\",\"cwd\":\".\",\"tipId\":\"m3\",\"next_seq\":4}\n" ++
        "{\"type\":\"message\",\"id\":\"m1\",\"parentId\":null,\"role\":\"user\",\"content\":\"fictional root\"}\n" ++
        "{\"type\":\"message\",\"id\":\"m2\",\"parentId\":\"m1\",\"role\":\"assistant\",\"content\":\"" ++ drive.owned_tree_label_escape_query ++ "\",\"piZigLabel\":\"stable-label\"}\n" ++
        "{\"type\":\"message\",\"id\":\"m3\",\"parentId\":\"m2\",\"role\":\"assistant\",\"content\":\"fictional active ending\"}\n";
    const profile = "{\"treeFilterMode\":\"all\"}";
    try ctx.write(archive, source);
    try ctx.write("agent/settings.json", profile);
    try ctx.write("agent/keybindings.json", drive.owned_tree_label_escape_bindings);
    try ctx.answers(&.{});
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "0");
    const before_names = try ctx.sessionFiles();
    try std.testing.expect(ctx.env.get("PI_TUI_ESC_TIMEOUT") == null);
    for ([_]?[]const u8{ null, "35" }) |timeout| {
        if (timeout) |ms| try ctx.env.put("PI_TUI_ESC_TIMEOUT", ms);
        const result = try terminal.run(ctx, .{
            .session = archive,
            .flags = &.{ "--no-tools", "--no-mcp" },
            .owned_tree_label_escape = true,
            .stages = drive.ownedTreeLabelEscapeStages(),
            .timeout_ms = 20_000,
            .stage_timeout_ms = 5_000,
            .report_timeout_state = true,
        });
        if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
        try Case.contains(result.output, "LABEL-ESC-ONEx!");
        try Case.contains(result.output, "LABEL-ESC-ONExy!");
        try Case.contains(result.output, "LBL-ESC-POST");
        try Case.contains(result.output, "tip=m3");
        try Case.absent(result.output, "Label saved.");
        try Case.absent(result.output, "Label cleared.");
        try Case.absent(result.output, "Label not changed:");
        try Case.absent(result.output, "Branch selected");
        try Case.absent(result.output, "Summarize branch?");
        try Case.absent(result.output, "Turn failed:");
        try std.testing.expectEqualStrings(source, try ctx.read(archive));
        try std.testing.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
        try std.testing.expectEqualStrings(drive.owned_tree_label_escape_bindings, try ctx.read("agent/keybindings.json"));
        try Case.expectStringList(before_names, try ctx.sessionFiles());
    }
}

fn capturedTreeCopy(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const encoder = std.base64.standard.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(text.len));
    _ = encoder.encode(encoded, text);
    return std.mem.concat(a, u8, &.{ "\x1b]52;c;", encoded, "\x1b\\" });
}

fn ownedTreeCopyFocus(ctx: *Case) !void {
    // Positive witnesses are captured bytes in an exclusive POSIX PTY, not
    // actual operating-system clipboard reads/writes or Windows delivery.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos)
        return error.SkipZigTest;
    const archive = "owned-tree-copy-focus.jsonl";
    const query = "copy-needle";
    const root_body = "copy-needle fictional root";
    const inactive_body = "copy-needle fictional inactive";
    const tool_body = "copy-needle fictional tool";
    const hidden_body = "PRIVATE-HIDDEN-COPY-BODY";
    const source = "{\"type\":\"header\",\"id\":\"fictional-tree-copy-focus\",\"cwd\":\".\",\"tipId\":\"m2\",\"next_seq\":7}\n" ++
        "{\"type\":\"message\",\"id\":\"m1\",\"parentId\":null,\"role\":\"user\",\"content\":\"" ++ root_body ++ "\"}\n" ++
        "{\"type\":\"message\",\"id\":\"m2\",\"parentId\":\"m1\",\"role\":\"assistant\",\"content\":\"copy-needle fictional active\"}\n" ++
        "{\"type\":\"message\",\"id\":\"m3\",\"parentId\":\"m1\",\"role\":\"assistant\",\"content\":\"" ++ inactive_body ++ "\"}\n" ++
        "{\"type\":\"message\",\"id\":\"m4\",\"parentId\":\"m3\",\"role\":\"tool\",\"content\":\"" ++ tool_body ++ "\",\"toolCallId\":\"fictional-owned\"}\n" ++
        "{\"type\":\"message\",\"id\":\"copy-needle-hidden\",\"parentId\":\"m3\",\"role\":\"custom\",\"content\":\"" ++ hidden_body ++ "\",\"customType\":\"fictional\",\"display\":false}\n" ++
        "{\"type\":\"message\",\"id\":\"m6\",\"parentId\":null,\"role\":\"user\",\"content\":\"copy-needle other root\"}\n";
    const profile = "{}";
    const bindings = "{\"app.message.copy\":[\"f6\",\"ctrl+x\"]}";
    try ctx.write(archive, source);
    try ctx.write("agent/settings.json", profile);
    try ctx.write("agent/keybindings.json", bindings);
    try ctx.answers(&.{});
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_CLIPBOARD_OSC52", "1");
    // Include a separate fictional pre-existing session so equal file counts
    // cannot conceal replacing or renaming a saved session.
    const saved_archive = "sessions/copy-focus-sentinel.jsonl";
    const saved_source = "{\"type\":\"header\",\"id\":\"fictional-copy-focus-sentinel\",\"cwd\":\".\",\"tipId\":\"m1\",\"next_seq\":2}\n" ++
        "{\"type\":\"message\",\"id\":\"m1\",\"parentId\":null,\"role\":\"user\",\"content\":\"unrelated fictional session\"}\n";
    try ctx.write(saved_archive, saved_source);
    const before_names = try ctx.sessionFiles();
    const before_files = before_names.len;
    try Case.expectStringList(&.{saved_archive}, before_names);
    const f6 = "\x1b[17~";
    const focused_root = "[1/2] all Filter: " ++ query;
    const focused_inactive = "[3/6] all Filter: " ++ query;
    const focused_tool = "[4/6] all Filter: " ++ query;
    const focused_hidden = "[5/6] all Filter: " ++ query;
    const result = try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--no-tools", "--no-mcp" },
        .timeout_ms = 20_000,
        .report_timeout_state = true,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[2/5] default Filter:" }, .keys = "\x01" ++ query },
            .{ .wait_for = .{ .saw = "[2/6] all Filter: " ++ query }, .keys = "\x1b[A" },
            .{ .wait_for = .{ .saw = "[1/6] all Filter: " ++ query }, .keys = "\x1b[1;5D" },
            .{ .wait_for = .{ .saw = focused_root }, .keys = f6 },
            // Same filtered folded original must still be focused after
            // both the encoded F-key copy and a raw explicitly bound alias.
            .{ .wait_for = .{ .saw = focused_root }, .keys = "\x18" },
            .{ .wait_for = .{ .saw = focused_root }, .keys = "\x1b[1;5C" },
            .{ .wait_for = .{ .saw = "[1/6] all Filter: " ++ query }, .keys = "\x1b[B\x1b[B" },
            .{ .wait_for = .{ .saw = focused_inactive }, .keys = f6 },
            .{ .wait_for = .{ .saw = focused_inactive }, .keys = "\x1b[B" },
            .{ .wait_for = .{ .saw = focused_tool }, .keys = f6 },
            .{ .wait_for = .{ .saw = focused_tool }, .keys = "\x1b[B" },
            .{ .wait_for = .{ .saw = focused_hidden }, .keys = f6 },
            .{ .wait_for = .{ .saw = focused_hidden }, .keys = "\x1b[A\x1b[A" },
            .{ .wait_for = .{ .saw = focused_inactive }, .keys = f6 },
            .{ .wait_for = .{ .saw = focused_inactive }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/session\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    });
    if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
    const output = result.output;
    const root_copy = try capturedTreeCopy(ctx.a, root_body);
    const inactive_copy = try capturedTreeCopy(ctx.a, inactive_body);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, root_copy));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, inactive_copy));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, output, "\x1b]52;"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "No eligible plain text copied."));
    try std.testing.expect(std.mem.indexOf(u8, output, root_copy).? < std.mem.indexOf(u8, output, inactive_copy).?);
    try Case.absent(output, try capturedTreeCopy(ctx.a, tool_body));
    try Case.absent(output, try capturedTreeCopy(ctx.a, hidden_body));
    try Case.absent(output, hidden_body);
    try Case.absent(output, "Branch selected");
    try Case.absent(output, "Summarize branch?");
    try Case.contains(output, "tip=m2");
    try std.testing.expectEqualStrings(source, try ctx.read(archive));
    try std.testing.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
    try std.testing.expectEqualStrings(bindings, try ctx.read("agent/keybindings.json"));
    const after_names = try ctx.sessionFiles();
    try std.testing.expectEqual(before_files, after_names.len);
    try Case.expectStringList(before_names, after_names);
    try std.testing.expectEqualStrings(saved_source, try ctx.read(saved_archive));
}

const SlashContext = pi.coding_agent.slash.SlashContext;
const Provider = @typeInfo(@FieldType(SlashContext, "branch_summary_provider")).optional.child;
const Request = @typeInfo(@typeInfo(@FieldType(Provider, "summarize")).pointer.child).@"fn".params[1].type.?;

const OfflineFixture = struct {
    arm: Arm,
    calls: usize = 0,
    restore_arm: ?RestoreArm = null,
    stopped: bool = false,

    fn cancelled(raw: ?*anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        return self.stopped;
    }

    fn summarize(raw: ?*anyopaque, request: Request, output: []u8) !usize {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.calls != 1 or self.arm == .plain or self.arm == .skip_prompt) return error.UnexpectedFixtureProviderCall;
        try std.testing.expectEqual(.branch, request.purpose);
        try std.testing.expectEqualStrings(if (self.arm == .custom_after_cancel) custom_text else "", request.custom_instructions);
        try std.testing.expectEqual(@as(usize, 2), request.rows.len);
        try std.testing.expectEqualStrings("user", request.rows[0].role);
        try std.testing.expectEqualStrings("outgoing-visible-question", request.rows[0].text);
        try std.testing.expectEqualStrings("assistant", request.rows[1].role);
        try std.testing.expectEqualStrings("outgoing-visible-answer", request.rows[1].text);
        if (self.arm == .abort) return error.Aborted;
        if (self.restore_arm) |restore| {
            // Inject restoration failure at the summary boundary, without
            // risking a real terminal or any live provider. Even a partial
            // output and simultaneous cancellation must not make it benign.
            try std.testing.expect(output.len >= restore_partial.len);
            @memcpy(output[0..restore_partial.len], restore_partial);
            self.stopped = restore == .restore_failed_with_cancel;
            return error.TerminalRestoreFailed;
        }
        @memcpy(output[0..callback_text.len], callback_text);
        return callback_text.len;
    }
};

const OfflineDecodedFixture = struct {
    arm: DecoderArm,
    decoder: pi.fixture_summary_decoder = .{},
    calls: usize = 0,
    stream_calls: usize = 0,
    observed_error: ?anyerror = null,

    fn client(self: *@This()) pi.ai.ModelClient {
        return .{ .ptr = self, .completeFn = complete, .streamFn = stream };
    }

    fn stream(ctx: *anyopaque, _: std.mem.Allocator, _: []const pi.ai.ChatMessage, _: []const u8, _: pi.ai.sse.Sink) anyerror!pi.ai.ModelResponse {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.stream_calls += 1;
        return error.UnexpectedFixtureStream;
    }

    fn complete(ctx: *anyopaque, a: std.mem.Allocator, messages: []const pi.ai.ChatMessage, tools: []const u8) !pi.ai.ModelResponse {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const t = std.testing;
        self.calls += 1;
        try t.expectEqual(@as(usize, 1), self.calls);
        try t.expectEqualStrings("[]", tools);
        try t.expectEqual(@as(usize, 2), messages.len);
        try t.expectEqualStrings("system", messages[0].role);
        try t.expectEqualStrings("user", messages[1].role);
        for (messages) |message| {
            try t.expectEqual(@as(usize, 0), message.images.len);
            try t.expect(message.tool_call_id == null and message.tool_name == null and message.continuation == null and message.tool_calls_json == null and !message.is_error);
        }
        const parsed = try std.json.parseFromSlice(std.json.Value, a, messages[1].content, .{});
        defer parsed.deinit();
        const object = parsed.value.object;
        try t.expectEqual(@as(usize, 5), object.count());
        try t.expectEqualStrings("pi-zig-summary-v1", object.get("schema").?.string);
        try t.expectEqualStrings("branch", object.get("purpose").?.string);
        try t.expectEqualStrings("", object.get("customInstructions").?.string);
        const cap = object.get("maxSummaryBytes").?.integer;
        try t.expect(cap > 0 and cap <= 64 * 1024);
        const rows = object.get("rows").?.array.items;
        try t.expectEqual(@as(usize, 2), rows.len);
        const expected = [_][2][]const u8{
            .{ "user", "outgoing-visible-question" },
            .{ "assistant", "outgoing-visible-answer" },
        };
        for (rows, expected) |row, record| {
            try t.expectEqual(@as(usize, 2), row.object.count());
            try t.expectEqualStrings(record[0], row.object.get("role").?.string);
            try t.expectEqualStrings(record[1], row.object.get("text").?.string);
        }
        // Actually parse and inspect a fictional provider body, not an
        // invented completion error. Unexpected success flows to the real
        // transaction and will fail the host's unchanged-state assertions.
        return self.decoder.decode(a, if (self.arm.isResponses()) .responses else .chat, self.arm.raw()) catch |err| {
            self.observed_error = err;
            return err;
        };
    }

    fn verify(self: *const @This(), adapter: *const pi.fixture_summary_adapter) !void {
        const t = std.testing;
        try t.expectEqual(@as(usize, 1), self.calls);
        try t.expectEqual(@as(usize, 0), self.stream_calls);
        try t.expect(self.decoder.used);
        try t.expectEqual(self.arm.expectedError(), self.observed_error orelse return error.ExpectedFixtureDecoderError);
        try t.expect(adapter.observation() == .client_invoked_response_unknown);
        if (self.arm == .decoder_rejected_envelope) {
            try t.expect(self.decoder.observed == .unvalidated_response);
        } else {
            try t.expect(self.decoder.observed == .validated_envelope);
            const usage = self.decoder.observed.validated_envelope orelse return error.ExpectedFixtureUsage;
            try t.expectEqual(@as(u64, 9), usage.input);
            try t.expectEqual(@as(u64, 4), usage.output);
            try t.expectEqual(@as(u64, 3), usage.cacheRead);
            try t.expectEqual(@as(u64, 16), usage.totalTokens);
            try t.expectEqual(@as(?u64, 1), usage.reasoning);
            try t.expect(usage.cost == null);
        }
    }
};

const ConsentArchiveProbe = struct {
    allocator: std.mem.Allocator,
    io: Io,
    store: *pi.agent.session.Store,
    path: []const u8,
    original: []const u8,
    original_memory: []const u8,
    tip: []const u8,
    count: usize,

    fn check(raw: *anyopaque) !void {
        const self: *ConsentArchiveProbe = @ptrCast(@alignCast(raw));
        const t = std.testing;
        try t.expect(!self.store.session.dirty);
        try t.expectEqualStrings(self.path, self.store.path.?);
        try t.expectEqualStrings(self.tip, self.store.session.lastEntryId().?);
        try t.expectEqual(self.count, self.store.session.entries.items.len);
        try t.expectEqualStrings(self.original, try Io.Dir.cwd().readFileAlloc(self.io, self.path, self.allocator, .limited(64 * 1024)));
        const in_memory = try self.store.session.toJsonl(self.allocator);
        try t.expectEqualStrings(self.original_memory, in_memory);
    }
};

fn expectConsentRows(before: []const u8, after: []const u8, count: usize, appended: bool) !void {
    const t = std.testing;
    var original = std.mem.splitScalar(u8, before, '\n');
    var saved = std.mem.splitScalar(u8, after, '\n');
    // The active tip/next sequence header changes after a successful summary;
    // every previously written entry line must remain byte-identical.
    _ = original.next() orelse return error.ExpectedFixtureArchive;
    _ = saved.next() orelse return error.ExpectedFixtureArchive;
    for (0..count) |_| try t.expectEqualStrings(original.next() orelse return error.ExpectedOriginalRow, saved.next() orelse return error.ExpectedOriginalRow);
    try t.expectEqualStrings("", original.next() orelse "");
    try t.expect(original.next() == null);
    if (appended) try t.expect((saved.next() orelse return error.ExpectedSummaryRow).len != 0);
    try t.expectEqualStrings("", saved.next() orelse "");
    try t.expect(saved.next() == null);
}

/// A narrowly recognized private runner child entry, never part of Pi's CLI.
/// It accepts no archive file or provider from its caller. All state is
/// created in a new exclusive fixture directory below the case-owned cwd.
pub fn host(init: std.process.Init, raw: []const []const u8) !void {
    if (raw.len != 10 or !Case.eql(raw[1], "--offline") or !Case.eql(raw[2], "--mock-script") or
        !Case.eql(raw[4], "-i") or !Case.eql(raw[5], "--no-session") or !Case.eql(raw[6], "--tui-mode") or
        !Case.eql(raw[7], "fullscreen") or !Case.eql(raw[8], marker_arg)) return error.InvalidTreeSummaryFixture;
    const io = init.io;
    const a = init.arena.allocator();
    const gpa = init.gpa;
    const factory_arm = std.meta.stringToEnum(tree_factory.Arm, raw[9]);
    const consent_arm = std.meta.stringToEnum(tree_consent.Arm, raw[9]);
    const typed_arm = std.meta.stringToEnum(TypedArm, raw[9]);
    const drive = @import("terminal_drive.zig");
    const summary_keys_arm = std.meta.stringToEnum(drive.SummaryKeysArm, raw[9]);
    const restore_arm = std.meta.stringToEnum(RestoreArm, raw[9]);
    const decoder_arm = std.meta.stringToEnum(DecoderArm, raw[9]);
    const hidden_arm = std.meta.stringToEnum(HiddenArm, raw[9]);
    const configured: ?FilterConfiguration = if (hidden_arm) |hidden_case|
        hidden_case.configuration()
    else if (std.meta.stringToEnum(FilterArm, raw[9])) |filter_arm|
        filter_arm.configuration()
    else
        null;
    const arm: Arm = std.meta.stringToEnum(Arm, raw[9]) orelse
        if (typed_arm != null) .plain else if (factory_arm) |factory_case| (if (factory_case == .factory_skip_prompt) .skip_prompt else .plain) else if (consent_arm) |consent_case| (if (consent_case == .consent_skip) .skip_prompt else .plain) else if (summary_keys_arm) |keys_case| (if (keys_case.saves()) .custom_after_cancel else .plain) else if (restore_arm != null) .default_after_back else if (decoder_arm != null) .plain else if (hidden_arm) |hidden_case| (if (hidden_case.aborts()) .abort else .plain) else if (configured) |filter|
            (if (filter.abort) .abort else .default_after_back)
        else
            return error.InvalidTreeSummaryFixture;
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", a);
    const case_leaf = std.fs.path.basename(cwd);
    const run_leaf = std.fs.path.basename(std.fs.path.dirname(cwd) orelse return error.InvalidTreeSummaryFixture);
    if (case_leaf.len == 0 or run_leaf.len != 24) return error.InvalidTreeSummaryFixture;
    for (case_leaf) |c| if (!std.ascii.isDigit(c)) return error.InvalidTreeSummaryFixture;
    for (run_leaf) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.InvalidTreeSummaryFixture;
    const mock_path = try std.fs.path.join(a, &.{ cwd, "answers.json" });
    if (!(if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(raw[3], mock_path) else Case.eql(raw[3], mock_path)))
        return error.InvalidTreeSummaryFixture;
    if (!(try Io.File.stdin().isTty(io)) or !(try Io.File.stdout().isTty(io))) return error.ExpectedFixtureTerminal;
    var marker_file = try Io.Dir.cwd().openFile(io, marker_name, .{ .follow_symlinks = false, .allow_directory = false });
    defer marker_file.close(io);
    // Pinned Zig's native Windows no-follow open uses an asynchronous
    // handle but does not report that mode in File.flags. Match the actual
    // mode on this one already-owned, read-only fixture handle only.
    if (comptime builtin.os.tag == .windows and std.mem.eql(u8, builtin.zig_version_string, "0.16.0")) {
        const native = Io.Threaded.global_single_threaded.io().vtable;
        if (io.vtable.dirOpenFile == native.dirOpenFile and io.vtable.fileReadPositional == native.fileReadPositional)
            marker_file.flags.nonblocking = true;
    }
    const stat = try marker_file.stat(io);
    if (stat.kind != .file or stat.nlink != 1 or stat.size != marker_content.len) return error.InvalidTreeSummaryFixture;
    var marker_buffer: [128]u8 = undefined;
    var marker_reader: Io.File.Reader = .init(marker_file, io, &marker_buffer);
    const marker = try marker_reader.interface.allocRemaining(a, .limited(128));
    if (!Case.eql(marker, marker_content)) return error.InvalidTreeSummaryFixture;
    const child_dir = try std.fmt.allocPrint(a, "tree-summary-host-{s}", .{raw[9]});
    try Io.Dir.cwd().createDir(io, child_dir, .default_dir);
    const dir = try std.fs.path.join(a, &.{ cwd, child_dir });

    var store = try pi.agent.session.Store.open(gpa, io, cwd, dir, .{ .session_id = "fictional-tree-summary-host" });
    defer store.deinit();
    if (store.exists or store.session.entries.items.len != 0) return error.UnexpectedFixtureArchive;
    const root = try store.session.appendMessage(null, "user", "shared-fixture-root", null, null);
    const selected_parent = try store.session.appendMessage(root, "assistant", "inactive-parent-fixture", null, null);
    const selected_text: []const u8 = if (consent_arm != null or typed_arm != null) consent_literal_draft else target_text;
    const selected = try store.session.appendMessage(selected_parent, "user", selected_text, null, null);
    const outgoing = try store.session.appendMessage(root, "user", "outgoing-visible-question", null, null);
    // Distinguish Default (six rows) from No Tools (five). The original
    // fixture remains six unfiltered rows, without this extra tool result.
    const prior = if (configured != null) try store.session.append(.{
        .id = "",
        .parent_id = outgoing,
        .role = "tool",
        .content = "withheld-tool-fixture",
        .tool_call_id = "fixture-tool-call",
    }) else outgoing;
    const hidden = try store.session.appendMessage(prior, "custom", "withheld-custom-fixture", null, null);
    const tip = try store.session.appendMessage(hidden, "assistant", "outgoing-visible-answer", null, null);
    if (configured) |filter| if (filter.expected == .labeled) {
        // In the hidden-root scenario there is deliberately no visible
        // ancestor. The two labels are on outgoing and alternate user rows.
        if (hidden_arm != null)
            try store.session.setLabel(outgoing, "fixture outgoing label", null)
        else
            try store.session.setLabel(root, "fixture root label", null);
        try store.session.setLabel(selected, "fixture chosen label", null);
    };
    const root_copy = try a.dupe(u8, root);
    const parent_copy = try a.dupe(u8, selected_parent);
    const selected_copy = try a.dupe(u8, selected);
    const tip_copy = try a.dupe(u8, tip);
    try store.save(io);
    const path = try a.dupe(u8, store.path orelse return error.ExpectedFixtureArchive);
    const before = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
    const count = store.session.entries.items.len;
    const original_usage = store.session.usageTotals();

    var settings: pi.coding_agent.settings.Settings = .{};
    defer settings.deinit(gpa);
    settings.branch_summary.skip_prompt = arm == .skip_prompt;
    if (configured) |filter| {
        settings.tree_filter = filter.owner;
        settings.project_tree_filter = filter.project;
    }
    var presentation = pi.coding_agent.settings.LocalPresentation.fromStartup(settings);
    var cfg: pi.agent.AgentConfig = .{ .compaction = .{ .context_window = 32_768 } };
    var model: ?[]const u8 = null;
    var provider_name: ?[]const u8 = null;
    var model_owned = false;
    var owned_system: ?[]u8 = null;
    var owned_context: ?[]u8 = null;
    var live: pi.coding_agent.live_state.LiveState = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = null,
        .settings = &settings,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    var factory: tree_factory.Fixture = .{ .arm = factory_arm orelse .factory_plain };
    var consent_probe: ConsentArchiveProbe = .{
        .allocator = a,
        .io = io,
        .store = &store,
        .path = path,
        .original = before,
        .original_memory = if (consent_arm != null or typed_arm != null or summary_keys_arm != null) try store.session.toJsonl(a) else "",
        .tip = tip_copy,
        .count = count,
    };
    var confirmation: tree_consent.Fixture = .{
        .arm = consent_arm orelse if (typed_arm == .typed_cancel_retry) .consent_cancel_retry else .consent_success,
        .live = &live,
        .retry = .{ .context = &consent_probe, .check = ConsentArchiveProbe.check },
    };
    defer if (consent_arm != null or typed_arm != null) confirmation.deinit(gpa);
    if (consent_arm != null or typed_arm != null) try confirmation.initialize();
    if (typed_arm == .typed_refusal) confirmation.raw.force_refusal = true;
    var generation: u64 = 7;
    var binding_map: pi.tui.keys.Bindings = if (summary_keys_arm != null)
        try pi.tui.keys.Bindings.parse(a, drive.summary_keys_bindings)
    else if (factory_arm == .factory_mapped_cancel_retry)
        try pi.tui.keys.Bindings.parse(a, "{\"app.interrupt\":\"f7\"}")
    else
        .{};
    var fixture: OfflineFixture = .{ .arm = arm, .restore_arm = restore_arm };
    var decoded_fixture: OfflineDecodedFixture = .{ .arm = decoder_arm orelse .decoder_chat_refusal };
    var adapter: pi.fixture_summary_adapter = .{ .allocator = gpa, .client = decoded_fixture.client() };
    const ctx: SlashContext = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &store.session,
        .store = &store,
        .session_dir = dir,
        .agent_dir = null,
        .model = &model,
        .provider = &provider_name,
        .settings_text = "",
        .trust_project = false,
        .live = &live,
        .local_presentation = if (configured != null) &presentation else null,
        .local_fullscreen = true,
        .local_transcript_viewport = true,
        .bindings = if (factory_arm != null or summary_keys_arm != null) &binding_map else null,
        .owned_tree_escape_timeout_ms = if (summary_keys_arm) |keys_case| keys_case.timeout() else null,
        .branch_summary_confirmation = if (typed_arm != null) .{ .owner = &confirmation.owner, .session_generation = &generation } else null,
        .branch_summary_factory = if (consent_arm != null or typed_arm != null) confirmation.factory() else if (factory_arm != null) factory.factory() else null,
        // Keep the legacy callback installed as a negative fallback witness.
        .branch_summary_provider = if (decoder_arm != null) adapter.provider() else .{
            .context = &fixture,
            .summarize = OfflineFixture.summarize,
            .cancelled = if (restore_arm != null) OfflineFixture.cancelled else null,
        },
    };
    var bytes: [8192]u8 = undefined;
    var stdin: Io.File.Reader = .init(.stdin(), io, &bytes);
    var console_buf: [4096]u8 = undefined;
    var console = pi.tui.input.consoleReader(&console_buf);
    const underlying = if (console) |*wide| wide else &stdin.interface;
    var shim_bytes: [256]u8 = undefined;
    var shim: TypedInput = .{
        .interface = .{ .vtable = &.{ .stream = TypedInput.stream }, .buffer = &shim_bytes, .seek = 0, .end = 0 },
        .source = underlying,
        .fixture = &confirmation,
        .probe = &consent_probe,
        .generation = &generation,
        .arm = typed_arm orelse .typed_decline,
    };
    const inject = typed_arm == .typed_archive or typed_arm == .typed_generation or typed_arm == .typed_revoke or typed_arm == .typed_model;
    const reader = if (inject) &shim.interface else underlying;
    var editor_restarts: usize = 0;
    const outcome = selected_result: {
        try pi.tui.render.writeAll(io, pi.tui.input.enable_paste);
        defer pi.tui.render.writeAll(io, pi.tui.input.disable_paste) catch {};
        try pi.tui.render.writeAll(io, "\x1b[?1049h\x1b[H");
        defer pi.tui.render.writeAll(io, "\x1b[?1049l") catch {};
        var selection = pi.coding_agent.pickers.dispatch(ctx, reader, "/tree") catch |err|
            break :selected_result @as(anyerror!pi.coding_agent.pickers.Result, err);
        if (factory_arm) |factory_case| {
            if (factory_case == .factory_refusal_retry or factory_case == .factory_refusal_paste or factory_case == .factory_open_failure) {
                // Verify the failed selection before reading any new input,
                // including the actual typed-ahead /tree resubmission.
                const t = std.testing;
                try t.expect(selection == .handled);
                try t.expect(!factory.active and factory.opens == 1);
                try t.expectEqual(@as(usize, if (factory_case == .factory_open_failure) 0 else 1), factory.closes);
                try t.expectEqualStrings(tip_copy, store.session.lastEntryId().?);
                try t.expectEqual(count, store.session.entries.items.len);
                const unchanged = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
                try t.expectEqualStrings(before, unchanged);
                editor_restarts += 1;
                var history: pi.tui.editor.History = .{};
                defer history.clear(gpa);
                const message = try pi.tui.input.readInteractive(reader, gpa, io, true, &history, &.{}, binding_map);
                defer gpa.free(message.text);
                try t.expect(message.intent == .submit and !message.unconfirmed_plain_submission);
                if (factory_case == .factory_refusal_paste) {
                    try t.expect(message.literal);
                    try t.expectEqualStrings(tree_factory.pasted, message.text);
                    try t.expectEqual(@as(usize, 0), history.len);
                } else {
                    try t.expect(!message.literal);
                    try t.expectEqualStrings(if (factory_case == .factory_refusal_retry) "/tree" else next_key_text, message.text);
                    if (factory_case == .factory_refusal_retry)
                        selection = try pi.coding_agent.pickers.dispatch(ctx, reader, message.text);
                }
            }
        }
        if (consent_arm) |consent_case| if (consent_case.rejected()) {
            const t = std.testing;
            try t.expect(selection == .handled);
            try ConsentArchiveProbe.check(&consent_probe);
            editor_restarts += 1;
            var history: pi.tui.editor.History = .{};
            defer history.clear(gpa);
            const next = try pi.tui.input.readInteractive(reader, gpa, io, true, &history, &.{}, .{});
            defer gpa.free(next.text);
            try t.expectEqualStrings(next_key_text, next.text);
            try t.expect(!next.literal and next.intent == .submit and !next.unconfirmed_plain_submission);
            try t.expectEqual(@as(usize, 1), history.len);
            try t.expectEqualStrings(next_key_text, history.entries[0]);
        };
        if (decoder_arm != null or restore_arm != null) {
            editor_restarts += 1;
            // A rejected generation must not supply a switched/literal
            // branch draft. Hand the very same terminal reader back to the
            // ordinary editor, as the owner would on the next prompt.
            try std.testing.expect(selection == .handled);
            var history: pi.tui.editor.History = .{};
            defer history.clear(gpa);
            const next = try pi.tui.input.readInteractive(reader, gpa, io, true, &history, &.{}, .{});
            defer gpa.free(next.text);
            try std.testing.expectEqualStrings(next_key_text, next.text);
            try std.testing.expect(!next.literal and next.intent == .submit and !next.unconfirmed_plain_submission);
            try std.testing.expectEqual(@as(usize, 1), history.len);
            try std.testing.expectEqualStrings(next_key_text, history.entries[0]);
        }
        break :selected_result @as(anyerror!pi.coding_agent.pickers.Result, selection);
    };
    const t = std.testing;
    // A fatal arm has no successful picker result. The ordinary branches
    // below only inspect the result after resolving their error union.
    const result: pi.coding_agent.pickers.Result = if (restore_arm == null) try outcome else .skip;
    if (summary_keys_arm) |keys_case| {
        try t.expectEqual(@as(usize, @intFromBool(keys_case.saves())), fixture.calls);
        try t.expectEqual(@as(usize, 0), editor_restarts);
        try t.expect(std.meta.eql(original_usage, store.session.usageTotals()));
        if (keys_case.saves()) {
            try t.expect(result == .switched);
            const draft = result.switched orelse return error.ExpectedFixtureDraft;
            defer gpa.free(draft);
            try t.expectEqualStrings(target_text, draft);
            try t.expectEqual(count + 1, store.session.entries.items.len);
            const summary = store.session.entry(store.session.lastEntryId().?).?;
            try t.expectEqual(.summary, summary.kind);
            try t.expectEqualStrings(parent_copy, summary.parent_id.?);
            try t.expectEqualStrings("[Branch summary]\n" ++ callback_text, summary.content);
            try t.expect(summary.usage == null);
            const after = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
            try expectConsentRows(before, after, count, true);
        } else {
            try t.expect(result == .handled);
            try ConsentArchiveProbe.check(&consent_probe);
        }
    } else if (typed_arm) |typed| {
        try t.expectEqual(inject, shim.changed);
        try t.expectEqual(@as(usize, 0), confirmation.opens); // Proper typed owner, not legacy factory.
        try t.expectEqual(@as(usize, 0), fixture.calls);
        try t.expect(std.meta.eql(original_usage, store.session.usageTotals()));
        const success = typed == .typed_success or typed == .typed_cancel_retry;
        const calls: usize = if (typed == .typed_cancel_retry) 2 else @intFromBool(typed == .typed_success or typed == .typed_refusal);
        try t.expectEqual(calls, confirmation.raw.calls.load(.acquire));
        try t.expectEqual(calls, confirmation.raw.exits.load(.acquire));
        try t.expectEqual(calls, confirmation.raw.observed);
        for (confirmation.raw.receipts[0..calls]) |receipt| {
            const obs = receipt orelse return error.ExpectedConsentReceipt;
            try t.expect(obs.raw_joined and obs.identity_ok and obs.raw_invoked);
        }
        try t.expectEqual(typed == .typed_cancel_retry, confirmation.raw.cancelled.load(.acquire));
        if (success) {
            try t.expect(result == .switched);
            const draft = result.switched orelse return error.ExpectedFixtureDraft;
            defer gpa.free(draft);
            try t.expectEqualStrings(consent_literal_draft, draft);
            try t.expectEqual(count + 1, store.session.entries.items.len);
            const summary = store.session.entry(store.session.lastEntryId().?).?;
            try t.expectEqual(.summary, summary.kind);
            try t.expectEqualStrings(parent_copy, summary.parent_id.?);
            try t.expectEqualStrings("[Branch summary]\n" ++ tree_consent.accepted, summary.content);
            try t.expect(summary.usage == null);
            const after = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
            try expectConsentRows(before, after, count, true);
        } else {
            try t.expect(result == .handled);
            try ConsentArchiveProbe.check(&consent_probe);
        }
    } else if (consent_arm) |consent_case| {
        try confirmation.verify(gpa);
        try t.expectEqual(@as(usize, 0), fixture.calls);
        try t.expectEqual(@as(usize, 0), decoded_fixture.calls);
        try t.expectEqual(@as(usize, @intFromBool(consent_case.rejected())), editor_restarts);
        try t.expect(std.meta.eql(original_usage, store.session.usageTotals()));
        if (consent_case.succeeds()) {
            try t.expect(result == .switched);
            const draft = result.switched orelse return error.ExpectedFixtureDraft;
            defer gpa.free(draft);
            try t.expectEqualStrings(consent_literal_draft, draft);
            try t.expectEqual(count + 1, store.session.entries.items.len);
            const summary = store.session.entry(store.session.lastEntryId().?).?;
            try t.expectEqual(.summary, summary.kind);
            try t.expectEqualStrings(parent_copy, summary.parent_id.?);
            try t.expectEqualStrings("[Branch summary]\n" ++ tree_consent.accepted, summary.content);
            try t.expect(summary.usage == null);
            const archive = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
            try t.expect(std.mem.indexOf(u8, archive, tree_consent.withheld) == null);
            try expectConsentRows(before, archive, count, true);
        } else if (consent_case.plain()) {
            try t.expect(result == .switched);
            const draft = result.switched orelse return error.ExpectedFixtureDraft;
            defer gpa.free(draft);
            try t.expectEqualStrings(consent_literal_draft, draft);
            try t.expectEqualStrings(parent_copy, store.session.lastEntryId().?);
            try t.expectEqual(count, store.session.entries.items.len);
            const archive = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
            try expectConsentRows(before, archive, count, false);
        } else {
            try t.expect(result == .handled);
            try ConsentArchiveProbe.check(&consent_probe);
        }
    } else if (factory_arm) |factory_case| {
        try factory.verify();
        try t.expectEqual(@as(usize, 0), fixture.calls);
        try t.expectEqual(@as(usize, 0), decoded_fixture.calls);
        try t.expectEqual(@as(usize, if (factory_case == .factory_refusal_retry or factory_case == .factory_refusal_paste or factory_case == .factory_open_failure) 1 else 0), editor_restarts);
        if (factory_case.succeeds() or factory_case.plain()) {
            try t.expect(result == .switched);
            const draft = result.switched orelse return error.ExpectedFixtureDraft;
            defer gpa.free(draft);
            try t.expectEqualStrings(target_text, draft);
            if (factory_case.succeeds()) {
                try t.expectEqual(count + 1, store.session.entries.items.len);
                const summary = store.session.entry(store.session.lastEntryId().?).?;
                try t.expectEqual(.summary, summary.kind);
                try t.expectEqualStrings(parent_copy, summary.parent_id.?);
                try t.expectEqualStrings("[Branch summary]\n" ++ tree_factory.summary_text, summary.content);
                try t.expect(summary.usage == null);
                const archive = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
                try t.expect(std.mem.indexOf(u8, archive, tree_factory.withheld) == null);
            } else {
                try t.expectEqual(count, store.session.entries.items.len);
                try t.expectEqualStrings(parent_copy, store.session.lastEntryId().?);
            }
        } else {
            try t.expect(result == .handled);
            try t.expectEqualStrings(tip_copy, store.session.lastEntryId().?);
            try t.expectEqual(count, store.session.entries.items.len);
            const after = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
            try t.expectEqualStrings(before, after);
        }
    } else if (restore_arm) |restore| {
        // The shipped main's existing fatal picker-error switch exits on
        // this exact error instead of continuing into the editor. Assert
        // the dispatch boundary, including the concurrent cancel signal.
        try t.expectError(error.TerminalRestoreFailed, outcome);
        try t.expectEqual(@as(usize, 0), editor_restarts);
        try t.expectEqual(@as(usize, 1), fixture.calls);
        try t.expectEqual(restore == .restore_failed_with_cancel, fixture.stopped);
        try t.expectEqual(@as(usize, 0), decoded_fixture.calls);
        try t.expectEqual(@as(usize, 0), decoded_fixture.stream_calls);
        try t.expectEqualStrings(tip_copy, store.session.lastEntryId().?);
        try t.expectEqual(count, store.session.entries.items.len);
        const after = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
        try t.expectEqualStrings(before, after);
    } else if (decoder_arm != null) {
        try t.expectEqual(@as(usize, 1), editor_restarts);
        try decoded_fixture.verify(&adapter);
        try t.expectEqual(@as(usize, 0), fixture.calls);
        try t.expect(result == .handled);
        try t.expectEqualStrings(tip_copy, store.session.lastEntryId().?);
        try t.expectEqual(count, store.session.entries.items.len);
        const after = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
        try t.expectEqualStrings(before, after);
    } else if (hidden_arm) |hidden_case| {
        try t.expectEqual(@as(usize, if (hidden_case.aborts()) 1 else 0), fixture.calls);
        try t.expectEqual(count, store.session.entries.items.len);
        if (!hidden_case.confirms()) {
            // Restoring focus to an alternate visible row must not select
            // it or take a draft. The entire saved archive stays identical.
            try t.expect(result == .handled);
            try t.expectEqualStrings(tip_copy, store.session.lastEntryId().?);
            const after = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
            try t.expectEqualStrings(before, after);
        } else {
            try t.expect(result == .switched);
            if (hidden_case.ancestor()) {
                try t.expect(result.switched == null);
                try t.expectEqualStrings(root_copy, store.session.lastEntryId().?);
            } else {
                const draft = result.switched orelse return error.ExpectedFixtureDraft;
                defer gpa.free(draft);
                try t.expectEqualStrings(target_text, draft);
                try t.expectEqualStrings(parent_copy, store.session.lastEntryId().?);
            }
        }
    } else if (arm == .abort) {
        try t.expect(result == .handled);
        try t.expectEqual(@as(usize, 1), fixture.calls);
        try t.expectEqualStrings(tip_copy, store.session.lastEntryId().?);
        try t.expectEqual(count, store.session.entries.items.len);
        const after = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
        try t.expectEqualStrings(before, after);
    } else {
        try t.expect(result == .switched);
        const draft = result.switched orelse return error.ExpectedFixtureDraft;
        defer gpa.free(draft);
        try t.expectEqualStrings(target_text, draft);
        if (arm == .plain or arm == .skip_prompt) {
            try t.expectEqual(@as(usize, 0), fixture.calls);
            try t.expectEqual(count, store.session.entries.items.len);
            try t.expectEqualStrings(parent_copy, store.session.lastEntryId().?);
        } else {
            try t.expectEqual(@as(usize, 1), fixture.calls);
            try t.expectEqual(count + 1, store.session.entries.items.len);
            const summary = store.session.entry(store.session.lastEntryId().?).?;
            try t.expectEqual(.summary, summary.kind);
            try t.expectEqualStrings(parent_copy, summary.parent_id.?);
            try t.expectEqualStrings("[Branch summary]\n" ++ callback_text, summary.content);
            try t.expect(summary.usage == null);
        }
    }
    try t.expect(!store.session.dirty);
    try t.expectEqualStrings(path, store.path.?);
    try t.expectEqualStrings(selected_text, store.session.entry(selected_copy).?.content);
    try t.expectEqualStrings("outgoing-visible-answer", store.session.entry(tip_copy).?.content);
    var reopened = try pi.agent.session.Session.load(gpa, io, path);
    defer reopened.deinit();
    try t.expectEqualStrings(store.session.lastEntryId().?, reopened.lastEntryId().?);
    try t.expectEqual(store.session.entries.items.len, reopened.entries.items.len);
    if (consent_arm) |consent_case| {
        try t.expect(std.meta.eql(original_usage, reopened.usageTotals()));
        if (consent_case.succeeds()) try t.expect(reopened.entry(reopened.lastEntryId().?).?.usage == null);
    }
    for (store.session.entries.items, reopened.entries.items) |memory, saved| {
        try t.expectEqualStrings(memory.id, saved.id);
        try t.expectEqual(memory.kind, saved.kind);
        try t.expectEqualStrings(memory.content, saved.content);
        if (memory.parent_id) |parent| try t.expectEqualStrings(parent, saved.parent_id.?) else try t.expect(saved.parent_id == null);
        if (memory.label) |label| try t.expectEqualStrings(label, saved.label.?) else try t.expect(saved.label == null);
    }
    try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "tree-summary-host verified {s}\n", .{raw[9]}));
}
