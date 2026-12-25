//! Native cases ported from the same named legacy black-box scenarios.
const std = @import("std");
const builtin = @import("builtin");
const Case = @import("case.zig");
const terminal = if (builtin.os.tag == .windows) @import("windows_pty.zig") else @import("posix_pty.zig");
const tail = @import("tail.zig");
const Endpoint = @import("loopback.zig");

pub const cases = .{
    .{ "test_fullscreen_and_truecolor_are_interactive_only", truecolor },
    .{ "test_theme_depth_settings_environment_reload_and_redirected_output", themeDepth },
    .{ "test_posix_fullscreen_truecolor_reload_uses_committed_owner_depth", reloadOwnerTrueColor },
    .{ "test_posix_explicit_theme_selection_survives_cancel_and_yields_to_manual_choices", explicitThemeSelectionReload },
    .{ "test_system_and_paired_terminal_palettes_preserve_explicit_overrides_and_plain_output", terminalAppearanceThemes },
    .{ "test_terminal_progress_is_only_for_opted_in_fullscreen_turns", terminalProgress },
    .{ "test_posix_fullscreen_terminal_progress_reload_preserves_startup_veto", reloadTerminalProgress },
    .{ "test_posix_owned_clone_and_fork_reset_status_only_after_saved_navigation", cloneForkProgramStatus },
    .{ "test_posix_owned_new_session_resets_settled_program_status", newSessionProgramStatus },
    .{ "test_manual_terminal_program_status_is_structural_and_tty_only", manualProgramStatus },
    .{ "test_posix_owned_manual_compaction_reports_redacted_settled_status", manualCompactionProgramStatus },
    .{ "test_posix_owned_resume_resets_status_only_for_original_native_session", resumeNativeOriginProgramStatus },
    .{ "test_picker_reports_only_opted_in_redacted_question_and_permission_states", pickerProgramStatus },
    .{ "test_posix_owned_picker_restores_last_settled_program_status", pickerRestoresSettledProgramStatus },
    .{ "test_usage_notices_report_known_cache_drop_and_local_compaction_only_in_opted_in_terminal", terminalUsageNotices },
    .{ "test_terminal_clipboard_copies_selected_visible_text_without_switching_branch", terminalClipboardCopy },
    .{ "test_posix_tree_copy_shortcut_selects_distinct_row_without_switching_active_answer", treeCopyDistinctShortcut },
    .{ "test_terminal_environment_cursor_and_link_flags_keep_profile_and_output_boundaries", terminalEnvironmentFlags },
    .{ "test_posix_fullscreen_owner_hyperlink_reload_never_creates_startup_permission", reloadOwnedAssistantLinks },
    .{ "test_terminal_markdown_indent_is_limited_to_fenced_bodies", markdownIndent },
    .{ "test_posix_inline_collected_markdown_indent_uses_startup_profile", inlineCollectedMarkdownIndent },
    .{ "test_posix_inline_streamed_markdown_indent_uses_startup_profile", inlineStreamedMarkdownIndent },
    .{ "test_local_fullscreen_markdown_code_indent_reloads_for_later_collected_replies", reloadMarkdownCodeIndent },
    .{ "test_posix_streamed_markdown_indent_follows_mermaid_and_keeps_redirected_bytes", streamedMarkdownIndent },
    .{ "test_explicit_native_mermaid_final_changes_only_supported_collected_terminal_fences", mermaidFinal },
    .{ "test_explicit_native_mermaid_streaming_projects_only_complete_terminal_fences", mermaidStreaming },
    .{ "test_posix_native_mermaid_projects_right_to_left_with_ordinary_comments", mermaidDirectionalComments },
    .{ "test_profile_mermaid_and_explicit_png_defaults_require_confirmation", profileMermaidAndImages },
    .{ "test_interactive_png_requires_staging_then_an_explicit_single_send", explicitTerminalAttachment },
    .{ "test_clipboard_image_chord_without_consent_keeps_the_draft", deniedClipboardImageKeepsDraft },
    .{ "test_posix_streamed_markdown_indent_reload_commits_owner_value_and_keeps_last_good", reloadStreamedMarkdownIndent },
    .{ "test_local_fullscreen_collected_assistant_default_padding_survives_reload", defaultCollectedAssistantPad },
    .{ "test_terminal_output_padding_applies_to_collected_assistant_lines_only", assistantOutputPad },
    .{ "test_local_fullscreen_output_padding_reload_preserves_last_good_and_project_override", reloadCollectedOutputPad },
    .{ "test_local_fullscreen_output_padding_decorates_only_eligible_collected_reports", collectedReportPadding },
    .{ "test_posix_fullscreen_transcript_scrollbar_reload_preserves_owned_search_paint", reloadOwnedTranscriptScrollbar },
    .{ "test_terminal_hyperlinks_only_link_visible_collected_profile_targets", assistantVisibleLinks },
    .{ "test_posix_fullscreen_editor_padding_reload_changes_only_the_next_owned_composer", reloadOwnedEditorPadding },
    .{ "test_fullscreen_editor_padding_does_not_change_input", editorPadding },
    .{ "test_posix_fullscreen_hardware_cursor_reload_keeps_the_last_good_owner_value", reloadComposerHardwareCursor },
    .{ "test_native_composer_drawn_caret_remains_presentation_only", drawnCaret },
    .{ "test_fullscreen_profile_settings_with_utf8_bom", bomProfileSettings },
    .{ "test_fullscreen_editor_keyboard_history_paste_and_terminal_restore", rawEditor },
    .{ "test_posix_fullscreen_clear_on_shrink_follows_owner_reload_and_environment", reloadOwnedClearOnShrink },
    .{ "test_fullscreen_history_restores_cursor_and_moves_duplicate_to_recent", historyDraft },
    .{ "test_posix_confirmed_transcript_detail_does_not_split_the_final_grapheme", confirmedTranscriptDetailBoundary },
    .{ "test_fullscreen_browses_active_only_transcript_without_sending", browseTranscript },
    .{ "test_fullscreen_saved_resume_named_and_path_aliases_preserve_exact_selection", resumeNamedPathAliases },
    .{ "test_posix_explicit_wrapped_transcript_resize_keeps_current_original_and_anchor", wrappedTranscriptLeaseResize },
    .{ "test_posix_wrapped_transcript_reflows_while_idle_and_keeps_its_original_anchor", idleWrappedTranscript },
    .{ "test_fullscreen_bare_tree_summary_is_structural_read_only_and_restores_choice", bareLocalBranchSummaryChoice },
    .{ "test_branch_summary_requires_local_fullscreen_and_affirmative_choice", localBranchSummaryChoice },
    .{ "test_stable_keymap_reassigns_native_editor_chords_with_exact_submitted_bytes", stableEditorRebind },
    .{ "test_fullscreen_search_shortcut_opens_only_active_transcript_excerpts", transcriptSearchEntry },
    .{ "test_profile_wheel_scopes_motion_and_restores_transcript_input", scopedTranscriptWheel },
    .{ "test_posix_fullscreen_transcript_wheel_changes_only_after_owner_reload", reloadOwnedTranscriptWheel },
    .{ "test_fullscreen_uses_only_the_user_profile_keymap_unless_an_explicit_file_wins", profileKeymap },
    .{ "test_transcript_browser_motion_aliases_remain_in_active_visible_history", transcriptMotionAliases },
    .{ "test_transcript_browser_scrollbar_is_display_only_and_scope_aware", transcriptScrollbar },
    .{ "test_transcript_prompt_and_search_aliases_keep_the_active_selection", transcriptPromptSearch },
    .{ "test_fullscreen_exit_output_is_explicit_bounded_and_active_only", exitOutput },
    .{ "test_local_fullscreen_exit_reload_uses_last_good_owner_choice_and_keeps_trusted_startup", reloadFullscreenExitOutput },
    .{ "test_posix_fullscreen_changelog_reload_keeps_owner_commit_and_trusted_startup", reloadCollapseChangelog },
    .{ "test_fullscreen_ctrl_c_discards_stalled_stream_and_restores_input", cancelStream },
    .{ "test_fullscreen_rebound_interrupt_cancels_only_the_current_model_wait", interruptAlias },
    .{ "test_fullscreen_explicit_escape_interrupt_requires_a_complete_key_report", interruptEscape },
    .{ "test_keymap_theme_and_prompt_reload_commit_together", reloadAtomic },
    .{ "test_local_fullscreen_reload_applies_profile_presentation_only_to_later_turns", reloadLocalPresentation },
    .{ "test_fullscreen_tail_keeps_every_chunk_and_rejects_runaway_output", tail.replay },
    .{ "test_fullscreen_pty_already_exited_child_retains_last_bytes", posixExitedTail },
    .{ "test_redirected_stdout_with_terminal_stdin_is_one_shot_without_consuming_input", redirectedTerminal },
    .{ "test_windows_fullscreen_console_uses_unicode_without_changing_code_pages", conptyUnicode },
    .{ "test_fullscreen_suspend_without_foreground_job_keeps_draft_and_caret", suspendUnavailable },
    .{ "test_posix_fullscreen_suspend_restores_own_pty_and_resumes_exact_draft", suspendAndResume },
    .{ "test_fullscreen_external_editor_imports_only_successful_owned_drafts_for_review", externalEditorDraft },
    .{ "test_fullscreen_command_suggestions_complete_without_immediate_dispatch", suggestions },
    .{ "test_fullscreen_tab_aliases_edit_visible_suggestions_without_dispatch", completionAliases },
    .{ "test_posix_owned_fullscreen_omitted_double_escape_opens_tree_without_mutation", ownedOmittedEscapePair },
    .{ "test_native_composer_double_escape_opens_only_the_chosen_picker", configuredEscapePair },
    .{ "test_posix_owned_escape_pair_preserves_cancel_suffix_paste_and_raw_eof", ownedEscapePairBoundaries },
    .{ "test_escape_timeout_does_not_steal_later_printable_or_immediate_alt_key", escapeTimeoutEditor },
    .{ "test_posix_owned_double_escape_pairs_resolved_input_within_half_second", ownedResolvedEscapeTiming },
    .{ "test_posix_owned_double_escape_restores_whitespace_draft_only_on_cancel", ownedWhitespaceChooser },
    .{ "test_native_composer_submit_alias_does_not_submit_a_literal_draft", submitAlias },
    .{ "test_posix_owned_omitted_double_escape_uses_the_same_whitespace_cancel_path", ownedDefaultWhitespaceChooser },
    .{ "test_native_composer_clear_and_exit_aliases_are_only_for_the_local_draft", draftClearExitAliases },
    .{ "test_fullscreen_draft_selection_copies_only_underlined_text_and_replaces_its_graphemes", draftSelection },
    .{ "test_fullscreen_copy_on_select_needs_both_profile_and_terminal_opt_in", autoCopyDraft },
    .{ "test_fullscreen_follow_up_drafts_require_dispatch_or_return_as_literal_review", heldFollowUps },
    .{ "test_explicit_pi_follow_up_chords_require_literal_review_before_sending", compatibleFollowUpChords },
    .{ "test_posix_fullscreen_dequeue_cancel_keeps_latest_until_deliberate_clear", cancelledFollowUpReview },
    .{ "test_fullscreen_follow_up_and_dequeue_keep_drawable_completion_until_submit", followUpCompletionOwnership },
    .{ "test_fullscreen_completion_does_not_rewrite_existing_arguments", suggestionsBeforeArguments },
    .{ "test_fullscreen_autocomplete_visible_limit_is_only_presentation", viewportLimits },
    .{ "test_local_fullscreen_reload_applies_only_later_autocomplete_row_limits", reloadAutocompleteLimit },
    .{ "test_fullscreen_skill_completion_is_independent_of_explicit_invocation", skillCompletion },
    .{ "test_fullscreen_settings_apply_to_later_turns_only_and_do_not_persist", settings },
    .{ "test_display_defaults_confirm_only_explicit_user_profile_changes", confirmedDisplayPolicy },
    .{ "test_fullscreen_profile_display_defaults_select_and_retain_an_exact_wheel_range_value", displayExactRange },
    .{ "test_startup_choices_confirm_profile_and_thinking_precedence", confirmedStartupChoice },
    .{ "test_conversation_presets_save_individual_queue_and_local_compaction_defaults", conversationPresets },
    .{ "test_startup_profile_persists_independent_per_model_thinking_and_theme", modelThinkingAndTheme },
    .{ "test_startup_theme_pairs_save_only_selected_profile_palettes_after_confirmation", saveProfileThemePair },
    .{ "test_rebound_model_and_cycle_save_review_only_the_selected_startup_values", modelStartupSaveKeys },
    .{ "test_rebound_thinking_save_preserves_runtime_enter_and_requires_confirmation", thinkingStartupSaveKeys },
    .{ "test_fullscreen_mapped_thinking_uses_one_supported_level_order_and_confirmed_save", mappedThinkingSelection },
    .{ "test_fullscreen_cluster_movement_and_delete_preserve_exact_utf8", unicodeClusters },
    .{ "test_fullscreen_word_moves_recognize_unicode_separators", unicodeWordMoves },
    .{ "test_fullscreen_status_reports_active_ancestry_and_not_just_tree_totals", activeAncestry },
    .{ "test_fullscreen_tree_branch_actions_follow_filtered_segments_and_disable_cleanly", filteredTreeBranchBindings },
    .{ "test_fullscreen_tree_filters_select_original_turns_across_branches", branches },
    .{ "test_fullscreen_tree_filter_keys_are_scoped_to_the_view", treeFilterKeys },
    .{ "test_fullscreen_direct_tree_filters_toggle_back_to_default_without_selecting", directTreeFilterToggles },
    .{ "test_fullscreen_direct_tree_filters_replace_bindings_and_disable_cleanly", directTreeFilterBindings },
    .{ "test_fullscreen_owned_tree_all_binding_toggles_default_without_switching", ownedTreeAllFilterToggle },
    .{ "test_posix_tree_default_and_user_toggles_preserve_query_and_focus", treeDefaultAndUserToggles },
    .{ "test_posix_owned_tree_query_restores_focus_without_selecting_or_copying", ownedTreeQueryRestoresFocus },
    .{ "test_fullscreen_tree_label_times_are_optional_and_not_searched", treeLabelTimes },
    .{ "test_fullscreen_tree_branch_chords_follow_only_the_bound_actions", treeBranchChords },
    .{ "test_posix_owned_tree_branch_keys_fold_and_unfold_live_filtered_rows", treeScopedProjectionFolds },
    .{ "test_fullscreen_picker_motion_rebinds_in_tree_without_selecting", pickerMotionBindings },
    .{ "test_fullscreen_tree_label_edit_is_literal_and_keeps_the_branch", editableTreeLabels },
    .{ "test_fullscreen_tree_label_edit_rebinds_and_disables_on_filtered_rows", scopedTreeLabelEdit },
    .{ "test_fullscreen_owned_tree_user_parent_returns_literal_draft_without_forking", ownedTreeUserParentDraft },
    .{ "test_posix_owned_tree_current_assistant_selection_is_read_only", sameOwnedAssistantTreeTip },
    .{ "test_fullscreen_picker_commit_keys_require_a_visible_choice", pickerCommitKeys },
    .{ "test_fullscreen_tree_viewport_changes_page_distance_on_next_key", pickerResizes },
    .{ "test_fullscreen_literal_draft_reflows_at_real_viewport_changes", draftResizes },
    .{ "test_posix_fullscreen_idle_composer_repaints_after_width_and_height_resize_without_input", idleComposerResizes },
    .{ "test_windows_owned_conpty_composer_observations_and_split_input", idleComposerWindowsPilot },
    .{ "test_windows_fullscreen_idle_composer_repaints_after_width_and_height_resize_without_input", idleComposerWindows },
    .{ "test_fullscreen_tree_search_matches_unicode_terms_in_any_order", treeUnicodeSearch },
    .{ "test_fullscreen_tree_starts_with_the_configured_label_filter", configuredTree },
    .{ "test_owned_fullscreen_tree_omission_uses_default_and_preserves_explicit_all", omittedOwnedTreeFilter },
    .{ "test_posix_tree_filter_reload_uses_committed_owner_mode_without_selecting", reloadOwnedTreeFilter },
    .{ "test_fullscreen_tree_folds_active_branch_before_selecting_a_sibling", folding },
    .{ "test_fullscreen_multiline_navigation_sends_one_literal_turn", multiline },
    .{ "test_fullscreen_encoded_editor_keys_keep_literal_and_grapheme_semantics", encodedEditing },
    .{ "test_fullscreen_keymap_edits_unicode_drafts_history_and_literal_input", mappedGestures },
    .{ "test_fullscreen_soft_wrapped_rows_are_navigable_without_changing_the_draft", visualLineMovement },
    .{ "test_fullscreen_page_up_preserves_soft_wrapped_draft_prefix", pageBacktracking },
    .{ "test_fullscreen_multiline_page_keys_preserve_a_literal_prompt", pageNavigation },
    .{ "test_fullscreen_character_jump_preserves_multiline_prompt", characterJump },
    .{ "test_fullscreen_word_deletion_preserves_literal_input_and_yank", wordDeletion },
    .{ "test_fullscreen_consecutive_kills_yank_in_document_order", consecutiveKills },
    .{ "test_fullscreen_ascii_word_punctuation_matches_the_native_oracle", asciiWordNavigation },
    .{ "test_fullscreen_unicode_word_boundaries_keep_draft_bytes", unicodePunctuation },
    .{ "test_fullscreen_undo_observes_unicode_whitespace_and_noop_deletes", unicodeUndo },
    .{ "test_fullscreen_resume_at_startup_filters_without_submitting_typed_or_pasted_text", resumePaste },
    .{ "test_posix_saved_named_threaded_resume_keeps_original_depth_and_identity", resumeNamedThreadedProjection },
    .{ "test_fullscreen_resume_toggles_named_path_and_literal_match_order", resumeOrder },
    .{ "test_fullscreen_resume_uses_context_scoped_picker_keybindings", resumeBindings },
    .{ "test_fullscreen_saved_resume_renames_only_the_confirmed_original", resumeRename },
    .{ "test_fullscreen_resume_launch_title_validates_only_after_confirmation", resumeLaunchTitle },
    .{ "test_fullscreen_resume_threads_only_visible_same_project_headers", resumeThreads },
    .{ "test_fullscreen_resume_unicode_titles_preserve_filtered_order_and_path_scope", resumeUnicodeTitles },
    .{ "test_posix_fullscreen_saved_path_toggle_draws_title_and_owned_path_together", resumePathDrawsSelectedPath },
    .{ "test_fullscreen_scoped_model_shortcuts_respect_matching_rows_and_cancel", modelScopeBindings },
    .{ "test_fullscreen_saved_named_filter_excludes_ecmascript_blank_archive_titles", resumeNamedUnicodeBlank },
    .{ "test_fullscreen_pickers_model_tree_fork_draft_and_saved_session", allPickers },
    .{ "test_fullscreen_prompt_recall_survives_failed_session_navigation", recallSurvivesFailedNavigation },
};

fn run(ctx: *Case, keys: []const u8, resume_mode: bool) ![]const u8 {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const result = try terminal.run(ctx, .{ .keys = keys, .resume_mode = resume_mode });
    if (result.term != .exited or result.term.exited != 0) {
        var log: [4096]u8 = undefined;
        std.debug.print("terminal exited with {any}: {s}\n", .{
            result.term, Case.escapeExcerpt(result.output[result.output.len -| 1024..], &log),
        });
        return error.TerminalUnexpectedExit;
    }
    return result.output;
}

fn characterJump(ctx: *Case) !void {
    try ctx.answers(&.{ "multiline jump receipt", "direct jump receipt" });
    const paste = "\x1b[200~alpha=\n👩x\nlast=x\x1b[201~";
    const keys = "/hotkeys\r" ++ paste ++ "\x1b[1;5H\x1dx!\x1b[1;5F\x1b\x1dx?\r" ++ "aXbXc\x01\x1dX!\r/quit\r";
    const output = try run(ctx, keys, false);
    try ctx.expectUsers("windows.jsonl", &.{ "alpha=\n👩!x\nlast=?x", "a!XbXc" });
    try Case.contains(output, "Ctrl+] then a character jumps forward");
    try Case.contains(output, "multiline jump receipt");
    try Case.contains(output, "direct jump receipt");
}

fn pageNavigation(ctx: *Case) !void {
    try ctx.answers(&.{"multiline page receipt"});
    const paste = "\x1b[200~a🙂bc\none\ntwo\nthree\nfour\nlast\x1b[201~";
    const keys = paste ++ "\x1b[1;5H\x1b[C\x1b[C\x1b[6~!\r/quit\r";
    const output = try run(ctx, keys, false);
    try ctx.expectUsers("windows.jsonl", &.{"a🙂bc\none\ntwo\nthree\nfour\nla!st"});
    try Case.contains(output, "multiline page receipt");
}

fn unicodeWordMoves(ctx: *Case) !void {
    try ctx.answers(&.{"unicode word receipt"});
    const keys = "alpha\u{a0}bravo\u{3000}charlie\x1b[1;5DX\r/quit\r";
    const output = try run(ctx, keys, false);
    try ctx.expectUsers("windows.jsonl", &.{"alpha\u{a0}bravo\u{3000}Xcharlie"});
    try Case.contains(output, "unicode word receipt");
}

fn wordDeletion(ctx: *Case) !void {
    try ctx.answers(&.{ "forward word receipt", "backward word receipt", "separator receipt" });
    const forward = "\x1b[200~keep\nalpha\u{a0}βeta\nlast\x1b[201~\x1b[1;5H\x1b[B\x1bd\r";
    const backward = "\x1b[200~left\none\u{2009}two\x1b[201~\x1b[127;3u!\x19\r";
    const separator = "\x1b[200~keep\nrest\x1b[201~\x1b[1;5H\x05\x1b[3;3~\r";
    const output = try run(ctx, "/hotkeys\r" ++ forward ++ backward ++ separator ++ "/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{ "keep\n\u{a0}βeta\nlast", "left\none\u{2009}!two", "keeprest" });
    try Case.contains(output, "Alt+D or Alt+Delete");
    try Case.contains(output, "forward word receipt");
    try Case.contains(output, "backward word receipt");
    try Case.contains(output, "separator receipt");
}

fn consecutiveKills(ctx: *Case) !void {
    try ctx.answers(&.{ "backward group receipt", "mixed group receipt", "split groups receipt" });
    const backward = "red blue\x17\x17\x19!\r";
    const mixed = "\x1b[200~start-end\nkeep\x1b[201~\x1b[1;5H" ++ "\x1b[C" ** 5 ++ "\x0b\x15\x19#\r";
    const split = "red blue\x17\x05\x17\x19\x1by!\r";
    const output = try run(ctx, backward ++ mixed ++ split ++ "/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{ "red blue!", "start-end#\nkeep", "blue!" });
    try Case.contains(output, "backward group receipt");
    try Case.contains(output, "mixed group receipt");
    try Case.contains(output, "split groups receipt");
}

fn asciiWordNavigation(ctx: *Case) !void {
    try ctx.answers(&.{ "dash boundary", "numeric punctuation", "underscore run", "punctuation run" });
    const keys = "hello-world\x01\x1bf!\r" ++ "v2.5_release\x01\x1bf#\r" ++
        "__--x\x01\x1bf=\r" ++ "hi!_?\x1bb~\r/quit\r";
    const output = try run(ctx, keys, false);
    try ctx.expectUsers("windows.jsonl", &.{ "hello!-world", "v2#.5_release", "__=--x", "hi~!_?" });
    try Case.contains(output, "punctuation run");
}

fn unicodePunctuation(ctx: *Case) !void {
    try ctx.answers(&.{ "accented receipt", "greek receipt", "literal fallback receipt" });
    const accent = "café-au-lait\x01\x1bf!\r";
    const greek = "αβ:γδ\x1bb#\r";
    const fallback = "é東京—駅\x01\x1bf=\r";
    const output = try run(ctx, accent ++ greek ++ fallback ++ "/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{ "café!-au-lait", "αβ:#γδ", "é東京—駅=" });
    try Case.contains(output, "accented receipt");
    try Case.contains(output, "greek receipt");
    try Case.contains(output, "literal fallback receipt");
}

fn visualLineMovement(ctx: *Case) !void {
    try ctx.write("agent/settings.json", "{\"editorPaddingX\":0}");
    try ctx.answers(&.{ "visual row receipt", "visual page receipt" });
    // The private drivers allocate 100x30 ConPTY and 80x24 POSIX ptys.
    // The viewport reserves five terminal cells before wrapping.
    const width = if (builtin.os.tag == .windows) 95 else 75;
    const page = if (builtin.os.tag == .windows) 9 else 7;
    const down_keys = "\x1b[200~" ++ "a" ** 180 ++ "\ndone\x1b[201~\x1b[1;5H\x1b[B!\r";
    const page_keys = "\x1b[200~" ++ "b" ** 900 ++ "\nend\x1b[201~\x1b[1;5H\x1b[6;5~@\r";
    const output = try run(ctx, down_keys ++ page_keys ++ "/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{
        "a" ** width ++ "!" ++ "a" ** (180 - width) ++ "\ndone",
        "b" ** (width * page) ++ "@" ++ "b" ** (900 - width * page) ++ "\nend",
    });
    try Case.contains(output, "visual row receipt");
    try Case.contains(output, "visual page receipt");
}

fn unicodeUndo(ctx: *Case) !void {
    try ctx.answers(&.{ "Unicode undo receipt", "end-of-draft receipt", "start-of-draft receipt" });
    const keys = "alpha\u{a0}\u{3000}bravo\x1b[45;5u!\r" ++
        "alpha bravo\x1b[3~\x1f@\r" ++
        "alpha bravo\x1b[H\x7f\x1f#\r/quit\r";
    const output = try run(ctx, keys, false);
    try ctx.expectUsers("windows.jsonl", &.{ "alpha\u{a0}!", "alpha@", "alpha#" });
    try Case.contains(output, "Unicode undo receipt");
    try Case.contains(output, "end-of-draft receipt");
    try Case.contains(output, "start-of-draft receipt");
}

fn pageBacktracking(ctx: *Case) !void {
    try ctx.write("agent/settings.json", "{\"editorPaddingX\":0}");
    try ctx.answers(&.{ "page backtracking receipt", "page clamp receipt" });
    const width = if (builtin.os.tag == .windows) 95 else 75;
    const page = if (builtin.os.tag == .windows) 9 else 7;
    const body = "c" ** 1800 ++ "\ntail";
    const from_top = "\x1b[200~" ++ body ++ "\x1b[201~\x1b[1;5H";
    const down = "\x1b[6;5~";
    const up = "\x1b[5;5~";
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    // Each large paste belongs to a distinct raw-editor turn.
    const result = try terminal.run(ctx, .{ .stages = &.{
        .{ .keys = from_top ++ down ++ down ++ up ++ "?\r" },
        .{ .wait_for = .prompt, .keys = from_top ++ down ++ up ++ up ++ "#\r" },
        .{ .wait_for = .prompt, .keys = "/quit\r" },
    } });
    if (result.term != .exited or result.term.exited != 0) {
        var log: [4096]u8 = undefined;
        std.debug.print("terminal exited with {any}: {s}\n", .{
            result.term, Case.escapeExcerpt(result.output[result.output.len -| 1024..], &log),
        });
        return error.TerminalUnexpectedExit;
    }
    const output = result.output;
    try ctx.expectUsers("windows.jsonl", &.{
        "c" ** (width * page) ++ "?" ++ "c" ** (1800 - width * page) ++ "\ntail",
        "#" ++ body,
    });
    try Case.contains(output, "page backtracking receipt");
    try Case.contains(output, "page clamp receipt");
}

fn redirectedTerminal(ctx: *Case) !void {
    try terminal.testRedirectedOutput(ctx);
}

fn posixExitedTail(ctx: *Case) !void {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    try terminal.testAlreadyExited(ctx);
}

fn externalEditorDraft(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/keybindings.json", "{\"app.editor.external\":\"f9\"}");
    const profile = try std.json.Stringify.valueAlloc(ctx.a, .{ .externalEditor = ctx.runner }, .{});
    try ctx.write("agent/settings.json", profile);
    try ctx.write("agent/keep.txt", "unchanged");
    for ([_]bool{ true, false }) |ok| {
        // Keep the injected name in the private accepted arm only.
        if (ok) try ctx.env.put("OSC7577_TOKEN", "fixture-presence-only");
        defer if (ok) {
            _ = ctx.env.swapRemove("OSC7577_TOKEN");
        };
        const archive = if (ok) "editor-accept.jsonl" else "editor-reject.jsonl";
        const original = if (ok) "edit this owned draft" else "retain original draft";
        const outcome = if (ok)
            "Returned from external editor. Review this literal draft before sending."
        else
            "No valid edit returned; draft kept.";
        try ctx.answers(&.{"owned editor response"});
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .stages = &.{
                .{ .keys = original },
                .{ .wait_for = .{ .saw = original }, .keys = "\x1b[20~" },
                .{ .wait_for = .{ .saw = outcome }, .keys = "\r" },
                .{ .wait_for = .{ .saw = "owned editor response" }, .keys = "/quit\r" },
            },
        }));
        try Case.contains(output, outcome);
        try Case.absent(output, "test rejected editor write");
        try ctx.expectUsers(archive, &.{if (ok) "/help\nreturned π" else original});
    }
    try std.testing.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
    try std.testing.expectEqualStrings("unchanged", try ctx.read("agent/keep.txt"));
    var directory = try ctx.dir.openDir(ctx.io, "agent", .{ .iterate = true });
    defer directory.close(ctx.io);
    var entries = directory.iterate();
    while (try entries.next(ctx.io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, "pi-editor-"));
    }
}

fn suspendAndResume(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.answers(&.{"continued draft response"});
    const archive = "owned-suspend-resume.jsonl";
    const output = try checkTerm(try terminal.runJobControl(ctx, .{
        .session = archive,
        .timeout_ms = 16000,
        .stages = &.{
            // The first stage waits for raw mode and the full prompt. Keep
            // these ordered keys together instead of depending on a paint
            // that happens to emit the whole draft as contiguous bytes.
            .{ .keys = "prefix\x1b[D\x1a" },
            .{ .wait_for = .{ .saw = "Composer resumed." }, .keys = "Z\r" },
            .{ .wait_for = .{ .saw = "continued draft response" }, .keys = "/quit\r" },
        },
    }));
    try ctx.expectUsers(archive, &.{"prefiZx"});
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "\x1b[?1049l"));
}

fn suspendUnavailable(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/keybindings.json", "{\"app.suspend\":\"f8\"}");
    try ctx.answers(&.{"kept draft response"});
    const unavailable = if (comptime builtin.os.tag == .windows)
        "Suspend is unavailable on Windows; draft kept."
    else
        "Suspend needs a separate foreground job; draft kept.";
    const archive = "suspend-unavailable.jsonl";
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .stages = &.{
            .{ .keys = "prefix\x1b[D\x1b[19~" },
            .{ .wait_for = .{ .saw = unavailable }, .keys = "Z\r" },
            .{ .wait_for = .{ .saw = "kept draft response" }, .keys = "/quit\r" },
        },
    }));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, unavailable));
    try ctx.expectUsers(archive, &.{"prefiZx"});
}

fn conptyUnicode(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    try ctx.answers(&.{ "reply-λ", "reply-two" });
    const output = try run(ctx, "aé🙂界c\x1b[Db\r\x1b[A!\r/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{ "aé🙂界bc", "aé🙂界bc!" });
    try Case.contains(output, "reply-λ");
    try Case.contains(output, "\x1b[?1049l");
}

fn suggestionsBeforeArguments(ctx: *Case) !void {
    try ctx.write("agent/prompts/flavor-a.md", "First $1");
    try ctx.write("agent/prompts/flavor-b.md", "Second $1");
    try ctx.answers(&.{"completion fixture reply"});
    const original = "/flav  juice";
    const keys = original ++ "\x1b[D" ** (original.len - "/flav".len) ++ "\t\x1b[B\r\r/quit\r";
    _ = try run(ctx, keys, false);
    try ctx.expectUsers("windows.jsonl", &.{"Second juice"});
}

fn suggestions(ctx: *Case) !void {
    try ctx.write("agent/prompts/flavor-a.md", "First $1");
    try ctx.write("agent/prompts/flavor-b.md", "Second $1");
    _ = try run(ctx, "/flav\t\x1b[B\rjuice\r" ++ "/lo\t\x1b[B\r\x03" ++ "/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{"Second juice"});
}

fn completionAliases(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("keys-completion.json", "{\"tui.input.tab\":[\"f2\",\"f3\"]}");
    try ctx.write("agent/prompts/flavor-a.md", "First $1");
    try ctx.write("agent/prompts/flavor-b.md", "Second $1");
    try ctx.answers(&.{ "alias completion receipt", "ordinary tab receipt", "literal draft receipt" });
    const output = try checkTerm(try terminal.run(ctx, .{
        .flags = &.{ "--keybindings", "keys-completion.json" },
        .stages = &.{
            .{ .keys = "/flav\x1b[12~\x1b[B\x1b[13~juice\r" },
            .{ .wait_for = .prompt, .keys = "/flav\t\rtea\r" },
            .{ .wait_for = .prompt, .keys = "\x1b[200~/flav\x1b[201~\x1b[12~\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    }));
    try ctx.expectUsers("windows.jsonl", &.{ "Second juice", "First tea", "/flav" });
    try Case.contains(output, "alias completion receipt");
    try Case.contains(output, "ordinary tab receipt");
    try Case.contains(output, "literal draft receipt");
}

fn bomProfileSettings(ctx: *Case) !void {
    const bom = "\xef\xbb\xbf";
    const profile = bom ++ "{\"enableSkillCommands\":false}";
    const project = bom ++ "{\"enableSkillCommands\":true}";
    const content = "A harmless local BOM profile fixture.";
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", profile);
    try ctx.write(".pi/settings.json", project);
    try ctx.write("agent/skills/bom-profile-fixture/SKILL.md", "---\ndescription: Offline BOM profile coverage\n---\n" ++ content);
    try ctx.answers(&.{"offline UTF-8 BOM profile reply"});
    const keys = "/skill:bom-pro\t\r/quit\r";
    const untrusted = try checkTerm(try terminal.run(ctx, .{ .keys = keys, .session = "bom-untrusted.jsonl" }));
    try Case.contains(untrusted, "UnknownSkill");
    try Case.absent(untrusted, "offline UTF-8 BOM profile reply");
    const trusted = try checkTerm(try terminal.run(ctx, .{ .keys = keys, .session = "bom-trusted.jsonl", .flags = &.{"--approve"} }));
    try Case.absent(trusted, "UnknownSkill");
    try Case.contains(trusted, "offline UTF-8 BOM profile reply");
    try Case.contains(try ctx.read("bom-trusted.jsonl"), content);
    try std.testing.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
    try std.testing.expectEqualStrings(project, try ctx.read(".pi/settings.json"));
}

fn reloadOwnedEditorPadding(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const profile = "agent/settings.json";
    const project = ".pi/settings.json";
    const startup = "{\"editorPaddingX\":1}";
    const capped = "{\"editorPaddingX\":99}";
    const malformed = "{\"editorPaddingX\":false}";
    const fractional = "{\"editorPaddingX\":2.9}";
    const omitted = "{}";
    const cap_request = "write fictional editor pad cap";
    const bad_request = "write fictional malformed editor pad";
    const fraction_request = "write fictional fractional editor pad";
    const omit_request = "write fictional absent editor pad";
    const cap_done = "qpad cap write completed";
    const bad_done = "qpad malformed write completed";
    const fraction_done = "qpad fraction write completed";
    const omit_done = "qpad omission write completed";
    const initial_probe = "qpad-initial-Q";
    const pending_probe = "qpad-pending-Q";
    const capped_probe = "qpad-capped-Q";
    const retained_probe = "qpad-retained-Q";
    const fraction_probe = "qpad-fraction-Q";
    const reset_probe = "qpad-reset-Q";

    const Fixture = struct {
        // Include the actual erase-row boundary; a smaller indentation cannot
        // be matched as the suffix of a larger one. Probe text is never sent.
        fn row(comptime cells: usize, comptime probe: []const u8) []const u8 {
            return "\r\x1b[2K" ++ (" " ** cells) ++ "> " ++ probe;
        }

        fn writeProfile(c: *Case, request: []const u8, value: []const u8, id: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .tool_calls = .{.{ .id = id, .name = "write", .arguments = .{ .path = "agent/settings.json", .content = value } }},
                .expect = .{ .streaming = false, .last_contains = request },
            }, .{}));
        }

        fn wroteProfile(c: *Case, response: []const u8, value: []const u8, id: []const u8) !Case.Json {
            const receipt = try std.fmt.allocPrint(c.a, "Wrote {d} bytes to agent/settings.json", .{value.len});
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .content = response,
                .expect = .{ .streaming = false, .last_contains = receipt, .last_tool_call_id = id, .last_is_error = false },
            }, .{}));
        }
    };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    // Keep the existing plain hardware prompt suffix in every readiness
    // stage. The probe is about indentation, not cursor configuration.
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    try ctx.write(profile, startup);
    try ctx.write(project, "{}");
    try ctx.answersValue([_]Case.Json{
        try Fixture.writeProfile(ctx, cap_request, capped, "qpad-cap"),
        try Fixture.wroteProfile(ctx, cap_done, capped, "qpad-cap"),
        try Fixture.writeProfile(ctx, bad_request, malformed, "qpad-malformed"),
        try Fixture.wroteProfile(ctx, bad_done, malformed, "qpad-malformed"),
        try Fixture.writeProfile(ctx, fraction_request, fractional, "qpad-fraction"),
        try Fixture.wroteProfile(ctx, fraction_done, fractional, "qpad-fraction"),
        try Fixture.writeProfile(ctx, omit_request, omitted, "qpad-omission"),
        try Fixture.wroteProfile(ctx, omit_done, omitted, "qpad-omission"),
    });
    const output = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .flags = &.{ "--approve", "--tools", "write" },
        .timeout_ms = 19000,
        .report_timeout_state = true,
        .stages = &.{
            .{ .keys = initial_probe },
            .{ .wait_for = .{ .saw = Fixture.row(1, initial_probe) }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = cap_request ++ "\r" },
            .{ .wait_for = .prompt, .keys = pending_probe },
            .{ .wait_for = .{ .saw = Fixture.row(1, pending_probe) }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = capped_probe },
            .{ .wait_for = .{ .saw = Fixture.row(3, capped_probe) }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = bad_request ++ "\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = retained_probe },
            .{ .wait_for = .{ .saw = Fixture.row(3, retained_probe) }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = fraction_request ++ "\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = fraction_probe },
            .{ .wait_for = .{ .saw = Fixture.row(2, fraction_probe) }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = omit_request ++ "\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = reset_probe },
            .{ .wait_for = .{ .saw = Fixture.row(0, reset_probe) }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    }));

    var cursor: usize = 0;
    for ([_][]const u8{
        Fixture.row(1, initial_probe), cap_done,                    Fixture.row(1, pending_probe),  "Reloaded:",
        Fixture.row(3, capped_probe),  bad_done,                    "Reloaded:",                    Fixture.row(3, retained_probe),
        fraction_done,                 "Reloaded:",                 Fixture.row(2, fraction_probe), omit_done,
        "Reloaded:",                   Fixture.row(0, reset_probe),
    }) |expected| {
        const fresh = output[cursor..];
        try Case.contains(fresh, expected);
        cursor += std.mem.indexOf(u8, fresh, expected).? + expected.len;
    }
    inline for (.{ .{ 1, initial_probe }, .{ 1, pending_probe }, .{ 3, capped_probe }, .{ 3, retained_probe }, .{ 2, fraction_probe }, .{ 0, reset_probe } }) |phase| {
        inline for (0..4) |other| {
            if (other != phase[0]) try Case.absent(output, Fixture.row(other, phase[1]));
        }
    }
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, output, "Reloaded:"));
    try Case.absent(output, "Turn failed:");
    try Case.absent(output, "Model request cancelled.");
    try std.testing.expectEqualStrings(omitted, try ctx.read(profile));
    try std.testing.expectEqualStrings("{}", try ctx.read(project));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn editorPadding(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"editorPaddingX\":3}");
    try ctx.answers(&.{"offline padded editor fixture"});
    const output = try run(ctx, "a界b\x1b[D!\r/quit\r", false);
    try Case.contains(output, "   > ");
    try ctx.expectUsers("windows.jsonl", &.{"a界!b"});
    const plain = try ctx.pi(&.{ "--no-session", "--no-tools", "-p", "plain fixture prompt" }, .{});
    try Case.expectLine(plain.stdout, "offline padded editor fixture");
    try Case.absent(plain.stdout, "   > ");
}

fn settings(ctx: *Case) !void {
    try ctx.answers(&.{"streamed-reply"});
    const output = try run(ctx, "/settings\rstr\rOn\r" ++ "/settings\rtool\rexp\r" ++ "/thinking\rmedium\r" ++
        "/theme\rlight\r" ++ "/scoped-models\r \x03" ++ "/settings\r\r" ++ "actual prompt\r/quit\r", false);
    for ([_][]const u8{ "Theme: light", "thinking=medium", "stream=true tool_output=true", "streamed-reply" }) |expected|
        try Case.contains(output, expected);
    try std.testing.expect(!(try ctx.exists("agent/settings.json")));
    try ctx.expectUsers("windows.jsonl", &.{"actual prompt"});
}

fn reloadOwnedClearOnShrink(ctx: *Case) !void {
    // This witnesses the relative raw erase frame, not a ConPTY cell view.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const Change = struct { value: []const u8, request: []const u8, id: []const u8, done: []const u8 };
    const Reload = enum { none, ok, refused };
    const Probe = struct {
        tag: []const u8,
        clear_tail: bool,
        change: ?Change = null,
        reload: Reload = .none,
    };
    const Fixture = struct {
        const Stage = @import("terminal_drive.zig").Stage;
        const profile = "agent/settings.json";
        const on = "{\"editorPaddingX\":0,\"terminal\":{\"clearOnShrink\":true}}";
        const off = "{\"editorPaddingX\":0,\"terminal\":{\"clearOnShrink\":false}}";
        const bad = "{\"editorPaddingX\":0,\"terminal\":{\"clearOnShrink\":\"true\"}}";
        const absent = "{\"editorPaddingX\":0}";
        const clear_row = "\r\x1b[2K";
        const start_paste = "\x1b[200~";
        const end_paste = "\x1b[201~";
        const refused = "InvalidTerminalClearOnShrink";

        fn writeProfile(c: *Case, answers: *std.ArrayList(Case.Json), change: Change) !void {
            try answers.append(c.a, try c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .tool_calls = .{.{ .id = change.id, .name = "write", .arguments = .{ .path = profile, .content = change.value } }},
                .expect = .{ .streaming = false, .last_contains = change.request },
            }, .{})));
            const receipt = try std.fmt.allocPrint(c.a, "Wrote {d} bytes to agent/settings.json", .{change.value.len});
            try answers.append(c.a, try c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .content = change.done,
                .expect = .{ .streaming = false, .last_contains = receipt, .last_tool_call_id = change.id, .last_is_error = false },
            }, .{})));
        }

        fn advance(output: *[]const u8, marker: []const u8) !void {
            try Case.contains(output.*, marker);
            output.* = output.*[std.mem.indexOf(u8, output.*, marker).? + marker.len ..];
        }

        fn expectShrink(bytes: []const u8, clear_tail: bool) !void {
            // Raw relative drawing climbs two rows from the active third row.
            // Only the PTY's known ONLCR transformation is tolerated here.
            const eol = "\r\n";
            const onlcr = "\r\r\n";
            const erase = "\r\x1b[J";
            const back_two = "\x1b[2A";
            const back_one = "\x1b[1A";
            const normal = if (clear_tail)
                back_two ++ eol ++ erase ++ back_one
            else
                back_two ++ eol ++ clear_row ++ eol ++ clear_row ++ back_two;
            const translated = if (clear_tail)
                back_two ++ onlcr ++ erase ++ back_one
            else
                back_two ++ onlcr ++ clear_row ++ onlcr ++ clear_row ++ back_two;
            if (!std.mem.eql(u8, bytes, translated)) try std.testing.expectEqualStrings(normal, bytes);
        }

        fn drive(c: *Case, initial: []const u8, probes: []const Probe) !void {
            const t = std.testing;
            try c.write(profile, initial);
            var stages: std.ArrayList(Stage) = .empty;
            var answers: std.ArrayList(Case.Json) = .empty;
            var profile_after = initial;
            var ok_count: usize = 0;
            var refused_count: usize = 0;
            for (probes) |probe| {
                if (probe.change) |change| {
                    try writeProfile(c, &answers, change);
                    const submit = try std.fmt.allocPrint(c.a, "{s}\r", .{change.request});
                    try stages.append(c.a, .{ .wait_for = .prompt, .keys = submit });
                    profile_after = change.value;
                }
                if (probe.reload != .none) {
                    try stages.append(c.a, .{ .wait_for = .prompt, .keys = "/reload\r" });
                    if (probe.reload == .ok) ok_count += 1 else refused_count += 1;
                }
                const prefix = try std.fmt.allocPrint(c.a, "shrink-{s}", .{probe.tag});
                const held = try std.fmt.allocPrint(c.a, start_paste ++ "\nshrink-middle\ntail-{s}" ++ end_paste, .{probe.tag});
                const plain = try std.fmt.allocPrint(c.a, clear_row ++ "> {s}", .{prefix});
                const tall = try std.fmt.allocPrint(c.a, clear_row ++ "| tail-{s}", .{probe.tag});
                const short = try std.fmt.allocPrint(c.a, clear_row ++ "| {s}", .{prefix});
                try stages.appendSlice(c.a, &.{
                    .{ .wait_for = .prompt, .keys = prefix },
                    .{ .wait_for = .{ .saw = plain }, .keys = held },
                    .{ .wait_for = .{ .saw = tall }, .keys = "\x1f" },
                    .{ .wait_for = .{ .saw = short }, .keys = "\x03" },
                });
            }
            try stages.append(c.a, .{ .wait_for = .prompt, .keys = "/quit\r" });
            try c.answersValue(answers.items);
            const output = try checkTerm(try terminal.run(c, .{
                .no_session = true,
                .flags = &.{ "--approve", "--tools", "write" },
                .stages = stages.items,
            }));

            var rest = output;
            for (probes) |probe| {
                if (probe.change) |change| try advance(&rest, change.done);
                switch (probe.reload) {
                    .none => {},
                    .ok => try advance(&rest, "Reloaded:"),
                    .refused => try advance(&rest, refused),
                }
                const tall = try std.fmt.allocPrint(c.a, clear_row ++ "| tail-{s}", .{probe.tag});
                const short = try std.fmt.allocPrint(c.a, clear_row ++ "| shrink-{s}", .{probe.tag});
                try advance(&rest, tall);
                try Case.contains(rest, short);
                const end = std.mem.indexOf(u8, rest, short).?;
                try expectShrink(rest[0..end], probe.clear_tail);
                rest = rest[end + short.len ..];
                try advance(&rest, clear_row ++ "^C");
            }
            try t.expectEqual(ok_count, std.mem.count(u8, output, "Reloaded:"));
            try t.expectEqual(refused_count, std.mem.count(u8, output, refused));
            try t.expectEqualStrings(profile_after, try c.read(profile));
            try t.expectEqual(@as(usize, 0), (try c.sessionFiles()).len);
        }
    };

    const enable: Change = .{ .value = Fixture.on, .request = "write fictional shrink on", .id = "shrink-on", .done = "fictional shrink on written" };
    const invalid: Change = .{ .value = Fixture.bad, .request = "write fictional malformed shrink", .id = "shrink-invalid", .done = "fictional malformed shrink written" };
    const omit: Change = .{ .value = Fixture.absent, .request = "write fictional absent shrink", .id = "shrink-absent", .done = "fictional absent shrink written" };
    const disable: Change = .{ .value = Fixture.off, .request = "write fictional shrink off", .id = "shrink-off", .done = "fictional shrink off written" };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    try ctx.env.put("PI_CLEAR_ON_SHRINK", "0");
    try Fixture.drive(ctx, Fixture.off, &.{
        .{ .tag = "startup", .clear_tail = false },
        .{ .tag = "pending", .clear_tail = false, .change = enable },
        .{ .tag = "enabled", .clear_tail = true, .reload = .ok },
        .{ .tag = "lastgood", .clear_tail = true, .change = invalid, .reload = .refused },
        .{ .tag = "default", .clear_tail = false, .change = omit, .reload = .ok },
    });
    try ctx.env.put("PI_CLEAR_ON_SHRINK", "1");
    try Fixture.drive(ctx, Fixture.absent, &.{
        .{ .tag = "environment", .clear_tail = true },
        .{ .tag = "override", .clear_tail = false, .change = disable, .reload = .ok },
        .{ .tag = "fallback", .clear_tail = true, .change = omit, .reload = .ok },
    });
}

fn historyDraft(ctx: *Case) !void {
    try ctx.answers(&.{ "first receipt", "second receipt", "repeated receipt", "restored receipt", "deduped receipt" });
    const keys = "first\rsecond\rfirst\r" ++ "a👩‍💻b\x1b[D\x1b[A\x1b[B!\r" ++ ("\x1b[A" ** 3) ++ "\r/quit\r";
    const output = try run(ctx, keys, false);
    try ctx.expectUsers("windows.jsonl", &.{ "first", "second", "first", "a👩‍💻!b", "second" });
    try Case.contains(output, "restored receipt");
    try Case.contains(output, "deduped receipt");
}

const WindowsExitRecapScreen = struct {
    // The unresized owned Windows fixture uses this size. Zero denotes an
    // unknown cell of the primary buffer, not a painted space.
    const columns = 100;
    const rows = 30;
    const Position = struct { row: usize, column: usize };

    cells: [rows][columns]u8 = @splat(@splat(0)),
    cursor: ?Position = null,

    fn coordinate(digits: []const u8, limit: usize) ?usize {
        if (digits.len == 0 or digits.len > 3) return null;
        var n: usize = 0;
        for (digits) |byte| {
            if (!std.ascii.isDigit(byte)) return null;
            n = n * 10 + byte - '0';
        }
        if (n == 0 or n > limit) return null;
        return n - 1;
    }

    fn csi(self: *WindowsExitRecapScreen, argument: []const u8, final: u8) bool {
        switch (final) {
            'h', 'l' => {
                // Only the nonpainting modes used by this fixture. They may
                // arrive before, between, or after the actual paint.
                if (std.mem.eql(u8, argument, "?25")) return true;
                return final == 'l' and
                    (std.mem.eql(u8, argument, "?2004") or
                        std.mem.eql(u8, argument, "?9001") or
                        std.mem.eql(u8, argument, "?1004"));
            },
            'H' => {
                const position: Position = if (argument.len == 0)
                    .{ .row = 0, .column = 0 }
                else blk: {
                    const split = std.mem.indexOfScalar(u8, argument, ';') orelse return false;
                    break :blk .{
                        .row = coordinate(argument[0..split], rows) orelse return false,
                        .column = coordinate(argument[split + 1 ..], columns) orelse return false,
                    };
                };
                if (self.cursor == null and (position.row != 0 or position.column != 0)) return false;
                self.cursor = position;
                return true;
            },
            'K' => {
                const position = self.cursor orelse return false;
                const row = &self.cells[position.row];
                if (argument.len == 0 or std.mem.eql(u8, argument, "0")) {
                    @memset(row[position.column..], ' ');
                } else if (std.mem.eql(u8, argument, "1")) {
                    @memset(row[0 .. position.column + 1], ' ');
                } else if (std.mem.eql(u8, argument, "2")) {
                    @memset(row, ' ');
                } else return false;
                return true;
            },
            else => return false,
        }
    }

    fn replay(self: *WindowsExitRecapScreen, raw: []const u8) bool {
        const leave = "\x1b[?1049l";
        if (raw.len > 8192 or !std.mem.startsWith(u8, raw, leave)) return false;
        var at: usize = leave.len;
        while (at < raw.len) {
            const byte = raw[at];
            at += 1;
            if (byte == 0x1b) {
                if (at == raw.len or raw[at] != '[') return false;
                at += 1;
                const start = at;
                while (at < raw.len and raw[at] >= 0x30 and raw[at] <= 0x3f) : (at += 1) {
                    if (at - start == 8) return false;
                }
                if (at == raw.len or !self.csi(raw[start..at], raw[at])) return false;
                at += 1;
                continue;
            }

            var position = self.cursor orelse return false;
            switch (byte) {
                '\r' => position.column = 0,
                '\n' => {
                    // Scrolling could move the original role and answer.
                    if (position.row + 1 == rows) return false;
                    position.row += 1;
                },
                else => {
                    // Do not infer the terminal's pending-autowrap state.
                    if (!std.ascii.isPrint(byte) or position.column + 1 == columns) return false;
                    self.cells[position.row][position.column] = byte;
                    position.column += 1;
                },
            }
            self.cursor = position;
        }

        // With incomplete repaint evidence we do not know the contents of
        // the restored primary buffer, even where it is expected to be blank.
        for (&self.cells) |*row| {
            if (std.mem.indexOfScalar(u8, row, 0) != null) return false;
        }
        return true;
    }

    fn rowIs(self: *const WindowsExitRecapScreen, index: usize, expected: []const u8) bool {
        const row = &self.cells[index];
        if (!std.mem.startsWith(u8, row, expected)) return false;
        for (row[expected.len..]) |byte| if (byte != ' ') return false;
        return true;
    }
};

fn windowsExitRecapMatchesScreen(
    raw: []const u8,
    comptime recap: []const u8,
    comptime question: []const u8,
    comptime reply: []const u8,
) bool {
    var screen: WindowsExitRecapScreen = .{};
    return screen.replay(raw) and screen.rowIs(0, recap) and
        screen.rowIs(1, "user: " ++ question) and screen.rowIs(2, "assistant: " ++ reply);
}

fn reloadFullscreenExitOutput(ctx: *Case) !void {
    const profile = "agent/settings.json";
    const project = ".pi/settings.json";
    const initial = "{\"fullscreenExitOutput\":\"resume-hint\"}";
    const updated = "{\"fullscreenExitOutput\":\"transcript\"}";
    const invalid = "{\"fullscreenExitOutput\":true}";
    const saved = "Saved session ID: owner-exit-reload";
    const recap = "Recent conversation (active branch):";
    const question = "owned active exit question";
    const active = "owned active exit reply";
    const hidden = "INACTIVE-OWNER-EXIT-RELOAD";
    const leave = "\x1b[?1049l";
    const archive_source =
        \\{"type":"header","id":"owner-exit-reload","cwd":".","tipId":"m3","next_seq":4}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"owned active exit question"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"INACTIVE-OWNER-EXIT-RELOAD"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"assistant","content":"owned active exit reply"}
        \\
    ;
    const owned = struct {
        fn change(c: *Case, content: []const u8, id: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{ .tool_calls = .{
                .{ .id = id, .name = "write", .arguments = .{ .path = "agent/settings.json", .content = content } },
            } }, .{}));
        }
    };
    if (comptime builtin.os.tag == .windows) {
        const opening = leave ++ "\x1b[?2004l\x1b[?25l\x1b[H" ++ recap ++ "\x1b[K\r\nuser: " ++ question ++
            "\x1b[K\r\nassistant:\x1b[K\r\n" ++ ("\x1b[K\r\n" ** 26);
        const position = "\x1b[K\x1b[3;12H";
        const modes = "\x1b[?9001l\x1b[?1004l";
        const cursor_mode = "\x1b[?25h";
        const painted = active ++ "\r\nuser: another ordinary row\r\n";
        const normal = opening ++ position ++ cursor_mode ++ painted ++ modes;
        try std.testing.expect(windowsExitRecapMatchesScreen(normal, recap, question, active));
        try std.testing.expect(windowsExitRecapMatchesScreen(opening ++ position ++ cursor_mode ++ modes ++ painted, recap, question, active));
        try std.testing.expect(!windowsExitRecapMatchesScreen(opening ++ "\x1b[K\x1b[4;12H" ++ cursor_mode ++ painted, recap, question, active));
        try std.testing.expect(!windowsExitRecapMatchesScreen(opening ++ "\x1b[K\x1b[3;11H" ++ cursor_mode ++ painted, recap, question, active));
        try std.testing.expect(!windowsExitRecapMatchesScreen(opening ++ "\x1b[K\r\n" ++ position ++ cursor_mode ++ painted, recap, question, active));
        try std.testing.expect(!windowsExitRecapMatchesScreen(opening ++ "\x1b[3;12H" ++ cursor_mode ++ painted, recap, question, active));
        try std.testing.expect(!windowsExitRecapMatchesScreen(opening ++ position ++ cursor_mode ++ "wrong answer\r\n", recap, question, active));
        try std.testing.expect(!windowsExitRecapMatchesScreen(normal, "wrong header", question, active));
        try std.testing.expect(!windowsExitRecapMatchesScreen(normal, recap, "wrong question", active));
        try std.testing.expect(!windowsExitRecapMatchesScreen(normal ++ "\x1b[3;1Hcorrupted", recap, question, active));
        try std.testing.expect(!windowsExitRecapMatchesScreen(normal ++ "\x1b[3;12H\x1b[K", recap, question, active));
        try std.testing.expect(!windowsExitRecapMatchesScreen(normal ++ "\x1b[6;1H" ++ ("r" ** 101), recap, question, active));
        try std.testing.expect(!windowsExitRecapMatchesScreen(normal ++ "\x1b[2;5r", recap, question, active));
        try std.testing.expect(!windowsExitRecapMatchesScreen(normal ++ "\x1b[30;101H", recap, question, active));
    }

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    for ([_][]const u8{ "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "TMUX", "STY" }) |name| {
        _ = ctx.env.swapRemove(name);
    }
    try ctx.write(project, updated);
    for ([_]bool{ false, true }) |trusted| {
        const archive = if (trusted) "exit-reload-trusted.jsonl" else "exit-reload-owner.jsonl";
        const trust_marker = if (trusted) "Project resources: approved for this run." else "Project resources: ignored.";
        try ctx.write(profile, initial);
        try ctx.write(archive, archive_source);
        try ctx.answersValue([_]Case.Json{
            try owned.change(ctx, updated, "owner-exit-good"),
            try ctx.parse("{\"content\":\"owned exit choice written\"}"),
            try owned.change(ctx, invalid, "owner-exit-bad"),
            try ctx.parse("{\"content\":\"owned invalid exit choice written\"}"),
        });
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .flags = if (trusted) &.{ "--approve", "--tools", "write" } else &.{ "--tools", "write" },
            .stages = &.{
                .{ .keys = "/trust\r" },
                .{ .wait_for = .{ .saw = trust_marker }, .keys = "write the owned exit choice\r" },
                .{ .wait_for = .{ .saw = "owned exit choice written" }, .keys = "/reload\r" },
                .{ .wait_for = .{ .saw = "Reloaded:" }, .keys = "write the invalid owned exit choice\r" },
                .{ .wait_for = .{ .saw = "owned invalid exit choice written" }, .keys = "/reload\r" },
                .{ .wait_for = .{ .saw = "Reloaded:" }, .keys = "/quit\r" },
            },
        }));
        try Case.contains(output, trust_marker);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "Reloaded:"));
        const end = std.mem.lastIndexOf(u8, output, leave) orelse return error.ScreenNotRestored;
        try Case.absent(output[0..end], recap);
        try Case.absent(output[0..end], saved);
        try Case.absent(output, hidden);
        if (trusted) {
            try Case.contains(output[end..], saved);
            try Case.absent(output, recap);
            try Case.absent(output[end..], active);
        } else {
            try Case.contains(output[end..], recap);
            if (comptime builtin.os.tag == .windows) {
                const after_exit = output[end..];
                if (std.mem.indexOf(u8, after_exit, "assistant: " ++ active) == null and
                    !windowsExitRecapMatchesScreen(after_exit, recap, question, active))
                    try Case.contains(after_exit, "assistant: " ++ active);
            } else try Case.contains(output[end..], "assistant: " ++ active);
            try Case.absent(output, saved);
        }
        try std.testing.expectEqualStrings(invalid, try ctx.read(profile));
        try std.testing.expectEqualStrings(updated, try ctx.read(project));
    }

    try ctx.write(profile, updated);
    const pipe_archive = "exit-reload-pipe.jsonl";
    try ctx.write(pipe_archive, archive_source);
    const pipe = try ctx.pi(&.{ "-i", "--tui-mode", "fullscreen", "--session", pipe_archive, "--no-tools" }, .{
        .input = "/reload\n/quit\n",
    });
    try Case.contains(pipe.stdout, "Reloaded:");
    try Case.absent(pipe.stdout, recap);
    try Case.absent(pipe.stdout, saved);
    try Case.absent(pipe.stdout, active);
    try Case.absent(pipe.stdout, hidden);
    try Case.absent(pipe.stdout, "\x1b[?1049h");
    try Case.absent(pipe.stdout, leave);
    try std.testing.expectEqualStrings(archive_source, try ctx.read(pipe_archive));
}

fn windowsExitHintMatchesScreen(raw: []const u8) bool {
    var screen: WindowsExitRecapScreen = .{};
    return screen.replay(raw) and screen.rowIs(0, "Saved session ID: exit-output") and
        screen.rowIs(1, "Use /resume in the same Pi profile to select it.");
}

fn exitOutput(ctx: *Case) !void {
    if (comptime builtin.os.tag == .windows) {
        const start = "\x1b[?1049l\x1b[?2004l\x1b[?25l\x1b[HSaved session ID:\x1b[K\r\n";
        const complete = start ++ ("\x1b[K\r\n" ** 28) ++ "\x1b[K";
        const hint_tail = "\x1b[?25hexit-output\r\nUse /resume in the same Pi profile to select it.\r\n\x1b[?9001l\x1b[?1004l";
        const normal = complete ++ "\x1b[1;19H" ++ hint_tail;
        try std.testing.expect(windowsExitHintMatchesScreen(normal));
        try std.testing.expect(!windowsExitHintMatchesScreen(complete ++ "\x1b[1;18H" ++ hint_tail));
        try std.testing.expect(!windowsExitHintMatchesScreen(complete ++ "\x1b[2;19H" ++ hint_tail));
        try std.testing.expect(!windowsExitHintMatchesScreen(complete ++ "\x1b[1;19Hwrong-id\r\nUse /resume in the same Pi profile to select it.\r\n"));
        try std.testing.expect(!windowsExitHintMatchesScreen(start ++ "\x1b[1;19H" ++ hint_tail));
        try std.testing.expect(!windowsExitHintMatchesScreen(normal ++ "\x1b[1;19HX"));
        try std.testing.expect(!windowsExitHintMatchesScreen(normal ++ "\x1b[2;1H\x1b[K"));
    }
    const base_archive =
        \\{"type":"header","id":"exit-output","cwd":".","tipId":"a5","next_seq":6}
        \\{"type":"message","id":"a1","parentId":null,"role":"user","content":"active conversation root"}
        \\{"type":"message","id":"a2","parentId":"a1","role":"assistant","content":"INACTIVE-EXIT-MARKER"}
        \\{"type":"message","id":"a3","parentId":"a1","role":"user","content":"visible line\n /login dummy-PRIVATE-EXIT-MARKER"}
        \\{"type":"message","id":"a4","parentId":"a3","role":"assistant","content":"active conversation answer"}
    ;
    const long_entry = "\n{\"type\":\"message\",\"id\":\"a5\",\"parentId\":\"a4\",\"role\":\"assistant\",\"content\":\"" ++ "x" ** 1023 ++ "界CUT-EXIT-TAIL\"}\n";
    const archive = base_archive ++ long_entry;
    const args = @import("terminal_drive.zig").Options{
        .session = "exit.jsonl",
        .keys = "/quit\r",
        .flags = &.{"--approve"},
    };
    try ctx.write("exit.jsonl", archive);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{}");
    try ctx.write(".pi/settings.json", "{\"fullscreenExitOutput\":\"transcript\"}");
    const initial = try checkTerm(try terminal.run(ctx, args));
    try Case.absent(initial, "Recent conversation (active branch):");
    try Case.absent(initial, "Saved session ID:");
    try Case.absent(initial, "active conversation answer");

    try ctx.write("agent/settings.json", "{\"fullscreenExitOutput\":\"transcript\"}");
    const transcript_result = try checkTerm(try terminal.run(ctx, args));
    const leave = "\x1b[?1049l";
    const offset = std.mem.lastIndexOf(u8, transcript_result, leave) orelse return error.ScreenNotRestored;
    try Case.absent(transcript_result[0..offset], "Recent conversation (active branch):");
    try Case.contains(transcript_result[offset..], "Recent conversation (active branch):");
    try Case.contains(transcript_result[offset..], "user: active conversation root");
    try Case.contains(transcript_result[offset..], "assistant: active conversation answer");
    try Case.absent(transcript_result, "INACTIVE-EXIT-MARKER");
    try Case.absent(transcript_result, "PRIVATE-EXIT-MARKER");
    try Case.absent(transcript_result[offset..], "CUT-EXIT-TAIL");
    try Case.contains(transcript_result[offset..], " […]");
    try Case.absent(transcript_result[offset..], "�");
    try Case.absent(transcript_result, "Saved session ID:");

    try ctx.write("agent/settings.json", "{\"fullscreenExitOutput\":\"resume-hint\"}");
    const hint = try checkTerm(try terminal.run(ctx, args));
    const hint_end = std.mem.lastIndexOf(u8, hint, leave) orelse return error.ScreenNotRestored;
    const restored = hint[hint_end..];
    const saved_hint = "Saved session ID: exit-output";
    if (comptime builtin.os.tag == .windows) {
        if (std.mem.indexOf(u8, restored, saved_hint) == null and !windowsExitHintMatchesScreen(restored))
            try Case.contains(restored, saved_hint);
    } else try Case.contains(restored, saved_hint);
    try Case.absent(hint, "active conversation answer");
    try Case.absent(hint, "exit.jsonl");

    const redirected = try ctx.pi(&.{ "-i", "--tui-mode", "fullscreen", "--session", "exit.jsonl" }, .{ .input = "/quit\n" });
    try Case.absent(redirected.stdout, "Saved session ID:");
    try Case.absent(redirected.stdout, leave);
    try std.testing.expectEqualStrings(archive, try ctx.read("exit.jsonl"));
}

fn browseTranscript(ctx: *Case) !void {
    const archive =
        \\{"type":"header","id":"browse-test","cwd":".","tipId":"m4","next_seq":5}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"find-me first line\nselected-detail"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"INACTIVE-SIBLING-MARKER"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"user","content":"visible prefix\n /login dummy-HIDDEN-ARCHIVE-MARKER"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"assistant","content":"active answer"}
    ;
    try ctx.write("browse.jsonl", archive ++ "\n");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = "browse.jsonl",
        .keys = "/session browse\rfind-me\r/session browse\rnot-a-result\x03/session\r/quit\r",
    }));
    try Case.contains(output, "Search active transcript excerpts");
    try Case.contains(output, "[m1] user excerpt:");
    try Case.contains(output, "selected-detail");
    try Case.contains(output, "session id=browse-test");
    try Case.absent(output, "INACTIVE-SIBLING-MARKER");
    try Case.absent(output, "HIDDEN-ARCHIVE-MARKER");
    try std.testing.expectEqualStrings(archive ++ "\n", try ctx.read("browse.jsonl"));

    const redirected = try ctx.pi(&.{ "-i", "--tui-mode", "fullscreen", "--session", "browse.jsonl" }, .{
        .input = "/session browse\n/quit\n",
    });
    try Case.contains(redirected.stdout, "Transcript browser needs a fullscreen terminal. Use /session history here.");
    try Case.absent(redirected.stdout, "Search active transcript excerpts");
    try std.testing.expectEqualStrings(archive ++ "\n", try ctx.read("browse.jsonl"));
}

fn confirmedTranscriptDetailBoundary(ctx: *Case) !void {
    // A raw POSIX capture can positively delimit the complete selected body.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const archive = "browse-detail-cap.jsonl";
    const profile = "agent/settings.json";
    const profile_text = "{}";
    const old_label = "long detail ";
    const ascii_body = old_label ++ ("z" ** (4095 - old_label.len));
    const fitting_body = "fitting detail e\u{0301} \u{1f469}\u{200d}\u{1f680}";
    const cap_marker = "[excerpt truncated]";
    const fixture =
        "{\"type\":\"header\",\"id\":\"browse-detail-cap\",\"name\":\"cap proof\",\"cwd\":\".\",\"tipId\":\"cap-fit\",\"next_seq\":3}\n" ++
        "{\"type\":\"message\",\"id\":\"cap-old\",\"parentId\":null,\"role\":\"user\",\"content\":\"" ++
        ascii_body ++ "e\u{0301} after-cap-tail\"}\n" ++
        "{\"type\":\"message\",\"id\":\"cap-fit\",\"parentId\":\"cap-old\",\"role\":\"assistant\",\"content\":\"" ++
        fitting_body ++ "\"}\n";
    const wipe = "\r\x1b[2K";
    const fitting_row = wipe ++ "> assistant: fitting detail ";
    const clipped_row = wipe ++ "> user: " ++ old_label;
    const fitting_head = "[cap-fit] assistant excerpt:";
    const clipped_head = "[cap-old] user excerpt:";
    const tip_receipt = "session id=browse-detail-cap name=cap proof messages=2 tip=cap-fit";
    const View = struct {
        fn nextLine(bytes: *[]const u8) ![]const u8 {
            const eol = std.mem.indexOfScalar(u8, bytes.*, '\n') orelse return error.MissingFixture;
            const line = bytes.*[0..eol];
            bytes.* = bytes.*[eol + 1 ..];
            return if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
        }
    };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(archive, fixture);
    try ctx.write(profile, profile_text);
    const capture = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{"--no-tools"},
        .stages = &.{
            .{ .keys = "/session browse\r" },
            .{ .wait_for = .{ .saw = fitting_row }, .keys = "\r" },
            .{ .wait_for = .prompt, .keys = "/session browse\r" },
            .{ .wait_for = .{ .saw = fitting_row }, .keys = "\x1b[F" },
            .{ .wait_for = .{ .saw = clipped_row }, .keys = "\r" },
            .{ .wait_for = .{ .saw = cap_marker }, .keys = "/session\r" },
            .{ .wait_for = .{ .saw = tip_receipt }, .keys = "/quit\r" },
        },
    }));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, capture, fitting_head));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, capture, clipped_head));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, capture, cap_marker));
    const fit_at = std.mem.indexOf(u8, capture, fitting_head) orelse return error.MissingFixture;
    const crop_at = std.mem.indexOf(u8, capture, clipped_head) orelse return error.MissingFixture;
    const tip_at = std.mem.indexOf(u8, capture, tip_receipt) orelse return error.MissingFixture;
    try std.testing.expect(fit_at < crop_at and crop_at < tip_at);
    var fit_capture = capture[fit_at..crop_at];
    try std.testing.expectEqualStrings(fitting_head, try View.nextLine(&fit_capture));
    try std.testing.expectEqualStrings(fitting_body, try View.nextLine(&fit_capture));
    try Case.absent(fit_capture, cap_marker);
    var clip_capture = capture[crop_at..tip_at];
    try std.testing.expectEqualStrings(clipped_head, try View.nextLine(&clip_capture));
    try std.testing.expectEqualStrings(ascii_body, try View.nextLine(&clip_capture));
    try std.testing.expectEqualStrings(cap_marker, try View.nextLine(&clip_capture));
    try Case.absent(capture, "after-cap-tail");
    try Case.absent(capture, "Branch selected.");
    try std.testing.expectEqualStrings(fixture, try ctx.read(archive));
    try std.testing.expectEqualStrings(profile_text, try ctx.read(profile));
}

fn wrappedTranscriptLeaseResize(ctx: *Case) !void {
    // The raw POSIX fixture can witness the complete app-emitted frame.
    // ConPTY may emit only a diff; that is not a portable cell-frame oracle.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const first = "abcdefghijklmnopqrstu"; // Exactly one row at 25 columns.
    const narrow = "NARROW-POINT-12345678";
    const rest = "third-fragment-end";
    const wide_marker = "WIDE-ACTIVE-TAIL";
    const wide_end = "WIDE-LAST-ONLY";
    const archive = "{\"type\":\"header\",\"id\":\"wrap-cur\",\"cwd\":\".\",\"tipId\":\"b\"}\n" ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"role\":\"user\",\"content\":\"historical predecessor\"}\n" ++
        "{\"type\":\"message\",\"id\":\"other\",\"parentId\":\"a\",\"role\":\"assistant\",\"content\":\"INACTIVE-WRAP-LEASE-MARKER\"}\n" ++
        "{\"type\":\"message\",\"id\":\"hidden\",\"parentId\":\"a\",\"role\":\"user\",\"content\":\"/login only HIDDEN-WRAP-LEASE-MARKER\"}\n" ++
        "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"hidden\",\"role\":\"assistant\",\"content\":\"" ++
        first ++ narrow ++ rest ++ "\\n" ++ wide_marker ++ "\\n" ++ wide_end ++ "\"}\n";
    const leaf = "wrapped-lease.jsonl";
    try ctx.write(leaf, archive);
    var endpoint: Endpoint = undefined;
    const address = try endpoint.create(ctx, &.{});
    defer endpoint.destroy();
    const narrow_row = "\r\x1b[2K  " ++ narrow;
    const narrow_end = "\r\x1b[2K  " ++ wide_marker;
    const header = "\r\x1b[2K  [1/1] Filter: N";
    const short_end = "\r\x1b[2K> assistant: abcdefghijk";
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = leaf,
        .fixture_url = address,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .resize = .{ .columns = 80, .rows = 12 }, .keys = "/session browse-wrap\r" },
            .{ .wait_for = .{ .saw = "\r\x1b[2K  " ++ wide_end }, .resize = .{ .columns = 25, .rows = 12 }, .keys = "\x1b[1;3B" },
            .{ .wait_for = .{ .saw = narrow_end }, .resize = .{ .columns = 25, .rows = 2 }, .keys = "N" },
            .{ .wait_for = .{ .saw = short_end }, .resize = .{ .columns = 25, .rows = 12 }, .keys = "\x1b[14~" },
            .{ .wait_for = .{ .saw = narrow_end }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "[b] assistant excerpt:" }, .keys = "/session\r" },
            .{ .wait_for = .{ .saw = "session id=wrap-cur" }, .keys = "/quit\r" },
        },
    }));
    // Scope absence to the newly emitted short frame. Earlier excerpts
    // may legitimately still exist above it in terminal history.
    const short_start = std.mem.indexOf(u8, output, header) orelse return error.MissingShortTranscriptFrame;
    const recovered = std.mem.indexOfPos(u8, output, short_start + header.len, header) orelse return error.MissingRecoveredTranscriptFrame;
    try Case.absent(output[short_start..recovered], "\r\x1b[2K  Excerpt");
    try Case.absent(output[short_start..recovered], narrow_row);
    try Case.contains(output[short_start..recovered], short_end);
    const confirm = std.mem.indexOfPos(u8, output, recovered + header.len, "[b] assistant excerpt:") orelse return error.MissingWrappedTranscriptSelection;
    try Case.contains(output[recovered..confirm], narrow_row);
    try Case.contains(output[confirm..], first ++ narrow ++ rest);
    try Case.contains(output[confirm..], wide_marker);
    try Case.absent(output, "INACTIVE-WRAP-LEASE-MARKER");
    try Case.absent(output, "HIDDEN-WRAP-LEASE-MARKER");
    try Case.absent(output, "Branch selected.");
    try std.testing.expectEqualStrings(archive, try ctx.read(leaf));
    try std.testing.expectEqual(@as(usize, 0), (try endpoint.finish()).len);
}

fn idleWrappedTranscript(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    const profile = "{\"fullscreenScrollbar\":\"hidden\",\"showHardwareCursor\":true}";
    try ctx.write("agent/settings.json", profile);
    const first = "start-original-marker";
    const anchor = "ABCDEFGHIJKLMNO123456"; // Exactly the 21 cells of a 25-column body row.
    const tail_part = "AnchorTailABC";
    const third = "nextOriginalRow";
    const fourth = "fourthOriginal";
    const fifth = "fifthOriginal";
    const latest = "latest-unselected";
    const archive = "{\"type\":\"header\",\"id\":\"wrap-idle\",\"cwd\":\".\",\"tipId\":\"b\"}\n" ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"role\":\"user\",\"content\":\"" ++
        first ++ "\\n" ++ anchor ++ tail_part ++ "\\n" ++ third ++ "\\n" ++ fourth ++ "\\n" ++ fifth ++ "\"}\n" ++
        "{\"type\":\"message\",\"id\":\"other\",\"parentId\":\"a\",\"role\":\"assistant\",\"content\":\"INACTIVE-IDLE-WRAP-MARKER\"}\n" ++
        "{\"type\":\"message\",\"id\":\"hidden\",\"parentId\":\"a\",\"role\":\"user\",\"content\":\"/login only HIDDEN-IDLE-WRAP-MARKER\"}\n" ++
        "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"hidden\",\"role\":\"assistant\",\"content\":\"" ++ latest ++ "\"}\n";
    const leaf = "wrapped-idle.jsonl";
    try ctx.write(leaf, archive);
    var endpoint: Endpoint = undefined;
    const address = try endpoint.create(ctx, &.{});
    defer endpoint.destroy();

    // Compare complete app-emitted frames. The owned slave translates
    // only line endings according to its actual ONLCR setting.
    const row = "\r\x1b[2K";
    const blank = "\n" ++ row ++ "  ";
    const active = "\n" ++ row ++ "> ";
    const target = "user: " ++ first ++ " " ++ anchor ++ tail_part ++ " " ++ third ++ " " ++ fourth ++ " " ++ fifth;
    const other = "assistant: " ++ latest;
    const open = row ++ "  [1/2] Filter: " ++ active ++ other ++ blank ++ target[0..77] ++ (blank ** 7) ++
        blank ++ "Excerpt" ++ blank ++ latest ++ (blank ** 3);
    const selected = "\r\n" ++ row ++ "  [2/2] Filter: ";
    const list_80 = selected ++ blank ++ other ++ active ++ target[0..77] ++ (blank ** 7);
    const list_25 = selected ++ blank ++ other[0..22] ++ active ++ target[0..22] ++ (blank ** 7);
    const list_64 = selected ++ blank ++ other ++ active ++ target[0..61] ++ (blank ** 7);
    const short_list = selected ++ blank ++ other ++ active ++ target[0..61] ++ (blank ** 2);
    const pane = blank ++ "Excerpt (partial)";
    const anchored = list_80 ++ pane ++ blank ++ anchor ++ tail_part ++ blank ++ third ++ blank ++ fourth ++ blank ++ fifth;
    const narrow = list_25 ++ pane ++ blank ++ anchor ++ blank ++ tail_part ++ blank ++ third ++ blank ++ fourth;
    const wide = list_64 ++ pane ++ blank ++ anchor ++ tail_part ++ blank ++ third ++ blank ++ fourth ++ blank ++ fifth;
    const short = short_list ++ pane ++ blank ++ anchor ++ tail_part ++ blank ++ third;
    const after_next_key = short_list ++ pane ++ blank ++ third ++ blank ++ fourth;
    const output = try checkTerm(try terminal.runIdleWrappedPicker(ctx, .{
        .session = leaf,
        .fixture_url = address,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .wait_for = .{ .saw = "> " }, .keys = "/session browse-wrap\r" },
            .{ .wait_for = .{ .saw = row ++ "  " ++ latest }, .keys = "\x1b[B\x1b[1;3B" },
            .{ .wait_for = .{ .saw = row ++ "  " ++ third }, .keys = "\x1b[1;3B" },
            .{ .wait_for = .{ .saw = row ++ "  " ++ fourth }, .keys = "\x03/session\r" },
            .{ .wait_for = .{ .saw = "session id=wrap-idle" }, .keys = "/quit\r" },
        },
    }, open, anchored, &.{
        .{ .size = .{ .columns = 25, .rows = 24 }, .repaint = narrow },
        .{ .size = .{ .columns = 64, .rows = 24 }, .repaint = wide },
        .{ .size = .{ .columns = 64, .rows = 10 }, .repaint = short },
    }, after_next_key));
    try Case.contains(output, "session id=wrap-idle");
    try Case.contains(output, "\x1b[?2004l");
    try Case.contains(output, "\x1b[?1049l");
    try Case.absent(output, "[a] user excerpt:");
    try Case.absent(output, "[b] assistant excerpt:");
    try Case.absent(output, "INACTIVE-IDLE-WRAP-MARKER");
    try Case.absent(output, "HIDDEN-IDLE-WRAP-MARKER");
    try Case.absent(output, "Branch selected.");
    try std.testing.expectEqualStrings(archive, try ctx.read(leaf));
    try std.testing.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
    try std.testing.expectEqual(@as(usize, 0), (try endpoint.finish()).len);
}

fn unicodeClusters(ctx: *Case) !void {
    _ = try run(ctx, "a👩🏽‍🔬b\x1b[D\x7f\r" ++ "e\u{0301}z\x01\x1b[C!\r" ++ "x🇬🇧\x7f\r/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{ "ab", "e\u{0301}!z", "x" });
}

fn activeAncestry(ctx: *Case) !void {
    try ctx.answersValue(.{
        .{ .content = "one", .usage = .{ .input = 13, .output = 6 } },
        .{ .content = "two", .usage = .{ .input = 15, .output = 8 } },
    });
    const output = try run(ctx, "first\rsecond\r/tree m2\r/quit\r", false);
    for ([_][]const u8{ "session tokens=19", "session tokens=42", "active=2  ctx=19", "cost=?" }) |expected|
        try Case.contains(output, expected);
    try std.testing.expectEqual(@as(usize, 2), (try ctx.userMessages("windows.jsonl")).len);
}

fn message(ctx: *Case, text: []const u8) !Case.Json {
    var found: ?Case.Json = null;
    const rows = try ctx.jsonLines(try ctx.read("windows.jsonl"));
    for (rows) |row| {
        if (row != .object or !row.object.contains("role")) continue;
        const content = row.object.get("content") orelse continue;
        if (content == .string and Case.eql(content.string, text)) found = row;
    }
    return found orelse error.NoFixtureMessage;
}

fn property(ctx: *Case, text: []const u8, which: []const u8) ![]const u8 {
    return Case.jsonText(try Case.field(try message(ctx, text), which));
}

fn branches(ctx: *Case) !void {
    try ctx.answers(&.{ "root answer", "first", "other", "final" });
    _ = try run(ctx, "root\rleft\r/label m4 branch-one\r/tree m2\rright\r" ++ "/tree\r\x0c\r" ++ "last\r/quit\r", false);
    try std.testing.expectEqualStrings(try property(ctx, "first", "id"), try property(ctx, "last", "parentId"));
    try std.testing.expectEqualStrings(try property(ctx, "right", "parentId"), try property(ctx, "left", "parentId"));
}

fn treeFilterKeys(ctx: *Case) !void {
    const fixture =
        \\{"type":"header","id":"tree-filter-bindings","cwd":".","tipId":"current","next_seq":6}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"fixture root"}
        \\{"type":"message","id":"labeled","parentId":"root","role":"assistant","content":"branch one","label":"saved label"}
        \\{"type":"message","id":"second","parentId":"root","role":"user","content":"other branch"}
        \\{"type":"message","id":"current","parentId":"second","role":"assistant","content":"active fixture"}
        \\
    ;
    try ctx.write("tree-keys.jsonl", fixture);
    try ctx.write("tree-keymap.json",
        \\{"app.tree.filter.default":"f5","app.tree.filter.noTools":[],
        \\"app.tree.filter.userOnly":"f2","app.tree.filter.labeledOnly":"f3","app.tree.filter.all":"f7",
        \\"app.tree.filter.cycleForward":"f6","app.tree.filter.cycleBackward":"f4","pi.help":"f4"}
    );
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"treeFilterMode\":\"all\"}");
    const flags: []const []const u8 = &.{ "--keybindings", "tree-keymap.json" };
    const protected = try checkTerm(try terminal.run(ctx, .{
        .session = "tree-keys.jsonl",
        .flags = flags,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "all Filter:" }, .keys = "\x0c\x0f\x14\x1b[200~f2 f3 \r\x1b[201~retired" },
            .{ .wait_for = .{ .saw = "all Filter: retired" }, .keys = "\x15\x03/session\r/quit\r" },
        },
    }));
    for ([_][]const u8{ "users Filter:", "labeled Filter:", "no_tools Filter:", "Branch selected." }) |e|
        try Case.absent(protected, e);
    const filtered = try checkTerm(try terminal.run(ctx, .{
        .session = "tree-keys.jsonl",
        .flags = flags,
        .timeout_ms = 16000,
        // ConPTY may coalesce redraw frames when keys arrive together. Wait
        // for each real, visible transition before sending the next gesture.
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "all Filter:" }, .keys = "\x1b[12~" },
            .{ .wait_for = .{ .saw = "users Filter:" }, .keys = "\x1b[13~" },
            .{ .wait_for = .{ .saw = "labeled Filter:" }, .keys = "\x1b[14~" },
            .{ .wait_for = .{ .saw = "users Filter:" }, .keys = "\x1b[15~" },
            .{ .wait_for = .{ .saw = "default Filter:" }, .keys = "\x1b[17~" },
            .{ .wait_for = .{ .saw = "no_tools Filter:" }, .keys = "\x1b[18~" },
            .{ .wait_for = .{ .saw = "all Filter:" }, .keys = "nothing" },
            .{ .wait_for = .{ .saw = "all Filter: nothing" }, .keys = "\x7f" ** 7 },
            .{ .wait_for = .{ .saw = "all Filter:" }, .keys = "\x03/session\r/quit\r" },
        },
    }));
    for ([_][]const u8{ "f2 users | f3 labels | f4 previous", "users Filter:", "labeled Filter:", "default Filter:", "no_tools Filter:", "all Filter:", "session id=tree-filter-bindings" }) |e|
        try Case.contains(filtered, e);
    // At least two separate user-filter frames prove the configured reverse
    // moved back from labeled into users, rather than being ignored.
    try std.testing.expect(std.mem.count(u8, filtered, "users Filter:") >= 2);
    try Case.absent(filtered, "Branch selected.");
    try std.testing.expectEqualStrings(fixture, try ctx.read("tree-keys.jsonl"));
}

const direct_tree_fixture_file = "direct-tree-filters.jsonl";
const direct_tree_fixture =
    \\{"type":"header","id":"tree-df","cwd":".","tipId":"a2","next_seq":8}
    \\{"type":"message","id":"u1","parentId":null,"role":"user","content":"probe root"}
    \\{"type":"message","id":"a1","parentId":"u1","role":"assistant","content":"probe labeled","piZigLabel":"kept"}
    \\{"type":"message","id":"t1","parentId":"a1","role":"tool","content":"probe tool","toolCallId":"owned"}
    \\{"type":"message","id":"c1","parentId":"a1","role":"custom","content":"SYNTHETIC-HIDDEN-TREE-MARKER","customType":"owned","display":false}
    \\{"type":"message","id":"e1","parentId":"a1","role":"assistant","content":"","piZigLabel":"probe empty"}
    \\{"type":"message","id":"u2","parentId":"t1","role":"user","content":"other user"}
    \\{"type":"message","id":"a2","parentId":"u2","role":"assistant","content":"active reply"}
    \\
;

fn prepareDirectTreeFixture(ctx: *Case) !void {
    try ctx.write(direct_tree_fixture_file, direct_tree_fixture);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    // Keep these exact legacy raw/empty-row witnesses on the existing nonowned view.
    try ctx.env.put("SSH_CONNECTION", "inert-remote-tree-fixture");
}

fn expectDirectTreeReadOnly(ctx: *Case, output: []const u8) !void {
    try Case.contains(output, "session id=tree-df");
    try Case.contains(output, "tip=a2");
    try Case.absent(output, "Branch selected.");
    try Case.absent(output, "SYNTHETIC-HIDDEN-TREE-MARKER");
    try std.testing.expectEqualStrings(direct_tree_fixture, try ctx.read(direct_tree_fixture_file));
}

fn directTreeFilterToggles(ctx: *Case) !void {
    try prepareDirectTreeFixture(ctx);
    var network: Endpoint = undefined;
    const address = try network.create(ctx, &.{});
    defer network.destroy();
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = direct_tree_fixture_file,
        .fixture_url = address,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "all Filter:" }, .keys = "probe" },
            .{ .wait_for = .{ .saw = "[1/4] all Filter: probe" }, .keys = "\x14" },
            .{ .wait_for = .{ .saw = "[1/2] no_tools Filter: probe" }, .keys = "\x14" },
            .{ .wait_for = .{ .saw = "[1/3] default Filter: probe" }, .keys = "\x0c" },
            .{ .wait_for = .{ .saw = "[1/1] labeled Filter: probe" }, .keys = "\x0c" },
            .{ .wait_for = .{ .saw = "default Filter: probe" }, .keys = "\x7f" ** 5 },
            .{ .wait_for = .{ .saw = "[1/5] default Filter:" }, .keys = "\x03/session\r" },
            .{ .wait_for = .{ .saw = "session id=tree-df" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(output, "[1/2] no_tools Filter: probe");
    try Case.contains(output, "[1/1] labeled Filter: probe");
    try Case.contains(output, "[1/5] default Filter:");
    try Case.absent(output, "users Filter:");
    try expectDirectTreeReadOnly(ctx, output);
    try std.testing.expectEqual(@as(usize, 0), (try network.finish()).len);
}

fn directTreeFilterBindings(ctx: *Case) !void {
    try prepareDirectTreeFixture(ctx);
    try ctx.write("direct-tree-keys.json",
        \\{"app.tree.filter.noTools":["f2","f3"],"app.tree.filter.labeledOnly":["f5","f6"],"pi.help":"f2"}
    );
    try ctx.write("direct-tree-disabled.json",
        \\{"app.tree.filter.noTools":[],"app.tree.filter.labeledOnly":[]}
    );
    var network: Endpoint = undefined;
    const address = try network.create(ctx, &.{});
    defer network.destroy();
    const remapped = try checkTerm(try terminal.run(ctx, .{
        .session = direct_tree_fixture_file,
        .fixture_url = address,
        .flags = &.{ "--keybindings", "direct-tree-keys.json" },
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "all Filter:" }, .keys = "\x14\x0c\x1b[200~f2 f5\r/quit\r\x1b[201~probe" },
            .{ .wait_for = .{ .saw = "[1/4] all Filter: probe" }, .keys = "\x1b[12~" },
            .{ .wait_for = .{ .saw = "[1/2] no_tools Filter: probe" }, .keys = "\x1b[13~" },
            .{ .wait_for = .{ .saw = "[1/3] default Filter: probe" }, .keys = "\x1b[15~" },
            .{ .wait_for = .{ .saw = "[1/1] labeled Filter: probe" }, .keys = "\x1b[17~" },
            .{ .wait_for = .{ .saw = "default Filter: probe" }, .keys = "\x03\x1b[12~" },
            .{ .wait_for = .{ .saw = "/session [models|history|browse|usage]" }, .keys = "/session\r" },
            .{ .wait_for = .{ .saw = "session id=tree-df" }, .keys = "/quit\r" },
        },
    }));
    try expectDirectTreeReadOnly(ctx, remapped);

    const disabled = try checkTerm(try terminal.run(ctx, .{
        .session = direct_tree_fixture_file,
        .fixture_url = address,
        .flags = &.{ "--keybindings", "direct-tree-disabled.json" },
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "all Filter:" }, .keys = "\x14\x0c\x1b[12~\x1b[17~probe" },
            .{ .wait_for = .{ .saw = "[1/4] all Filter: probe" }, .keys = "\x7f" ** 5 },
            .{ .wait_for = .{ .saw = "[1/7] all Filter:" }, .keys = "\x03/session\r" },
            .{ .wait_for = .{ .saw = "session id=tree-df" }, .keys = "/quit\r" },
        },
    }));
    for ([_][]const u8{ "no_tools Filter:", "labeled Filter:", "default Filter:", "users Filter:" }) |marker|
        try Case.absent(disabled, marker);
    try expectDirectTreeReadOnly(ctx, disabled);
    try std.testing.expectEqual(@as(usize, 0), (try network.finish()).len);
}

fn ownedTreeAllFilterToggle(ctx: *Case) !void {
    const Stage = @import("terminal_drive.zig").Stage;
    const archive = "owned-tree-all-toggle.jsonl";
    const profile_path = "agent/settings.json";
    const source =
        \\{"type":"header","id":"tree-all-toggle","cwd":".","tipId":"tip","next_seq":7}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"needle root question"}
        \\{"type":"message","id":"peer","parentId":"root","role":"assistant","content":"needle side branch"}
        \\{"type":"message","id":"parent","parentId":"root","role":"assistant","content":"needle active parent"}
        \\{"type":"message","id":"needle-book","parentId":"parent","role":"custom","content":"UNPAINTED-TREE-ALL-FIXTURE","customType":"owned","display":false}
        \\{"type":"message","id":"chosen","parentId":"parent","role":"user","content":"needle chosen question"}
        \\{"type":"message","id":"tip","parentId":"chosen","role":"assistant","content":"active tail stays"}
        \\
    ;
    const rebound_path = "tree-all-rebound.json";
    const disabled_path = "tree-all-disabled.json";
    const rebound_keys = "{\"app.tree.filter.all\":\"f7\"}";
    const disabled_keys = "{\"app.tree.filter.all\":[]}";
    try ctx.write(archive, source);
    try ctx.write(rebound_path, rebound_keys);
    try ctx.write(disabled_path, disabled_keys);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    for ([_][]const u8{ "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "TMUX", "STY" }) |key| {
        _ = ctx.env.swapRemove(key);
    }

    var network: Endpoint = undefined;
    const address = try network.create(ctx, &.{});
    defer network.destroy();
    const ctrl_a = "\x01";
    const f7 = "\x1b[18~";
    const down = "\x1b[B";
    const cancel = "\x03";
    const finish = [_]Stage{
        .{ .wait_for = .prompt, .keys = "/session\r" },
        .{ .wait_for = .{ .saw = "session id=tree-all-toggle" }, .keys = "/quit\r" },
    };
    for ([_]struct { profile_bytes: []const u8, keys_path: ?[]const u8 = null, steps: []const Stage }{
        .{ .profile_bytes = "{}", .steps = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[4/5] default Filter:" }, .keys = "\x1b[Hneedle" },
            .{ .wait_for = .{ .saw = "[1/4] default Filter: needle" }, .keys = down },
            .{ .wait_for = .{ .saw = "[2/4] default Filter: needle" }, .keys = ctrl_a },
            .{ .wait_for = .{ .saw = "[2/5] all Filter: needle" }, .keys = ctrl_a },
            .{ .wait_for = .{ .saw = "[2/4] default Filter: needle" }, .keys = cancel },
        } },
        .{ .profile_bytes = "{\"treeFilterMode\":\"all\"}", .keys_path = rebound_path, .steps = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[4/6] all Filter:" }, .keys = "\x1b[Hneedle" },
            .{ .wait_for = .{ .saw = "[1/5] all Filter: needle" }, .keys = ctrl_a ++ down },
            .{ .wait_for = .{ .saw = "[2/5] all Filter: needle" }, .keys = f7 },
            .{ .wait_for = .{ .saw = "[2/4] default Filter: needle" }, .keys = f7 },
            .{ .wait_for = .{ .saw = "[2/5] all Filter: needle" }, .keys = cancel },
        } },
        .{ .profile_bytes = "{\"treeFilterMode\":\"all\"}", .keys_path = disabled_path, .steps = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[4/6] all Filter:" }, .keys = "\x1b[Hneedle" },
            .{ .wait_for = .{ .saw = "[1/5] all Filter: needle" }, .keys = ctrl_a ++ down },
            .{ .wait_for = .{ .saw = "[2/5] all Filter: needle" }, .keys = f7 ++ down },
            .{ .wait_for = .{ .saw = "[3/5] all Filter: needle" }, .keys = cancel },
        } },
    }) |scenario| {
        try ctx.write(profile_path, scenario.profile_bytes);
        const stages = try std.mem.concat(ctx.a, Stage, &.{ scenario.steps, &finish });
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .fixture_url = address,
            .flags = if (scenario.keys_path) |map| &.{ "--no-tools", "--keybindings", map } else &.{"--no-tools"},
            .timeout_ms = 16000,
            .stages = stages,
        }));
        try Case.contains(output, "session id=tree-all-toggle");
        try Case.contains(output, "tip=tip");
        try Case.absent(output, "Branch selected.");
        try Case.absent(output, "UNPAINTED-TREE-ALL-FIXTURE");
        if (scenario.keys_path != null and Case.eql(scenario.keys_path.?, disabled_path))
            try Case.absent(output, "default Filter:");
        try std.testing.expectEqualStrings(source, try ctx.read(archive));
        try std.testing.expectEqualStrings(scenario.profile_bytes, try ctx.read(profile_path));
    }
    try std.testing.expectEqualStrings(rebound_keys, try ctx.read(rebound_path));
    try std.testing.expectEqualStrings(disabled_keys, try ctx.read(disabled_path));
    try std.testing.expectEqual(@as(usize, 0), (try network.finish()).len);
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn treeDefaultAndUserToggles(ctx: *Case) !void {
    // This case proves complete raw original rows and focus, not just a
    // filter heading. ConPTY may omit unchanged cells in a display delta.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const Witness = struct {
        const Stage = @import("terminal_drive.zig").Stage;
        const archive = "tree-user-default-owned.jsonl";
        const history =
            \\{"type":"header","id":"tree-user-default-owner","cwd":".","tipId":"tip","next_seq":7}
            \\{"type":"message","id":"root","parentId":null,"role":"user","content":"needle root question"}
            \\{"type":"message","id":"peer","parentId":"root","role":"assistant","content":"needle side branch"}
            \\{"type":"message","id":"parent","parentId":"root","role":"assistant","content":"needle active parent"}
            \\{"type":"message","id":"needle-book","parentId":"parent","role":"custom","content":"UNSHOWN-BOOKKEEPING-KEY81","customType":"owned","display":false}
            \\{"type":"message","id":"chosen","parentId":"parent","role":"user","content":"needle chosen question"}
            \\{"type":"message","id":"tip","parentId":"chosen","role":"assistant","content":"active tail stays"}
            \\
        ;
        const Row = enum { root, parent, chosen, tip, book, peer };
        const labels = [_][]const u8{
            ". root user   needle root question",
            ". | parent assistant   needle active parent",
            ". | | chosen user   needle chosen question",
            "* | | tip assistant   active tail stays",
            "  | | needle-book custom   [hidden custom message]",
            "  | peer assistant   needle side branch",
        };
        const full: []const Row = &.{ .root, .parent, .chosen, .tip, .book, .peer };
        const hits: []const Row = &.{ .root, .parent, .chosen, .book, .peer };
        const users: []const Row = &.{ .root, .chosen };
        const defaults: []const Row = &.{ .root, .parent, .chosen, .peer };
        const View = struct { heading: []const u8, order: []const Row, focus: Row, fold_gutter: bool = false };
        const Step = struct { view: View, keys: []const u8 };
        const full_tip: View = .{ .heading = "[4/6] all Filter: ", .order = full, .focus = .tip, .fold_gutter = true };
        const all_hit_root: View = .{ .heading = "[1/5] all Filter: needle", .order = hits, .focus = .root };
        const all_hit_parent: View = .{ .heading = "[2/5] all Filter: needle", .order = hits, .focus = .parent };
        const all_hit_chosen: View = .{ .heading = "[3/5] all Filter: needle", .order = hits, .focus = .chosen };
        const cleared_user_chosen: View = .{ .heading = "[2/2] users Filter: ", .order = users, .focus = .chosen };
        const user_hit_chosen: View = .{ .heading = "[2/2] users Filter: needle", .order = users, .focus = .chosen };
        const default_hit: View = .{ .heading = "[3/4] default Filter: needle", .order = defaults, .focus = .chosen };

        fn checkFrame(remaining: *[]const u8, view: View) !void {
            const wipe = "\r\x1b[2K";
            var head: [128]u8 = undefined;
            const marker = try std.fmt.bufPrint(&head, "{s}  {s}", .{ wipe, view.heading });
            const at = std.mem.indexOf(u8, remaining.*, marker) orelse return error.MissingTreeFilterFrame;
            var bytes = remaining.*[at + marker.len ..];
            for (view.order) |row| {
                bytes = if (std.mem.startsWith(u8, bytes, "\r\n"))
                    bytes[2..]
                else if (std.mem.startsWith(u8, bytes, "\n"))
                    bytes[1..]
                else
                    return error.MissingTreeFilterRowBoundary;
                const folded_parent = view.fold_gutter and (row == .root or row == .parent or row == .chosen);
                var line: [128]u8 = undefined;
                const expected = try std.fmt.bufPrint(&line, "{s}{s}{s}{s}", .{
                    wipe,
                    if (row == view.focus) "> " else "  ",
                    if (folded_parent) "- " else "  ",
                    labels[@intFromEnum(row)],
                });
                if (!std.mem.startsWith(u8, bytes, expected)) return error.TreeFilterRowOrFocusMismatch;
                bytes = bytes[expected.len..];
            }
            if (bytes.len != 0 and bytes[0] != '\r' and bytes[0] != '\n' and bytes[0] != 0x1b)
                return error.MissingTreeFilterRowBoundary;
            remaining.* = bytes;
        }

        fn drive(c: *Case, profile: ?[]const u8, comptime steps: []const Step) !void {
            const session_receipt = "session id=tree-user-default-owner ";
            var stages: [steps.len + 2]Stage = undefined;
            stages[0] = .{ .keys = "/tree\r" };
            for (steps, 0..) |step, index| {
                stages[index + 1] = .{ .wait_for = .{ .saw = step.view.heading }, .keys = step.keys };
            }
            // After the modal has actually returned, raw Ctrl+D still
            // exits the empty composer; it is not a global new binding.
            stages[steps.len + 1] = .{ .wait_for = .prompt, .keys = "\x04" };
            const output = try checkTerm(try terminal.run(c, .{
                .session = archive,
                .flags = if (profile) |map| &.{ "--keybindings", map, "--no-tools" } else &.{"--no-tools"},
                .timeout_ms = 16000,
                .stages = &stages,
            }));
            var remaining = output;
            for (steps) |step| try checkFrame(&remaining, step.view);
            // The modal cancelled, then the actual session report still
            // names the original active tip, independently of picker focus.
            const report = std.mem.indexOf(u8, remaining, session_receipt) orelse return error.MissingFixture;
            const row = remaining[report..];
            const end = std.mem.indexOfScalar(u8, row, '\n') orelse return error.MissingFixture;
            try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, row[0..end], "\r"), " tip=tip"));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, session_receipt));
            try Case.absent(output, "Branch selected.");
            try Case.absent(output, "UNSHOWN-BOOKKEEPING-KEY81");
            try std.testing.expectEqualStrings(history, try c.read(archive));
            try std.testing.expectEqual(@as(usize, 0), (try c.sessionFiles()).len);
        }
    };

    const up = "\x1b[A";
    const down = "\x1b[B";
    const ctrl_d = "\x04";
    const ctrl_u = "\x15";
    const f2 = "\x1b[12~";
    const f3 = "\x1b[13~";
    const f5 = "\x1b[15~";
    const f6 = "\x1b[17~";
    const f8 = "\x1b[19~";
    const cancel = "\x03/session\r";
    const aliases = "tree-toggle-r2-bindings.json";
    const disabled = "tree-toggle-r2-disabled.json";
    const alias_map = "{\"app.tree.filter.userOnly\":[\"f2\",\"f3\"],\"app.tree.filter.default\":[\"f5\",\"f6\"],\"tui.select.cancel\":\"f8\"}";
    const disabled_map = "{\"app.tree.filter.userOnly\":[],\"app.tree.filter.default\":[]}";
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"treeFilterMode\":\"all\"}");
    try ctx.write(Witness.archive, Witness.history);
    try ctx.write(aliases, alias_map);
    try ctx.write(disabled, disabled_map);

    try Witness.drive(ctx, null, &.{
        .{ .view = Witness.full_tip, .keys = "\x1b[Hneedle" },
        .{ .view = Witness.all_hit_root, .keys = down ++ down },
        .{ .view = Witness.all_hit_chosen, .keys = ctrl_d },
        .{ .view = Witness.default_hit, .keys = ctrl_u },
        .{ .view = Witness.user_hit_chosen, .keys = ctrl_u },
        // Raw Ctrl+C still cancels with a nonempty query, without
        // selecting a branch or returning the query as a prompt.
        .{ .view = Witness.default_hit, .keys = cancel },
    });

    try Witness.drive(ctx, aliases, &.{
        .{ .view = Witness.full_tip, .keys = "\x1b[Hneedle" },
        .{ .view = Witness.all_hit_root, .keys = down ++ down },
        // All remains visible and the query is intact after both displaced
        // physical chords. Ordinary motion gives each a fresh receipt.
        .{ .view = Witness.all_hit_chosen, .keys = ctrl_d ++ up },
        .{ .view = Witness.all_hit_parent, .keys = ctrl_u ++ down },
        .{ .view = Witness.all_hit_chosen, .keys = f2 },
        .{ .view = Witness.user_hit_chosen, .keys = f3 },
        .{ .view = Witness.default_hit, .keys = f2 },
        .{ .view = Witness.user_hit_chosen, .keys = f5 },
        .{ .view = Witness.default_hit, .keys = f3 },
        .{ .view = Witness.user_hit_chosen, .keys = f6 },
        .{ .view = Witness.default_hit, .keys = f2 },
        .{ .view = Witness.user_hit_chosen, .keys = f8 },
        // The bound cancel clears the nonempty query without resetting
        // Users or the selected original. Only the next cancels the modal.
        .{ .view = Witness.cleared_user_chosen, .keys = f8 ++ "/session\r" },
    });

    try Witness.drive(ctx, disabled, &.{
        .{ .view = Witness.full_tip, .keys = "\x1b[Hneedle" },
        .{ .view = Witness.all_hit_root, .keys = ctrl_d ++ down },
        .{ .view = Witness.all_hit_parent, .keys = ctrl_u ++ down },
        .{ .view = Witness.all_hit_chosen, .keys = f2 ++ up },
        .{ .view = Witness.all_hit_parent, .keys = f3 ++ down },
        .{ .view = Witness.all_hit_chosen, .keys = f5 ++ up },
        .{ .view = Witness.all_hit_parent, .keys = f6 ++ down },
        .{ .view = Witness.all_hit_chosen, .keys = cancel },
    });
    try std.testing.expectEqualStrings(alias_map, try ctx.read(aliases));
    try std.testing.expectEqualStrings(disabled_map, try ctx.read(disabled));
}

fn ownedTreeQueryRestoresFocus(ctx: *Case) !void {
    // The existing POSIX driver captures the isolated child's terminal
    // output as bytes without interpreting clipboard escape sequences.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const archive = "tree-search-retention-owned.jsonl";
    const profile = "agent/settings.json";
    const keypath = "agent/keybindings.json";
    const original =
        \\{"type":"header","id":"tree-search-retention-owner","cwd":".","tipId":"quiet-tail","next_seq":5}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"needle shared earlier result"}
        \\{"type":"message","id":"other","parentId":"root","role":"assistant","content":"needle shared other branch"}
        \\{"type":"message","id":"chosen","parentId":"root","role":"assistant","content":"needle shared retained focus"}
        \\{"type":"message","id":"quiet-tail","parentId":"chosen","role":"user","content":"preserve original branch"}
        \\
    ;
    const profile_contents = "{\"treeFilterMode\":\"all\"}";
    const aliases = "{\"app.message.copy\":\"f6\",\"tui.select.cancel\":\"f8\"}";
    try ctx.write(archive, original);
    try ctx.write(profile, profile_contents);
    try ctx.write(keypath, aliases);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    try ctx.env.put("PI_CLIPBOARD_OSC52", "1");

    const wipe = "\r\x1b[2K";
    const first_hit = wipe ++ "  [1/3] all Filter: needle";
    const selected = wipe ++ "  [2/3] all Filter: needle";
    const narrowed = wipe ++ "  [2/3] all Filter: needle shared";
    const empty = wipe ++ "  [0/0] all Filter: needle shared!";
    const cleared = wipe ++ "  [2/4] all Filter: ";
    const focused = wipe ++ ">   . | chosen assistant   needle shared retained focus";
    const receipt = "session id=tree-search-retention-owner ";
    var network: Endpoint = undefined;
    const address = try network.create(ctx, &.{});
    defer network.destroy();
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .fixture_url = address,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "f6 copy selected message" }, .keys = "\x1b[Hneedle" },
            .{ .wait_for = .{ .saw = first_hit }, .keys = "\x1b[B" },
            .{ .wait_for = .{ .saw = selected }, .keys = " shared" },
            .{ .wait_for = .{ .saw = narrowed }, .keys = "!" },
            .{ .wait_for = .{ .saw = empty }, .keys = "\x1b[17~\r\x7f" },
            .{ .wait_for = .{ .saw = narrowed }, .keys = "\x1b[19~" },
            .{ .wait_for = .{ .saw = cleared }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/session\r" },
            .{ .wait_for = .{ .saw = receipt }, .keys = "/quit\r" },
        },
    }));
    const before = std.mem.indexOf(u8, output, narrowed) orelse return error.MissingFixture;
    const no_matches = std.mem.indexOfPos(u8, output, before + narrowed.len, empty) orelse return error.MissingFixture;
    const restored = std.mem.indexOfPos(u8, output, no_matches + empty.len, narrowed) orelse return error.MissingFixture;
    const reset = std.mem.indexOfPos(u8, output, restored + narrowed.len, cleared) orelse return error.MissingFixture;
    const report = std.mem.indexOfPos(u8, output, reset + cleared.len, receipt) orelse return error.MissingFixture;
    const new_line = report + (std.mem.indexOfScalar(u8, output[report..], '\n') orelse return error.MissingFixture);
    try Case.contains(output[before..no_matches], focused);
    try Case.absent(output[no_matches..restored], wipe ++ "> ");
    try Case.contains(output[restored..reset], focused);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, output[report..new_line], "\r"), " tip=quiet-tail"));
    try Case.absent(output, "Branch selected.");
    try Case.absent(output, "Clipboard request sent");
    try Case.absent(output, "\x1b]52;");
    try std.testing.expectEqual(@as(usize, 0), (try network.finish()).len);
    try std.testing.expectEqualStrings(original, try ctx.read(archive));
    try std.testing.expectEqualStrings(profile_contents, try ctx.read(profile));
    try std.testing.expectEqualStrings(aliases, try ctx.read(keypath));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn treeLabelTimes(ctx: *Case) !void {
    const fixture =
        \\{"type":"header","id":"tree-time-fixture","cwd":".","tipId":"latest","next_seq":3}
        \\{"type":"message","id":"first","parentId":null,"role":"user","content":"archive row one","piZigLabel":"dated","piZigLabelTimestamp":"2026-01-02T13:00:10.123Z"}
        \\{"type":"message","id":"latest","parentId":"first","role":"assistant","content":"archive row two","piZigLabel":"undated","piZigLabelTimestamp":"2026-02-30T13:00:10.123Z"}
        \\
    ;
    const name = "tree-time.jsonl";
    const stamp = "2026-01-02T13:00:10.123Z";
    try ctx.write(name, fixture);
    try ctx.write("tree-time-keys.json", "{\"app.tree.toggleLabelTimestamp\":\"f8\"}");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"treeFilterMode\":\"all\"}");
    const flags: []const []const u8 = &.{ "--keybindings", "tree-time-keys.json" };
    const normal = try checkTerm(try terminal.run(ctx, .{
        .session = name,
        .flags = flags,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "all Filter:" }, .keys = "T" },
            .{ .wait_for = .{ .saw = "all Filter: T" }, .keys = "\x03/session\r/quit\r" },
        },
    }));
    try Case.absent(normal, stamp);
    try Case.absent(normal, "2026-02-30");
    try Case.contains(normal, "first user dated");
    try Case.contains(normal, "latest assistant undated");
    try Case.contains(normal, "all Filter: T");

    const encoded = try checkTerm(try terminal.run(ctx, .{
        .session = name,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "all Filter:" }, .keys = "\x1b[116;2u" },
            .{ .wait_for = .{ .saw = stamp }, .keys = "\x03/session\r/quit\r" },
        },
    }));
    try Case.contains(encoded, stamp);
    try Case.absent(encoded, "Branch selected.");
    const view = try checkTerm(try terminal.run(ctx, .{
        .session = name,
        .flags = flags,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "all Filter:" }, .keys = "\x1b[19~" },
            .{ .wait_for = .{ .saw = stamp }, .keys = "2026-01-02" },
            .{ .wait_for = .{ .saw = "[0/0] all +label time Filter: 2026-01-02" }, .keys = "\x7f" ** 10 },
            .{ .wait_for = .{ .saw = stamp }, .keys = "\x1b[19~" },
            .{ .wait_for = .{ .saw = "all Filter:" }, .keys = "\x03/session\r/quit\r" },
        },
    }));
    try Case.contains(view, stamp);
    try Case.contains(view, "session id=tree-time-fixture");
    try Case.contains(view, "[0/0] all +label time Filter: 2026-01-02");
    try Case.absent(view, "2026-02-30");
    try Case.absent(view, "Branch selected.");
    try std.testing.expectEqualStrings(fixture, try ctx.read(name));
}

fn treeBranchChords(ctx: *Case) !void {
    // Native preorder puts the active subtree first, before its older sibling.
    const fixture =
        \\{"type":"header","id":"tree-branch-keys","cwd":".","tipId":"turn-four","next_seq":6}
        \\{"type":"message","id":"turn-one","parentId":null,"role":"user","content":"navigation root"}
        \\{"type":"message","id":"sibling","parentId":"turn-one","role":"assistant","content":"different branch"}
        \\{"type":"message","id":"turn-two","parentId":"turn-one","role":"user","content":"navigation segment start"}
        \\{"type":"message","id":"turn-three","parentId":"turn-two","role":"assistant","content":"navigation interior"}
        \\{"type":"message","id":"turn-four","parentId":"turn-three","role":"assistant","content":"navigation child"}
        \\
    ;
    const name = "tree-branch-keys.jsonl";
    try ctx.write(name, fixture);
    try ctx.write("tree-branch-keymap.json",
        \\{"app.tree.foldOrUp":"f7","app.tree.unfoldOrDown":"f8","pi.help":"f7"}
    );
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"treeFilterMode\":\"all\"}");
    const default = try checkTerm(try terminal.run(ctx, .{
        .session = name,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[4/5] all Filter:" }, .keys = "\x1b[1;5D" },
            .{ .wait_for = .{ .saw = "[2/5] all Filter:" }, .keys = "\x1b[1;3D" },
            .{ .wait_for = .{ .saw = "[2/3] all Filter:" }, .keys = "\x1b[1;5C" },
            .{ .wait_for = .{ .saw = "[2/5] all Filter:" }, .keys = "\x1b[1;3C" },
            .{ .wait_for = .{ .saw = "[4/5] all Filter:" }, .keys = "\x03/session\r/quit\r" },
        },
    }));
    try Case.contains(default, "session id=tree-branch-keys");
    try Case.absent(default, "Branch selected.");
    const rebound = try checkTerm(try terminal.run(ctx, .{
        .session = name,
        .flags = &.{ "--keybindings", "tree-branch-keymap.json" },
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[4/5] all Filter:" }, .keys = "\x1b[18~" },
            .{ .wait_for = .{ .saw = "[2/5] all Filter:" }, .keys = "\x1b[18~" },
            .{ .wait_for = .{ .saw = "[2/3] all Filter:" }, .keys = "\x1b[1;3C\x1b[19~" },
            .{ .wait_for = .{ .saw = "[2/5] all Filter:" }, .keys = "no-such-branch" },
            .{ .wait_for = .{ .saw = "[0/0] all Filter: no-such-branch" }, .keys = "\x1b[18~\x1b[19~\x03/session\r/quit\r" },
        },
    }));
    try Case.contains(rebound, "session id=tree-branch-keys");
    try Case.absent(rebound, "Branch selected.");
    try std.testing.expectEqualStrings(fixture, try ctx.read(name));
}

fn treeScopedProjectionFolds(ctx: *Case) !void {
    // This proves complete current raw rows, not a changing ConPTY caption.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const Witness = struct {
        const archive = "tree-scoped-fold-owned.jsonl";
        const profile = "tree-scoped-fold-keys.json";
        const bindings = "{\"app.tree.foldOrUp\":\"f7\",\"app.tree.unfoldOrDown\":\"f8\"}";
        const history =
            \\{"type":"header","id":"scoped-fold-owner","name":"fold proof","cwd":".","tipId":"pf-peer","next_seq":6}
            \\{"type":"message","id":"pf-base","parentId":null,"role":"user","content":"unmatched root"}
            \\{"type":"message","id":"pf-branch","parentId":"pf-base","role":"user","content":"foldproof branch"}
            \\{"type":"message","id":"pf-bridge","parentId":"pf-branch","role":"assistant","content":"unmatched bridge"}
            \\{"type":"message","id":"pf-child","parentId":"pf-bridge","role":"user","content":"foldproof child"}
            \\{"type":"message","id":"pf-peer","parentId":"pf-base","role":"user","content":"foldproof peer"}
            \\
        ;
        const wipe = "\r\x1b[2K";
        const initial = wipe ++ "  [2/5] all Filter: ";
        const users = wipe ++ "  [2/4] users Filter: ";
        const first_hit = wipe ++ "  [1/3] users Filter: foldproof";
        const focus = wipe ++ "  [2/3] users Filter: foldproof";
        const folded = wipe ++ "  [2/2] users Filter: foldproof";
        const child_focus = wipe ++ "  [3/3] users Filter: foldproof";
        const edited = wipe ++ "  [2/3] users Filter: foldproof ";
        const default_focus = wipe ++ "  [2/3] default Filter: foldproof ";
        const default_folded = wipe ++ "  [2/2] default Filter: foldproof ";
        const final = "session id=scoped-fold-owner name=fold proof messages=5 tip=pf-peer";
        const rows = [_][]const u8{
            "* | pf-peer user   foldproof peer",
            "  | pf-branch user   foldproof branch",
            "  | pf-child user   foldproof child",
        };
        const selected_branch = wipe ++ "> " ++ "  " ++ rows[1];
        const selected_fold = wipe ++ "> " ++ "+ " ++ rows[1];
        const selected_child = wipe ++ "> " ++ "  " ++ rows[2];

        fn takeRow(rest: *[]const u8) ![]const u8 {
            const newline = std.mem.indexOfScalar(u8, rest.*, '\n') orelse return error.MissingProjectionRow;
            const bytes = rest.*[0..newline];
            rest.* = rest.*[newline + 1 ..];
            return if (std.mem.endsWith(u8, bytes, "\r")) bytes[0 .. bytes.len - 1] else bytes;
        }

        fn frame(rest: *[]const u8, heading: []const u8, selected: usize, branch_folded: bool) !void {
            const start = std.mem.indexOf(u8, rest.*, heading) orelse return error.MissingProjectionFrame;
            rest.* = rest.*[start..];
            try std.testing.expectEqualStrings(heading, try takeRow(rest));
            const count: usize = if (branch_folded) 2 else rows.len;
            for (rows[0..count], 0..) |row, i| {
                var storage: [96]u8 = undefined;
                const expected = try std.fmt.bufPrint(&storage, "{s}{s}{s}{s}", .{
                    wipe,
                    if (i == selected) "> " else "  ",
                    if (branch_folded and i == 1) "+ " else "  ",
                    row,
                });
                try std.testing.expectEqualStrings(expected, try takeRow(rest));
            }
            try std.testing.expectEqualStrings(wipe ++ "  ", try takeRow(rest));
        }
    };

    try ctx.write(Witness.archive, Witness.history);
    try ctx.write(Witness.profile, Witness.bindings);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"treeFilterMode\":\"all\"}");
    const fold_key = "\x1b[18~";
    const expand_key = "\x1b[19~";
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = Witness.archive,
        .flags = &.{ "--keybindings", Witness.profile, "--no-tools" },
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = Witness.initial }, .keys = "\x15" },
            .{ .wait_for = .{ .saw = Witness.users }, .keys = "foldproof" },
            .{ .wait_for = .{ .saw = Witness.first_hit }, .keys = "\x1b[B" },
            .{ .wait_for = .{ .saw = Witness.selected_branch }, .keys = fold_key },
            .{ .wait_for = .{ .saw = Witness.selected_fold }, .keys = expand_key },
            .{ .wait_for = .{ .saw = Witness.selected_branch }, .keys = "\x1b[B" },
            .{ .wait_for = .{ .saw = Witness.selected_child }, .keys = "\x1b[A" },
            .{ .wait_for = .{ .saw = Witness.selected_branch }, .keys = fold_key },
            .{ .wait_for = .{ .saw = Witness.selected_fold }, .keys = " " },
            .{ .wait_for = .{ .saw = Witness.edited }, .keys = "\x04" },
            .{ .wait_for = .{ .saw = Witness.default_focus }, .keys = fold_key },
            .{ .wait_for = .{ .saw = Witness.default_folded }, .keys = "\x04" },
            .{ .wait_for = .{ .saw = Witness.default_focus }, .keys = "\x03/session\r" },
            .{ .wait_for = .{ .saw = Witness.final }, .keys = "/quit\r" },
        },
    }));
    var capture = output;
    try Witness.frame(&capture, Witness.first_hit, 0, false);
    try Witness.frame(&capture, Witness.focus, 1, false);
    try Witness.frame(&capture, Witness.folded, 1, true);
    try Witness.frame(&capture, Witness.focus, 1, false);
    try Witness.frame(&capture, Witness.child_focus, 2, false);
    try Witness.frame(&capture, Witness.focus, 1, false);
    try Witness.frame(&capture, Witness.folded, 1, true);
    // The single trailing space changes query bytes without changing its
    // words. The same selected original stays and its matching child returns.
    try Witness.frame(&capture, Witness.edited, 1, false);
    // Both Default actions keep the query and selected original; the second
    // restores the matching child from a folded Default frame.
    try Witness.frame(&capture, Witness.default_focus, 1, false);
    try Witness.frame(&capture, Witness.default_folded, 1, true);
    try Witness.frame(&capture, Witness.default_focus, 1, false);
    try Case.contains(capture, Witness.final);
    try Case.absent(output, "Branch selected.");
    try std.testing.expectEqualStrings(Witness.history, try ctx.read(Witness.archive));
    try std.testing.expectEqualStrings(Witness.bindings, try ctx.read(Witness.profile));
}

fn pickerMotionBindings(ctx: *Case) !void {
    const fixture =
        \\{"type":"header","id":"picker-motion-fixture","cwd":".","tipId":"four","next_seq":5}
        \\{"type":"message","id":"one","parentId":null,"role":"user","content":"one navigation row"}
        \\{"type":"message","id":"two","parentId":"one","role":"assistant","content":"two navigation row"}
        \\{"type":"message","id":"three","parentId":"two","role":"user","content":"three navigation row"}
        \\{"type":"message","id":"four","parentId":"three","role":"assistant","content":"four navigation row"}
        \\
    ;
    const archive = "picker-motion.jsonl";
    try ctx.write(archive, fixture);
    try ctx.write("picker-motion-keys.json",
        \\{"tui.select.up":"f3","tui.select.down":"f4","tui.select.pageUp":"f5","tui.select.pageDown":"f6",
        \\"pi.help":"f3"}
    );
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"treeFilterMode\":\"all\"}");
    const out = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--keybindings", "picker-motion-keys.json" },
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[4/4] all Filter:" }, .keys = "\x1b[13~" },
            .{ .wait_for = .{ .saw = "[3/4] all Filter:" }, .keys = "\x1b[15~" },
            .{ .wait_for = .{ .saw = "[1/4] all Filter:" }, .keys = "\x1b[14~" },
            .{ .wait_for = .{ .saw = "[2/4] all Filter:" }, .keys = "\x1b[17~" },
            .{ .wait_for = .{ .saw = "[4/4] all Filter:" }, .keys = "\x03/session\r/quit\r" },
        },
    }));
    try Case.contains(out, "session id=picker-motion-fixture");
    try Case.absent(out, "Branch selected.");
    try std.testing.expectEqualStrings(fixture, try ctx.read(archive));
}

fn treeLabelArchive(ctx: *Case, path: []const u8, expected: ?[]const u8) !void {
    const t = std.testing;
    var lines = std.mem.tokenizeScalar(u8, try ctx.read(path), '\n');
    const header = try std.json.parseFromSlice(std.json.Value, ctx.a, lines.next() orelse return error.InvalidFixture, .{});
    const first = try std.json.parseFromSlice(std.json.Value, ctx.a, lines.next() orelse return error.InvalidFixture, .{});
    const last = try std.json.parseFromSlice(std.json.Value, ctx.a, lines.next() orelse return error.InvalidFixture, .{});
    try t.expect(lines.next() == null);
    try t.expectEqualStrings("last", header.value.object.get("tipId").?.string);
    try t.expectEqualStrings("first", first.value.object.get("id").?.string);
    try t.expectEqualStrings("original beginning", first.value.object.get("content").?.string);
    try t.expectEqualStrings("first", last.value.object.get("parentId").?.string);
    try t.expectEqualStrings("original continuation", last.value.object.get("content").?.string);
    try t.expectEqualStrings("unchanged", last.value.object.get("piZigLabel").?.string);
    const label = first.value.object.get("piZigLabel");
    const stamp = first.value.object.get("piZigLabelTimestamp");
    if (expected) |text| {
        try t.expectEqualStrings(text, label.?.string);
        const time = stamp.?.string;
        try t.expectEqual(@as(usize, 24), time.len);
        try t.expect(time[10] == 'T' and time[23] == 'Z');
    } else {
        try t.expect(label == null);
        try t.expect(stamp == null);
    }
}

fn editableTreeLabels(ctx: *Case) !void {
    const fixture =
        \\{"type":"header","id":"tree-edit-fixture","cwd":".","tipId":"last","next_seq":3}
        \\{"type":"message","id":"first","parentId":null,"role":"user","content":"original beginning","piZigLabel":"initial"}
        \\{"type":"message","id":"last","parentId":"first","role":"assistant","content":"original continuation","piZigLabel":"unchanged"}
        \\
    ;
    const archive = "label-edit.jsonl";
    try ctx.write(archive, fixture);
    const bindings = "{\"app.tree.editLabel\":\"f2\"}";
    try ctx.write("label-edit-keys.json", bindings);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"treeFilterMode\":\"all\"}");
    var network: Endpoint = undefined;
    const address = try network.create(ctx, &.{});
    defer network.destroy();

    const cancel = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .fixture_url = address,
        .flags = &.{ "--keybindings", "label-edit-keys.json" },
        .timeout_ms = 24000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[2/2] all Filter:" }, .keys = "\x1b[HL" },
            .{ .wait_for = .{ .saw = "Filter: L" }, .keys = "\x7f" },
            .{ .wait_for = .{ .saw = "[1/2] all Filter:" }, .keys = "\x1b[12~" },
            .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x15local draft\x03" },
            .{ .wait_for = .{ .saw = "[1/2] all Filter:" }, .keys = "\x1b[12~" },
            .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x1b[200~local text\r\x03another line\x1b[201~\r" },
            .{ .wait_for = .{ .saw = "Label not changed: invalid" }, .keys = "\x03/session\r/quit\r" },
        },
    }));
    try Case.contains(cancel, "session id=tree-edit-fixture");
    try Case.absent(cancel, "Branch selected.");
    try Case.absent(cancel, "Label saved.");
    try std.testing.expectEqualStrings(fixture, try ctx.read(archive));

    const apply = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .fixture_url = address,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[2/2] all Filter:" }, .keys = "\x1b[A\x1b[108;2u" },
            .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x15fresh label\r" },
            .{ .wait_for = .{ .saw = "first user fresh label" }, .keys = "\x03/quit\r" },
        },
    }));
    try Case.contains(apply, "Label saved.");
    try Case.absent(apply, "Branch selected.");
    try treeLabelArchive(ctx, archive, "fresh label");

    const clear = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .fixture_url = address,
        .flags = &.{ "--keybindings", "label-edit-keys.json" },
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[2/2] all Filter:" }, .keys = "\x1b[A\x1b[12~" },
            .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x15\r" },
            .{ .wait_for = .{ .saw = "Label cleared." }, .keys = "\x03/quit\r" },
        },
    }));
    try Case.absent(clear, "Branch selected.");
    try treeLabelArchive(ctx, archive, null);
    try std.testing.expectEqual(@as(usize, 0), (try network.finish()).len);
    try std.testing.expectEqualStrings(bindings, try ctx.read("label-edit-keys.json"));
}

fn scopedTreeLabelEdit(ctx: *Case) !void {
    const t = std.testing;
    const fixture =
        \\{"type":"header","id":"tree-label-aliases","cwd":".","tipId":"scope-tip","next_seq":8}
        \\{"type":"message","id":"label-root","parentId":null,"role":"user","content":"Original beginning","piZigLabel":"root kept"}
        \\{"type":"message","id":"twin-a","parentId":"label-root","role":"assistant","content":"Duplicate body","piZigLabel":"zqv-dupe"}
        \\{"type":"message","id":"twin-b","parentId":"twin-a","role":"assistant","content":"Duplicate body","piZigLabel":"zqv-dupe"}
        \\{"type":"message","id":"twin-c","parentId":"twin-b","role":"assistant","content":"Duplicate body","piZigLabel":"zqv-dupe","piZigLabelTimestamp":"2026-01-02T03:04:05.000Z"}
        \\{"type":"message","id":"scope-tip","parentId":"twin-c","role":"user","content":"Original active ending","piZigLabel":"tip kept"}
        \\
    ;
    const alias_archive = "tree-label-aliases.jsonl";
    const disabled_archive = "tree-label-disabled.jsonl";
    const aliases = "{\"app.tree.editLabel\":[\"f5\",\"f6\"]}";
    const disabled = "{\"app.tree.editLabel\":[]}";
    const shift_l = "\x1b[108;2u";
    const f5 = "\x1b[15~";
    const f6 = "\x1b[17~";
    try ctx.write(alias_archive, fixture);
    try ctx.write(disabled_archive, fixture);
    try ctx.write("tree-label-aliases.json", aliases);
    try ctx.write("tree-label-disabled.json", disabled);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"treeFilterMode\":\"all\"}");

    // Each .saw is in the capture after the last stage's completed write.
    // The query only hits the three equal labels, not their bodies or IDs.
    const remapped = try checkTerm(try terminal.run(ctx, .{
        .session = alias_archive,
        .flags = &.{ "--keybindings", "tree-label-aliases.json" },
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[5/5] all Filter:" }, .keys = shift_l ++ "\x1b[H\x1b[Bzqv-dupe" },
            .{ .wait_for = .{ .saw = "[1/3] all Filter: zqv-dupe" }, .keys = "\x1b[B" },
            .{ .wait_for = .{ .saw = "[2/3] all Filter: zqv-dupe" }, .keys = f5 },
            .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x15/quit\r" },
            // Saving moves twin-b out of the query. Focus must follow twin-c,
            // not fall back to the first identical display label, twin-a.
            .{ .wait_for = .{ .saw = "[2/2] all Filter: zqv-dupe" }, .keys = f6 },
            .{ .wait_for = .{ .saw = "Edit row label" }, .keys = "\x15abandoned alias draft\x03" },
            .{ .wait_for = .{ .saw = "[2/2] all Filter: zqv-dupe" }, .keys = ("\x7f" ** "zqv-dupe".len) ++ "zqv-absent" },
            // F5 is bound in this process but must not open an editor at zero
            // results. The next input must still reach this same tree query.
            .{ .wait_for = .{ .saw = "[0/0] all Filter: zqv-absent" }, .keys = f5 ++ ("\x7f" ** "zqv-absent".len) ++ "twin-a" },
            .{ .wait_for = .{ .saw = "[1/1] all Filter: twin-a" }, .keys = "\x03/session\r" },
            .{ .wait_for = .{ .saw = "session id=tree-label-aliases" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(remapped, "Label saved.");
    try Case.contains(remapped, "tip=scope-tip");
    try Case.absent(remapped, "Branch selected.");
    try Case.absent(remapped, "Label not changed");

    var lines = std.mem.tokenizeScalar(u8, try ctx.read(alias_archive), '\n');
    const header = try std.json.parseFromSlice(std.json.Value, ctx.a, lines.next() orelse return error.InvalidFixture, .{});
    try t.expectEqualStrings("tree-label-aliases", header.value.object.get("id").?.string);
    try t.expectEqualStrings("scope-tip", header.value.object.get("tipId").?.string);
    for ([_]struct {
        id: []const u8,
        parent: ?[]const u8,
        role: []const u8,
        body: []const u8,
        label: []const u8,
        old_stamp: ?[]const u8 = null,
        saved: bool = false,
    }{
        .{ .id = "label-root", .parent = null, .role = "user", .body = "Original beginning", .label = "root kept" },
        .{ .id = "twin-a", .parent = "label-root", .role = "assistant", .body = "Duplicate body", .label = "zqv-dupe" },
        .{ .id = "twin-b", .parent = "twin-a", .role = "assistant", .body = "Duplicate body", .label = "/quit", .saved = true },
        .{
            .id = "twin-c",
            .parent = "twin-b",
            .role = "assistant",
            .body = "Duplicate body",
            .label = "zqv-dupe",
            .old_stamp = "2026-01-02T03:04:05.000Z",
        },
        .{ .id = "scope-tip", .parent = "twin-c", .role = "user", .body = "Original active ending", .label = "tip kept" },
    }) |row| {
        const item = try std.json.parseFromSlice(std.json.Value, ctx.a, lines.next() orelse return error.InvalidFixture, .{});
        const fields = item.value.object;
        try t.expectEqualStrings(row.id, fields.get("id").?.string);
        const parent = fields.get("parentId") orelse return error.InvalidFixture;
        if (row.parent) |id| try t.expectEqualStrings(id, parent.string) else try t.expect(parent == .null);
        try t.expectEqualStrings(row.role, fields.get("role").?.string);
        try t.expectEqualStrings(row.body, fields.get("content").?.string);
        try t.expectEqualStrings(row.label, fields.get("piZigLabel").?.string);
        const stamp = fields.get("piZigLabelTimestamp");
        if (row.saved) {
            const time = stamp.?.string;
            try t.expectEqual(@as(usize, 24), time.len);
            try t.expect(time[10] == 'T' and time[23] == 'Z');
        } else if (row.old_stamp) |expected| {
            try t.expectEqualStrings(expected, stamp.?.string);
        } else {
            try t.expect(stamp == null);
        }
    }
    try t.expect(lines.next() == null);

    // All three unbound gestures are exercised while a real row is selected.
    // Typing after each must still produce its own fresh tree result.
    const unbound = try checkTerm(try terminal.run(ctx, .{
        .session = disabled_archive,
        .flags = &.{ "--keybindings", "tree-label-disabled.json" },
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[5/5] all Filter:" }, .keys = shift_l ++ "\x1b[H\x1b[Bzqv-dupe" },
            .{ .wait_for = .{ .saw = "[1/3] all Filter: zqv-dupe" }, .keys = f5 ++ ("\x7f" ** "zqv-dupe".len) ++ "twin-b" },
            .{ .wait_for = .{ .saw = "[1/1] all Filter: twin-b" }, .keys = f6 ++ ("\x7f" ** "twin-b".len) ++ "zqv-disabled" },
            .{ .wait_for = .{ .saw = "[0/0] all Filter: zqv-disabled" }, .keys = "\x03/session\r" },
            .{ .wait_for = .{ .saw = "session id=tree-label-aliases" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(unbound, "tip=scope-tip");
    for ([_][]const u8{ "Edit row label", "Label saved.", "Label cleared.", "Branch selected." }) |marker|
        try Case.absent(unbound, marker);
    try t.expectEqualStrings(fixture, try ctx.read(disabled_archive));
    try t.expectEqualStrings(aliases, try ctx.read("tree-label-aliases.json"));
    try t.expectEqualStrings(disabled, try ctx.read("tree-label-disabled.json"));
    try t.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn sameOwnedAssistantTreeTip(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const archive = "tree-owned-current-tip.jsonl";
    const profile = "agent/settings.json";
    const profile_bytes = "{\"treeFilterMode\":\"all\",\"doubleEscapeAction\":\"tree\"}";
    // The native writer compacts this legal spacing. Byte equality here
    // distinguishes a genuine no-op from selecting and saving the same tip.
    const spaced =
        \\{ "type": "header", "id": "tree-same-tip-owner", "cwd": ".", "tipId": "current", "next_seq": 4 }
        \\{ "type": "message", "id": "root", "parentId": null, "role": "user", "content": "fictional tree root" }
        \\{ "type": "message", "id": "sibling", "parentId": "root", "role": "assistant", "content": "distinct sibling choice" }
        \\{ "type": "message", "id": "current", "parentId": "root", "role": "assistant", "content": "current assistant choice" }
        \\
    ;
    try ctx.write(archive, spaced);
    try ctx.write(profile, profile_bytes);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    try ctx.env.put("PI_TUI_ESC_TIMEOUT", "35");
    var network: Endpoint = undefined;
    const address = try network.create(ctx, &.{});
    defer network.destroy();

    const receipt = "session id=tree-same-tip-owner ";
    for ([_][]const u8{ "/tree\r", "\x1b\x1b" }) |start| {
        const unchanged = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .fixture_url = address,
            .flags = &.{"--no-tools"},
            .timeout_ms = 16000,
            .stages = &.{
                .{ .keys = start },
                .{ .wait_for = .{ .saw = "Select branch tip" }, .keys = "current assistant choice" },
                .{ .wait_for = .{ .saw = "[1/1] all Filter: current assistant choice" }, .keys = "\r" },
                .{ .wait_for = .{ .saw = "Already at this point" }, .keys = "/session\r" },
                .{ .wait_for = .{ .saw = receipt }, .keys = "/quit\r" },
            },
        }));
        try Case.contains(unchanged, "tip=current");
        try Case.absent(unchanged, "Branch selected.");
        try std.testing.expectEqualStrings(spaced, try ctx.read(archive));
    }

    const switched = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .fixture_url = address,
        .flags = &.{"--no-tools"},
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "Select branch tip" }, .keys = "distinct sibling choice" },
            .{ .wait_for = .{ .saw = "[1/1] all Filter: distinct sibling choice" }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "Branch selected." }, .keys = "/session\r" },
            .{ .wait_for = .{ .saw = receipt }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(switched, "tip=sibling");
    try Case.absent(switched, "Already at this point");
    const persisted = try ctx.read(archive);
    try std.testing.expect(!Case.eql(spaced, persisted));
    const records = try ctx.jsonLines(persisted);
    try std.testing.expectEqualStrings("sibling", try Case.text(records[0], "tipId"));
    try Case.contains(persisted, "current assistant choice");
    try std.testing.expectEqualStrings(profile_bytes, try ctx.read(profile));
    try std.testing.expectEqual(@as(usize, 0), (try network.finish()).len);
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn ownedTreeUserParentDraft(ctx: *Case) !void {
    const t = std.testing;
    const Stage = @import("terminal_drive.zig").Stage;
    const tail_marker = "TREE-DRAFT-TAIL-6C21";
    const draft = "/quit fictional editable row\n" ++ (" " ** 260) ++ "\n" ++ tail_marker;
    const profile = "{\"treeFilterMode\":\"all\"}";
    const receipt = "session id=tree-user-parent-owner ";
    const draft_notice = "Edit the literal draft; Enter sends, Ctrl+C discards.";
    try ctx.write("agent/settings.json", profile);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    var network: Endpoint = undefined;
    const address = try network.create(ctx, &.{});
    defer network.destroy();

    const Scenario = struct {
        name: []const u8,
        before_tip: []const u8 = "current",
        expected_tip: []const u8,
        query: []const u8 = "editable row",
        needle: []const u8 = "[1/1] all Filter: editable row",
        body: []const u8 = draft,
        prefill: bool = false,
        unchanged: bool = false,
        cancel: bool = false,
        linked: bool = false,
        explicit: bool = false,
    };
    for ([_]Scenario{
        .{ .name = "sibling", .expected_tip = "left-parent", .prefill = true },
        .{ .name = "active-parent", .before_tip = "left-parent", .expected_tip = "left-parent", .prefill = true, .unchanged = true },
        .{ .name = "cancel", .expected_tip = "current", .unchanged = true, .cancel = true },
        .{ .name = "root", .query = "root choice", .needle = "[1/1] all Filter: root choice", .expected_tip = "root" },
        .{ .name = "linked", .expected_tip = "chosen", .linked = true },
        .{ .name = "image-marker", .expected_tip = "chosen", .body = draft ++ " [image omitted]" },
        .{ .name = "attachment-marker", .expected_tip = "chosen", .body = draft ++ " [1 image attachment(s) omitted from history]" },
        .{ .name = "explicit-id", .expected_tip = "chosen", .explicit = true },
    }) |arm| {
        const archive = try std.fmt.allocPrint(ctx.a, "tree-user-parent-{s}.jsonl", .{arm.name});
        const quoted = try std.json.Stringify.valueAlloc(ctx.a, arm.body, .{});
        const link = if (arm.linked) ", \"parentSession\": \"inert-parent-not-opened.jsonl\"" else "";
        const source = try std.fmt.allocPrint(
            ctx.a,
            "{{ \"type\": \"header\", \"id\": \"tree-user-parent-owner\", \"cwd\": \".\", \"tipId\": \"{s}\", \"next_seq\": 8{s} }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"root\", \"parentId\": null, \"role\": \"user\", \"content\": \"fictional root choice\" }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"left-parent\", \"parentId\": \"root\", \"role\": \"assistant\", \"content\": \"left parent reply\" }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"chosen\", \"parentId\": \"left-parent\", \"role\": \"user\", \"content\": {s} }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"left-reply\", \"parentId\": \"chosen\", \"role\": \"assistant\", \"content\": \"retained old answer\" }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"right-parent\", \"parentId\": \"root\", \"role\": \"assistant\", \"content\": \"right parent reply\" }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"right-user\", \"parentId\": \"right-parent\", \"role\": \"user\", \"content\": \"right user question\" }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"current\", \"parentId\": \"right-user\", \"role\": \"assistant\", \"content\": \"active sibling answer\" }}\n",
            .{ arm.before_tip, link, quoted },
        );
        try ctx.write(archive, source);
        const stages: []const Stage = if (arm.explicit) &.{
            .{ .keys = "/tree chosen\r" },
            .{ .wait_for = .prompt, .keys = "/session\r" },
            .{ .wait_for = .{ .saw = receipt }, .keys = "/quit\r" },
        } else if (arm.prefill) &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "Select branch tip" }, .keys = arm.query },
            .{ .wait_for = .{ .saw = arm.needle }, .keys = "\r" },
            // The tail is beyond the tree's 256-byte preview. Observe the
            // actual literal composer before discarding it, not a row paint.
            .{ .wait_for = .{ .saw = tail_marker }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/session\r" },
            .{ .wait_for = .{ .saw = receipt }, .keys = "/quit\r" },
        } else &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "Select branch tip" }, .keys = arm.query },
            .{ .wait_for = .{ .saw = arm.needle }, .keys = if (arm.cancel) "\x03" else "\r" },
            .{ .wait_for = .prompt, .keys = "/session\r" },
            .{ .wait_for = .{ .saw = receipt }, .keys = "/quit\r" },
        };
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .fixture_url = address,
            .flags = &.{"--no-tools"},
            .timeout_ms = 16000,
            .report_timeout_state = true,
            .stages = stages,
        }));
        const expected_tip = try std.fmt.allocPrint(ctx.a, "tip={s}", .{arm.expected_tip});
        try Case.contains(output, receipt);
        try Case.contains(output, expected_tip);
        if (arm.prefill) {
            try Case.contains(output, draft_notice);
            try Case.contains(output, tail_marker);
        } else {
            try Case.absent(output, draft_notice);
            try Case.absent(output, tail_marker);
        }
        const saved = try ctx.read(archive);
        if (arm.unchanged) try t.expectEqualStrings(source, saved);
        const rows = try ctx.jsonLines(saved);
        try t.expectEqual(@as(usize, 8), rows.len);
        try t.expectEqualStrings("tree-user-parent-owner", try Case.text(rows[0], "id"));
        try t.expectEqualStrings(arm.expected_tip, try Case.text(rows[0], "tipId"));
        const ids = [_][]const u8{ "root", "left-parent", "chosen", "left-reply", "right-parent", "right-user", "current" };
        for (rows[1..], ids) |row, id| try t.expectEqualStrings(id, try Case.text(row, "id"));
        try t.expectEqualStrings(arm.body, try Case.text(rows[3], "content"));
        try t.expectEqualStrings("left-parent", try Case.text(rows[3], "parentId"));
        try t.expectEqualStrings("active sibling answer", try Case.text(rows[7], "content"));
    }
    try t.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
    try t.expectEqual(@as(usize, 0), (try network.finish()).len);
    try t.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn pickerCommitKeys(ctx: *Case) !void {
    const fixture =
        \\{"type":"header","id":"picker-commit-fixture","cwd":".","tipId":"last","next_seq":3}
        \\{"type":"message","id":"first","parentId":null,"role":"user","content":"first retained row"}
        \\{"type":"message","id":"last","parentId":"first","role":"assistant","content":"last retained row"}
        \\
    ;
    const archive = "picker-commit.jsonl";
    try ctx.write(archive, fixture);
    const bindings = "{\"tui.select.confirm\":\"f6\",\"tui.select.cancel\":\"f7\",\"pi.help\":\"f6\"}";
    try ctx.write("picker-commit-keys.json", bindings);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"treeFilterMode\":\"all\"}");
    var network: Endpoint = undefined;
    const address = try network.create(ctx, &.{});
    defer network.destroy();
    const flags: []const []const u8 = &.{ "--keybindings", "picker-commit-keys.json" };

    const no_match = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .fixture_url = address,
        .flags = flags,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[2/2] all Filter:" }, .keys = "no matching row" },
            .{ .wait_for = .{ .saw = "[0/0] all Filter: no matching row" }, .keys = "\x1b[17~" },
            .{ .wait_for = .{ .saw = "[0/0] all Filter: no matching row" }, .keys = "\x1b[18~" },
            .{ .wait_for = .{ .saw = "[2/2] all Filter:" }, .keys = "\x1b[18~/session\r/quit\r" },
        },
    }));
    try Case.contains(no_match, "session id=picker-commit-fixture");
    try Case.absent(no_match, "Branch selected.");
    try std.testing.expectEqualStrings(fixture, try ctx.read(archive));

    const selected = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .fixture_url = address,
        .flags = flags,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[2/2] all Filter:" }, .keys = "\x1b[A" },
            .{ .wait_for = .{ .saw = "[1/2] all Filter:" }, .keys = "\x1b[17~" },
            .{ .wait_for = .{ .saw = "Branch selected." }, .keys = "/quit\r" },
        },
    }));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, selected, "Branch selected."));
    const file = try ctx.read(archive);
    var lines = std.mem.tokenizeScalar(u8, file, '\n');
    const header = try std.json.parseFromSlice(std.json.Value, ctx.a, lines.next() orelse return error.InvalidFixture, .{});
    try std.testing.expectEqualStrings("first", header.value.object.get("tipId").?.string);
    const first = lines.next() orelse return error.InvalidFixture;
    const last = lines.next() orelse return error.InvalidFixture;
    try Case.contains(first, "first retained row");
    try Case.contains(last, "last retained row");
    try Case.contains(last, "\"parentId\":\"first\"");
    try std.testing.expect(lines.next() == null);
    try std.testing.expectEqual(@as(usize, 0), (try network.finish()).len);
    try std.testing.expectEqualStrings(bindings, try ctx.read("picker-commit-keys.json"));
}

fn pickerResizes(ctx: *Case) !void {
    var fixture: std.Io.Writer.Allocating = .init(ctx.a);
    defer fixture.deinit();
    try fixture.writer.writeAll("{\"type\":\"header\",\"id\":\"tree-resize-fixture\",\"cwd\":\".\",\"tipId\":\"row16\",\"next_seq\":17}\n");
    for (1..17) |i| {
        try fixture.writer.print("{{\"type\":\"message\",\"id\":\"row{d}\",\"parentId\":", .{i});
        if (i == 1) try fixture.writer.writeAll("null") else try fixture.writer.print("\"row{d}\"", .{i - 1});
        try fixture.writer.print(",\"role\":\"user\",\"content\":\"retained row {d}\"}}\n", .{i});
    }
    const archive = "tree-resize.jsonl";
    try ctx.write(archive, fixture.written());
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"treeFilterMode\":\"all\"}");
    var network: Endpoint = undefined;
    const address = try network.create(ctx, &.{});
    defer network.destroy();

    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .fixture_url = address,
        .timeout_ms = 16000,
        .report_timeout_state = true,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[16/16] all Filter:" }, .keys = "\x1b[H" },
            .{ .wait_for = .{ .saw = "[1/16] all Filter:" }, .resize = .{ .columns = 64, .rows = 8 }, .confirm_windows_resize = true, .keys = "\x1b[6~" },
            .{ .wait_for = .{ .saw = "[4/16] all Filter:" }, .resize = .{ .columns = 100, .rows = 14 }, .confirm_windows_resize = true, .keys = "\x1b[6~" },
            .{ .wait_for = .{ .saw = "[13/16] all Filter:" }, .keys = "\x03/quit\r" },
        },
    }));
    try Case.contains(output, "[4/16] all Filter:");
    try Case.contains(output, "[13/16] all Filter:");
    try Case.absent(output, "Branch selected.");
    try std.testing.expectEqualStrings(fixture.written(), try ctx.read(archive));
    try std.testing.expectEqual(@as(usize, 0), (try network.finish()).len);
}

fn draftResizes(ctx: *Case) !void {
    const literal = "0123456789" ** 5 ++ "tail!";
    const expected = literal[0..37] ++ "zz!" ++ literal[37..];
    const archive = "draft-resize.jsonl";
    try ctx.answers(&.{"draft viewport checked"});
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "\x1b[200~" ++ literal ++ "\x1b[201~" },
            .{ .wait_for = .{ .saw = "tail!" }, .resize = .{ .columns = 23, .rows = 12 }, .confirm_windows_resize = true, .keys = "\x1b[Azz" },
            .{ .wait_for = .{ .saw = "zz" }, .resize = .{ .columns = 100, .rows = 24 }, .confirm_windows_resize = true, .keys = "\x1b[A!\r" },
            .{ .wait_for = .{ .saw = "draft viewport checked" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(output, "draft viewport checked");
    // At 23 columns the composer uses 18 cells: one visual move from
    // byte 55 keeps the last-row's first column and lands at byte 37.
    // The following move after growing to one row cannot change that row.
    try ctx.expectUsers(archive, &.{expected});
}

fn idleComposerResizes(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const draft = "abcdefghijklmnopqrstuvwx\u{00e9}";
    // With the caret on the last grapheme, the existing software-caret
    // frame saves its position, draws the reverse cell, and restores it.
    const caret = "\x1b7\x1b[7m\u{00e9}\x1b[27m\x1b8";
    const edge_caret = "\x1b7\x1b[7m>\x1b[27m\x1b8";
    const startup = "\r\x1b[2K> \x1b7\x1b[7m \x1b[27m\x1b8";
    const initial = "\r\x1b[2K| abcdefghijklmnopqrstuvwx" ++ caret;
    // On the fresh relative line, row zero has the first twenty draft
    // cells; row one owns the remaining four and the unchanged caret.
    const narrow = "\r\n\r\x1b[2K: abcdefghijklmnopqrst\r\n\r\x1b[2K| uvwx" ++ caret;
    // At seven rows the existing editor switches to one clipped row.
    const short = "\r\n\r\x1b[2K| <efghijklmnopqrstuvwx" ++ edge_caret;
    const archive = "idle-compose.jsonl";
    const snapshot =
        \\{"type":"header","id":"idle-size","cwd":".","tipId":"first"}
        \\{"type":"message","id":"first","role":"user","content":"already saved"}
        \\
    ;
    try ctx.write(archive, snapshot);
    try ctx.write("agent/settings.json", "{\"editorPaddingX\":0,\"showHardwareCursor\":false}");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "0");
    var endpoint: Endpoint = undefined;
    const address = try endpoint.create(ctx, &.{});
    defer endpoint.destroy();

    const output = try checkTerm(try terminal.runIdleComposer(ctx, .{
        .session = archive,
        .fixture_url = address,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .wait_for = .{ .saw = startup }, .keys = "\x1b[200~" ++ draft ++ "\x1b[201~\x1b[D" },
            .{ .wait_for = .{ .saw = edge_caret }, .keys = "\x03/session\r" },
            .{ .wait_for = .{ .saw = "session id=idle-size" }, .keys = "/quit\r" },
        },
    }, initial, &.{
        .{ .size = .{ .columns = 25, .rows = 24 }, .repaint = narrow },
        .{ .size = .{ .columns = 25, .rows = 7 }, .repaint = short },
    }));
    try Case.contains(output, "^C");
    try Case.contains(output, "session id=idle-size");
    try Case.contains(output, "\x1b[?25h");
    try Case.contains(output, "\x1b[?2004l");
    try Case.contains(output, "\x1b[?1049l");
    try std.testing.expectEqualStrings(snapshot, try ctx.read(archive));
    try std.testing.expectEqual(@as(usize, 0), (try endpoint.finish()).len);
}

fn idleComposerWindowsPilot(ctx: *Case) !void {
    return idleComposerWindowsWithProof(ctx, true);
}

fn idleComposerWindows(ctx: *Case) !void {
    return idleComposerWindowsWithProof(ctx, false);
}

fn idleComposerWindowsWithProof(ctx: *Case, pilot: bool) !void {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const archive = "idle-composer-win.jsonl";
    const snapshot =
        \\{"type":"header","id":"idle-win","cwd":".","tipId":"first"}
        \\{"type":"message","id":"first","role":"user","content":"already saved"}
        \\
    ;
    const fixture_settings = "{\"editorPaddingX\":0,\"showHardwareCursor\":false}";
    try ctx.write(archive, snapshot);
    try ctx.write("agent/settings.json", fixture_settings);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "0");
    var endpoint: Endpoint = undefined;
    const address = try endpoint.create(ctx, &.{});
    defer endpoint.destroy();
    const out = try checkTerm(try terminal.runIdleComposer(ctx, archive, address, if (pilot) .transport_pilot else .repaint));
    try Case.contains(out, "^C");
    try Case.contains(out, "session id=idle-win");
    try Case.contains(out, "\x1b[?25h");
    try Case.contains(out, "\x1b[?2004l");
    try Case.contains(out, "\x1b[?1049l");
    try std.testing.expectEqualStrings(snapshot, try ctx.read(archive));
    try std.testing.expectEqualStrings(fixture_settings, try ctx.read("agent/settings.json"));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
    try std.testing.expectEqual(@as(usize, 0), (try endpoint.finish()).len);
}

fn filteredTreeBranchBindings(ctx: *Case) !void {
    // The active arm comes first in the native preorder. The search skips
    // both quiet links, leaving root, start, middle, tip and older sibling.
    const fixture =
        \\{"type":"header","id":"tree-projection-keys","cwd":".","tipId":"proj-tip","next_seq":9}
        \\{"type":"message","id":"proj-root","parentId":null,"role":"user","content":"twig-marker root"}
        \\{"type":"message","id":"proj-sibling","parentId":"proj-root","role":"assistant","content":"twig-marker older sibling"}
        \\{"type":"message","id":"proj-start","parentId":"proj-root","role":"user","content":"twig-marker segment start"}
        \\{"type":"message","id":"quiet-a","parentId":"proj-start","role":"assistant","content":"first intermediate link"}
        \\{"type":"message","id":"proj-middle","parentId":"quiet-a","role":"user","content":"twig-marker interior"}
        \\{"type":"message","id":"quiet-b","parentId":"proj-middle","role":"assistant","content":"second intermediate link"}
        \\{"type":"message","id":"proj-tip","parentId":"quiet-b","role":"user","content":"twig-marker active end"}
        \\
    ;
    const archive = "tree-projection-keys.jsonl";
    const rebound = "{\"app.tree.foldOrUp\":\"f5\",\"app.tree.unfoldOrDown\":\"f6\"}";
    const disabled = "{\"app.tree.foldOrUp\":[],\"app.tree.unfoldOrDown\":[]}";
    const up = "\x1b[A";
    const down = "\x1b[B";
    const ctrl_left = "\x1b[1;5D";
    const alt_left = "\x1b[1;3D";
    const ctrl_right = "\x1b[1;5C";
    const alt_right = "\x1b[1;3C";
    try ctx.write(archive, fixture);
    try ctx.write("tree-projection-rebound.json", rebound);
    try ctx.write("tree-projection-disabled.json", disabled);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"treeFilterMode\":\"all\"}");

    const projected = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--keybindings", "tree-projection-rebound.json" },
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[6/7] all Filter:" }, .keys = "\x1b[Htwig-marker" },
            .{ .wait_for = .{ .saw = "[1/5] all Filter: twig-marker" }, .keys = down },
            .{ .wait_for = .{ .saw = "[2/5] all Filter: twig-marker" }, .keys = "\x1b[17~" },
            // Slot 3 is another visible member of the same projected arm:
            // one adjacent move cannot satisfy either branch transition.
            .{ .wait_for = .{ .saw = "[4/5] all Filter: twig-marker" }, .keys = "\x1b[15~" },
            .{ .wait_for = .{ .saw = "[2/5] all Filter: twig-marker" }, .keys = ("\x7f" ** "twig-marker".len) ++ "proj-sibling" },
            .{ .wait_for = .{ .saw = "[1/1] all Filter: proj-sibling" }, .keys = "\x03/session\r" },
            .{ .wait_for = .{ .saw = "session id=tree-projection-keys" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(projected, "tip=proj-tip");
    try Case.absent(projected, "Branch selected.");
    try std.testing.expectEqualStrings(fixture, try ctx.read(archive));

    const inert = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--keybindings", "tree-projection-disabled.json" },
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[6/7] all Filter:" }, .keys = "\x1b[Htwig-marker" },
            .{ .wait_for = .{ .saw = "[1/5] all Filter: twig-marker" }, .keys = down ++ down },
            // Every retired chord starts at the middle. The final ordinary
            // arrow must reach a different slot, rather than rely on an
            // identical redraw after an ignored key.
            .{ .wait_for = .{ .saw = "[3/5] all Filter: twig-marker" }, .keys = ctrl_left ++ down },
            .{ .wait_for = .{ .saw = "[4/5] all Filter: twig-marker" }, .keys = up },
            .{ .wait_for = .{ .saw = "[3/5] all Filter: twig-marker" }, .keys = alt_left ++ down },
            .{ .wait_for = .{ .saw = "[4/5] all Filter: twig-marker" }, .keys = up },
            .{ .wait_for = .{ .saw = "[3/5] all Filter: twig-marker" }, .keys = ctrl_right ++ up },
            .{ .wait_for = .{ .saw = "[2/5] all Filter: twig-marker" }, .keys = down },
            .{ .wait_for = .{ .saw = "[3/5] all Filter: twig-marker" }, .keys = alt_right ++ up },
            .{ .wait_for = .{ .saw = "[2/5] all Filter: twig-marker" }, .keys = ("\x7f" ** "twig-marker".len) ++ "proj-sibling" },
            .{ .wait_for = .{ .saw = "[1/1] all Filter: proj-sibling" }, .keys = "\x03/session\r" },
            .{ .wait_for = .{ .saw = "session id=tree-projection-keys" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(inert, "tip=proj-tip");
    try Case.absent(inert, "Branch selected.");
    try std.testing.expectEqualStrings(fixture, try ctx.read(archive));
    try std.testing.expectEqualStrings(rebound, try ctx.read("tree-projection-rebound.json"));
    try std.testing.expectEqualStrings(disabled, try ctx.read("tree-projection-disabled.json"));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn treeUnicodeSearch(ctx: *Case) !void {
    try ctx.answers(&.{ "root-reply", "older-branch-answer", "different-branch-answer", "retained-branch-answer" });
    const keys = "root\rone\r/label m4 Café Λήψη\r/tree m2\rtwo\r/tree\rΛΉΨΗ\u{a0}CAFÉ\r" ++ "after search\r/quit\r";
    const output = try run(ctx, keys, false);
    try Case.contains(output, "Select branch tip");
    try Case.contains(output, "Branch selected.");
    try std.testing.expectEqualStrings(try property(ctx, "older-branch-answer", "id"), try property(ctx, "after search", "parentId"));
    try ctx.expectUsers("windows.jsonl", &.{ "root", "one", "two", "after search" });
}

fn folding(ctx: *Case) !void {
    try ctx.answers(&.{ "ack", "old", "new", "post-selection" });
    const output = try run(ctx, "root\rleft\r/tree m2\rright\r/tree\r" ++ "\x1b[D\x1b[D" ++ "\x1b[B\x1b[C\r" ++ "after\r/quit\r", false);
    try std.testing.expectEqualStrings(try property(ctx, "old", "id"), try property(ctx, "after", "parentId"));
    try std.testing.expectEqualStrings(try property(ctx, "left", "parentId"), try property(ctx, "right", "parentId"));
    try Case.contains(output, "Branch selected.");
}

fn multiline(ctx: *Case) !void {
    try ctx.answers(&.{ "first", "second" });
    const output = try run(ctx, "prior\r" ++ "/quit\x1b\rX\x1b\rabc" ++ "\x1b[A\x1b[A\x05!\r" ++ "drop\x1b\rme\x1b[A\x03" ++ "/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{ "prior", "/quit!\nX\nabc" });
    if (comptime builtin.os.tag != .windows) {
        try Case.contains(output, ": abc");
        try Case.contains(output, "\x1b[2B");
    }
    try Case.contains(output, "\x1b[?1049l");
}

fn mappedGestures(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("keys.json",
        \\{"tui.editor.cursorLeft":"ctrl+p","tui.editor.deleteCharBackward":"ctrl+r",
        \\"tui.editor.historyPrevious":"ctrl+l","tui.input.newLine":"ctrl+o"}
    );
    try ctx.answers(&.{ "moved", "recalled", "literal" });
    const output = try checkTerm(try terminal.run(ctx, .{
        .flags = &.{ "--keybindings", "keys.json" },
        .keys = "\x10a👩‍💻b\x10\x12!\r\x0c?\r/quit\x0f/new\r/quit\r",
    }));
    try ctx.expectUsers("windows.jsonl", &.{ "a!b", "a!b?", "/quit\n/new" });
    try Case.contains(output, "moved");
    try Case.contains(output, "recalled");
    try Case.contains(output, "literal");
    try Case.absent(output, "/cycle-model");
    try Case.absent(output, "Reloaded:");
}

fn encodedEditing(ctx: *Case) !void {
    try ctx.answers(&.{ "encoded newline receipt", "encoded backspace receipt", "ignored release receipt" });
    const keys = "left\x1b[106;5:1uβeta\x1b[119;5:2u!\x19\r" ++
        "red👩‍💻\x1b[127;2u#\r" ++
        "blue\x1b[106;5:3u\x1b[119;5:3u?\r/quit\r";
    const output = try run(ctx, keys, false);
    try ctx.expectUsers("windows.jsonl", &.{ "left\n!βeta", "red#", "blue?" });
    try Case.contains(output, "encoded newline receipt");
    try Case.contains(output, "encoded backspace receipt");
    try Case.contains(output, "ignored release receipt");
}

fn onlySession(ctx: *Case) ![]const u8 {
    const list = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 1), list.len);
    return list[0];
}

const Snapshot = struct {
    paths: []const []const u8,
    data: []const []const u8,

    fn save(ctx: *Case) !Snapshot {
        const paths = try ctx.sessionFiles();
        const data = try ctx.a.alloc([]const u8, paths.len);
        for (data, paths) |*value, path| value.* = try ctx.read(path);
        return .{ .paths = paths, .data = data };
    }

    fn verify(s: Snapshot, ctx: *Case, except: ?[]const u8, exact: bool) !void {
        if (exact) try Case.expectStringList(s.paths, try ctx.sessionFiles());
        for (s.paths, s.data) |path, expected| {
            if (except) |target| if (Case.eql(target, path)) continue;
            try std.testing.expectEqualStrings(expected, try ctx.read(path));
        }
    }
};

fn resumeNamedUnicodeBlank(ctx: *Case) !void {
    const Fixture = struct {
        const Stage = @import("terminal_drive.zig").Stage;
        const active = "unicode-named-active.jsonl";
        const Record = struct { path: []const u8, id: []const u8, title: []const u8, stamp: i64 };

        fn archive(c: *Case, id: []const u8, title: []const u8) ![]const u8 {
            const header = try std.json.Stringify.valueAlloc(c.a, .{
                .type = "header",
                .id = id,
                .cwd = c.root,
                .name = title,
                .tipId = "u1",
                .next_seq = @as(usize, 2),
            }, .{});
            const row = "{\"type\":\"message\",\"id\":\"u1\",\"parentId\":null,\"role\":\"user\",\"content\":\"owned fictional seed\"}";
            return std.fmt.allocPrint(c.a, "{s}\n{s}\n", .{ header, row });
        }

        fn drive(c: *Case, rows: []const Record, startup: bool, profile: []const u8, rest: []const Stage) ![]const u8 {
            for (rows) |row| try c.setSeconds(row.path, row.stamp);
            var stages: std.ArrayList(Stage) = .empty;
            if (!startup) try stages.append(c.a, .{ .keys = "/resume\r" });
            // Keep these Named and movement checks in real Recent order.
            try stages.append(c.a, .{ .wait_for = .{ .saw = "threaded Filter:" }, .keys = "\x13" });
            try stages.append(c.a, .{ .wait_for = .{ .saw = "recent Filter:" }, .keys = "space-scope" });
            try stages.appendSlice(c.a, rest);
            return checkTerm(try terminal.run(c, .{
                .session = active,
                .resume_mode = startup,
                .flags = &.{ "--keybindings", profile, "--no-tools" },
                .stages = stages.items,
            }));
        }
    };

    // Legacy titles are supplied directly to the fictional archives. The
    // runtime change is only the chooser's named test, not a title rewrite.
    const rows = [_]Fixture.Record{
        .{ .path = "sessions/space-scope-one.jsonl", .id = "k60-named-top", .title = "ordinary named", .stamp = 1_700_000_050 },
        .{ .path = "sessions/space-scope-two.jsonl", .id = "k60-only-nbsp", .title = "\u{a0}", .stamp = 1_700_000_040 },
        .{ .path = "sessions/space-scope-three.jsonl", .id = "k60-named-unicode", .title = "\u{a0}ชื่อ\u{3000}", .stamp = 1_700_000_030 },
        .{ .path = "sessions/space-scope-four.jsonl", .id = "k60-only-bom", .title = "\u{feff}", .stamp = 1_700_000_020 },
        .{ .path = "sessions/space-scope-five.jsonl", .id = "k60-only-ideo", .title = "\u{3000}", .stamp = 1_700_000_010 },
    };
    const aliases = "unicode-named-aliases.json";
    const disabled = "unicode-named-disabled.json";
    const alias_map = "{\"app.session.toggleNamedFilter\":[\"f5\",\"f6\"]}";
    const disabled_map = "{\"app.session.toggleNamedFilter\":[]}";
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(aliases, alias_map);
    try ctx.write(disabled, disabled_map);
    for (rows) |row| try ctx.write(row.path, try Fixture.archive(ctx, row.id, row.title));
    const active = try Fixture.archive(ctx, "k60-original-active", "owned original");
    try ctx.write(Fixture.active, active);
    const before = try Snapshot.save(ctx);
    try std.testing.expectEqual(@as(usize, rows.len), before.paths.len);

    const retired = "\x0e";
    const f5 = "\x1b[15~";
    const f6 = "\x1b[17~";
    const down = "\x1b[B";
    for ([_]bool{ true, false }) |startup| {
        const selected = try Fixture.drive(ctx, &rows, startup, aliases, &.{
            .{ .wait_for = .{ .saw = "[1/5] recent Filter: space-scope" }, .keys = retired ++ down },
            .{ .wait_for = .{ .saw = "[2/5] recent Filter: space-scope" }, .keys = f5 },
            // The NBSP-only selected row disappears. The next surviving
            // original is the nonblank Unicode title, not the first row.
            .{ .wait_for = .{ .saw = "[2/2] recent named Filter: space-scope" }, .keys = f6 },
            .{ .wait_for = .{ .saw = "[3/5] recent Filter: space-scope" }, .keys = f5 },
            .{ .wait_for = .{ .saw = "[2/2] recent named Filter: space-scope" }, .keys = "\r/session\r" },
            .{ .wait_for = .{ .saw = "session id=k60-named-unicode " }, .keys = "/quit\r" },
        });
        try Case.absent(selected, "session id=k60-named-top ");
        try Case.absent(selected, "session id=k60-only-");

        const unchanged = try Fixture.drive(ctx, &rows, startup, disabled, &.{
            .{ .wait_for = .{ .saw = "[1/5] recent Filter: space-scope" }, .keys = retired ++ down },
            .{ .wait_for = .{ .saw = "[2/5] recent Filter: space-scope" }, .keys = f5 ++ down },
            .{ .wait_for = .{ .saw = "[3/5] recent Filter: space-scope" }, .keys = f6 ++ down },
            .{ .wait_for = .{ .saw = "[4/5] recent Filter: space-scope" }, .keys = down },
            .{ .wait_for = .{ .saw = "[5/5] recent Filter: space-scope" }, .keys = down },
            .{ .wait_for = .{ .saw = "[1/5] recent Filter: space-scope" }, .keys = "\r/session\r" },
            .{ .wait_for = .{ .saw = "session id=k60-named-top " }, .keys = "/quit\r" },
        });
        try Case.absent(unchanged, "named Filter:");
        try Case.absent(unchanged, "session id=k60-named-unicode ");
        try Case.absent(unchanged, "session id=k60-only-");
    }
    try before.verify(ctx, null, true);
    try std.testing.expectEqualStrings(active, try ctx.read(Fixture.active));
    try std.testing.expectEqualStrings(alias_map, try ctx.read(aliases));
    try std.testing.expectEqualStrings(disabled_map, try ctx.read(disabled));
}

fn resumePaste(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--name", "target-λ", "-p", "start" }, .{});
    const target = try onlySession(ctx);
    _ = try ctx.pi(&.{ "--name", "other", "-p", "wrong file" }, .{});
    const before = try Snapshot.save(ctx);
    const dismissed = try run(ctx, "\x03", true);
    try Case.contains(dismissed, "Resume a saved session");
    try before.verify(ctx, null, true);
    const output = try run(ctx, "\x1b[200~other\r/quit\r\x1b[201~" ++ "λ\ractual prompt\r/quit\r", true);
    try Case.contains(output, "Filter:");
    try Case.absent(output, "Resume number");
    try ctx.expectUsers(target, &.{ "start", "actual prompt" });
    try before.verify(ctx, target, true);
}

fn resumePathDrawsSelectedPath(ctx: *Case) !void {
    // ConPTY can omit unchanged cells. This oracle requires a complete
    // raw selected-row repaint, not just the changing mode heading.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const Fixture = struct {
        const Stage = @import("terminal_drive.zig").Stage;
        const active = "paths-active.jsonl";
        const first = "sessions/pw-a.jsonl";
        const chosen = "sessions/pw-b.jsonl";
        const title = "needle58 focus  key58-focus  pw-b.jsonl";
        const row_cells = 80 - 3;
        const wipe = "\r\x1b[2K";
        const header = struct {
            id: []const u8,
            name: []const u8,
        };

        fn archive(c: *Case, row: header) ![]const u8 {
            const line = try std.json.Stringify.valueAlloc(c.a, .{
                .type = "header",
                .id = row.id,
                .cwd = c.root,
                .name = row.name,
                .tipId = "u1",
                .next_seq = @as(usize, 2),
            }, .{});
            const seed = "{\"type\":\"message\",\"id\":\"u1\",\"parentId\":null,\"role\":\"user\",\"content\":\"owned fixture seed\"}";
            return std.fmt.allocPrint(c.a, "{s}\n{s}\n", .{ line, seed });
        }

        fn drive(c: *Case, startup: bool, profile: []const u8, rest: []const Stage) ![]const u8 {
            try c.setSeconds(first, 1_700_000_020);
            try c.setSeconds(chosen, 1_700_000_010);
            var stages: std.ArrayList(Stage) = .empty;
            if (!startup) try stages.append(c.a, .{ .keys = "/resume\r" });
            // Exercise the exact path/title witnesses in explicitly selected Recent.
            try stages.append(c.a, .{ .wait_for = .{ .saw = "[1/2] threaded Filter:" }, .keys = "\x13" });
            try stages.append(c.a, .{ .wait_for = .{ .saw = "[1/2] recent Filter:" }, .keys = "needle58" });
            try stages.appendSlice(c.a, rest);
            return checkTerm(try terminal.run(c, .{
                .session = active,
                .resume_mode = startup,
                .flags = &.{ "--keybindings", profile, "--no-tools" },
                .stages = stages.items,
            }));
        }

        fn selectedRow(remaining: *[]const u8, heading: []const u8, selected: usize, expected_path: ?[]const u8) !void {
            var head: [96]u8 = undefined;
            const marker = try std.fmt.bufPrint(&head, "{s}  {s}", .{ wipe, heading });
            const at = std.mem.indexOf(u8, remaining.*, marker) orelse return error.MissingSavedPathFrame;
            var row_tail = remaining.*[at + marker.len ..];
            for (0..selected + 1) |row| {
                row_tail = if (std.mem.startsWith(u8, row_tail, "\r\n"))
                    row_tail[2..]
                else if (std.mem.startsWith(u8, row_tail, "\n"))
                    row_tail[1..]
                else
                    return error.MissingSavedPathRowBoundary;
                const end = std.mem.indexOfScalar(u8, row_tail, '\n') orelse return error.MissingSavedPathRowBoundary;
                const line = std.mem.trimEnd(u8, row_tail[0..end], "\r");
                if (row == selected) {
                    const prefix = wipe ++ "> ";
                    if (!std.mem.startsWith(u8, line, prefix)) return error.MissingSavedPathFocus;
                    const value = line[prefix.len..];
                    if (expected_path) |owned_path| {
                        if (value.len != row_cells or !std.mem.startsWith(u8, value, title) or
                            !std.mem.endsWith(u8, value, owned_path) or title.len + owned_path.len + 2 > value.len)
                            return error.WrongSavedPathRow;
                        const gap_bytes = value[title.len .. value.len - owned_path.len];
                        for (gap_bytes) |byte| if (byte != ' ') return error.WrongSavedPathRow;
                    } else if (!std.mem.eql(u8, value, title)) return error.WrongSavedPathRow;
                } else if (!std.mem.startsWith(u8, line, wipe ++ "  ")) {
                    return error.WrongSavedPathRow;
                }
                row_tail = row_tail[end..];
            }
            remaining.* = row_tail;
        }
    };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(Fixture.first, try Fixture.archive(ctx, .{ .id = "key58-top", .name = "needle58 top" }));
    try ctx.write(Fixture.chosen, try Fixture.archive(ctx, .{ .id = "key58-focus", .name = "needle58 focus" }));
    const active = try Fixture.archive(ctx, .{ .id = "key58-active", .name = "owned active" });
    try ctx.write(Fixture.active, active);
    const aliases = "paths-aliases.json";
    const disabled = "paths-disabled.json";
    const alias_map = "{\"app.session.togglePath\":[\"f5\",\"f6\"]}";
    const disabled_map = "{\"app.session.togglePath\":[]}";
    try ctx.write(aliases, alias_map);
    try ctx.write(disabled, disabled_map);
    const before = try Snapshot.save(ctx);
    try std.testing.expectEqual(@as(usize, 2), before.paths.len);

    // The ordinary title already contains the basename. Require a rooted
    // prefix with an actual directory separator and the exact right edge.
    const absolute = try ctx.path(Fixture.chosen);
    const available = Fixture.row_cells - Fixture.title.len - 2;
    const path_end = if (absolute.len <= available) absolute.len else available - 3;
    if (path_end < 8 or absolute[0] != '/' or std.mem.indexOfScalar(u8, absolute[1..path_end], '/') == null)
        return error.SavedPathPrefixNotObservable;
    for (absolute[0..path_end]) |byte| if (!std.ascii.isPrint(byte)) return error.SavedPathPrefixNotObservable;
    const shown_path = if (path_end == absolute.len) absolute else try std.fmt.allocPrint(ctx.a, "{s}...", .{absolute[0..path_end]});

    const down = "\x1b[B";
    const retired = "\x10";
    const f5 = "\x1b[15~";
    const f6 = "\x1b[17~";
    for ([_]bool{ true, false }) |startup| {
        var visible = try Fixture.drive(ctx, startup, aliases, &.{
            .{ .wait_for = .{ .saw = "[1/2] recent Filter: needle58" }, .keys = retired ++ down },
            .{ .wait_for = .{ .saw = "[2/2] recent Filter: needle58" }, .keys = f5 },
            .{ .wait_for = .{ .saw = "[2/2] recent paths Filter: needle58" }, .keys = f6 },
            .{ .wait_for = .{ .saw = "[2/2] recent Filter: needle58" }, .keys = f5 },
            .{ .wait_for = .{ .saw = "[2/2] recent paths Filter: needle58" }, .keys = "\x15sessions" },
            // The visible directory text is not a search key, and Enter
            // must leave the chooser alive when that query matches nothing.
            .{ .wait_for = .{ .saw = "[0/0] recent paths Filter: sessions" }, .keys = "\r\x15needle58 focus" },
            .{ .wait_for = .{ .saw = "[1/1] recent paths Filter: needle58 focus" }, .keys = f6 },
            .{ .wait_for = .{ .saw = "[1/1] recent Filter: needle58 focus" }, .keys = "\r/session\r" },
            .{ .wait_for = .{ .saw = "session id=key58-focus " }, .keys = "/quit\r" },
        });
        try Case.absent(visible, "session id=key58-top ");
        try Fixture.selectedRow(&visible, "[2/2] recent Filter: needle58", 1, null);
        try Fixture.selectedRow(&visible, "[2/2] recent paths Filter: needle58", 1, shown_path);
        try Fixture.selectedRow(&visible, "[2/2] recent Filter: needle58", 1, null);
        try Fixture.selectedRow(&visible, "[2/2] recent paths Filter: needle58", 1, shown_path);
        try Fixture.selectedRow(&visible, "[1/1] recent paths Filter: needle58 focus", 0, shown_path);
        try Fixture.selectedRow(&visible, "[1/1] recent Filter: needle58 focus", 0, null);

        var unchanged = try Fixture.drive(ctx, startup, disabled, &.{
            .{ .wait_for = .{ .saw = "[1/2] recent Filter: needle58" }, .keys = retired ++ down },
            .{ .wait_for = .{ .saw = "[2/2] recent Filter: needle58" }, .keys = f5 ++ "\x15needle58 focus" },
            .{ .wait_for = .{ .saw = "[1/1] recent Filter: needle58 focus" }, .keys = f6 ++ "\x15needle58" },
            .{ .wait_for = .{ .saw = "[1/2] recent Filter: needle58" }, .keys = down },
            .{ .wait_for = .{ .saw = "[2/2] recent Filter: needle58" }, .keys = "\r/session\r" },
            .{ .wait_for = .{ .saw = "session id=key58-focus " }, .keys = "/quit\r" },
        });
        try Case.absent(unchanged, "paths Filter:");
        try Case.absent(unchanged, "session id=key58-top ");
        try Fixture.selectedRow(&unchanged, "[2/2] recent Filter: needle58", 1, null);
        try Fixture.selectedRow(&unchanged, "[1/1] recent Filter: needle58 focus", 0, null);
        try Fixture.selectedRow(&unchanged, "[2/2] recent Filter: needle58", 1, null);
    }
    try before.verify(ctx, null, true);
    try std.testing.expectEqualStrings(active, try ctx.read(Fixture.active));
    try std.testing.expectEqualStrings(alias_map, try ctx.read(aliases));
    try std.testing.expectEqualStrings(disabled_map, try ctx.read(disabled));
}

fn resumeOrder(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--name", "match-older", "-p", "target" }, .{});
    const target = try onlySession(ctx);
    _ = try ctx.pi(&.{ "--name", "another-match", "-p", "unrelated" }, .{});
    _ = try ctx.pi(&.{ "-p", "unnamed" }, .{});
    const before = try Snapshot.save(ctx);
    const output = try run(ctx, "\x13\x0e\x10\x10match\x13\radded\r/quit\r", true);
    try Case.contains(output, "Ctrl+N named");
    try ctx.expectUsers(target, &.{ "target", "added" });
    try before.verify(ctx, target, false);
}

fn resumeNamedThreadedProjection(ctx: *Case) !void {
    // Complete raw row and gutter evidence is required. A ConPTY delta
    // can legitimately omit cells that are already visible.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const Witness = struct {
        const Stage = @import("terminal_drive.zig").Stage;
        const Row = enum { orphan, child, peer, unnamed, parent };
        const paths = [_][]const u8{
            "sessions/nt-orphan.jsonl",
            "sessions/nt-child.jsonl",
            "sessions/nt-peer.jsonl",
            "sessions/nt-unnamed.jsonl",
            "sessions/nt-parent.jsonl",
        };
        const ids = [_][]const u8{ "nt-live-orphan", "nt-live-child", "nt-live-peer", "nt-live-unnamed", "nt-live-parent" };
        const titles = [_][]const u8{ "late needle twin", "late needle twin", "ordinary peer", "", "needle parent" };
        const stamps = [_]i64{ 1_700_000_050, 1_700_000_040, 1_700_000_030, 1_700_000_020, 1_700_000_010 };
        const active = "named-thread-active.jsonl";
        const profile = "named-thread-bindings.json";
        const bindings = "{\"app.session.toggleNamedFilter\":\"f2\",\"app.session.toggleSort\":[\"f5\",\"f6\"]}";
        const wipe = "\r\x1b[2K";
        const gutters = [_][]const u8{ "", "| ", "  | " };
        const Paint = struct { row: Row, depth: usize = 0 };
        const View = struct { caption: []const u8, rows: []const Paint, selected: Row };
        const Step = struct { view: View, keys: []const u8 };
        const Header = struct {
            type: []const u8 = "header",
            id: []const u8,
            name: []const u8,
            cwd: []const u8,
            parentSession: ?[]const u8 = null,
            next_seq: usize = 1,
        };

        const recent: []const Paint = &.{
            .{ .row = .orphan },
            .{ .row = .child },
            .{ .row = .peer },
            .{ .row = .unnamed },
            .{ .row = .parent },
        };
        const named_recent: []const Paint = &.{
            .{ .row = .orphan },
            .{ .row = .child },
            .{ .row = .peer },
            .{ .row = .parent },
        };
        const all_threaded: []const Paint = &.{
            .{ .row = .parent },
            .{ .row = .unnamed, .depth = 1 },
            .{ .row = .orphan, .depth = 2 },
            .{ .row = .child, .depth = 1 },
            .{ .row = .peer },
        };
        const named_threaded: []const Paint = &.{
            .{ .row = .orphan },
            .{ .row = .parent },
            .{ .row = .child, .depth = 1 },
            .{ .row = .peer },
        };
        const flat_rank: []const Paint = &.{ .{ .row = .parent }, .{ .row = .orphan }, .{ .row = .child } };
        const initial_thread: View = .{ .caption = "[1/5] threaded Filter: ", .rows = all_threaded, .selected = .parent };
        const recent_parent: View = .{ .caption = "[5/5] recent Filter: ", .rows = recent, .selected = .parent };
        const first: View = .{ .caption = "[1/5] recent Filter: ", .rows = recent, .selected = .orphan };
        const named_first: View = .{ .caption = "[1/4] recent named Filter: ", .rows = named_recent, .selected = .orphan };
        const match_first: View = .{ .caption = "[1/4] match named Filter: ", .rows = named_recent, .selected = .orphan };
        const match_child: View = .{ .caption = "[2/4] match named Filter: ", .rows = named_recent, .selected = .child };
        const all_unnamed: View = .{ .caption = "[2/5] threaded Filter: ", .rows = all_threaded, .selected = .unnamed };
        const all_orphan: View = .{ .caption = "[3/5] threaded Filter: ", .rows = all_threaded, .selected = .orphan };
        const all_child: View = .{ .caption = "[4/5] threaded Filter: ", .rows = all_threaded, .selected = .child };
        const named_child: View = .{ .caption = "[3/4] threaded named Filter: ", .rows = named_threaded, .selected = .child };
        const recent_search: []const Paint = &.{ .{ .row = .orphan }, .{ .row = .child }, .{ .row = .parent } };
        const ranked: View = .{ .caption = "[1/3] threaded named Filter: needle", .rows = flat_rank, .selected = .parent };
        const searched_recent: View = .{ .caption = "[3/3] recent named Filter: needle", .rows = recent_search, .selected = .parent };
        const searched_match: View = .{ .caption = "[1/3] match named Filter: needle", .rows = flat_rank, .selected = .parent };
        const searched_match_orphan: View = .{ .caption = "[2/3] match named Filter: needle", .rows = flat_rank, .selected = .orphan };
        const searched_thread_orphan: View = .{ .caption = "[2/3] threaded named Filter: needle", .rows = flat_rank, .selected = .orphan };
        const cleared: View = .{ .caption = "[1/4] threaded named Filter: ", .rows = named_threaded, .selected = .orphan };

        fn archive(c: *Case, item: Header) ![]const u8 {
            const line = try std.json.Stringify.valueAlloc(c.a, item, .{});
            return std.fmt.allocPrint(c.a, "{s}\n", .{line});
        }

        fn heading(storage: []u8, view: View) ![]const u8 {
            return std.fmt.bufPrint(storage, "{s}  {s}", .{ wipe, view.caption });
        }

        fn checkFrame(remaining: *[]const u8, view: View) !void {
            var heading_storage: [96]u8 = undefined;
            const marker = try heading(&heading_storage, view);
            const at = std.mem.indexOf(u8, remaining.*, marker) orelse return error.MissingNamedThreadHeading;
            var frame = remaining.*[at + marker.len ..];
            for (view.rows) |paint| {
                frame = if (std.mem.startsWith(u8, frame, "\r\n"))
                    frame[2..]
                else if (std.mem.startsWith(u8, frame, "\n"))
                    frame[1..]
                else
                    return error.MissingNamedThreadRowBoundary;
                const end = std.mem.indexOfScalar(u8, frame, '\n') orelse return error.MissingNamedThreadRowBoundary;
                const eol = if (end != 0 and frame[end - 1] == '\r') end - 1 else end;
                var row_storage: [128]u8 = undefined;
                const index = @intFromEnum(paint.row);
                const expected = try std.fmt.bufPrint(&row_storage, "{s}{s}{s}{s}  {s}  {s}", .{
                    wipe,
                    if (paint.row == view.selected) "> " else "  ",
                    gutters[paint.depth],
                    titles[index],
                    ids[index],
                    std.fs.path.basename(paths[index]),
                });
                try std.testing.expectEqualStrings(expected, frame[0..eol]);
                frame = frame[eol..];
            }
            // The stock screen fits this whole list. One blank filler row
            // proves no extra parent was drawn before the next frame.
            frame = if (std.mem.startsWith(u8, frame, "\r\n"))
                frame[2..]
            else if (std.mem.startsWith(u8, frame, "\n"))
                frame[1..]
            else
                return error.MissingNamedThreadRowBoundary;
            const blank = wipe ++ "  ";
            if (!std.mem.startsWith(u8, frame, blank ++ "\r\n") and !std.mem.startsWith(u8, frame, blank ++ "\n"))
                return error.UnexpectedNamedThreadExtraRow;
            remaining.* = frame[blank.len..];
        }

        fn drive(c: *Case, startup: bool, comptime steps: []const Step, selected_status: []const u8) ![]const u8 {
            for (paths, stamps) |path, stamp| try c.setSeconds(path, stamp);
            var stages: [steps.len + 2]Stage = undefined;
            var heading_storage: [steps.len][96]u8 = undefined;
            var used: usize = 0;
            if (!startup) {
                stages[used] = .{ .keys = "/resume\r" };
                used += 1;
            }
            for (steps, 0..) |step, i| {
                stages[used] = .{
                    .wait_for = if (startup and i == 0) .initial else .{ .saw = try heading(&heading_storage[i], step.view) },
                    .keys = step.keys,
                };
                used += 1;
            }
            stages[used] = .{ .wait_for = .{ .saw = selected_status }, .keys = "/quit\r" };
            used += 1;
            const output = try checkTerm(try terminal.run(c, .{
                .resume_mode = startup,
                .session = active,
                .flags = &.{ "--keybindings", profile, "--no-tools" },
                .stages = stages[0..used],
            }));

            var remaining = output;
            for (steps) |step| try checkFrame(&remaining, step.view);
            try Case.contains(remaining, selected_status);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, "session id="));
            return output;
        }
    };

    const parent = try ctx.path(Witness.paths[@intFromEnum(Witness.Row.parent)]);
    const unnamed = try ctx.path(Witness.paths[@intFromEnum(Witness.Row.unnamed)]);
    for (Witness.paths, Witness.ids, Witness.titles, 0..) |path, id, title, i| {
        const row: Witness.Row = @enumFromInt(i);
        try ctx.write(path, try Witness.archive(ctx, .{
            .id = id,
            .name = title,
            .cwd = ctx.root,
            .parentSession = switch (row) {
                .orphan => unnamed,
                .child, .unnamed => parent,
                else => null,
            },
        }));
    }
    const active = try Witness.archive(ctx, .{ .id = "nt-live-active", .name = "owned start", .cwd = ctx.root });
    try ctx.write(Witness.active, active);
    try ctx.write(Witness.profile, Witness.bindings);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const before = try Snapshot.save(ctx);
    try std.testing.expectEqual(@as(usize, 5), before.paths.len);
    const named = "\x1b[12~";
    const sort = "\x1b[15~";
    const sort_alias = "\x1b[17~";
    const down = "\x1b[B";

    const confirmed = try Witness.drive(ctx, true, &.{
        .{ .view = Witness.initial_thread, .keys = sort },
        .{ .view = Witness.recent_parent, .keys = "\x1b[H" },
        .{ .view = Witness.first, .keys = named },
        .{ .view = Witness.named_first, .keys = sort },
        .{ .view = Witness.match_first, .keys = down },
        .{ .view = Witness.match_child, .keys = sort },
        .{ .view = Witness.named_child, .keys = "\r/session\r" },
    }, "session id=nt-live-child name=");
    try Case.absent(confirmed, "session id=nt-live-orphan name=");
    try before.verify(ctx, null, true);

    // Default All threading keeps the selected child when Named hides
    // its sibling's parent. Keep the query live across all three sorts.
    const cancelled = try Witness.drive(ctx, false, &.{
        .{ .view = Witness.initial_thread, .keys = down },
        .{ .view = Witness.all_unnamed, .keys = down },
        .{ .view = Witness.all_orphan, .keys = down },
        .{ .view = Witness.all_child, .keys = named },
        .{ .view = Witness.named_child, .keys = "needle" },
        .{ .view = Witness.ranked, .keys = sort },
        .{ .view = Witness.searched_recent, .keys = sort_alias },
        .{ .view = Witness.searched_match, .keys = "\x13" ++ down },
        .{ .view = Witness.searched_match_orphan, .keys = sort_alias },
        .{ .view = Witness.searched_thread_orphan, .keys = "\x15" },
        .{ .view = Witness.cleared, .keys = "\x03/session\r" },
    }, "session id=nt-live-active name=");
    try Case.absent(cancelled, "Session resumed.");
    try Case.absent(cancelled, "session id=nt-live-child name=");
    try Case.absent(cancelled, "session id=nt-live-orphan name=");
    try before.verify(ctx, null, true);
    try std.testing.expectEqualStrings(active, try ctx.read(Witness.active));
    try std.testing.expectEqualStrings(Witness.bindings, try ctx.read(Witness.profile));
}

fn resumeBindings(ctx: *Case) !void {
    const Header = struct {
        type: []const u8 = "header",
        id: []const u8,
        name: []const u8,
        cwd: []const u8,
        next_seq: usize = 1,
    };
    const choices = [_]Header{
        .{ .id = "resume-exact", .name = "match older", .cwd = ctx.root },
        .{ .id = "resume-recent", .name = "another-match", .cwd = ctx.root },
        .{ .id = "resume-unnamed", .name = "", .cwd = ctx.root },
    };
    for (choices, 0..) |item, i| {
        const path = try std.fmt.allocPrint(ctx.a, "sessions/{d}.jsonl", .{i});
        const line = try std.json.Stringify.valueAlloc(ctx.a, item, .{});
        try ctx.write(path, try std.fmt.allocPrint(ctx.a, "{s}\n", .{line}));
        try ctx.setSeconds(path, 1_700_000_000 + @as(i64, @intCast(i)));
    }
    try ctx.write("resume-keys.json",
        \\{"app.session.toggleNamedFilter":"f2","app.session.togglePath":"f3",
        \\"app.session.toggleSort":"f4","pi.help":"f4"}
    );
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const before = try Snapshot.save(ctx);
    const flags: []const []const u8 = &.{ "--keybindings", "resume-keys.json" };
    const retired = try checkTerm(try terminal.run(ctx, .{
        .flags = flags,
        .resume_mode = true,
        .keys = "\x10\x13\x0e\x1b[200~f2 f3 f4\r/quit\r\x1b[201~\r/session\r/quit\r",
    }));
    try Case.contains(retired, "f2 named | f3 paths | f4 sort");
    try Case.absent(retired, "paths Filter:");
    try Case.absent(retired, "match Filter:");
    try Case.contains(retired, "session id=resume-unnamed");

    const select = "\x1b[14~\x1b[12~\x1b[13~match\x1b[14~\r/session\r/quit\r";
    const startup = try checkTerm(try terminal.run(ctx, .{ .flags = flags, .resume_mode = true, .keys = select }));
    try Case.contains(startup, "match named paths Filter: match");
    try Case.contains(startup, "session id=resume-exact");
    const live = try checkTerm(try terminal.run(ctx, .{ .flags = flags, .keys = "/resume\r" ++ select }));
    try Case.contains(live, "match named paths Filter: match");
    try Case.contains(live, "session id=resume-exact");
    try before.verify(ctx, null, true);
}

fn resumeRename(ctx: *Case) !void {
    const target = try std.fs.path.join(ctx.a, &.{ "sessions", "rename-picked.jsonl" });
    const sibling = try std.fs.path.join(ctx.a, &.{ "sessions", "rename-other.jsonl" });
    const Header = struct {
        type: []const u8 = "header",
        id: []const u8,
        cwd: []const u8,
        name: []const u8 = "duplicate title",
        tipId: []const u8 = "u1",
        next_seq: usize = 2,
    };
    for ([_][]const u8{ target, sibling }, [_][]const u8{ "rename-picked", "rename-other" }) |path, id| {
        const header = try std.json.Stringify.valueAlloc(ctx.a, Header{ .id = id, .cwd = ctx.root }, .{});
        const fixture = try std.fmt.allocPrint(ctx.a, "{s}\n{s}\n", .{
            header, "{\"type\":\"message\",\"id\":\"u1\",\"parentId\":null,\"role\":\"user\",\"content\":\"owned rename seed\"}",
        });
        try ctx.write(path, fixture);
    }
    try ctx.write("rename-keys.json", "{\"app.session.rename\":\"f5\"}");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    for ([_][]const u8{ "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "TMUX", "STY" }) |name| {
        _ = ctx.env.swapRemove(name);
    }
    const before = try Snapshot.save(ctx);
    const default_cancel = try checkTerm(try terminal.run(ctx, .{
        .resume_mode = true,
        .stages = &.{
            .{ .keys = "rename-picked\x12" },
            .{ .wait_for = .{ .saw = "Rename session | Enter save" }, .keys = "\x15discard this title\x03\x03" },
        },
    }));
    try Case.absent(default_cancel, "Session renamed.");
    try Case.absent(default_cancel, "session id=");
    try before.verify(ctx, null, true);

    const flags: []const []const u8 = &.{ "--keybindings", "rename-keys.json", "--no-tools" };
    const retired = try checkTerm(try terminal.run(ctx, .{
        .flags = flags,
        .resume_mode = true,
        .keys = "rename-picked\x12\x03\x03",
    }));
    try Case.absent(retired, "Rename session | Enter save");
    try before.verify(ctx, null, true);

    const renamed = try checkTerm(try terminal.run(ctx, .{
        .flags = flags,
        .resume_mode = true,
        .stages = &.{
            .{ .keys = "rename-picked" },
            .{ .wait_for = .{ .saw = "[1/1] threaded Filter: rename-picked" }, .keys = "\x1b[15~" },
            .{ .wait_for = .{ .saw = "Rename session | Enter save" }, .keys = "\x15  kept-safe  \r" },
            .{ .wait_for = .{ .saw = "kept-safe  rename-picked" }, .keys = "\r/session\r" },
            .{ .wait_for = .{ .saw = "session id=rename-picked" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(renamed, "f5 rename");
    try Case.contains(renamed, "Session renamed.");
    try Case.absent(renamed, "session id=rename-other");
    try Case.contains(try ctx.read(target), "\"name\":\"kept-safe\"");
    try ctx.expectUsers(target, &.{"owned rename seed"});
    try before.verify(ctx, target, true);
}

fn resumeLaunchTitle(ctx: *Case) !void {
    const target = try std.fs.path.join(ctx.a, &.{ "sessions", "launch-title-picked.jsonl" });
    const neighbor = try std.fs.path.join(ctx.a, &.{ "sessions", "launch-title-other.jsonl" });
    for ([_][]const u8{ target, neighbor }, [_][]const u8{ "launch-title-picked", "launch-title-other" }, [_][]const u8{ "picked seed", "other seed" }) |path, archive_id, seed| {
        const header = try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "header",
            .id = archive_id,
            .cwd = ctx.root,
            .name = "duplicate title",
            .tipId = "u1",
            .next_seq = @as(usize, 2),
        }, .{});
        const row = try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "message",
            .id = "u1",
            .parentId = @as(?[]const u8, null),
            .role = "user",
            .content = seed,
        }, .{});
        try ctx.write(path, try std.fmt.allocPrint(ctx.a, "{s}\n{s}\n", .{ header, row }));
    }
    try ctx.answers(&.{});
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const before = try Snapshot.save(ctx);
    const invalid_title = "z" ** 257;
    const refused_flags = [_][]const u8{ "--name", invalid_title, "--provider", "fixture-unregistered-title-provider", "--no-tools", "--no-mcp" };
    const launch_threaded = "threaded Filter:";
    const launch_recent = "recent Filter:";
    const filtered = "[1/1] recent Filter: launch-title-picked";

    const listed = try ctx.pi(&([_][]const u8{"--resume"} ++ refused_flags), .{});
    try Case.contains(listed.stdout, "launch-title-picked");
    try Case.contains(listed.stdout, "launch-title-other");
    try Case.absent(listed.stdout, "Resume number or ID");
    try std.testing.expectEqualStrings("", listed.stderr);
    try before.verify(ctx, null, true);

    // -i can admit a plain pipe choice, but it is not a TTY confirmation.
    const redirected = try ctx.pi(&([_][]const u8{ "--resume", "-i" } ++ refused_flags), .{
        .input = "launch-title-picked\n",
        .success = false,
    });
    try std.testing.expect(redirected.term == .exited and redirected.term.exited == 1);
    try Case.contains(redirected.stdout, "Resume number or ID");
    try std.testing.expectEqualStrings("pi: UnknownProvider\n", redirected.stderr);
    try before.verify(ctx, null, true);

    const cancelled = try checkTerm(try terminal.run(ctx, .{
        .resume_mode = true,
        .flags = &refused_flags,
        .stages = &.{
            .{ .wait_for = .{ .saw = launch_threaded }, .keys = "\x13" },
            .{ .wait_for = .{ .saw = launch_recent }, .keys = "launch-title-picked" },
            .{ .wait_for = .{ .saw = filtered }, .keys = "\x03" },
        },
    }));
    try Case.contains(cancelled, "Resume a saved session");
    try Case.absent(cancelled, "InvalidSessionName");
    try Case.absent(cancelled, "UnknownProvider");
    try before.verify(ctx, null, true);

    // The fictional provider cannot resolve. Its diagnostic distinguishes
    // the old path from the new refusal without letting a request start.
    for ([_]bool{ true, false }) |persist| {
        const flags: []const []const u8 = if (persist) &refused_flags else &(refused_flags ++ [_][]const u8{"--no-session"});
        const confirmed = try terminal.run(ctx, .{
            .resume_mode = true,
            .flags = flags,
            .stages = &.{
                .{ .wait_for = .{ .saw = launch_threaded }, .keys = "\x13" },
                .{ .wait_for = .{ .saw = launch_recent }, .keys = "launch-title-picked" },
                .{ .wait_for = .{ .saw = filtered }, .keys = "\r" },
            },
        });
        try std.testing.expect(confirmed.term == .exited and confirmed.term.exited == 1);
        try Case.contains(confirmed.output, if (persist) "pi: InvalidSessionName" else "pi: UnknownProvider");
        try Case.absent(confirmed.output, if (persist) "UnknownProvider" else "InvalidSessionName");
        try before.verify(ctx, null, true);
    }

    const requested_name = "  selected launch title  ";
    const saved = try checkTerm(try terminal.run(ctx, .{
        .resume_mode = true,
        .flags = &.{ "-n", requested_name, "--no-tools", "--no-mcp" },
        .stages = &.{
            .{ .wait_for = .{ .saw = launch_threaded }, .keys = "\x13" },
            .{ .wait_for = .{ .saw = launch_recent }, .keys = "launch-title-picked" },
            .{ .wait_for = .{ .saw = filtered }, .keys = "\r/session\r" },
            .{ .wait_for = .{ .saw = "session id=launch-title-picked" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(saved, "session id=launch-title-picked");
    try Case.absent(saved, "session id=launch-title-other");
    const records = try ctx.jsonLines(try ctx.read(target));
    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expectEqualStrings("launch-title-picked", try Case.text(records[0], "id"));
    try std.testing.expectEqualStrings("u1", try Case.text(records[0], "tipId"));
    try std.testing.expectEqualStrings("selected launch title", try Case.text(records[0], "name"));
    try ctx.expectUsers(target, &.{"picked seed"});
    try before.verify(ctx, target, true);
}

fn resumeThreads(ctx: *Case) !void {
    const parent = try std.fs.path.join(ctx.a, &.{ ctx.root, "sessions", "parent.jsonl" });
    const foreign = try std.fs.path.join(ctx.a, &.{ ctx.root, "sessions", "foreign.jsonl" });
    const outside = try ctx.path("outside.jsonl");
    const wrong_cwd = try ctx.path("other-project");
    const Header = struct {
        type: []const u8 = "header",
        id: []const u8,
        name: []const u8,
        cwd: []const u8,
        parentSession: ?[]const u8 = null,
        next_seq: usize = 1,
    };
    const inputs = [_]struct { file: []const u8, when: i64, header: Header }{
        .{ .file = "sessions/parent.jsonl", .when = 100, .header = .{ .id = "resume-parent", .name = "parked-parent", .cwd = ctx.root } },
        .{ .file = "sessions/other.jsonl", .when = 200, .header = .{ .id = "resume-other", .name = "other-ordinary", .cwd = ctx.root, .parentSession = outside } },
        .{ .file = "sessions/child.jsonl", .when = 300, .header = .{ .id = "resume-child", .name = "recent-child", .cwd = ctx.root, .parentSession = parent } },
        .{ .file = "sessions/foreign.jsonl", .when = 400, .header = .{ .id = "resume-foreign", .name = "EXCLUDED-PROJECT-HEADER", .cwd = wrong_cwd } },
        .{ .file = "sessions/orphan.jsonl", .when = 250, .header = .{ .id = "resume-orphan", .name = "ordinary-orphan", .cwd = ctx.root, .parentSession = foreign } },
        .{ .file = "outside.jsonl", .when = 500, .header = .{ .id = "resume-outside", .name = "NEVER-READ-PARENT-HINT", .cwd = ctx.root } },
    };
    for (inputs) |item| {
        const header = try std.json.Stringify.valueAlloc(ctx.a, item.header, .{});
        try ctx.write(item.file, try std.fmt.allocPrint(ctx.a, "{s}\n", .{header}));
        try ctx.setSeconds(item.file, 1_700_000_000 + item.when);
    }
    const outside_before = try ctx.read("outside.jsonl");
    const before = try Snapshot.save(ctx);

    const ordinary = try checkTerm(try terminal.run(ctx, .{
        .resume_mode = true,
        .stages = &.{
            .{ .keys = "\x14" },
            .{ .wait_for = .{ .saw = "recent Filter:" }, .keys = "\x1b[H\r/session\r/quit\r" },
        },
    }));
    try Case.contains(ordinary, "session id=resume-child");
    try Case.contains(ordinary, "recent Filter:");
    const grouped = try run(ctx, "\r/session\r/quit\r", true);
    try Case.contains(grouped, "threaded Filter:");
    try Case.contains(grouped, "| recent-child");
    try Case.contains(grouped, "session id=resume-parent");
    const in_process = try run(ctx, "/resume\r\r/session\r/quit\r", false);
    try Case.contains(in_process, "threaded Filter:");
    try Case.contains(in_process, "Session resumed.");
    try Case.contains(in_process, "session id=resume-parent");
    const cancelled = try run(ctx, "\x03", true);
    try Case.contains(cancelled, "threaded Filter:");
    try Case.absent(cancelled, "session id=");
    for ([_][]const u8{ ordinary, grouped, in_process, cancelled }) |result| {
        try Case.absent(result, "EXCLUDED-PROJECT-HEADER");
        try Case.absent(result, "NEVER-READ-PARENT-HINT");
        try Case.absent(result, foreign);
        try Case.absent(result, outside);
    }
    try before.verify(ctx, null, true);
    try std.testing.expectEqualStrings(outside_before, try ctx.read("outside.jsonl"));
}

fn resumeUnicodeTitles(ctx: *Case) !void {
    const nonvisible = try ctx.path("CAFÉ-parent-only.jsonl");
    const Header = struct {
        type: []const u8 = "header",
        id: []const u8,
        name: []const u8,
        cwd: []const u8,
        parentSession: ?[]const u8 = null,
        next_seq: usize = 1,
    };
    const choices = [_]struct { path: []const u8, stamp: i64, header: Header }{
        .{ .path = "sessions/older.jsonl", .stamp = 10, .header = .{ .id = "unicode-older", .name = "KÉLVIN older", .cwd = ctx.root } },
        .{ .path = "sessions/newer.jsonl", .stamp = 20, .header = .{ .id = "unicode-newer", .name = "🧪 KÉLVIN current", .cwd = ctx.root } },
        .{ .path = "sessions/ordinary.jsonl", .stamp = 30, .header = .{ .id = "unicode-path-only", .name = "Ordinary unnamed label", .cwd = ctx.root, .parentSession = nonvisible } },
    };
    for (choices) |item| {
        const header = try std.json.Stringify.valueAlloc(ctx.a, item.header, .{});
        try ctx.write(item.path, try std.fmt.allocPrint(ctx.a, "{s}\n", .{header}));
        try ctx.setSeconds(item.path, 1_700_000_000 + item.stamp);
    }
    const before = try Snapshot.save(ctx);
    const recent = try run(ctx, "\x13kélvin\r/session\r/quit\r", true);
    try Case.contains(recent, "session id=unicode-newer");
    const ranked = try run(ctx, "kélvin\x13\x13\r/session\r/quit\r", true);
    try Case.contains(ranked, "match Filter:");
    try Case.contains(ranked, "session id=unicode-older");
    const interactive = try run(ctx, "/resume\rkélvin\x13\x13\r/session\r/quit\r", false);
    try Case.contains(interactive, "Session resumed.");
    try Case.contains(interactive, "session id=unicode-older");
    const ignored = try run(ctx, "\x10café-parent-only\r\x03", true);
    try Case.absent(ignored, "session id=");
    try Case.absent(ignored, "Session resumed.");
    try before.verify(ctx, null, true);
}

fn modelScopeBindings(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const map = "{\"app.models.clearAll\":\"f6\",\"app.models.enableAll\":\"f7\",\"app.models.reorderUp\":\"f8\",\"app.models.reorderDown\":\"f9\",\"app.models.toggleProvider\":\"f10\"}";
    try ctx.write("scoped-model-keymap.json", map);
    const Loopback = @import("loopback.zig");
    var fixture: Loopback = undefined;
    const endpoint = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const model = "gpt-4.1-mini";
    const out = try checkTerm(try terminal.run(ctx, .{
        .fixture_url = endpoint,
        .no_session = true,
        .flags = &.{ "--keybindings", "scoped-model-keymap.json", "--model", "gpt-4o", "--models", "gpt-4o,gpt-4.1-mini" },
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/scoped-models\r" },
            .{ .wait_for = .{ .saw = "Scope keys:" }, .keys = model },
            .{ .wait_for = .{ .saw = "Filter: " ++ model }, .keys = "\x1b[17~" },
            .{ .wait_for = .{ .saw = "[ ] openai/" ++ model }, .keys = "\x13" },
            .{ .wait_for = .{ .saw = "Cycling scope: 1 models" }, .keys = "/scoped-models\r" },
            .{ .wait_for = .{ .saw = "Scope keys:" }, .keys = model },
            .{ .wait_for = .{ .saw = "Filter: " ++ model }, .keys = "\x1b[18~" },
            .{ .wait_for = .{ .saw = "[x] openai/" ++ model }, .keys = "\x03/scoped-models\r" },
            .{ .wait_for = .{ .saw = "Scope keys:" }, .keys = model },
            .{ .wait_for = .{ .saw = "[ ] openai/" ++ model }, .keys = "\x03/quit\r" },
        },
    }));
    try Case.contains(out, "Cycling scope: 1 models");
    try Case.absent(out, "Cycling scope: 2 models");
    try Case.absent(out, "Keep at least one model");
    // Three rendered menus, and both checked appearances. The middle
    // temporary checked row was not applied by cancellation.
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out, "Scope keys:"));
    try std.testing.expect(std.mem.count(u8, out, "[ ] openai/" ++ model) >= 2);
    try Case.contains(out, "[x] openai/" ++ model);
    try std.testing.expectEqual(@as(usize, 0), (try fixture.finish()).len);
    try std.testing.expect(!(try ctx.exists("agent/settings.json")));
    try std.testing.expectEqualStrings(map, try ctx.read("scoped-model-keymap.json"));
}

fn allPickers(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--name", "archived-turn", "-p", "previous" }, .{});
    try ctx.answers(&.{ "ack-one", "ack-two", "ack-draft", "ack-final" });
    const output = try run(ctx, "\x0cMocK\r" ++ "one\rsecond\r/tree\rone\r" ++ "/fork\rseco!\x7fnd\r revised\r" ++
        "/resume\rarchived-turn\rfinal\r/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{ "one", "second" });
    const files = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 2), files.len);
    const r = try ctx.userMessages(files[0]);
    const s = try ctx.userMessages(files[1]);
    const first: []const []const u8 = &.{ "one", "second revised" };
    const second: []const []const u8 = &.{ "previous", "final" };
    if (r.len == 2 and Case.eql(r[0], "one")) {
        try Case.expectStringList(first, r);
        try Case.expectStringList(second, s);
    } else {
        try Case.expectStringList(second, r);
        try Case.expectStringList(first, s);
    }
    for ([_][]const u8{ "Select model", "Branch selected", "Session resumed" }) |text|
        try Case.contains(output, text);
}

fn recallSurvivesFailedNavigation(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.answers(&.{ "first-local-ack", "recall-after-missing", "recall-after-argument", "new-local-ack" });
    const old = "old-session-local-text";
    const fresh = "new-session-local-text";
    const output = try checkTerm(try terminal.run(ctx, .{
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = old ++ "\r" },
            .{ .wait_for = .prompt, .keys = "/resume absent-history-file.jsonl\r" },
            .{ .wait_for = .prompt, .keys = "\x1b[A\r" },
            .{ .wait_for = .prompt, .keys = "/clone --unexpected\r" },
            .{ .wait_for = .prompt, .keys = "\x1b[A\r" },
            .{ .wait_for = .prompt, .keys = "/new\r" },
            .{ .wait_for = .prompt, .keys = "\x1b[A\r" },
            .{ .wait_for = .prompt, .keys = fresh ++ "\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    }));
    try ctx.expectUsers("windows.jsonl", &.{ old, old, old });
    const paths = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 1), paths.len);
    try ctx.expectUsers(paths[0], &.{fresh});
    try Case.contains(output, "FileNotFound");
    try Case.contains(output, "Usage: /clone");
    try Case.contains(output, "recall-after-missing");
    try Case.contains(output, "recall-after-argument");
    try Case.contains(output, "new-local-ack");
}

fn checkTerm(result: anytype) ![]const u8 {
    if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
    return result.output;
}

fn stripSgr(ctx: *Case, transcript: []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < transcript.len) {
        if (std.mem.startsWith(u8, transcript[i..], "\x1b[")) {
            var end = i + 2;
            while (end < transcript.len and (std.ascii.isDigit(transcript[end]) or transcript[end] == ';')) end += 1;
            if (end < transcript.len and transcript[end] == 'm') {
                i = end + 1;
                continue;
            }
        }
        try text.append(ctx.a, transcript[i]);
        i += 1;
    }
    return text.items;
}

const progress_active = "\x1b]9;4;3\x07";
const progress_clear = "\x1b]9;4;0\x07";

fn terminalProgress(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const path = "agent/settings.json";
    const opt_out = "{\"terminal\":{\"showTerminalProgress\":false}}";
    const opt_in = "{\"terminal\":{\"showTerminalProgress\":true}}";
    const text = "local progress fixture answer";
    try ctx.answers(&.{text});

    try ctx.write(path, opt_out);
    const inactive = try checkTerm(try terminal.run(ctx, .{ .keys = "one\r/quit\r", .no_session = true }));
    try Case.contains(inactive, text);
    try Case.absent(inactive, "\x1b]9;4;");

    try ctx.write(path, opt_in);
    const active = try checkTerm(try terminal.run(ctx, .{ .keys = "one\r/quit\r", .no_session = true }));
    try Case.contains(active, text);
    // Windows ConPTY may consume the host display OSC itself; exact
    // relay bytes and their ordering are verified on POSIX terminals.
    if (comptime builtin.os.tag != .windows) {
        const begin = std.mem.indexOf(u8, active, progress_active) orelse return error.MissingFixture;
        const end = std.mem.indexOf(u8, active, progress_clear) orelse return error.MissingFixture;
        try std.testing.expect(begin < end);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, active, progress_active));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, active, progress_clear));
    }

    const plain = try ctx.pi(&.{ "--no-session", "-i" }, .{ .input = "one\n/quit\n" });
    try Case.contains(plain.stdout, text);
    try Case.absent(plain.stdout, "\x1b]9;4;");
    try std.testing.expectEqualStrings(opt_in, try ctx.read(path));
}

fn reloadTerminalProgress(ctx: *Case) !void {
    // ConPTY may consume progress OSCs, so absence there cannot prove a veto.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const profile = "agent/settings.json";
    const off = "{\"terminal\":{\"showTerminalProgress\":false},\"outputPad\":0}";
    const on = "{\"terminal\":{\"showTerminalProgress\":true},\"outputPad\":0}";
    const malformed = "{\"terminal\":{\"showTerminalProgress\":\"true\"},\"outputPad\":1}";
    const veto_on = "{\"terminal\":{\"showTerminalProgress\":true},\"outputPad\":1}";
    const baseline = "C44-WITNESS-BASELINE";
    const wrote_off = "C44-WITNESS-WROTE-OFF";
    const pending = "C44-WITNESS-PENDING";
    const disabled = "C44-WITNESS-DISABLED";
    const wrote_bad = "C44-WITNESS-WROTE-BAD";
    const retained = "C44-WITNESS-RETAINED";
    const wrote_on = "C44-WITNESS-WROTE-ON";
    const restored = "C44-WITNESS-RESTORED";
    const veto_baseline = "C44-VETO-BASELINE";
    const veto_write = "C44-VETO-WROTE-ON";
    const veto_later = "C44-VETO-LATER";
    const ignored_project = "Project resources: ignored.";
    const reloaded = "Reloaded:";

    const fixture = struct {
        const Stage = @import("terminal_drive.zig").Stage;
        const status = "session entries";
        const prompt = "> ";
        const prefix = "\x1b]9;4;";
        const Turn = struct {
            keys: []const u8,
            marker: []const u8,
            active: bool = false,
            padded: ?bool = null,
        };

        fn reply(c: *Case, line: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{ .content = line }, .{}));
        }

        fn writeProfile(c: *Case, id: []const u8, document: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{ .tool_calls = .{
                .{ .id = id, .name = "write", .arguments = .{ .path = "agent/settings.json", .content = document } },
            } }, .{}));
        }

        fn beforeNextStatus(remaining: *[]const u8) ![]const u8 {
            const at = std.mem.indexOf(u8, remaining.*, status) orelse return error.MissingFixture;
            const prior = remaining.*[0..at];
            remaining.* = remaining.*[at + status.len ..];
            return prior;
        }

        fn afterPrompt(frame: []const u8) ![]const u8 {
            const at = std.mem.indexOf(u8, frame, prompt) orelse return error.MissingFixture;
            try Case.absent(frame[0..at], prefix);
            return frame[at + prompt.len ..];
        }

        fn checkFrame(frame: []const u8, marker: []const u8, active: bool, padded: ?bool) !void {
            const at = std.mem.indexOf(u8, frame, marker) orelse return error.MissingFixture;
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame, marker));
            try std.testing.expectEqual(@as(usize, if (active) 2 else 0), std.mem.count(u8, frame, prefix));
            if (active) {
                const begin = std.mem.indexOf(u8, frame[0..at], progress_active) orelse return error.MissingFixture;
                const clear = std.mem.indexOf(u8, frame[0..at], progress_clear) orelse return error.MissingFixture;
                try std.testing.expect(begin < clear);
            }
            if (padded) |expected| {
                try std.testing.expectEqual(expected, at > 0 and frame[at - 1] == ' ');
                const rest = frame[at + marker.len ..];
                try std.testing.expect(if (expected)
                    std.mem.startsWith(u8, rest, " \n") or std.mem.startsWith(u8, rest, " \r\n")
                else
                    std.mem.startsWith(u8, rest, "\n") or std.mem.startsWith(u8, rest, "\r\n"));
            }
        }

        fn drive(c: *Case, startup_key: []const u8, startup_reply: []const u8, startup_active: bool, comptime turns: []const Turn) !void {
            var stages: [turns.len + 1]Stage = undefined;
            for (turns, 0..) |turn, i| stages[i] = .{
                .wait_for = if (i == 0) .initial else .prompt,
                .keys = turn.keys,
            };
            stages[turns.len] = .{ .wait_for = .prompt, .keys = "/quit\r" };
            const output = try checkTerm(try terminal.run(c, .{
                .no_session = true,
                .flags = &.{ "--tools", "write", startup_key },
                .timeout_ms = 19000,
                .stages = &stages,
            }));
            // Each stock prompt gate requires a fresh status and actual raw mode.
            // The next status then bounds the complete submitted command's output.
            var remaining = output;
            const opening = try beforeNextStatus(&remaining);
            try Case.contains(opening, "\x1b[?1049h");
            try Case.contains(opening, "\x1b[?2004h");
            try checkFrame(opening, startup_reply, startup_active, false);
            for (turns) |turn| {
                const frame = try afterPrompt(try beforeNextStatus(&remaining));
                try checkFrame(frame, turn.marker, turn.active, turn.padded);
            }
            try Case.absent(remaining, status);
            const closing = try afterPrompt(remaining);
            try Case.absent(closing, prefix);
            try Case.contains(closing, "\x1b[?1049l");
            try Case.contains(closing, "\x1b[?2004l");
        }
    };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(profile, on);
    try ctx.answersValue([_]Case.Json{
        try fixture.reply(ctx, baseline),
        try fixture.writeProfile(ctx, "progress-off", off),
        try fixture.reply(ctx, wrote_off),
        try fixture.reply(ctx, pending),
        try fixture.reply(ctx, disabled),
        try fixture.writeProfile(ctx, "progress-malformed", malformed),
        try fixture.reply(ctx, wrote_bad),
        try fixture.reply(ctx, retained),
        try fixture.writeProfile(ctx, "progress-on", on),
        try fixture.reply(ctx, wrote_on),
        try fixture.reply(ctx, restored),
    });
    try fixture.drive(ctx, "start with progress enabled", baseline, true, &.{
        .{ .keys = "/trust\r", .marker = ignored_project },
        .{ .keys = "write the disabled profile\r", .marker = wrote_off, .active = true },
        .{ .keys = "observe before committing\r", .marker = pending, .active = true },
        .{ .keys = "/reload\r", .marker = reloaded },
        .{ .keys = "observe the disabled turn\r", .marker = disabled },
        .{ .keys = "write the malformed profile\r", .marker = wrote_bad },
        .{ .keys = "/reload\r", .marker = reloaded },
        // The independent padding marker proves the malformed document was
        // actually committed; a scripted writer reply alone cannot prove it.
        .{ .keys = "observe the last good turn\r", .marker = retained, .padded = true },
        .{ .keys = "write the enabled profile\r", .marker = wrote_on },
        .{ .keys = "/reload\r", .marker = reloaded },
        .{ .keys = "observe the restored turn\r", .marker = restored, .active = true, .padded = false },
    });
    try std.testing.expectEqualStrings(on, try ctx.read(profile));

    try ctx.write(profile, off);
    try ctx.answersValue([_]Case.Json{
        try fixture.reply(ctx, veto_baseline),
        try fixture.writeProfile(ctx, "progress-veto", veto_on),
        try fixture.reply(ctx, veto_write),
        try fixture.reply(ctx, veto_later),
    });
    try fixture.drive(ctx, "start with progress disabled", veto_baseline, false, &.{
        .{ .keys = "/trust\r", .marker = ignored_project },
        .{ .keys = "write an enabled startup veto fixture\r", .marker = veto_write },
        .{ .keys = "/reload\r", .marker = reloaded },
        .{ .keys = "observe the startup veto\r", .marker = veto_later, .padded = true },
    });
    try std.testing.expectEqualStrings(veto_on, try ctx.read(profile));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn reloadCollapseChangelog(ctx: *Case) !void {
    // Use an actual raw prompt boundary and wire lines. ConPTY's display
    // deltas need not reproduce repeated literal frames or screen controls.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const profile = "agent/settings.json";
    const off = "{\"collapseChangelog\":false,\"outputPad\":0}";
    const on = "{\"collapseChangelog\":true,\"outputPad\":0}";
    const malformed = "{\"collapseChangelog\":\"false\",\"outputPad\":1}";
    const trusted_on = "{\"collapseChangelog\":true,\"outputPad\":1}";
    const owner_archive = "owner-changelog-reload.jsonl";
    const trusted_archive = "trusted-changelog-reload.jsonl";
    const wrote_on = "C73-OWNER-WROTE-ON";
    const wrote_bad = "C73-OWNER-WROTE-MALFORMED";
    const committed_bad = "C73-OWNER-COMMITTED-MALFORMED";
    const wrote_off = "C73-OWNER-WROTE-OFF";
    const wrote_trusted = "C73-TRUSTED-WROTE-ON";
    const committed_trusted = "C73-TRUSTED-COMMITTED-ON";

    const Witness = struct {
        const Stage = @import("terminal_drive.zig").Stage;
        const status = " session entries";
        const prompt = "> ";
        const expanded_heading = "pi-zig changelog (summary):";
        const compact_heading = "pi-zig releases:";
        const compact_line = compact_heading ++ " Unreleased (parity work), 0.2.0 (native client), 0.1.0 (initial agent).";
        const Expected = union(enum) {
            expanded,
            compact,
            receipt: []const u8,
            reply: struct { marker: []const u8, padded: bool },
        };
        const Step = struct { keys: []const u8, expected: Expected };

        fn reply(c: *Case, marker: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{ .content = marker }, .{}));
        }

        fn writeProfile(c: *Case, id: []const u8, document: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{ .tool_calls = .{
                .{ .id = id, .name = "write", .arguments = .{ .path = "agent/settings.json", .content = document } },
            } }, .{}));
        }

        fn beforeStatus(remaining: *[]const u8) ![]const u8 {
            const at = std.mem.indexOf(u8, remaining.*, status) orelse return error.MissingFixture;
            const prior = remaining.*[0..at];
            remaining.* = remaining.*[at + status.len ..];
            return prior;
        }

        fn afterPrompt(frame: []const u8) ![]const u8 {
            const at = std.mem.indexOf(u8, frame, prompt) orelse return error.MissingFixture;
            try noChangelog(frame[0..at]);
            return frame[at + prompt.len ..];
        }

        fn noChangelog(frame: []const u8) !void {
            try Case.absent(frame, expanded_heading);
            try Case.absent(frame, compact_heading);
        }

        fn expandedWire(comptime eol: []const u8) []const u8 {
            return expanded_heading ++ eol ++
                "  Unreleased - branch labels, Pi exchange, context estimates, streaming, RPC, native SDK" ++ eol ++
                "  0.2.0 - multiple providers, 7 tools, sessions, skills and modes" ++ eol ++
                "  0.1.0 — minimal agent loop" ++ eol;
        }

        fn completeWire(frame: []const u8, lf: []const u8, crlf: []const u8) !void {
            if (std.mem.indexOf(u8, frame, lf) == null and std.mem.indexOf(u8, frame, crlf) == null)
                return error.MissingCompleteChangelogFrame;
        }

        fn checkFrame(frame: []const u8, expected: Expected) !void {
            switch (expected) {
                .expanded => {
                    try completeWire(frame, expandedWire("\n"), expandedWire("\r\n"));
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame, expanded_heading));
                    try Case.absent(frame, compact_heading);
                },
                .compact => {
                    try completeWire(frame, compact_line ++ "\n", compact_line ++ "\r\n");
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame, compact_heading));
                    try Case.absent(frame, expanded_heading);
                },
                .receipt => |marker| {
                    try noChangelog(frame);
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame, marker));
                },
                .reply => |item| {
                    try noChangelog(frame);
                    const at = std.mem.indexOf(u8, frame, item.marker) orelse return error.MissingFixture;
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame, item.marker));
                    try std.testing.expectEqual(item.padded, at > 0 and frame[at - 1] == ' ');
                    const rest = frame[at + item.marker.len ..];
                    try std.testing.expect(if (item.padded)
                        std.mem.startsWith(u8, rest, " \n") or std.mem.startsWith(u8, rest, " \r\n")
                    else
                        std.mem.startsWith(u8, rest, "\n") or std.mem.startsWith(u8, rest, "\r\n"));
                },
            }
        }

        fn drive(c: *Case, archive: []const u8, trusted: bool, comptime steps: []const Step) !void {
            var stages: [steps.len + 1]Stage = undefined;
            for (steps, 0..) |step, i| stages[i] = .{
                .wait_for = if (i == 0) .initial else .prompt,
                .keys = step.keys,
            };
            stages[steps.len] = .{ .wait_for = .prompt, .keys = "/quit\r" };
            const output = try checkTerm(try terminal.run(c, .{
                .session = archive,
                .flags = if (trusted) &.{ "--approve", "--tools", "write" } else &.{ "--tools", "write" },
                .timeout_ms = 19000,
                .stages = &stages,
            }));

            // Stock gates require a fresh status, actual raw mode and a full
            // prompt before writing each key sequence. The next status bounds
            // the completed command so an earlier identical title cannot pass.
            var remaining = output;
            const opening = try beforeStatus(&remaining);
            try noChangelog(opening);
            try Case.contains(opening, "\x1b[?1049h");
            try Case.contains(opening, "\x1b[?2004h");
            for (steps) |step| try checkFrame(try afterPrompt(try beforeStatus(&remaining)), step.expected);
            try Case.absent(remaining, status);
            const closing = try afterPrompt(remaining);
            try noChangelog(closing);
            const screen_off = "\x1b[?1049l";
            const paste_off = "\x1b[?2004l";
            const left_screen = std.mem.indexOf(u8, closing, screen_off) orelse return error.ScreenNotRestored;
            const left_paste = std.mem.indexOf(u8, closing, paste_off) orelse return error.PasteNotRestored;
            try std.testing.expect(left_screen < left_paste);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, screen_off));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, paste_off));
        }
    };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(profile, off);
    try ctx.answersValue([_]Case.Json{
        try Witness.writeProfile(ctx, "changelog-owner-on", on),
        try Witness.reply(ctx, wrote_on),
        try Witness.writeProfile(ctx, "changelog-owner-malformed", malformed),
        try Witness.reply(ctx, wrote_bad),
        try Witness.reply(ctx, committed_bad),
        try Witness.writeProfile(ctx, "changelog-owner-off", off),
        try Witness.reply(ctx, wrote_off),
    });
    try Witness.drive(ctx, owner_archive, false, &.{
        .{ .keys = "/trust\r", .expected = .{ .receipt = "Project resources: ignored." } },
        .{ .keys = "/changelog\r", .expected = .expanded },
        .{ .keys = "write valid owner changelog true\r", .expected = .{ .reply = .{ .marker = wrote_on, .padded = false } } },
        .{ .keys = "/changelog\r", .expected = .expanded },
        .{ .keys = "/reload\r", .expected = .{ .receipt = "Reloaded:" } },
        .{ .keys = "/changelog\r", .expected = .compact },
        .{ .keys = "write malformed owner changelog field\r", .expected = .{ .reply = .{ .marker = wrote_bad, .padded = false } } },
        .{ .keys = "/reload\r", .expected = .{ .receipt = "Reloaded:" } },
        .{ .keys = "/changelog\r", .expected = .compact },
        // Padding changed only in the malformed document. This later raw
        // reply proves that document committed, not just that a tool replied.
        .{ .keys = "observe malformed document commit\r", .expected = .{ .reply = .{ .marker = committed_bad, .padded = true } } },
        .{ .keys = "write valid owner changelog false\r", .expected = .{ .reply = .{ .marker = wrote_off, .padded = true } } },
        .{ .keys = "/reload\r", .expected = .{ .receipt = "Reloaded:" } },
        .{ .keys = "/changelog\r", .expected = .expanded },
    });
    try ctx.expectUsers(owner_archive, &.{
        "write valid owner changelog true",
        "write malformed owner changelog field",
        "observe malformed document commit",
        "write valid owner changelog false",
    });
    try std.testing.expectEqualStrings(off, try ctx.read(profile));
    const owner_after = try ctx.read(owner_archive);

    try ctx.answersValue([_]Case.Json{
        try Witness.writeProfile(ctx, "changelog-trusted-on", trusted_on),
        try Witness.reply(ctx, wrote_trusted),
        try Witness.reply(ctx, committed_trusted),
    });
    try Witness.drive(ctx, trusted_archive, true, &.{
        .{ .keys = "/trust\r", .expected = .{ .receipt = "Project resources: approved for this run." } },
        .{ .keys = "/changelog\r", .expected = .expanded },
        .{ .keys = "write valid trusted-arm owner change\r", .expected = .{ .reply = .{ .marker = wrote_trusted, .padded = false } } },
        .{ .keys = "/reload\r", .expected = .{ .receipt = "Reloaded:" } },
        .{ .keys = "observe trusted document commit\r", .expected = .{ .reply = .{ .marker = committed_trusted, .padded = true } } },
        .{ .keys = "/changelog\r", .expected = .expanded },
    });
    try ctx.expectUsers(trusted_archive, &.{ "write valid trusted-arm owner change", "observe trusted document commit" });
    try std.testing.expectEqualStrings(trusted_on, try ctx.read(profile));
    try std.testing.expectEqualStrings(owner_after, try ctx.read(owner_archive));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn resumeNativeOriginProgramStatus(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const Stage = @import("terminal_drive.zig").Stage;
    const NativeHeader = struct {
        type: []const u8 = "header",
        id: []const u8,
        name: []const u8,
        cwd: []const u8,
        next_seq: usize = 1,
    };
    const ForeignHeader = struct {
        type: []const u8 = "session",
        version: usize = 3,
        id: []const u8,
        name: []const u8,
        cwd: []const u8,
    };
    const native_path = "sessions/status-native-target.jsonl";
    const native_id = "status-native-target";
    const foreign_direct_path = "sessions/status-pi-direct.jsonl";
    const foreign_direct_id = "status-pi-direct";
    const foreign_picker_path = "sessions/status-pi-picker.jsonl";
    const foreign_picker_id = "status-pi-picker";
    const native_row =
        \\{ "type": "message", "id": "native-tip", "parentId": null, "role": "user", "content": "native saved target" }
    ;
    const foreign_row =
        \\{ "type": "message", "id": "foreign-tip", "parentId": null, "message": {"role": "user", "content": "original foreign saved target"} }
    ;
    const native_head = try std.json.Stringify.valueAlloc(ctx.a, NativeHeader{
        .id = native_id,
        .name = native_id,
        .cwd = ctx.root,
        .next_seq = 2,
    }, .{});
    const direct_head = try std.json.Stringify.valueAlloc(ctx.a, ForeignHeader{
        .id = foreign_direct_id,
        .name = foreign_direct_id,
        .cwd = ctx.root,
    }, .{});
    const picker_head = try std.json.Stringify.valueAlloc(ctx.a, ForeignHeader{
        .id = foreign_picker_id,
        .name = foreign_picker_id,
        .cwd = ctx.root,
    }, .{});
    const native_bytes = try std.fmt.allocPrint(ctx.a, "{s}\n{s}\n", .{ native_head, native_row });
    const foreign_direct_bytes = try std.fmt.allocPrint(ctx.a, "{s}\n{s}\n", .{ direct_head, foreign_row });
    const foreign_picker_bytes = try std.fmt.allocPrint(ctx.a, "{s}\n{s}\n", .{ picker_head, foreign_row });
    try ctx.write(native_path, native_bytes);
    try ctx.write(foreign_direct_path, foreign_direct_bytes);
    try ctx.write(foreign_picker_path, foreign_picker_bytes);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const prefix = "\x1b]7501;";
    const idle = "\x1b]7501;state=idle:app=pi\x1b\\";
    const working = "\x1b]7501;state=working:app=pi\x1b\\";
    const done = "\x1b]7501;state=done:app=pi\x1b\\";
    const clear = "\x1b]7501;state=clear:app=pi\x1b\\";
    const draft = "private settled resume source prompt";
    const answer = "private settled resume source reply";
    const Route = enum { direct_id, direct_path, picker_native, direct_foreign, picker_foreign, direct_same, picker_same, picker_cancel, missing, disabled };
    for ([_]Route{ .direct_id, .direct_path, .picker_native, .direct_foreign, .picker_foreign, .direct_same, .picker_same, .picker_cancel, .missing, .disabled }, 0..) |route, i| {
        const origin_id = try std.fmt.allocPrint(ctx.a, "status-resume-origin-{d}", .{i});
        const origin_path = try std.fmt.allocPrint(ctx.a, "sessions/{s}.jsonl", .{origin_id});
        const origin_header = try std.json.Stringify.valueAlloc(ctx.a, NativeHeader{
            .id = origin_id,
            .name = origin_id,
            .cwd = ctx.root,
        }, .{});
        try ctx.write(origin_path, try std.fmt.allocPrint(ctx.a, "{s}\n", .{origin_header}));
        const before_files = (try ctx.sessionFiles()).len;
        try ctx.answers(&.{answer});
        const enabled = route != .disabled;
        try ctx.env.put("PI_PROGRAM_STATUS", if (enabled) "1" else "0");
        var stages: [6]Stage = undefined;
        stages[0] = .{ .keys = draft ++ "\r" };
        const uses_picker = switch (route) {
            .picker_native, .picker_foreign, .picker_same, .picker_cancel => true,
            else => false,
        };
        const stage_count: usize = if (uses_picker) count: {
            stages[1] = .{ .wait_for = .prompt, .keys = "/resume\r" };
            if (route == .picker_cancel) {
                stages[2] = .{ .wait_for = .{ .saw = "Resume a saved session" }, .keys = "\x03" };
                stages[3] = .{ .wait_for = .prompt, .keys = "/session\r" };
                stages[4] = .{ .wait_for = .{ .saw = "session id=" }, .keys = "/quit\r" };
                break :count 5;
            }
            const query = switch (route) {
                .picker_native => native_id,
                .picker_foreign => foreign_picker_id,
                .picker_same => origin_id,
                else => unreachable,
            };
            stages[2] = .{ .wait_for = .{ .saw = "Resume a saved session" }, .keys = query };
            stages[3] = .{ .wait_for = .{ .saw = try std.fmt.allocPrint(ctx.a, "Filter: {s}", .{query}) }, .keys = "\r" };
            stages[4] = .{ .wait_for = .{ .saw = "Session resumed." }, .keys = "/session\r" };
            stages[5] = .{ .wait_for = .{ .saw = "session id=" }, .keys = "/quit\r" };
            break :count 6;
        } else count: {
            const command: []const u8 = switch (route) {
                .direct_id, .disabled => "/resume " ++ native_id ++ "\r",
                .direct_path => "/resume " ++ native_path ++ "\r",
                .direct_foreign => "/resume " ++ foreign_direct_path ++ "\r",
                .direct_same => try std.fmt.allocPrint(ctx.a, "/resume {s}\r", .{origin_id}),
                .missing => "/resume missing-status-session.jsonl\r",
                else => unreachable,
            };
            stages[1] = .{ .wait_for = .prompt, .keys = command };
            stages[2] = .{ .wait_for = .{ .saw = if (route == .missing) "FileNotFound" else "Session resumed." }, .keys = "/session\r" };
            stages[3] = .{ .wait_for = .{ .saw = "session id=" }, .keys = "/quit\r" };
            break :count 4;
        };
        const output = try checkTerm(try terminal.run(ctx, .{ .session = origin_path, .flags = &.{"--no-tools"}, .stages = stages[0..stage_count] }));
        try Case.contains(output, answer);
        const native_target = route == .direct_id or route == .direct_path or route == .picker_native or route == .disabled;
        const converted = route == .direct_foreign or route == .picker_foreign;
        const info = std.mem.indexOf(u8, output, "session id=") orelse return error.MissingFixture;
        const id_start = info + "session id=".len;
        const id_end = id_start + (std.mem.indexOfScalar(u8, output[id_start..], ' ') orelse return error.MissingFixture);
        const active_id = output[id_start..id_end];
        if (native_target) {
            try t.expectEqualStrings(native_id, active_id);
            try Case.contains(output[info..], "messages=1 tip=native-tip");
        } else if (converted) {
            try t.expectEqual(@as(usize, 36), active_id.len);
            try t.expect(!std.mem.eql(u8, active_id, origin_id) and !std.mem.eql(u8, active_id, foreign_direct_id) and !std.mem.eql(u8, active_id, foreign_picker_id));
            for (active_id, 0..) |ch, j| {
                if (j == 8 or j == 13 or j == 18 or j == 23) {
                    try t.expectEqual(@as(u8, '-'), ch);
                } else try t.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
            }
            try Case.contains(output[info..], "messages=1 tip=foreign-tip");
        } else {
            try t.expectEqualStrings(origin_id, active_id);
            try Case.contains(output[info..], "messages=2");
        }
        try ctx.expectUsers(origin_path, &.{draft});
        try Case.contains(try ctx.read(origin_path), answer);
        try t.expectEqualStrings(native_bytes, try ctx.read(native_path));
        try t.expectEqualStrings(foreign_direct_bytes, try ctx.read(foreign_direct_path));
        try t.expectEqualStrings(foreign_picker_bytes, try ctx.read(foreign_picker_path));
        try t.expectEqual(before_files + @as(usize, @intFromBool(converted)), (try ctx.sessionFiles()).len);
        if (!enabled) {
            try Case.absent(output, prefix);
        } else {
            const opened = std.mem.indexOf(u8, output, idle) orelse return error.MissingFixture;
            const began = std.mem.indexOfPos(u8, output, opened + idle.len, working) orelse return error.MissingFixture;
            const settled = std.mem.indexOfPos(u8, output, began + working.len, done) orelse return error.MissingFixture;
            const finished = std.mem.indexOfPos(u8, output, info, clear) orelse return error.MissingFixture;
            try t.expect(opened < began and began < settled and settled < info and info < finished);
            if (native_target) {
                const notice = std.mem.indexOfPos(u8, output, settled + done.len, "Session resumed.") orelse return error.MissingFixture;
                const reset = std.mem.indexOfPos(u8, output, notice, idle) orelse return error.MissingFixture;
                try t.expect(settled < notice and notice < reset and reset < info);
                try t.expectEqual(@as(usize, 5), std.mem.count(u8, output, prefix));
            } else {
                try t.expect(std.mem.indexOfPos(u8, output, settled + done.len, idle) == null);
                try t.expectEqual(@as(usize, 4), std.mem.count(u8, output, prefix));
            }
            try Case.absent(output, ":msg=");
            try Case.absent(output, ":title=");
            try Case.absent(output, "\x1b]7501;?");
        }
    }
}

fn pickerProgramStatus(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const original = "{\"quietStartup\":false}";
    try ctx.write("agent/settings.json", original);
    const question = "\x1b]7501;state=blocked:kind=question:app=pi\x1b\\";
    const permission = "\x1b]7501;state=blocked:kind=permission:app=pi\x1b\\";
    const idle = "\x1b]7501;state=idle:app=pi\x1b\\";
    const stages: []const @import("terminal_drive.zig").Stage = &.{
        .{ .keys = "/settings\r" },
        .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\x1b[A\r" },
        .{ .wait_for = .{ .saw = "Display defaults (user profile)" }, .keys = "condensed changelog\r" },
        .{ .wait_for = .{ .saw = "Choose default: Condensed changelog" }, .keys = "on\r" },
        .{ .wait_for = .{ .saw = "Save Condensed changelog: On?" }, .keys = "\r" },
        .{ .wait_for = .{ .saw = "Profile unchanged." }, .keys = "/quit\r" },
    };
    for ([_]bool{ false, true }) |enabled| {
        try ctx.env.put("PI_PROGRAM_STATUS", if (enabled) "1" else "0");
        const output = try checkTerm(try terminal.run(ctx, .{ .no_session = true, .stages = stages }));
        try Case.contains(output, "Profile unchanged.");
        try std.testing.expectEqualStrings(original, try ctx.read("agent/settings.json"));
        if (!enabled) try Case.absent(output, "\x1b]7501;");
        if (enabled and builtin.os.tag != .windows) {
            try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, output, question));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, permission));
            try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, output, idle));
            const permit = std.mem.indexOf(u8, output, permission) orelse return error.MissingFixture;
            const reset = std.mem.indexOfPos(u8, output, permit + permission.len, idle) orelse return error.MissingFixture;
            const unchanged = std.mem.indexOfPos(u8, output, permit + permission.len, "Profile unchanged.") orelse return error.MissingFixture;
            try std.testing.expect(permit < reset and reset < unchanged);
            try Case.absent(output, ":msg=");
            try Case.absent(output, ":title=");
            try Case.absent(output, "\x1b]7501;?");
        }
    }
}

fn pickerRestoresSettledProgramStatus(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const original = "{\"quietStartup\":false}";
    const success_prompt = "private settled success fixture prompt";
    const failed_prompt = "private settled failure fixture prompt";
    const answer = "private settled fixture answer";
    const marker = "\x1b]7501;";
    const end = "\x1b\\";
    const idle = marker ++ "state=idle:app=pi" ++ end;
    const failed = marker ++ "state=error:app=pi" ++ end;
    const runtime = "Runtime settings (this process only)";
    const display = "Display defaults (user profile)";
    const choice = "Choose default: Condensed changelog";
    const permission = "Save Condensed changelog: On?";
    try ctx.write("agent/settings.json", original);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");

    const Stage = @import("terminal_drive.zig").Stage;
    for ([_]bool{ true, false }) |enabled| {
        try ctx.env.put("PI_PROGRAM_STATUS", if (enabled) "1" else "0");
        const replies = [_]Endpoint.Reply{
            .{
                .content_type = "text/event-stream",
                .body = "data: {\"choices\":[{\"delta\":{\"content\":\"" ++ answer ++ "\"},\"finish_reason\":\"stop\"}]}\r\n\r\ndata: [DONE]\r\n\r\n",
            },
            .{ .status = 401, .body = "{\"error\":{\"message\":\"private settled fixture refusal\"}}" },
        };
        var server: Endpoint = undefined;
        const url = try server.create(ctx, &replies);
        defer server.destroy();
        const stages: []const Stage = &.{
            .{ .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = runtime }, .keys = "\x03" },
            .{ .wait_for = if (enabled) .{ .saw = idle } else .prompt, .keys = success_prompt ++ "\r" },
            .{ .wait_for = .{ .saw = answer }, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = runtime }, .keys = "\x1b[A\x1b[A\r" },
            .{ .wait_for = .{ .saw = display }, .keys = "condensed changelog\r" },
            .{ .wait_for = .{ .saw = choice }, .keys = "on\r" },
            .{ .wait_for = .{ .saw = permission }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "Profile unchanged." }, .keys = failed_prompt ++ "\r" },
            .{ .wait_for = .{ .saw = "Turn failed:" }, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = runtime }, .keys = "\x03" },
            .{ .wait_for = if (enabled) .{ .saw = failed } else .prompt, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = runtime }, .keys = "\x1b[A\x1b[A\r" },
            .{ .wait_for = .{ .saw = display }, .keys = "condensed changelog\r" },
            .{ .wait_for = .{ .saw = choice }, .keys = "on\r" },
            .{ .wait_for = .{ .saw = permission }, .keys = "\x03" },
            .{ .wait_for = if (enabled) .{ .saw = failed } else .prompt, .keys = "/quit\r" },
        };
        const output = try checkTerm(try terminal.run(ctx, .{
            .no_session = true,
            .fixture_url = url,
            .flags = &.{"--no-tools"},
            .force_stream = true,
            .timeout_ms = 22000,
            .stages = stages,
        }));
        try Case.contains(output, answer);
        try Case.contains(output, "Turn failed:");
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, output, "Profile unchanged."));
        try t.expectEqualStrings(original, try ctx.read("agent/settings.json"));
        const requests = try server.finish();
        try t.expectEqual(@as(usize, 2), requests.len);
        try Case.contains(requests[0].bytes, success_prompt);
        try Case.contains(requests[1].bytes, failed_prompt);
        try t.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
        if (!enabled) {
            try Case.absent(output, marker);
            continue;
        }
        const expected = [_][]const u8{
            "state=idle:app=pi",
            "state=blocked:kind=question:app=pi",
            "state=idle:app=pi",
            "state=working:app=pi",
            "state=done:app=pi",
            "state=blocked:kind=question:app=pi",
            "state=done:app=pi",
            "state=blocked:kind=question:app=pi",
            "state=done:app=pi",
            "state=blocked:kind=question:app=pi",
            "state=done:app=pi",
            "state=blocked:kind=permission:app=pi",
            "state=done:app=pi",
            "state=working:app=pi",
            "state=error:app=pi",
            "state=blocked:kind=question:app=pi",
            "state=error:app=pi",
            "state=blocked:kind=question:app=pi",
            "state=error:app=pi",
            "state=blocked:kind=question:app=pi",
            "state=error:app=pi",
            "state=blocked:kind=question:app=pi",
            "state=error:app=pi",
            "state=blocked:kind=permission:app=pi",
            "state=error:app=pi",
            "state=clear:app=pi",
        };
        var reports = std.mem.splitSequence(u8, output, marker);
        _ = reports.next();
        for (expected) |state| {
            const report = reports.next() orelse return error.MissingFixture;
            const last = std.mem.indexOf(u8, report, end) orelse return error.MissingFixture;
            try t.expectEqualStrings(state, report[0..last]);
        }
        try t.expect(reports.next() == null);
    }
}

fn cloneForkProgramStatus(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const Stage = @import("terminal_drive.zig").Stage;
    const marker = "\x1b]7501;";
    const end = "\x1b\\";
    const idle = "state=idle:app=pi";
    const working = "state=working:app=pi";
    const done = "state=done:app=pi";
    const failed = "state=error:app=pi";
    const blocked = "state=blocked:kind=question:app=pi";
    const clear = "state=clear:app=pi";
    const prompt = "private derived status fixture prompt";
    const answer = "private derived status fixture response";
    const root_user = "fictional retained root question";
    const root_reply = "fictional retained root answer";
    const query = "status-fork-selection-7A2C";
    const tail_marker = "STATUS-FORK-LITERAL-TAIL-8B1E";
    const literal_draft = "/quit " ++ query ++ (" " ** 260) ++ "\n" ++ tail_marker;
    const quoted_draft = try std.json.Stringify.valueAlloc(ctx.a, literal_draft, .{});
    const blocker = "status-derived-blocked-directory";
    const blocker_bytes = "fictional regular file, not a session directory\n";
    const profile = "{\"showHardwareCursor\":true}";
    try ctx.write(blocker, blocker_bytes);
    try ctx.write("agent/settings.json", profile);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");

    const Scenario = struct {
        fork_picker: bool = false,
        clone_all: bool = false,
        error_turn: bool = false,
        cancel: bool = false,
        failed_save: bool = false,
        enabled: bool = true,
    };
    for ([_]Scenario{
        .{},
        .{ .clone_all = true, .error_turn = true },
        .{ .fork_picker = true },
        .{ .fork_picker = true, .error_turn = true },
        .{ .fork_picker = true, .cancel = true },
        .{ .fork_picker = true, .error_turn = true, .cancel = true },
        .{ .failed_save = true },
        .{ .fork_picker = true, .error_turn = true, .failed_save = true },
        .{ .enabled = false },
        .{ .fork_picker = true, .enabled = false },
    }, 0..) |arm, index| {
        const origin_id = try std.fmt.allocPrint(ctx.a, "derived-status-origin-{d}", .{index});
        const archive = try std.fmt.allocPrint(ctx.a, "{s}.jsonl", .{origin_id});
        const source = try std.fmt.allocPrint(
            ctx.a,
            "{{ \"type\": \"header\", \"id\": \"{s}\", \"cwd\": \".\", \"tipId\": \"old-reply\", \"next_seq\": 5 }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"root-user\", \"parentId\": null, \"role\": \"user\", \"content\": \"" ++ root_user ++ "\" }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"root-reply\", \"parentId\": \"root-user\", \"role\": \"assistant\", \"content\": \"" ++ root_reply ++ "\" }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"old-user\", \"parentId\": \"root-reply\", \"role\": \"user\", \"content\": {s} }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"old-reply\", \"parentId\": \"old-user\", \"role\": \"assistant\", \"content\": \"fictional prior active answer\" }}\n",
            .{ origin_id, quoted_draft },
        );
        try ctx.write(archive, source);
        try ctx.env.put("PI_PROGRAM_STATUS", if (arm.enabled) "1" else "0");
        const before_files = (try ctx.sessionFiles()).len;
        const replies = [_]Endpoint.Reply{if (arm.error_turn)
            .{ .status = 401, .body = "{\"error\":{\"message\":\"private derived fixture refusal\"}}" }
        else
            .{ .content_type = "text/event-stream", .body = "data: {\"choices\":[{\"delta\":{\"content\":\"" ++ answer ++ "\"},\"finish_reason\":\"stop\"}]}\r\n\r\ndata: [DONE]\r\n\r\n" }};
        var server: Endpoint = undefined;
        const url = try server.create(ctx, &replies);
        defer server.destroy();

        var stages: std.ArrayList(Stage) = .empty;
        defer stages.deinit(ctx.a);
        try stages.append(ctx.a, .{ .keys = prompt ++ "\r" });
        const command = if (arm.fork_picker) "/fork\r" else if (arm.clone_all) "/clone --all-branches\r" else "/clone\r";
        try stages.append(ctx.a, .{ .wait_for = .prompt, .keys = command });
        if (arm.fork_picker) {
            try stages.appendSlice(ctx.a, &.{
                .{ .wait_for = .{ .saw = "Fork before a user turn and edit its text" }, .keys = query },
                .{ .wait_for = .{ .saw = "[1/1] Filter: " ++ query }, .keys = if (arm.cancel) "\x03" else "\r" },
            });
            if (!arm.cancel and !arm.failed_save) {
                // The suffix beyond the old 256-byte label cannot come from
                // the picker. Discard only after the real literal editor paints it.
                try stages.append(ctx.a, .{ .wait_for = .{ .saw = tail_marker }, .keys = "\x03" });
            }
        }
        try stages.appendSlice(ctx.a, &.{
            .{ .wait_for = .prompt, .keys = "/session\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        });
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .fixture_url = url,
            .force_stream = true,
            .flags = if (arm.failed_save) &.{ "--no-tools", "--session-dir", blocker } else &.{"--no-tools"},
            .stages = stages.items,
            .timeout_ms = 18000,
            .report_timeout_state = true,
        }));
        if (arm.error_turn) try Case.contains(output, "Turn failed:") else try Case.contains(output, answer);
        const succeeded = !arm.cancel and !arm.failed_save;
        const notice = if (arm.fork_picker) "Forked. Edit the literal draft; Enter sends, Ctrl+C discards." else "Session cloned.";
        const info = std.mem.indexOf(u8, output, "session id=") orelse return error.MissingFixture;
        const id_start = info + "session id=".len;
        const id_end = id_start + (std.mem.indexOfScalar(u8, output[id_start..], ' ') orelse return error.MissingFixture);
        const active_id = output[id_start..id_end];
        if (succeeded) {
            try Case.contains(output, notice);
            try t.expectEqual(@as(usize, 36), active_id.len);
            try t.expect(!std.mem.eql(u8, origin_id, active_id));
            for (active_id, 0..) |ch, i| {
                if (i == 8 or i == 13 or i == 18 or i == 23) try t.expectEqual(@as(u8, '-'), ch) else try t.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
            }
            const child_path = try std.fmt.allocPrint(ctx.a, "sessions/{s}.jsonl", .{active_id});
            const child = try ctx.jsonLines(try ctx.read(child_path));
            try t.expectEqualStrings(active_id, try Case.text(child[0], "id"));
            if (arm.fork_picker) {
                try Case.contains(output, tail_marker);
                try Case.contains(output[info..], "messages=2 tip=root-reply");
                try t.expectEqual(@as(usize, 3), child.len);
                try t.expectEqualStrings("root-reply", try Case.text(child[0], "tipId"));
                try ctx.expectUsers(child_path, &.{root_user});
            } else {
                try ctx.expectUsers(child_path, if (arm.error_turn) &.{ root_user, literal_draft } else &.{ root_user, literal_draft, prompt });
            }
        } else {
            try t.expectEqualStrings(origin_id, active_id);
            try Case.absent(output, notice);
            try Case.absent(output, tail_marker);
            if (arm.failed_save) try Case.contains(output, "NotDir");
        }
        try t.expectEqual(before_files + @as(usize, @intFromBool(succeeded)), (try ctx.sessionFiles()).len);
        const saved = try ctx.read(archive);
        if (arm.error_turn) try t.expectEqualStrings(source, saved);
        try ctx.expectUsers(archive, if (arm.error_turn) &.{ root_user, literal_draft } else &.{ root_user, literal_draft, prompt });
        const rows = try ctx.jsonLines(saved);
        try t.expectEqualStrings(origin_id, try Case.text(rows[0], "id"));
        try t.expectEqualStrings("root-user", try Case.text(rows[1], "id"));
        try t.expectEqualStrings("root-reply", try Case.text(rows[2], "id"));
        try t.expectEqualStrings(literal_draft, try Case.text(rows[3], "content"));
        if (!arm.error_turn) try Case.contains(saved, answer);
        try t.expectEqualStrings(blocker_bytes, try ctx.read(blocker));
        try t.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
        const requests = try server.finish();
        try t.expectEqual(@as(usize, 1), requests.len);
        try Case.contains(requests[0].bytes, prompt);

        if (!arm.enabled) {
            try Case.absent(output, marker);
            continue;
        }
        const settled = if (arm.error_turn) failed else done;
        var expected: std.ArrayList([]const u8) = .empty;
        defer expected.deinit(ctx.a);
        try expected.appendSlice(ctx.a, &.{ idle, working, settled });
        if (arm.fork_picker) try expected.appendSlice(ctx.a, &.{ blocked, settled });
        if (succeeded) try expected.append(ctx.a, idle);
        try expected.append(ctx.a, clear);
        var reports = std.mem.splitSequence(u8, output, marker);
        _ = reports.next();
        for (expected.items) |state| {
            const report = reports.next() orelse return error.MissingFixture;
            const last = std.mem.indexOf(u8, report, end) orelse return error.MissingFixture;
            try t.expectEqualStrings(state, report[0..last]);
        }
        try t.expect(reports.next() == null);
        const prior = std.mem.indexOf(u8, output, settled) orelse return error.MissingFixture;
        if (succeeded) {
            const navigated = std.mem.indexOfPos(u8, output, prior, notice) orelse return error.MissingFixture;
            const reset = std.mem.indexOfPos(u8, output, navigated + notice.len, marker ++ idle ++ end) orelse return error.MissingFixture;
            try t.expect(prior < navigated and navigated < reset and reset < info);
        } else try t.expect(std.mem.indexOfPos(u8, output, prior, marker ++ idle ++ end) == null);
    }
}

fn newSessionProgramStatus(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const archive = "owned-status-new.jsonl";
    const original_id = "owned-status-old";
    const Header = struct {
        type: []const u8 = "header",
        id: []const u8 = original_id,
        cwd: []const u8,
        next_seq: usize = 1,
    };
    const header = try std.json.Stringify.valueAlloc(ctx.a, Header{ .cwd = ctx.root }, .{});
    try ctx.write(archive, try std.fmt.allocPrint(ctx.a, "{s}\n", .{header}));
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_PROGRAM_STATUS", "1");
    const prefix = "\x1b]7501;";
    const idle = "\x1b]7501;state=idle:app=pi\x1b\\";
    const working = "\x1b]7501;state=working:app=pi\x1b\\";
    const done = "\x1b]7501;state=done:app=pi\x1b\\";
    const clear = "\x1b]7501;state=clear:app=pi\x1b\\";
    const draft = "private settled old session draft";
    const answer = "private settled old session response";
    const before_files = (try ctx.sessionFiles()).len;
    try ctx.answers(&.{answer});
    const stages: []const @import("terminal_drive.zig").Stage = &.{
        .{ .keys = draft ++ "\r" },
        .{ .wait_for = .prompt, .keys = "/new\r" },
        .{ .wait_for = .{ .saw = "Started new session." }, .keys = "/session\r" },
        .{ .wait_for = .{ .saw = "session id=" }, .keys = "/quit\r" },
    };
    const output = try checkTerm(try terminal.run(ctx, .{ .session = archive, .stages = stages, .flags = &.{"--no-tools"} }));
    try Case.contains(output, answer);
    const start = std.mem.indexOf(u8, output, idle) orelse return error.MissingFixture;
    const began = std.mem.indexOfPos(u8, output, start + idle.len, working) orelse return error.MissingFixture;
    const settled = std.mem.indexOfPos(u8, output, began + working.len, done) orelse return error.MissingFixture;
    const navigation = std.mem.indexOfPos(u8, output, settled + done.len, "Started new session.") orelse return error.MissingFixture;
    const reset = std.mem.indexOfPos(u8, output, navigation, idle) orelse return error.MissingFixture;
    const info = std.mem.indexOfPos(u8, output, reset + idle.len, "session id=") orelse return error.MissingFixture;
    const finished = std.mem.indexOfPos(u8, output, info, clear) orelse return error.MissingFixture;
    try t.expect(start < began and began < settled and settled < navigation and navigation < reset and reset < info and info < finished);
    try t.expectEqual(@as(usize, 5), std.mem.count(u8, output, prefix));
    const Witness = struct {
        fn fresh(text: []const u8) !void {
            const report = std.mem.indexOf(u8, text, "session id=") orelse return error.MissingFixture;
            const first = report + "session id=".len;
            const last = first + (std.mem.indexOfScalar(u8, text[first..], ' ') orelse return error.MissingFixture);
            const id = text[first..last];
            // The existing native generator emits a UUID. No ID is sent in OSC.
            try t.expectEqual(@as(usize, 36), id.len);
            try t.expect(!std.mem.eql(u8, original_id, id));
            for (id, 0..) |ch, i| {
                if (i == 8 or i == 13 or i == 18 or i == 23) {
                    try t.expectEqual(@as(u8, '-'), ch);
                } else try t.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
            }
            try Case.contains(text[report..], "messages=0 tip=none");
            try Case.absent(text, ":msg=");
            try Case.absent(text, ":title=");
        }
    };
    try Witness.fresh(output);
    try ctx.expectUsers(archive, &.{draft});
    const committed = try ctx.read(archive);
    try Case.contains(committed, answer);
    try t.expectEqual(before_files, (try ctx.sessionFiles()).len);

    // Independently prove a clean saved archive's exact bytes survive /new,
    // including fresh navigation when no new provider turn was requested.
    for ([_]bool{ true, false }) |enabled| {
        try ctx.env.put("PI_PROGRAM_STATUS", if (enabled) "1" else "0");
        const clean = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .flags = &.{"--no-tools"},
            .stages = &.{
                .{ .keys = "/new\r" },
                .{ .wait_for = .{ .saw = "Started new session." }, .keys = "/session\r" },
                .{ .wait_for = .{ .saw = "session id=" }, .keys = "/quit\r" },
            },
        }));
        try Witness.fresh(clean);
        try t.expectEqualStrings(committed, try ctx.read(archive));
        try t.expectEqual(before_files, (try ctx.sessionFiles()).len);
        if (enabled) {
            const notice = std.mem.indexOf(u8, clean, "Started new session.") orelse return error.MissingFixture;
            const fresh_idle = std.mem.indexOfPos(u8, clean, notice, idle) orelse return error.MissingFixture;
            const report = std.mem.indexOfPos(u8, clean, fresh_idle + idle.len, "session id=") orelse return error.MissingFixture;
            const cleared = std.mem.indexOfPos(u8, clean, report, clear) orelse return error.MissingFixture;
            try t.expect(notice < fresh_idle and fresh_idle < report and report < cleared);
            try t.expectEqual(@as(usize, 3), std.mem.count(u8, clean, prefix));
        } else try Case.absent(clean, prefix);
    }
}

fn manualProgramStatus(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const status_prefix = "\x1b]7501;";
    const answer = "private program status fixture reply";
    const draft = "private program status fixture draft";
    try ctx.answers(&.{answer});
    try ctx.env.put("PI_PROGRAM_STATUS", "0");
    const disabled = try checkTerm(try terminal.run(ctx, .{ .keys = draft ++ "\r/quit\r", .no_session = true }));
    try Case.contains(disabled, answer);
    try Case.absent(disabled, status_prefix);

    try ctx.env.put("PI_PROGRAM_STATUS", "1");
    const active = try checkTerm(try terminal.run(ctx, .{ .keys = draft ++ "\r/quit\r", .no_session = true }));
    try Case.contains(active, answer);
    if (comptime builtin.os.tag != .windows) {
        const idle = "\x1b]7501;state=idle:app=pi\x1b\\";
        const working = "\x1b]7501;state=working:app=pi\x1b\\";
        const done = "\x1b]7501;state=done:app=pi\x1b\\";
        const clear = "\x1b]7501;state=clear:app=pi\x1b\\";
        const a = std.mem.indexOf(u8, active, idle) orelse return error.MissingFixture;
        const b = std.mem.indexOf(u8, active, working) orelse return error.MissingFixture;
        const c = std.mem.indexOf(u8, active, done) orelse return error.MissingFixture;
        const d = std.mem.indexOf(u8, active, clear) orelse return error.MissingFixture;
        try std.testing.expect(a < b and b < c and c < d);
        try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, active, status_prefix));
        try Case.absent(active, ":msg=");
    }

    const redirected = try ctx.pi(&.{ "--no-session", "-i" }, .{ .input = draft ++ "\n/quit\n" });
    try Case.contains(redirected.stdout, answer);
    try Case.absent(redirected.stdout, status_prefix);
    try ctx.env.put("TMUX", "inert-fixture");
    const multiplexed = try checkTerm(try terminal.run(ctx, .{ .keys = draft ++ "\r/quit\r", .no_session = true }));
    try Case.contains(multiplexed, answer);
    try Case.absent(multiplexed, status_prefix);
}

fn manualCompactionProgramStatus(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const Fixture = struct {
        const archive = "status-manual-compaction.jsonl";
        const short_archive = "status-short-compaction.jsonl";
        const marker = "\x1b]7501;";
        const end = "\x1b\\";
        const done = marker ++ "state=done:app=pi" ++ end;
        const failed = marker ++ "state=error:app=pi" ++ end;
        const short_source =
            \\{"type":"header","id":"status-short-owner","name":"opaque short status tag","cwd":".","tipId":"b2","next_seq":3}
            \\{"type":"message","id":"b1","parentId":null,"role":"user","content":"synthetic short confidential question"}
            \\{"type":"message","id":"b2","parentId":"b1","role":"assistant","content":"synthetic short confidential answer"}
            \\
        ;

        fn expectStates(output: []const u8, states: []const []const u8) !void {
            var reports = std.mem.splitSequence(u8, output, marker);
            _ = reports.next();
            for (states) |state| {
                const rest = reports.next() orelse return error.MissingFixture;
                const last = std.mem.indexOf(u8, rest, end) orelse return error.MissingFixture;
                var buf: [40]u8 = undefined;
                const expected = try std.fmt.bufPrint(&buf, "state={s}:app=pi", .{state});
                try std.testing.expectEqualStrings(expected, rest[0..last]);
            }
            try std.testing.expect(reports.next() == null);
        }
    };
    var archive_text: std.Io.Writer.Allocating = .init(ctx.a);
    defer archive_text.deinit();
    try archive_text.writer.writeAll("{\"type\":\"header\",\"id\":\"status-long-owner\",\"name\":\"opaque long status tag\",\"cwd\":\".\",\"tipId\":\"a12\",\"next_seq\":13}\n");
    for (1..13) |i| {
        try archive_text.writer.print("{{\"type\":\"message\",\"id\":\"a{d}\",\"parentId\":", .{i});
        if (i == 1)
            try archive_text.writer.writeAll("null")
        else
            try archive_text.writer.print("\"a{d}\"", .{i - 1});
        const role = if (i % 2 == 1) "user" else "assistant";
        try archive_text.writer.print(",\"role\":\"{s}\",\"content\":\"synthetic confidential row {d}\"}}\n", .{ role, i });
    }
    try ctx.write(Fixture.archive, archive_text.written());
    try ctx.write(Fixture.short_archive, Fixture.short_source);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    try ctx.env.put("PI_PROGRAM_STATUS", "1");

    var network: Endpoint = undefined;
    const address = try network.create(ctx, &.{});
    defer network.destroy();
    const committed = try checkTerm(try terminal.run(ctx, .{
        .session = Fixture.archive,
        .fixture_url = address,
        .stages = &.{
            .{ .keys = "/compact\r" },
            .{ .wait_for = .{ .saw = "Session compacted." }, .keys = "/quit\r" },
        },
    }));
    try Fixture.expectStates(committed, &.{ "idle", "working", "done", "clear" });
    const settled = std.mem.indexOf(u8, committed, Fixture.done) orelse return error.MissingFixture;
    try Case.contains(committed[settled + Fixture.done.len ..], "Session compacted.");
    const saved = try ctx.read(Fixture.archive);
    const records = try ctx.jsonLines(saved);
    try std.testing.expectEqual(@as(usize, 1), (try ctx.pick(records, "piZigEntryKind", "summary")).len);
    try std.testing.expectEqual(@as(usize, 6), (try ctx.pick(records, "piZigEntryKind", "replay")).len);
    try Case.contains(saved, "synthetic confidential row 1");
    try Case.contains(saved, "synthetic confidential row 12");

    const refused_and_idle = try checkTerm(try terminal.run(ctx, .{
        .session = Fixture.short_archive,
        .fixture_url = address,
        .stages = &.{
            .{ .keys = "/compact " ++ ("x" ** 1025) ++ "\r" },
            .{ .wait_for = .{ .saw = "InvalidCompactionFocus" }, .keys = "/compact\r" },
            .{ .wait_for = .{ .saw = "No safe compaction needed." }, .keys = "/quit\r" },
        },
    }));
    try Fixture.expectStates(refused_and_idle, &.{ "idle", "working", "error", "working", "idle", "clear" });
    const refused = std.mem.indexOf(u8, refused_and_idle, Fixture.failed) orelse return error.MissingFixture;
    try Case.contains(refused_and_idle[refused + Fixture.failed.len ..], "InvalidCompactionFocus");
    try std.testing.expectEqualStrings(Fixture.short_source, try ctx.read(Fixture.short_archive));

    try ctx.env.put("PI_PROGRAM_STATUS", "0");
    const disabled = try checkTerm(try terminal.run(ctx, .{
        .session = Fixture.short_archive,
        .fixture_url = address,
        .keys = "/compact\r/quit\r",
    }));
    try Case.contains(disabled, "No safe compaction needed.");
    try Case.absent(disabled, Fixture.marker);

    try ctx.env.put("PI_PROGRAM_STATUS", "1");
    const redirected = try ctx.pi(&.{
        "--session", Fixture.short_archive, "-i", "--provider", "openai", "--base-url", address, "--api-key", "dummy", "--no-tools",
    }, .{ .input = "/compact\n/quit\n", .mock = false });
    try Case.contains(redirected.stdout, "No safe compaction needed.");
    try Case.absent(redirected.stdout, Fixture.marker);
    try Case.absent(redirected.stderr, Fixture.marker);
    try std.testing.expectEqualStrings(Fixture.short_source, try ctx.read(Fixture.short_archive));
    try std.testing.expectEqualStrings(saved, try ctx.read(Fixture.archive));
    try std.testing.expectEqual(@as(usize, 0), (try network.finish()).len);
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn terminalUsageNotices(ctx: *Case) !void {
    const item = struct { content: []const u8, usage: struct { input: u64, output: u64 = 4, cacheRead: u64 } };
    try ctx.answersValue([_]item{
        .{ .content = "cache warm witness", .usage = .{ .input = 1000, .cacheRead = 1600 } },
        .{ .content = "cache drop witness", .usage = .{ .input = 2400, .cacheRead = 384 } },
        .{ .content = "cache unknown witness", .usage = .{ .input = 4000, .cacheRead = 0 } },
        .{ .content = "cache new witness", .usage = .{ .input = 1800, .cacheRead = 1000 } },
        .{ .content = "cache same witness", .usage = .{ .input = 2200, .cacheRead = 1000 } },
    });
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const enabled = "{\"notices\":{\"cacheMisses\":true,\"compactionCosts\":true}}";
    const disabled = "{\"notices\":{\"cacheMisses\":false,\"compactionCosts\":false}}";
    const notice = "Cache usage: provider reported 1600 → 384 cache-read tokens.";
    const compacted = "Compaction ran locally; no model request was made for it.";
    // A project cannot opt the owner into showing usage details.
    try ctx.write(".pi/settings.json", enabled);
    for ([_]bool{ false, true }) |opt_in| {
        try ctx.write("agent/settings.json", if (opt_in) enabled else disabled);
        const out = try checkTerm(try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{"--approve"},
            .timeout_ms = 16000,
            .stages = &.{
                .{ .keys = "one\r" },
                .{ .wait_for = .prompt, .keys = "two\r" },
                .{ .wait_for = .prompt, .keys = "three\r" },
                .{ .wait_for = .prompt, .keys = "four\r" },
                .{ .wait_for = .prompt, .keys = "five\r" },
                .{ .wait_for = .prompt, .keys = "/compact\r" },
                .{ .wait_for = .{ .saw = if (opt_in) compacted else "Session compacted." }, .keys = "/quit\r" },
            },
        }));
        try Case.contains(out, "cache same witness");
        try Case.contains(out, "Session compacted.");
        if (opt_in) {
            try Case.contains(out, notice);
            try Case.contains(out, compacted);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "Cache usage:"));
        } else {
            try Case.absent(out, "Cache usage:");
            try Case.absent(out, compacted);
        }
    }
    const plain = try ctx.pi(&.{ "--no-session", "-i" }, .{
        .input = "one\ntwo\nthree\nfour\nfive\n/compact\n/quit\n",
    });
    try Case.contains(plain.stdout, "cache same witness");
    try Case.absent(plain.stdout, "Cache usage:");
    try Case.absent(plain.stdout, compacted);
}

fn bareLocalBranchSummaryChoice(ctx: *Case) !void {
    const t = std.testing;
    const Stage = @import("terminal_drive.zig").Stage;
    const archive = "bare-local-tree-review.jsonl";
    const title = "Select branch for local review";
    const outgoing = "OUTGOING-LOCAL-TEXT-7A1B";
    const excerpt = "Local outgoing excerpt: " ++ outgoing;
    const source =
        \\{ "type": "header", "id": "bare-local-review-owner", "cwd": ".", "tipId": "current-active", "next_seq": 5 }
        \\{ "type": "message", "id": "root", "parentId": null, "role": "user", "content": "ROOT-PRIVATE-5B2C" }
        \\{ "type": "message", "id": "target-other", "parentId": "root", "role": "assistant", "content": "INACTIVE-PRIVATE-5B2C", "label": "LABEL-PRIVATE-5B2C" }
        \\{ "type": "message", "id": "current-active", "parentId": "root", "role": "assistant", "content": "OUTGOING-LOCAL-TEXT-7A1B" }
        \\{ "type": "message", "id": "hidden-custom", "parentId": "target-other", "role": "custom", "content": "HIDDEN-PRIVATE-5B2C" }
        \\
    ;
    const normal = "{\"compaction\":{\"contextWindow\":32768},\"branchSummary\":{\"reserveTokens\":16384,\"skipPrompt\":false}}";
    const skipped = "{\"compaction\":{\"contextWindow\":32768},\"branchSummary\":{\"reserveTokens\":16384,\"skipPrompt\":true}}";
    const no_budget = "{\"compaction\":{\"contextWindow\":32768},\"branchSummary\":{\"reserveTokens\":32768,\"skipPrompt\":false}}";
    try ctx.write(archive, source);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    var network: Endpoint = undefined;
    const address = try network.create(ctx, &.{});
    defer network.destroy();

    const Arm = enum { decline, retry, cancel, skipped, no_budget, remote };
    for (std.meta.tags(Arm)) |arm| {
        const profile = switch (arm) {
            .skipped => skipped,
            .no_budget => no_budget,
            else => normal,
        };
        try ctx.write("agent/settings.json", profile);
        if (arm == .remote) try ctx.env.put("SSH_CONNECTION", "inert-bare-summary-remote");
        defer if (arm == .remote) {
            _ = ctx.env.swapRemove("SSH_CONNECTION");
        };
        var stages: std.ArrayList(Stage) = .empty;
        defer stages.deinit(ctx.a);
        try stages.append(ctx.a, .{ .keys = "/tree-summary\r" });
        if (arm == .cancel) {
            try stages.append(ctx.a, .{ .wait_for = .{ .saw = title }, .keys = "\x03" });
        } else if (arm != .remote) {
            try stages.appendSlice(ctx.a, &.{
                .{ .wait_for = .{ .saw = title }, .keys = "target-other" },
                .{ .wait_for = .{ .saw = "[1/1] all Filter: target-other" }, .keys = "\r" },
            });
            switch (arm) {
                .decline => try stages.append(ctx.a, .{ .wait_for = .{ .saw = "Show one local excerpt?" }, .keys = "\r" }),
                .retry => try stages.appendSlice(ctx.a, &.{
                    .{ .wait_for = .{ .saw = "Show one local excerpt?" }, .keys = "\x03" },
                    // The full unfiltered tree has root, active, target,
                    // hidden. The selected target must be the third row;
                    // do not search again before accepting that exact row.
                    .{ .wait_for = .{ .saw = "[3/4] all Filter:" }, .keys = "\r" },
                    .{ .wait_for = .{ .saw = "Show one local excerpt?" }, .keys = "\x1b[B\r" },
                }),
                else => {},
            }
        }
        // After the read-only route, the ordinary composer must return
        // without any prefill. A new draft can still be typed and discarded.
        try stages.appendSlice(ctx.a, &.{
            .{ .wait_for = .prompt, .keys = "\x1b[200~/tree-summary literal review draft 6D2A\x1b[201~" },
            .{ .wait_for = .{ .saw = "literal review draft 6D2A" }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/session\r" },
            .{ .wait_for = .{ .saw = "session id=bare-local-review-owner " }, .keys = "/quit\r" },
        });
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .fixture_url = address,
            .flags = &.{"--no-tools"},
            .timeout_ms = 16000,
            .report_timeout_state = true,
            .stages = stages.items,
        }));
        switch (arm) {
            .decline => try Case.contains(output, "No branch excerpt shown."),
            .retry => {
                const at = std.mem.indexOf(u8, output, excerpt) orelse return error.MissingLocalExcerpt;
                try Case.absent(output[0..at], outgoing);
                try t.expect(std.mem.indexOf(u8, output[0..at], "[3/4] all Filter:") != null);
            },
            .skipped => try Case.contains(output, "Branch summary skipped by settings."),
            .no_budget => try Case.contains(output, "No eligible local excerpt is available."),
            .cancel => try Case.absent(output, "Outgoing branch:"),
            .remote => {
                try Case.contains(output, "Branch summaries are available only in a local fullscreen terminal.");
                try Case.absent(output, title);
            },
        }
        if (arm != .retry) {
            try Case.absent(output, "Local outgoing excerpt:");
            try Case.absent(output, outgoing);
        }
        if (arm == .skipped or arm == .no_budget or arm == .cancel or arm == .remote)
            try Case.absent(output, "Show one local excerpt?");
        for ([_][]const u8{ "ROOT-PRIVATE-5B2C", "INACTIVE-PRIVATE-5B2C", "HIDDEN-PRIVATE-5B2C", "LABEL-PRIVATE-5B2C", "Edit the literal draft;" }) |private|
            try Case.absent(output, private);
        try Case.contains(output, "/tree-summary literal review draft 6D2A");
        try Case.contains(output, "tip=current-active");
        try t.expectEqualStrings(source, try ctx.read(archive));
        try t.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
    }
    try t.expectEqual(@as(usize, 0), (try network.finish()).len);
    try t.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn localBranchSummaryChoice(ctx: *Case) !void {
    const archive = "owned-branch-summary.jsonl";
    const source =
        \\{"type":"header","id":"owned-branch-summary","cwd":".","tipId":"m3","next_seq":5}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"shared local question"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"inactive branch summary marker"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"assistant","content":"visible outgoing answer"}
        \\{"type":"message","id":"m4","parentId":"m2","role":"custom","content":"hidden summary fixture"}
        \\
    ;
    const summary_profile_json = "{\"compaction\":{\"contextWindow\":32768},\"branchSummary\":{\"reserveTokens\":16384,\"skipPrompt\":false}}";
    const excerpt = "Local outgoing excerpt: visible outgoing answer";
    try ctx.write(archive, source);
    try ctx.write("answers.json", "[{\"content\":\"unexpected terminal summary model call\"}]");
    try ctx.write("agent/settings.json", summary_profile_json);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");

    const declined = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .stages = &.{
            .{ .keys = "/tree-summary m2\r" },
            .{ .wait_for = .{ .saw = "Show one local excerpt?" }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "No branch excerpt shown." }, .keys = "/quit\r" },
        },
    }));
    try Case.absent(declined, "Local outgoing excerpt:");

    const accepted = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .stages = &.{
            .{ .keys = "/tree-summary m2\r" },
            .{ .wait_for = .{ .saw = "Show one local excerpt?" }, .keys = "\x1b[B\r" },
            .{ .wait_for = .{ .saw = excerpt }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(accepted, excerpt);
    try Case.absent(accepted, "inactive branch summary marker");
    try Case.absent(accepted, "hidden summary fixture");

    const remote = blk: {
        try ctx.env.put("SSH_CONNECTION", "inert-branch-summary-remote");
        defer _ = ctx.env.swapRemove("SSH_CONNECTION");
        break :blk try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .stages = &.{
                .{ .keys = "/tree-summary m2\r" },
                .{ .wait_for = .{ .saw = "Branch summaries are available only in a local fullscreen terminal." }, .keys = "/quit\r" },
            },
        }));
    };
    try Case.absent(remote, "Show one local excerpt?");
    try Case.absent(remote, "Local outgoing excerpt:");

    try ctx.write("agent/settings.json", "{\"compaction\":{\"contextWindow\":32768},\"branchSummary\":{\"reserveTokens\":16384,\"skipPrompt\":true}}");
    const skipped = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .stages = &.{
            .{ .keys = "/tree-summary m2\r" },
            .{ .wait_for = .{ .saw = "Branch summary skipped by settings." }, .keys = "/quit\r" },
        },
    }));
    try Case.absent(skipped, "Show one local excerpt?");
    try Case.absent(skipped, "Local outgoing excerpt:");

    try ctx.write("agent/settings.json", "{\"compaction\":{\"contextWindow\":32768},\"branchSummary\":{\"reserveTokens\":32768,\"skipPrompt\":false}}");
    const no_budget = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .stages = &.{
            .{ .keys = "/tree-summary m2\r" },
            .{ .wait_for = .{ .saw = "No eligible local excerpt is available." }, .keys = "/quit\r" },
        },
    }));
    try Case.absent(no_budget, "Show one local excerpt?");
    try Case.absent(no_budget, "Local outgoing excerpt:");
    for ([_][]const u8{ declined, accepted, remote, skipped, no_budget }) |output|
        try Case.absent(output, "unexpected terminal summary model call");
    try std.testing.expectEqualStrings(source, try ctx.read(archive));
}

fn terminalClipboardCopy(ctx: *Case) !void {
    const archive = "clipboard-branches.jsonl";
    const source =
        \\{"type":"header","id":"clipboard-fixture","cwd":".","tipId":"m2","next_seq":4}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"local clipboard question"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"active text π"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"assistant","content":"inactive sibling text"}
        \\
    ;
    try ctx.write(archive, source);
    try ctx.write("agent/keybindings.json", "{\"app.message.copy\":\"f6\"}");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");

    // Native PS/ConPTY need not be allowed to interpret an owned test
    // clipboard request. Only the capture-only POSIX PTY exercises the
    // positive delivery bytes; every platform tests redirected refusal.
    if (comptime builtin.os.tag != .windows) {
        try ctx.env.put("PI_CLIPBOARD_OSC52", "1");
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .stages = &.{
                .{ .keys = "/tree\r" },
                .{ .wait_for = .{ .saw = "f6 copy selected message" }, .keys = "\x1b[17~" },
                .{ .wait_for = .{ .saw = "Clipboard request sent to this terminal." }, .keys = "\x03" },
                .{ .wait_for = .prompt, .keys = "/copy\r" },
                .{ .wait_for = .{ .saw = "Clipboard request sent to this terminal." }, .keys = "/quit\r" },
            },
        }));
        const code = "\x1b]52;c;YWN0aXZlIHRleHQgz4A=\x1b\\";
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, code));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "\x1b]52;"));
        try Case.absent(output, "Branch selected.");
        try std.testing.expectEqualStrings(source, try ctx.read(archive));

        try ctx.env.put("SSH_CONNECTION", "inert-remote-fixture");
        const remote = try checkTerm(try terminal.run(ctx, .{ .session = archive, .keys = "/copy\r/quit\r" }));
        try Case.contains(remote, "active text π");
        try Case.absent(remote, "\x1b]52;");
        _ = ctx.env.swapRemove("SSH_CONNECTION");
    }

    try ctx.env.put("PI_CLIPBOARD_OSC52", "1");
    const redirected = try ctx.pi(&.{ "--session", archive, "-i" }, .{ .input = "/copy\n/quit\n" });
    try Case.contains(redirected.stdout, "active text π");
    try Case.absent(redirected.stdout, "\x1b]52;");
    try Case.absent(redirected.stdout, "inactive sibling text");
}

fn treeCopyDistinctShortcut(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const archive = "owned-distinct-copy-branches.jsonl";
    const source =
        \\{"type":"header","id":"fictional-distinct-copy","cwd":".","tipId":"m2","next_seq":4}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"fictional tree question"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"fictional active assistant π","stopReason":"stop"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"assistant","content":"fictional inactive branch λ","stopReason":"stop"}
        \\
    ;
    const profile_settings = "{\"treeFilterMode\":\"all\"}";
    const bindings = "{\"app.message.copy\":\"f6\"}";
    try ctx.write(archive, source);
    try ctx.write("agent/settings.json", profile_settings);
    try ctx.write("agent/keybindings.json", bindings);
    try ctx.answers(&.{});
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_CLIPBOARD_OSC52", "1");
    const before = try ctx.sessionFiles();

    // The actual cursor starts on the active assistant. Moving down to the
    // next visible sibling is not a branch selection.
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--no-tools", "--no-mcp" },
        .report_timeout_state = true,
        .stages = &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = "[2/3] all Filter:" }, .keys = "\x1b[B" },
            .{ .wait_for = .{ .saw = "[3/3] all Filter:" }, .keys = "\x1b[17~" },
            .{ .wait_for = .{ .saw = "Clipboard request sent to this terminal." }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/copy\r" },
            .{ .wait_for = .{ .saw = "Clipboard request sent to this terminal." }, .keys = "/quit\r" },
        },
    }));
    const selected = "\x1b]52;c;ZmljdGlvbmFsIGluYWN0aXZlIGJyYW5jaCDOuw==\x1b\\";
    const active = "\x1b]52;c;ZmljdGlvbmFsIGFjdGl2ZSBhc3Npc3RhbnQgz4A=\x1b\\";
    const first = std.mem.indexOf(u8, output, selected) orelse return error.MissingSelectedCopy;
    const second = std.mem.indexOf(u8, output, active) orelse return error.MissingActiveCopy;
    try t.expect(first < second);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, output, selected));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, output, active));
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, output, "\x1b]52;"));
    try Case.contains(output, "f6 copy selected message");
    try Case.absent(output, "Branch selected.");
    try t.expectEqualStrings(source, try ctx.read(archive));
    try t.expectEqualStrings(profile_settings, try ctx.read("agent/settings.json"));
    try t.expectEqualStrings(bindings, try ctx.read("agent/keybindings.json"));
    try Case.expectStringList(before, try ctx.sessionFiles());
}

fn terminalEnvironmentFlags(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    try ctx.env.put("PI_HYPERLINKS", "1");
    const url = "https://terminal-environment.example.invalid/read";
    const target = "\x1b]8;;" ++ url;
    const answer = "[visible fixture](" ++ url ++ ")";
    const selected_profile = "{\"showHardwareCursor\":false}";
    const blocking_profile = "{\"showHardwareCursor\":false,\"terminal\":{\"hyperlinks\":false}}";
    try ctx.answers(&.{answer});
    try ctx.write("agent/settings.json", selected_profile);
    const enabled = try checkTerm(try terminal.run(ctx, .{ .keys = "fixture\r/quit\r", .no_session = true }));
    try Case.contains(enabled, "visible fixture");
    try Case.absent(enabled, "\x1b7\x1b[7m");
    if (comptime builtin.os.tag != .windows) try Case.contains(enabled, target);

    try ctx.write("agent/settings.json", blocking_profile);
    const blocked = try checkTerm(try terminal.run(ctx, .{ .keys = "fixture\r/quit\r", .no_session = true }));
    try Case.contains(blocked, "visible fixture");
    try Case.absent(blocked, target);
    try std.testing.expectEqualStrings(blocking_profile, try ctx.read("agent/settings.json"));
    const redirected = try ctx.pi(&.{ "--no-session", "-i" }, .{ .input = "fixture\n/quit\n" });
    try Case.absent(redirected.stdout, target);
}

fn defaultCollectedAssistantPad(ctx: *Case) !void {
    const profile = "agent/settings.json";
    const omitted = "{}";
    const malformed = "{\"outputPad\":true}";
    const explicit_zero = "{\"outputPad\":0}";
    const startup = "owner default padding begins";
    const kept = "owner default padding survived";
    const disabled = "owner padding explicitly disabled";
    const restored = "owner default padding restored";
    const sent_bad = "owned malformed padding sent";
    const sent_zero = "owned zero padding sent";
    const sent_omitted = "owned omitted padding sent";

    const Fixture = struct {
        fn reply(c: *Case, value: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{ .content = value }, .{}));
        }

        fn replaceProfile(c: *Case, path: []const u8, value: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{ .tool_calls = .{
                .{ .id = "owner-default-pad", .name = "write", .arguments = .{ .path = path, .content = value } },
            } }, .{}));
        }
    };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(profile, omitted);
    try ctx.answersValue([_]Case.Json{
        try Fixture.reply(ctx, startup),
        try Fixture.replaceProfile(ctx, profile, malformed),
        try Fixture.reply(ctx, sent_bad),
        try Fixture.reply(ctx, kept),
        try Fixture.replaceProfile(ctx, profile, explicit_zero),
        try Fixture.reply(ctx, sent_zero),
        try Fixture.reply(ctx, disabled),
        try Fixture.replaceProfile(ctx, profile, omitted),
        try Fixture.reply(ctx, sent_omitted),
        try Fixture.reply(ctx, restored),
    });
    const output = try stripSgr(ctx, try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .flags = &.{ "--approve", "--tools", "write" },
        .timeout_ms = 19000,
        .stages = &.{
            .{ .keys = "show initial reply\r" },
            .{ .wait_for = .{ .saw = startup }, .keys = "stage malformed owner option\r" },
            .{ .wait_for = .{ .saw = sent_bad }, .keys = "/reload\r" },
            .{ .wait_for = .{ .saw = "Reloaded:" }, .keys = "show retained reply\r" },
            .{ .wait_for = .{ .saw = kept }, .keys = "stage zero owner option\r" },
            .{ .wait_for = .{ .saw = sent_zero }, .keys = "/reload\r" },
            .{ .wait_for = .{ .saw = "Reloaded:" }, .keys = "show unpadded reply\r" },
            .{ .wait_for = .{ .saw = disabled }, .keys = "stage omitted owner option\r" },
            .{ .wait_for = .{ .saw = sent_omitted }, .keys = "/reload\r" },
            .{ .wait_for = .{ .saw = "Reloaded:" }, .keys = "show restored reply\r" },
            .{ .wait_for = .{ .saw = restored }, .keys = "/quit\r" },
        },
    })));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, output, "Reloaded:"));
    for ([_][]const u8{ startup, kept, restored }) |witness| {
        try Case.contains(output, try std.fmt.allocPrint(ctx.a, " {s}", .{witness}));
        try Case.absent(output, try std.fmt.allocPrint(ctx.a, "  {s}", .{witness}));
    }
    try Case.contains(output, disabled);
    try Case.absent(output, " " ++ disabled);
    if (comptime builtin.os.tag != .windows) {
        try std.testing.expect(std.mem.indexOf(u8, output, " " ++ restored ++ " \r\n") != null or
            std.mem.indexOf(u8, output, " " ++ restored ++ " \n") != null);
    }
    try std.testing.expectEqualStrings(omitted, try ctx.read(profile));

    const pipe_reply = "owner default pipe first\nowner default pipe second";
    try ctx.answers(&.{pipe_reply});
    const plain = try ctx.pi(&.{ "--no-session", "-i", "--tui-mode", "fullscreen" }, .{ .input = "pipe witness\n/quit\n" });
    try Case.contains(plain.stdout, pipe_reply);
    try Case.absent(plain.stdout, "\n owner default pipe second");
}

fn assistantOutputPad(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const profile = "agent/settings.json";
    const answer = "reply marker zero\nreply marker one";
    try ctx.answers(&.{answer});
    try ctx.write(profile, "{\"outputPad\":0}");
    const normal = try stripSgr(ctx, try checkTerm(try terminal.run(ctx, .{ .keys = "one\r/quit\r", .no_session = true })));
    try Case.contains(normal, "reply marker one");
    try Case.absent(normal, " reply marker one");
    try ctx.write(profile, "{\"outputPad\":1}");
    const padded = try stripSgr(ctx, try checkTerm(try terminal.run(ctx, .{ .keys = "one\r/quit\r", .no_session = true })));
    try Case.contains(padded, " reply marker zero");
    try Case.contains(padded, " reply marker one");
    // ConPTY can omit trailing spaces during translation; POSIX sees the
    // raw line ending and both cells.
    if (comptime builtin.os.tag != .windows) {
        try std.testing.expect(std.mem.indexOf(u8, padded, " reply marker one \r\n") != null or
            std.mem.indexOf(u8, padded, " reply marker one \n") != null);
    }
    const plain = try ctx.pi(&.{ "--no-session", "-i" }, .{ .input = "one\n/quit\n" });
    try Case.contains(plain.stdout, answer);
    try Case.absent(plain.stdout, " reply marker one");
    try std.testing.expectEqualStrings("{\"outputPad\":1}", try ctx.read(profile));
}

fn reloadCollectedOutputPad(ctx: *Case) !void {
    const profile = "agent/settings.json";
    const project = ".pi/settings.json";
    const off = "{\"outputPad\":0}";
    const on = "{\"outputPad\":1}";
    const malformed = "{\"outputPad\":true}";
    const before = "padding witness before";
    const pending = "padding witness pending";
    const after = "padding witness committed";
    const retained = "padding witness retained";
    const valid_written = "owned padding value written";
    const invalid_written = "owned malformed padding written";
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");

    const fixture = struct {
        fn padFixtureReply(c: *Case, reply_text: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{ .content = reply_text }, .{}));
        }

        fn writePadFixture(c: *Case, relative_target: []const u8, json_value: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{ .tool_calls = .{
                .{ .id = "owner-pad", .name = "write", .arguments = .{ .path = relative_target, .content = json_value } },
            } }, .{}));
        }
    };
    for ([_]bool{ false, true }) |project_masks| {
        // With a trusted explicit zero, even the enabled startup owner value
        // must remain masked after a later owner reload.
        if (project_masks) try ctx.write(project, off);
        try ctx.write(profile, if (project_masks) on else off);
        try ctx.answersValue([_]Case.Json{
            try fixture.padFixtureReply(ctx, before),
            try fixture.writePadFixture(ctx, profile, on),
            try fixture.padFixtureReply(ctx, valid_written),
            try fixture.padFixtureReply(ctx, pending),
            try fixture.padFixtureReply(ctx, after),
            try fixture.writePadFixture(ctx, profile, malformed),
            try fixture.padFixtureReply(ctx, invalid_written),
            try fixture.padFixtureReply(ctx, retained),
        });
        const output = try stripSgr(ctx, try checkTerm(try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ "--approve", "--tools", "write" },
            .timeout_ms = 19000,
            .stages = &.{
                .{ .keys = "show original padding\r" },
                .{ .wait_for = .{ .saw = before }, .keys = "write owned valid padding\r" },
                .{ .wait_for = .{ .saw = valid_written }, .keys = "show not yet reloaded\r" },
                .{ .wait_for = .{ .saw = pending }, .keys = "/reload\r" },
                .{ .wait_for = .{ .saw = "Reloaded:" }, .keys = "show committed padding\r" },
                .{ .wait_for = .{ .saw = after }, .keys = "write owned malformed padding\r" },
                .{ .wait_for = .{ .saw = invalid_written }, .keys = "/reload\r" },
                .{ .wait_for = .{ .saw = "Reloaded:" }, .keys = "show last good padding\r" },
                .{ .wait_for = .{ .saw = retained }, .keys = "/quit\r" },
            },
        })));
        try Case.absent(output, " " ++ before);
        try Case.absent(output, " " ++ pending);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "Reloaded:"));
        try std.testing.expectEqualStrings(malformed, try ctx.read(profile));
        if (project_masks) {
            try Case.absent(output, " " ++ after);
            try Case.absent(output, " " ++ retained);
            try std.testing.expectEqualStrings(off, try ctx.read(project));
        } else {
            try Case.contains(output, " " ++ after);
            try Case.contains(output, " " ++ retained);
            try ctx.write(profile, on);
            const redirected_head_line = "padding witness redirected first";
            const redirected_next_line = "padding witness redirected second";
            try ctx.answers(&.{redirected_head_line ++ "\n" ++ redirected_next_line});
            const plain = try ctx.pi(&.{ "--no-session", "-i", "--tui-mode", "fullscreen" }, .{ .input = "show pipe padding\n/quit\n" });
            // Forced line mode writes the inherited prompt on the first reply line.
            const redirected_lf_frame = "> " ++ redirected_head_line ++ "\n" ++ redirected_next_line ++ "\n";
            const redirected_crlf_frame = "> " ++ redirected_head_line ++ "\r\n" ++ redirected_next_line ++ "\r\n";
            try std.testing.expect(std.mem.indexOf(u8, plain.stdout, redirected_lf_frame) != null or
                std.mem.indexOf(u8, plain.stdout, redirected_crlf_frame) != null);
            try Case.absent(plain.stdout, ">  " ++ redirected_head_line);
            try Case.absent(plain.stdout, redirected_head_line ++ " ");
            try Case.absent(plain.stdout, "\n " ++ redirected_next_line);
            try Case.absent(plain.stdout, redirected_next_line ++ " ");
        }
    }
}

const CollectedReportWitness = struct {
    const Scenario = enum { profile_default, owner_pad, project_zero, streaming, pipe };
    const Row = enum { branching, active, active_input, stored, stored_input, compact, summary, excerpt, error_line, pipe_refusal };

    scenario: Scenario,
    row: Row,
};

const CollectedReportBoundary = enum { unavailable, edge, space, cr, lf, escape, printable, other };

fn collectedReportBoundary(bytes: []const u8, at: usize) CollectedReportBoundary {
    if (at >= bytes.len) return .edge;
    return switch (bytes[at]) {
        ' ' => .space,
        '\r' => .cr,
        '\n' => .lf,
        '\x1b' => .escape,
        '!'...'~' => .printable,
        else => .other,
    };
}

fn reportCollectedReportEndingMismatch(
    output: []const u8,
    prefix: []const u8,
    row: []const u8,
    suffix: []const u8,
    witness: CollectedReportWitness,
) void {
    const Body = enum { absent, unique, multiple };
    var body: Body = .absent;
    var left_matches = false;
    var suffix_matches = false;
    var before: CollectedReportBoundary = .unavailable;
    var after_first: CollectedReportBoundary = .unavailable;
    var after_second: CollectedReportBoundary = .unavailable;
    if (row.len != 0) {
        if (std.mem.indexOf(u8, output, row)) |at| {
            if (std.mem.indexOf(u8, output[at + 1 ..], row) != null) {
                body = .multiple;
            } else {
                body = .unique;
                const left = output[0..at];
                const right = output[at + row.len ..];
                left_matches = std.mem.endsWith(u8, left, prefix);
                suffix_matches = std.mem.startsWith(u8, right, suffix);
                before = if (at == 0) .edge else collectedReportBoundary(left, at - 1);
                // When the expected suffix is present, classify the next bytes
                // after it; otherwise classify the immediate boundary.
                const suffix_skip = if (suffix_matches) suffix.len else 0;
                const ending = right[suffix_skip..];
                after_first = collectedReportBoundary(ending, 0);
                after_second = collectedReportBoundary(ending, 1);
            }
        }
    }
    // The matching predicate already failed for both LF and CRLF. Never
    // include retained text, key bytes, paths, cursor offsets or raw controls.
    std.debug.print(
        "report-pad-ending scenario={d} row={d} lf=0 crlf=0 body={d} left={} suffix={} before={d} after0={d} after1={d}\n",
        .{
            @intFromEnum(witness.scenario), @intFromEnum(witness.row),  @intFromEnum(body),
            left_matches,                   suffix_matches,             @intFromEnum(before),
            @intFromEnum(after_first),      @intFromEnum(after_second),
        },
    );
}

fn expectCollectedReportEnding(
    output: []const u8,
    prefix: []const u8,
    row: []const u8,
    suffix: []const u8,
    witness: CollectedReportWitness,
) !void {
    var plain_buf: [256]u8 = undefined;
    var crlf_buf: [256]u8 = undefined;
    const lf = try std.fmt.bufPrint(&plain_buf, "{s}{s}{s}\n", .{ prefix, row, suffix });
    const crlf = try std.fmt.bufPrint(&crlf_buf, "{s}{s}{s}\r\n", .{ prefix, row, suffix });
    const matches = std.mem.indexOf(u8, output, lf) != null or std.mem.indexOf(u8, output, crlf) != null;
    if (!matches) reportCollectedReportEndingMismatch(output, prefix, row, suffix, witness);
    try std.testing.expect(matches);
}

fn expectCollectedReportRow(output: []const u8, row: []const u8, padded: bool, witness: CollectedReportWitness) !void {
    // ConPTY emits screen deltas and can elide trailing cells or split
    // long rows. Prove the visible leading text there, not raw row endings.
    const head = row[0..@min(row.len, 85)];
    var lead_buf: [96]u8 = undefined;
    const leading = try std.fmt.bufPrint(&lead_buf, " {s}", .{head});
    if (padded) {
        try Case.contains(output, leading);
    } else {
        try Case.contains(output, head);
        try Case.absent(output, leading);
    }
    if (comptime builtin.os.tag != .windows) {
        const pad = if (padded) " " else "";
        try expectCollectedReportEnding(output, pad, row, pad, witness);
        if (padded) {
            var duplicate_buf: [96]u8 = undefined;
            try Case.absent(output, try std.fmt.bufPrint(&duplicate_buf, "  {s}", .{head}));
        }
    }
}

fn collectedReportPadding(ctx: *Case) !void {
    const archive = "padding-report-owned.jsonl";
    const source =
        \\{"type":"header","id":"padding-report-owned","cwd":".","tipId":"m8","next_seq":11}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"first"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"second"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"user","content":"third"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"assistant","content":"fourth"}
        \\{"type":"message","id":"m5","parentId":"m4","role":"user","content":"fifth"}
        \\{"type":"message","id":"m6","parentId":"m5","role":"assistant","content":"sixth"}
        \\{"type":"message","id":"m7","parentId":"m6","role":"user","content":"seventh"}
        \\{"type":"message","id":"m8","parentId":"m7","role":"assistant","content":"warm active tail"}
        \\{"type":"message","id":"m9","parentId":"m7","role":"assistant","content":"padding inactive branch must stay private"}
        \\{"type":"message","id":"m10","parentId":"m9","role":"custom","content":"padding hidden row must stay private"}
        \\
    ;
    const profile = "agent/settings.json";
    const project = ".pi/settings.json";
    const choices = "\"compaction\":{\"contextWindow\":32768},\"branchSummary\":{\"reserveTokens\":16384,\"skipPrompt\":false}";
    const no_preference = "{" ++ choices ++ "}";
    const enabled = "{\"outputPad\":1," ++ choices ++ "}";
    const project_zero = "{\"outputPad\":0}";
    const branching = "Branch preview: other branch; retain 7, leave 1, enter 1. Nothing changed.";
    const active = "Active branch usage evidence: 0/4 eligible rows report usage. Not a bill or a context estimate.";
    const active_input = "input: unavailable (0/4 observed; 0 ambiguous zeros; 0 invalid subsets)";
    const stored = "Stored usage evidence: 0/5 eligible rows report usage. Not a bill or a context estimate.";
    const stored_input = "input: unavailable (0/5 observed; 0 ambiguous zeros; 0 invalid subsets)";
    const compact = "Compaction preview: would replace 2 older active-path entries with a 106-byte local summary and keep 6 recent entries. Nothing changed.";
    const summary = "Outgoing branch: 0 user and 1 assistant messages; about 4 tokens. Nothing changed.";
    const excerpt = "Local outgoing excerpt: warm active tail";
    const error_line = "Unknown entry. Use /tree to list entry IDs.";
    const unexpected = "unexpected collected report model request";
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(archive, source);
    try ctx.answers(&.{unexpected});
    const stages: []const @import("terminal_drive.zig").Stage = &.{
        .{ .keys = "/tree-preview m9\r" },
        .{ .wait_for = .{ .saw = "Branch preview: other branch" }, .keys = "/session usage active\r" },
        .{ .wait_for = .{ .saw = active_input }, .keys = "/session usage\r" },
        .{ .wait_for = .{ .saw = stored_input }, .keys = "/session compact-preview\r" },
        .{ .wait_for = .{ .saw = "Compaction preview: would replace 2" }, .keys = "/tree-summary m9\r" },
        .{ .wait_for = .{ .saw = "Show one local excerpt?" }, .keys = "\x1b[B\r" },
        .{ .wait_for = .{ .saw = excerpt }, .keys = "/tree-preview missing\r" },
        .{ .wait_for = .{ .saw = error_line }, .keys = "/quit\r" },
    };
    const scenarios = [_]struct {
        owner: []const u8,
        project_value: []const u8 = "{}",
        stream: bool = false,
        pad: bool = false,
    }{
        .{ .owner = no_preference },
        .{ .owner = enabled, .pad = true },
        .{ .owner = enabled, .project_value = project_zero },
        .{ .owner = enabled, .stream = true },
    };
    // Four terminal scenarios with nine exact endings each on POSIX,
    // plus five headline and two continuation endings on the forced pipe.
    const scenario_tags: [scenarios.len]CollectedReportWitness.Scenario = .{ .profile_default, .owner_pad, .project_zero, .streaming };
    for (scenarios, scenario_tags) |scenario, scenario_tag| {
        try ctx.write(profile, scenario.owner);
        try ctx.write(project, scenario.project_value);
        const output = try stripSgr(ctx, try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .flags = if (scenario.stream) &.{ "--approve", "--no-tools", "--stream" } else &.{ "--approve", "--no-tools" },
            .timeout_ms = 12000,
            .stages = stages,
        })));
        const report_rows = [_][]const u8{ branching, active, active_input, stored, stored_input, compact, summary };
        const report_tags: [report_rows.len]CollectedReportWitness.Row = .{ .branching, .active, .active_input, .stored, .stored_input, .compact, .summary };
        for (report_rows, report_tags) |report_row, row_tag| {
            try expectCollectedReportRow(output, report_row, scenario.pad, .{ .scenario = scenario_tag, .row = row_tag });
        }
        try expectCollectedReportRow(output, excerpt, false, .{ .scenario = scenario_tag, .row = .excerpt });
        try expectCollectedReportRow(output, error_line, false, .{ .scenario = scenario_tag, .row = .error_line });
        try Case.absent(output, "padding inactive branch must stay private");
        try Case.absent(output, "padding hidden row must stay private");
        try Case.absent(output, unexpected);
        try std.testing.expectEqualStrings(source, try ctx.read(archive));
        try std.testing.expectEqualStrings(scenario.owner, try ctx.read(profile));
        try std.testing.expectEqualStrings(scenario.project_value, try ctx.read(project));
    }

    const pipe = try ctx.pi(&.{ "--session", archive, "-i", "--tui-mode", "fullscreen", "--approve", "--no-tools" }, .{
        .input = "/tree-preview m9\n/session usage active\n/session usage\n/session compact-preview\n/tree-summary m9\n/quit\n",
    });
    // The pipe retains the inherited prompt on the first report row only.
    const headlines = [_][]const u8{ branching, active, stored, compact, "TreeSummaryRequiresLocalFullscreen" };
    const headline_tags: [headlines.len]CollectedReportWitness.Row = .{ .branching, .active, .stored, .compact, .pipe_refusal };
    for (headlines, headline_tags) |headline, row_tag| {
        try expectCollectedReportEnding(pipe.stdout, "> ", headline, "", .{ .scenario = .pipe, .row = row_tag });
        var frame: [256]u8 = undefined;
        try Case.absent(pipe.stdout, try std.fmt.bufPrint(&frame, ">  {s}", .{headline}));
    }
    const continuations = [_][]const u8{ active_input, stored_input };
    const continuation_tags: [continuations.len]CollectedReportWitness.Row = .{ .active_input, .stored_input };
    for (continuations, continuation_tags) |continuation, row_tag| {
        try expectCollectedReportEnding(pipe.stdout, "\n", continuation, "", .{ .scenario = .pipe, .row = row_tag });
        var frame: [96]u8 = undefined;
        try Case.absent(pipe.stdout, try std.fmt.bufPrint(&frame, "\n {s}", .{continuation}));
    }
    try Case.absent(pipe.stdout, "Show one local excerpt?");
    try Case.absent(pipe.stdout, excerpt);
    try Case.absent(pipe.stdout, "padding inactive branch must stay private");
    try Case.absent(pipe.stdout, "padding hidden row must stay private");
    try Case.absent(pipe.stdout, unexpected);
    try std.testing.expectEqualStrings(source, try ctx.read(archive));
    try std.testing.expectEqualStrings(enabled, try ctx.read(profile));
    try std.testing.expectEqualStrings("{}", try ctx.read(project));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn reloadOwnedTranscriptScrollbar(ctx: *Case) !void {
    // This asserts the raw clear-row boundary and the first actual painted row.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const Update = struct { value: []const u8, request: []const u8, id: []const u8, done: []const u8 };
    const Phase = struct {
        query: []const u8,
        rail: bool,
        update: ?Update = null,
        reload: bool = false,
    };
    const Fixture = struct {
        const Stage = @import("terminal_drive.zig").Stage;
        const profile = "agent/settings.json";
        const project = ".pi/settings.json";
        const initial = "{\"fullscreenScrollbar\":\"hidden\"}";
        const original_user = "fictional rail source prompt";
        const original_answer = "qrail-init qrail-pend qrail-now qrail-last qrail-omit";
        const sibling = "rail fixture private sibling";
        const archive_bytes = "{\"type\":\"header\",\"id\":\"owned-scrollbar\",\"cwd\":\".\",\"tipId\":\"m2\",\"next_seq\":4}\n" ++
            "{\"type\":\"message\",\"id\":\"m1\",\"parentId\":null,\"role\":\"user\",\"content\":\"" ++ original_user ++ "\"}\n" ++
            "{\"type\":\"message\",\"id\":\"m2\",\"parentId\":\"m1\",\"role\":\"assistant\",\"content\":\"" ++ original_answer ++ "\"}\n" ++
            "{\"type\":\"message\",\"id\":\"m3\",\"parentId\":\"m1\",\"role\":\"assistant\",\"content\":\"" ++ sibling ++ "\"}\n";
        const clear = "\r\x1b[2K";
        const query_head = clear ++ "  [1/1] Search: ";
        const excerpt = "[m2] assistant excerpt:";

        fn appendWrite(c: *Case, replies: *std.ArrayList(Case.Json), update: Update) !void {
            try replies.append(c.a, try c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .tool_calls = .{.{ .id = update.id, .name = "write", .arguments = .{ .path = profile, .content = update.value } }},
                .expect = .{ .streaming = false, .last_contains = update.request },
            }, .{})));
            const receipt = try std.fmt.allocPrint(c.a, "Wrote {d} bytes to agent/settings.json", .{update.value.len});
            try replies.append(c.a, try c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .content = update.done,
                .expect = .{ .streaming = false, .last_contains = receipt, .last_tool_call_id = update.id, .last_is_error = false },
            }, .{})));
        }

        fn advance(output: *[]const u8, marker: []const u8) !void {
            try Case.contains(output.*, marker);
            output.* = output.*[std.mem.indexOf(u8, output.*, marker).? + marker.len ..];
        }

        fn line(output: *[]const u8) ![]const u8 {
            const end = std.mem.indexOfScalar(u8, output.*, '\n') orelse return error.MissingScrollbarFixtureLine;
            const bytes = output.*[0..end];
            output.* = output.*[end + 1 ..];
            // The owned POSIX PTY may apply ONLCR; strip that single CR only.
            return if (std.mem.endsWith(u8, bytes, "\r")) bytes[0 .. bytes.len - 1] else bytes;
        }

        fn drive(c: *Case, archive: []const u8, project_bytes: []const u8, phases: []const Phase) !void {
            const t = std.testing;
            try c.write(profile, initial);
            try c.write(project, project_bytes);
            try c.write(archive, archive_bytes);
            var stages: std.ArrayList(Stage) = .empty;
            var replies: std.ArrayList(Case.Json) = .empty;
            var users: std.ArrayList([]const u8) = .empty;
            try users.append(c.a, original_user);
            var reloads: usize = 0;
            var profile_after: []const u8 = initial;
            for (phases) |phase| {
                if (phase.update) |update| {
                    try appendWrite(c, &replies, update);
                    try users.append(c.a, update.request);
                    profile_after = update.value;
                    const submit = try std.fmt.allocPrint(c.a, "{s}\r", .{update.request});
                    try stages.append(c.a, .{ .wait_for = .prompt, .keys = submit });
                }
                if (phase.reload) {
                    try stages.append(c.a, .{ .wait_for = .prompt, .keys = "/reload\r" });
                    reloads += 1;
                }
                const header = try std.fmt.allocPrint(c.a, "{s}{s}", .{ query_head, phase.query });
                try stages.appendSlice(c.a, &.{
                    .{ .wait_for = .prompt, .keys = "/session search\r" },
                    .{ .wait_for = .{ .saw = "] Search: " }, .keys = phase.query },
                    .{ .wait_for = .{ .saw = header }, .keys = "\r" },
                });
            }
            try stages.append(c.a, .{ .wait_for = .prompt, .keys = "/quit\r" });
            try c.answersValue(replies.items);
            const output = try checkTerm(try terminal.run(c, .{
                .session = archive,
                .flags = &.{ "--approve", "--tools", "write" },
                .stages = stages.items,
            }));
            var rest = output;
            for (phases) |phase| {
                if (phase.update) |update| try advance(&rest, update.done);
                if (phase.reload) try advance(&rest, "Reloaded:");
                const header = try std.fmt.allocPrint(c.a, "{s}{s}", .{ query_head, phase.query });
                try advance(&rest, header);
                try t.expectEqualStrings("", try line(&rest));
                const painted = if (phase.rail)
                    clear ++ "> # assistant: " ++ original_answer
                else
                    clear ++ "> assistant: " ++ original_answer;
                try t.expectEqualStrings(painted, try line(&rest));
                try advance(&rest, excerpt);
                try t.expectEqualStrings("", try line(&rest));
                try t.expectEqualStrings(original_answer, try line(&rest));
            }
            try t.expectEqual(phases.len, std.mem.count(u8, output, excerpt));
            try t.expectEqual(reloads, std.mem.count(u8, output, "Reloaded:"));
            try Case.absent(output, sibling);
            try c.expectUsers(archive, users.items);
            const saved = try c.jsonLines(try c.read(archive));
            const selected = try c.pick(saved, "id", "m2");
            try t.expectEqual(@as(usize, 1), selected.len);
            try t.expectEqualStrings("m1", try Case.text(selected[0], "parentId"));
            try t.expectEqualStrings("assistant", try Case.text(selected[0], "role"));
            try t.expectEqualStrings(original_answer, try Case.text(selected[0], "content"));
            try t.expectEqualStrings(profile_after, try c.read(profile));
            try t.expectEqualStrings(project_bytes, try c.read(project));
            try t.expectEqual(@as(usize, 0), (try c.sessionFiles()).len);
        }
    };

    const enable: Update = .{ .value = "{\"fullscreenScrollbar\":\"always\"}", .request = "write fictional rail on", .id = "rail-on", .done = "fictional rail change written" };
    const bad: Update = .{ .value = "{\"fullscreenScrollbar\":\"never\"}", .request = "write fictional rail mistake", .id = "rail-invalid", .done = "fictional rail mistake written" };
    const omit: Update = .{ .value = "{}", .request = "write fictional rail default", .id = "rail-omit", .done = "fictional rail default written" };
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    for ([_][]const u8{ "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "TMUX", "STY" }) |key| _ = ctx.env.swapRemove(key);
    try Fixture.drive(ctx, "rail-owned.jsonl", "{}", &.{
        .{ .query = "qrail-init", .rail = false },
        .{ .query = "qrail-pend", .rail = false, .update = enable },
        .{ .query = "qrail-now", .rail = true, .reload = true },
        .{ .query = "qrail-last", .rail = true, .update = bad, .reload = true },
        .{ .query = "qrail-omit", .rail = false, .update = omit, .reload = true },
    });

    const startup_only = [_]Phase{
        .{ .query = "qrail-init", .rail = false },
        .{ .query = "qrail-now", .rail = false, .update = enable, .reload = true },
    };
    try Fixture.drive(ctx, "rail-project.jsonl", "{\"fullscreenScrollbar\":\"auto\"}", &startup_only);
    // Exercise the existing not-locally-owned gate; no SSH client is launched.
    try ctx.env.put("SSH_CONNECTION", "inert-scrollbar-fixture");
    defer _ = ctx.env.swapRemove("SSH_CONNECTION");
    try Fixture.drive(ctx, "rail-unowned.jsonl", "{}", &startup_only);
}

fn assistantVisibleLinks(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const url = "https://docs.example.invalid/probe";
    const line = "[note](" ++ url ++ ")";
    const inactive_literal = "[not](file:///tmp/not-used)";
    const answer = line ++ "\n" ++ inactive_literal ++ "\n~~~\n[fenced](" ++ url ++ ")\n~~~";
    const open = "\x1b]8;;" ++ url ++ "\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    const enabled = "{\"terminal\":{\"hyperlinks\":true},\"outputPad\":1}";
    try ctx.answers(&.{answer});
    const path = "agent/settings.json";
    for ([_][]const u8{ "{}", "{\"terminal\":{\"hyperlinks\":\"auto\"}}", "{\"terminal\":{\"hyperlinks\":false}}" }) |setting| {
        try ctx.write(path, setting);
        const plain = try checkTerm(try terminal.run(ctx, .{ .keys = "one\r/quit\r", .no_session = true }));
        try Case.contains(plain, line);
        try Case.absent(plain, "\x1b]8;");
    }
    try ctx.write("agent/settings.json", enabled);
    const active = try checkTerm(try terminal.run(ctx, .{ .keys = "one\r/quit\r", .no_session = true }));
    try Case.contains(active, "[note]");
    try Case.contains(active, " [note]");
    try Case.contains(active, url);
    try Case.contains(active, inactive_literal);
    try Case.contains(active, "[fenced](" ++ url ++ ")");
    // The Windows console bridge can consume OSC. The emitter's exact
    // byte assertion runs in the unit target on every OS.
    if (comptime builtin.os.tag != .windows) {
        try Case.contains(active, "[note](" ++ open ++ url ++ close ++ ")");
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, active, open));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, active, close));
    }
    const redirected = try ctx.pi(&.{ "--no-session", "-i" }, .{ .input = "one\n/quit\n" });
    try Case.contains(redirected.stdout, answer);
    try Case.absent(redirected.stdout, "\x1b]8;");
    const streamed = try checkTerm(try terminal.run(ctx, .{ .keys = "one\r/quit\r", .no_session = true, .flags = &.{"--stream"} }));
    try Case.contains(streamed, "[note]");
    try Case.absent(streamed, " [note]");
    try Case.contains(streamed, url);
    try Case.absent(streamed, "\x1b]8;");

    try ctx.write(path, "{}");
    try ctx.write(".pi/settings.json", enabled);
    // Even an already trusted project is not profile consent.
    const project = try checkTerm(try terminal.run(ctx, .{ .keys = "one\r/quit\r", .no_session = true, .flags = &.{"--approve"} }));
    try Case.contains(project, line);
    try Case.absent(project, "\x1b]8;");
    try std.testing.expectEqualStrings(enabled, try ctx.read(".pi/settings.json"));
}

fn reloadOwnedAssistantLinks(ctx: *Case) !void {
    // The assertions are exact raw POSIX OSC 8 bytes, not a ConPTY cell claim.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const Change = struct { value: []const u8, request: []const u8, id: []const u8, done: []const u8 };
    const Probe = struct {
        tag: []const u8,
        linked: bool,
        change: ?Change = null,
        reload: bool = false,
    };
    const Fixture = struct {
        const Stage = @import("terminal_drive.zig").Stage;
        const profile = "agent/settings.json";
        const project = ".pi/settings.json";
        const allow = "{\"terminal\":{\"hyperlinks\":true}}";
        const deny = "{\"terminal\":{\"hyperlinks\":false}}";
        const target = "https://guide.example.invalid/owner-pref";
        const label = "[owned link](";
        const plain = label ++ target ++ ")";
        const linked = label ++ "\x1b]8;;" ++ target ++ "\x1b\\" ++ target ++ "\x1b]8;;\x1b\\)";
        const begin = "owner link probe begin ";
        const end = "owner link probe end ";

        fn appendChange(c: *Case, answers: *std.ArrayList(Case.Json), change: Change) !void {
            try answers.append(c.a, try c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .tool_calls = .{.{ .id = change.id, .name = "write", .arguments = .{ .path = profile, .content = change.value } }},
                .expect = .{ .streaming = false, .last_contains = change.request },
            }, .{})));
            const receipt = try std.fmt.allocPrint(c.a, "Wrote {d} bytes to agent/settings.json", .{change.value.len});
            try answers.append(c.a, try c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .content = change.done,
                .expect = .{ .streaming = false, .last_contains = receipt, .last_tool_call_id = change.id, .last_is_error = false },
            }, .{})));
        }

        fn advance(output: *[]const u8, marker: []const u8) !void {
            try Case.contains(output.*, marker);
            output.* = output.*[std.mem.indexOf(u8, output.*, marker).? + marker.len ..];
        }

        fn drive(c: *Case, initial: []const u8, probes: []const Probe) !void {
            const t = std.testing;
            try c.write(profile, initial);
            // Even a trusted project requesting hyperlinks cannot grant them.
            try c.write(project, allow);
            var stages: std.ArrayList(Stage) = .empty;
            var answers: std.ArrayList(Case.Json) = .empty;
            var profile_after = initial;
            var reloads: usize = 0;
            for (probes) |probe| {
                if (probe.change) |change| {
                    try appendChange(c, &answers, change);
                    const keys = try std.fmt.allocPrint(c.a, "{s}\r", .{change.request});
                    try stages.append(c.a, .{ .wait_for = .prompt, .keys = keys });
                    profile_after = change.value;
                }
                if (probe.reload) {
                    try stages.append(c.a, .{ .wait_for = .prompt, .keys = "/reload\r" });
                    reloads += 1;
                }
                const content = try std.fmt.allocPrint(c.a, "{s}{s}\n{s}\n{s}{s}", .{ begin, probe.tag, plain, end, probe.tag });
                try answers.append(c.a, try c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                    .content = content,
                    .expect = .{ .streaming = false, .last_contains = "show fictional owner links" },
                }, .{})));
                try stages.append(c.a, .{ .wait_for = .prompt, .keys = "show fictional owner links\r" });
            }
            try stages.append(c.a, .{ .wait_for = .prompt, .keys = "/quit\r" });
            try c.answersValue(answers.items);
            const output = try checkTerm(try terminal.run(c, .{
                .no_session = true,
                .flags = &.{ "--approve", "--tools", "write" },
                .stages = stages.items,
            }));

            var rest = output;
            for (probes) |probe| {
                if (probe.change) |change| try advance(&rest, change.done);
                if (probe.reload) try advance(&rest, "Reloaded:");
                try advance(&rest, try std.fmt.allocPrint(c.a, "{s}{s}", .{ begin, probe.tag }));
                const bound = try std.fmt.allocPrint(c.a, "{s}{s}", .{ end, probe.tag });
                try Case.contains(rest, bound);
                const stop = std.mem.indexOf(u8, rest, bound).?;
                const paint = rest[0..stop];
                try Case.contains(paint, if (probe.linked) linked else plain);
                try Case.absent(paint, if (probe.linked) plain else linked);
                try t.expectEqual(@as(usize, if (probe.linked) 2 else 0), std.mem.count(u8, paint, "\x1b]8;"));
                rest = rest[stop + bound.len ..];
            }
            try t.expectEqual(reloads, std.mem.count(u8, output, "Reloaded:"));
            try t.expectEqualStrings(profile_after, try c.read(profile));
            try t.expectEqualStrings(allow, try c.read(project));
            try t.expectEqual(@as(usize, 0), (try c.sessionFiles()).len);
        }
    };

    const opt_out: Change = .{ .value = Fixture.deny, .request = "write fictional link opt out", .id = "links-off", .done = "fictional opt out written" };
    const missing: Change = .{ .value = "{}", .request = "write fictional absent links", .id = "links-absent", .done = "fictional omission written" };
    const opt_in: Change = .{ .value = Fixture.allow, .request = "write fictional link opt in", .id = "links-on", .done = "fictional opt in written" };
    const invalid: Change = .{ .value = "{\"terminal\":{\"hyperlinks\":\"true\"}}", .request = "write fictional malformed links", .id = "links-invalid", .done = "fictional malformed links written" };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    try ctx.env.put("PI_HYPERLINKS", "1");
    try Fixture.drive(ctx, Fixture.allow, &.{
        .{ .tag = "startup", .linked = true },
        .{ .tag = "pending", .linked = true, .change = opt_out },
        .{ .tag = "off", .linked = false, .reload = true },
        .{ .tag = "omitted", .linked = false, .change = missing, .reload = true },
        .{ .tag = "restored", .linked = true, .change = opt_in, .reload = true },
        .{ .tag = "malformed", .linked = false, .change = invalid, .reload = true },
    });
    try Fixture.drive(ctx, Fixture.deny, &.{
        .{ .tag = "startup-denied", .linked = false },
        .{ .tag = "still-denied", .linked = false, .change = opt_in, .reload = true },
    });
}

fn markdownIndent(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const path = "agent/settings.json";
    const configured = "{\"markdown\":{\"codeBlockIndent\":\"|> \"}}";
    const response = "before fixture\n~~~~\nsource body alpha\n\n~~~\n~~~~\nafter fixture";
    try ctx.write(path, configured);
    try ctx.answers(&.{response});

    const output = try stripSgr(ctx, try checkTerm(try terminal.run(ctx, .{ .keys = "one\r/quit\r", .no_session = true })));
    try Case.contains(output, "|> source body alpha");
    try Case.contains(output, "before fixture");
    try Case.contains(output, "after fixture");
    try Case.absent(output, "|> before fixture");
    try Case.absent(output, "|> after fixture");
    try Case.absent(output, "|> ~~~~");
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, output, "|>"));

    const empty = "{\"markdown\":{\"codeBlockIndent\":\"\"}}";
    try ctx.write(path, empty);
    const disabled = try checkTerm(try terminal.run(ctx, .{ .keys = "one\r/quit\r", .no_session = true }));
    try Case.contains(disabled, "source body alpha");
    try Case.absent(disabled, "|>");
    try ctx.write(path, configured);
    const plain = try ctx.pi(&.{ "--no-session", "-i" }, .{ .input = "one\n/quit\n" });
    try Case.contains(plain.stdout, response);
    try Case.absent(plain.stdout, "|>");
    try std.testing.expectEqualStrings(configured, try ctx.read(path));
}

fn inlineCollectedMarkdownIndent(ctx: *Case) !void {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const profile = "agent/settings.json";
    const indent = "|inline| ";
    const configured = "{\"markdown\":{\"codeBlockIndent\":\"" ++ indent ++ "\"}}";
    const before = "inline fixture prose before";
    const first = "inline fixture code first";
    const second = "inline fixture code second";
    const after = "inline fixture prose complete";
    const response = before ++ "\n~~~~\n" ++ first ++ "\n" ++ second ++ "\n~~~~\n" ++ after;
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(profile, configured);
    try ctx.answers(&.{response});

    const output = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        // The POSIX driver supplies fullscreen first; regular is the inline mode.
        .flags = &.{ "--no-tools", "--tui-mode", "regular" },
        .stages = &.{
            .{ .wait_for = .{ .saw = "> " }, .keys = "show the inline fixture\n" },
            .{ .wait_for = .{ .saw = after }, .keys = "/quit\n" },
        },
    }));

    const lf = before ++ "\n~~~~\n" ++ indent ++ first ++ "\n" ++ indent ++ second ++ "\n~~~~\n" ++ after ++ "\n";
    const crlf = before ++ "\r\n~~~~\r\n" ++ indent ++ first ++ "\r\n" ++ indent ++ second ++ "\r\n~~~~\r\n" ++ after ++ "\r\n";
    if (std.mem.indexOf(u8, output, crlf) == null) try Case.contains(output, lf);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, indent));
    try Case.absent(output, "session entries");
    try Case.absent(output, "\x1b[?1049h");
    try std.testing.expectEqualStrings(configured, try ctx.read(profile));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn reloadMarkdownCodeIndent(ctx: *Case) !void {
    const profile = "agent/settings.json";
    const project = ".pi/settings.json";
    const initial = "{\"markdown\":{\"codeBlockIndent\":\"old| \"}}";
    const changed = "{\"markdown\":{\"codeBlockIndent\":\"next| \"}}";
    const malformed = "{\"markdown\":{\"codeBlockIndent\":false}}";
    const empty = "{\"markdown\":{\"codeBlockIndent\":\"\"}}";
    const before = "indent body initial";
    const pending = "indent body pending";
    const after = "indent body committed";
    const retained = "indent body retained";
    const wrote_valid = "owned indent value written";
    const wrote_bad = "owned malformed indent written";
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");

    const Fixture = struct {
        fn reply(c: *Case, content: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{ .content = content }, .{}));
        }

        fn fenced(c: *Case, content: []const u8) !Case.Json {
            return reply(c, try std.fmt.allocPrint(c.a, "indent fixture prose\n~~~~\n{s}\n~~~~\nend fixture prose", .{content}));
        }

        fn writeProfile(c: *Case, value: []const u8, id: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{ .tool_calls = .{
                .{ .id = id, .name = "write", .arguments = .{ .path = "agent/settings.json", .content = value } },
            } }, .{}));
        }
    };

    for ([_]bool{ false, true }) |project_masks| {
        const project_value = if (project_masks) empty else "{}";
        try ctx.write(project, project_value);
        try ctx.write(profile, initial);
        try ctx.answersValue([_]Case.Json{
            try Fixture.fenced(ctx, before),
            try Fixture.writeProfile(ctx, changed, "owner-indent-next"),
            try Fixture.reply(ctx, wrote_valid),
            try Fixture.fenced(ctx, pending),
            try Fixture.fenced(ctx, after),
            try Fixture.writeProfile(ctx, malformed, "owner-indent-bad"),
            try Fixture.reply(ctx, wrote_bad),
            try Fixture.fenced(ctx, retained),
        });
        const out = try stripSgr(ctx, try checkTerm(try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ "--approve", "--tools", "write" },
            .timeout_ms = 19000,
            .stages = &.{
                .{ .keys = "show original indentation\r" },
                .{ .wait_for = .{ .saw = before }, .keys = "write updated indentation\r" },
                .{ .wait_for = .{ .saw = wrote_valid }, .keys = "show pending indentation\r" },
                .{ .wait_for = .{ .saw = pending }, .keys = "/reload\r" },
                .{ .wait_for = .{ .saw = "Reloaded:" }, .keys = "show committed indentation\r" },
                .{ .wait_for = .{ .saw = after }, .keys = "write malformed indentation\r" },
                .{ .wait_for = .{ .saw = wrote_bad }, .keys = "/reload\r" },
                .{ .wait_for = .{ .saw = "Reloaded:" }, .keys = "show last good indentation\r" },
                .{ .wait_for = .{ .saw = retained }, .keys = "/quit\r" },
            },
        })));
        for ([_][]const u8{ before, pending, after, retained }, 0..) |body, index| {
            try Case.contains(out, body);
            for ([_][]const u8{ "old| ", "next| " }, 0..) |prefix, which| {
                const decorated = try std.fmt.allocPrint(ctx.a, "{s}{s}", .{ prefix, body });
                if (!project_masks and which == @as(usize, @intFromBool(index >= 2)))
                    try Case.contains(out, decorated)
                else
                    try Case.absent(out, decorated);
            }
        }
        try Case.contains(out, "indent fixture prose");
        try Case.contains(out, "end fixture prose");
        try Case.contains(out, "~~~~");
        try Case.absent(out, "old| indent fixture prose");
        try Case.absent(out, "next| indent fixture prose");
        try Case.absent(out, "old| end fixture prose");
        try Case.absent(out, "next| end fixture prose");
        try Case.absent(out, "old| ~~~~");
        try Case.absent(out, "next| ~~~~");
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "Reloaded:"));
        try std.testing.expectEqualStrings(malformed, try ctx.read(profile));
        try std.testing.expectEqualStrings(project_value, try ctx.read(project));
    }

    try ctx.write(project, "{}");
    try ctx.write(profile, changed);
    const piped_reply = "piped indent prose\n~~~~\npiped indent body\n~~~~\npiped indent after";
    try ctx.answers(&.{piped_reply});
    const plain = try ctx.pi(&.{ "--no-session", "-i", "--tui-mode", "fullscreen", "--no-tools" }, .{
        .input = "/reload\nshow redirected indentation\n/quit\n",
    });
    const lf = "> " ++ piped_reply ++ "\n";
    const crlf = "> piped indent prose\r\n~~~~\r\npiped indent body\r\n~~~~\r\npiped indent after\r\n";
    try std.testing.expect(std.mem.indexOf(u8, plain.stdout, lf) != null or
        std.mem.indexOf(u8, plain.stdout, crlf) != null);
    try Case.contains(plain.stdout, "Reloaded:");
    try Case.absent(plain.stdout, "next| ");
    try Case.absent(plain.stdout, "\x1b[?1049h");
    try std.testing.expectEqualStrings(changed, try ctx.read(profile));
    try std.testing.expectEqualStrings("{}", try ctx.read(project));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn inlineStreamedMarkdownIndent(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const profile = "agent/settings.json";
    const indent = "|inline-stream| ";
    const configured = "{\"markdown\":{\"codeBlockIndent\":\"" ++ indent ++ "\"}}";
    const before = "cfg50 regular stream prose before";
    const first_start = "cfg50 regular stream ";
    const first = first_start ++ "first body";
    const second = "cfg50 regular stream second body";
    const after = "cfg50 regular stream prose complete";
    const pair = "\x60\x60";
    const wide = pair ++ pair;
    const short = pair ++ "\x60";
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(profile, configured);
    try ctx.answersValue(.{.{
        .chunks = &.{
            before ++ "\n" ++ pair,
            pair ++ "zig\n" ++ first_start,
            "first body\n" ++ pair,
            "\x60\n" ++ second ++ "\n" ++ pair,
            pair ++ "\n" ++ after,
        },
        .expect = .{ .streaming = true },
    }});

    const output = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        // Regular is the final mode flag, overriding the stock fullscreen default.
        .flags = &.{ "--stream", "--no-tools", "--tui-mode", "regular" },
        .stages = &.{
            .{ .wait_for = .{ .saw = "> " }, .keys = "show regular streamed indentation\n" },
            .{ .wait_for = .{ .saw = after }, .keys = "/quit\n" },
        },
    }));

    const lf = before ++ "\n" ++ wide ++ "zig\n" ++ indent ++ first ++ "\n" ++ indent ++ short ++
        "\n" ++ indent ++ second ++ "\n" ++ wide ++ "\n" ++ after;
    const crlf = before ++ "\r\n" ++ wide ++ "zig\r\n" ++ indent ++ first ++ "\r\n" ++ indent ++ short ++
        "\r\n" ++ indent ++ second ++ "\r\n" ++ wide ++ "\r\n" ++ after;
    try std.testing.expect(std.mem.indexOf(u8, output, lf) != null or std.mem.indexOf(u8, output, crlf) != null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, output, indent));
    try Case.absent(output, "session entries");
    try Case.absent(output, "\x1b[?1049h");
    try std.testing.expectEqualStrings(configured, try ctx.read(profile));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn streamedMarkdownIndent(ctx: *Case) !void {
    // Complete raw rows are part of this assertion; ConPTY deltas are not.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const profile = "agent/settings.json";
    const indent = "|stream| ";
    const configured = "{\"markdown\":{\"codeBlockIndent\":\"" ++ indent ++ "\",\"mermaid\":\"streaming\"}}";
    const archive = "streamed-code-indent.jsonl";
    const prompt_text = "show the local split stream fixture";
    const prose_before = "cfg50 stream before";
    const first = "cfg50 code alpha";
    const second = "cfg50 code beta";
    const middle = "cfg50 plain between";
    const prose_after = "cfg50 stream finished";
    const edge = "A[Source] --> B[Result]";
    const draw = "[Source] --> [Result]";

    // Split the ordinary opener, its first body line, its real closer, and the
    // Mermaid opener and closer. The short fence is still an ordinary body row.
    const first_delta = prose_before ++ "\n~~";
    const second_delta = "~~zig\ncfg50 code ";
    const third_delta = "alpha\n~~~\n" ++ second ++ "\n~~";
    const fourth_delta = "~~\n" ++ middle ++ "\n~~~mer";
    const fifth_delta = "maid\nflowchart LR\n" ++ edge ++ "\n~~";
    const sixth_delta = "~\n" ++ prose_after;
    const answer = first_delta ++ second_delta ++ third_delta ++ fourth_delta ++ fifth_delta ++ sixth_delta;
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(profile, configured);
    try ctx.answersValue(.{.{
        .chunks = &.{ first_delta, second_delta, third_delta, fourth_delta, fifth_delta, sixth_delta },
        .expect = .{ .streaming = true },
    }});
    const output = try stripSgr(ctx, try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--stream", "--no-tools" },
        .stages = &.{
            .{ .keys = prompt_text ++ "\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    })));
    for ([_][]const u8{ "~~~~zig", indent ++ first, indent ++ "~~~", indent ++ second, "~~~~", middle }) |row|
        try Case.expectLine(output, row);

    // Applying the non-whitespace indent before Mermaid would corrupt its
    // source header. The displayed edge must instead follow the ordinary code.
    var cursor: usize = 0;
    for ([_][]const u8{ prose_before, "~~~~zig", indent ++ first, indent ++ "~~~", indent ++ second, "~~~~", middle, draw, prose_after }) |part| {
        try Case.contains(output[cursor..], part);
        cursor += std.mem.indexOf(u8, output[cursor..], part).? + part.len;
    }
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, output, indent));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, draw));
    try Case.absent(output, "flowchart LR");
    try Case.absent(output, edge);
    try ctx.expectUsers(archive, &.{prompt_text});
    const saved_archive = try ctx.read(archive);
    const journal = try ctx.jsonLines(saved_archive);
    const replies = try ctx.pick(journal, "role", "assistant");
    try std.testing.expectEqual(@as(usize, 1), replies.len);
    try std.testing.expectEqualStrings(answer, try Case.text(replies[0], "content"));

    const piped = try ctx.pi(&.{ "-i", "--stream", "--no-session", "--no-tools" }, .{ .input = prompt_text ++ "\n/quit\n" });
    try Case.contains(piped.stdout, answer);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, piped.stdout, answer));
    try Case.absent(piped.stdout, indent);
    try Case.absent(piped.stdout, draw);
    try std.testing.expectEqualStrings(configured, try ctx.read(profile));
    try std.testing.expectEqualStrings(saved_archive, try ctx.read(archive));
}

fn themeDepth(ctx: *Case) !void {
    try ctx.write("depth.json", "{\"name\":\"demo\",\"colors\":{\"accent\":\"#123456\",\"mdHeading\":\"#abc\",\"mdCode\":233}}");
    const flags = &[_][]const u8{ "--theme", "depth.json", "--use-theme", "demo" };
    try ctx.answers(&.{"# Title"});
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("PI_TRUE_COLOR", "1");
    // Redirection stays plain even if the environment explicitly asks for RGB.
    const plain = try ctx.pi(&.{ "-i", "--theme", "depth.json", "--use-theme", "demo", "--no-session" }, .{ .input = "title\n/quit\n" });
    try Case.contains(plain.stdout, "# Title");
    try Case.absent(plain.stdout, "\x1b[38;");
    // ConPTY rewrites SGR; exact color bytes are checked on POSIX terminals.
    if (comptime builtin.os.tag != .windows) {
        const setting_values = [_][]const u8{ "false", "true", "\"auto\"", "\"auto\"" };
        const env = [_][]const u8{ "1", "0", "0", "1" };
        for (setting_values, env, [_]bool{ false, true, false, true }) |raw, forced, rgb| {
            const json = try std.fmt.allocPrint(ctx.a, "{{\"terminal\":{{\"trueColor\":{s}}}}}", .{raw});
            try ctx.write("agent/settings.json", json);
            try ctx.env.put("PI_TRUE_COLOR", forced);
            const out = try checkTerm(try terminal.run(ctx, .{
                .keys = "/reload\rtitle\r/quit\r",
                .no_session = true,
                .flags = flags,
            }));
            try Case.contains(out, if (rgb) "\x1b[38;2;18;52;86m" else "\x1b[38;5;23m");
            try Case.contains(out, if (rgb) "\x1b[38;2;170;187;204m" else "\x1b[38;5;146m");
            try Case.absent(out, if (rgb) "\x1b[38;5;23m" else "\x1b[38;2;");
            try Case.contains(try stripSgr(ctx, out), "# Title");
            try std.testing.expectEqualStrings(json, try ctx.read("agent/settings.json"));
        }
    }
}

fn reloadOwnerTrueColor(ctx: *Case) !void {
    // Exact phase-local raw SGR is not a ConPTY rendered-cell assertion.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const profile = "agent/settings.json";
    const initial = "{\"terminal\":{\"trueColor\":false}}";
    const enabled = "{\"terminal\":{\"trueColor\":true}}";
    const malformed = "{\"terminal\":{\"trueColor\":\"True\"}}";
    const automatic = "{\"terminal\":{\"trueColor\":\"auto\"}}";
    const theme_file = "owner-depth.json";
    const theme_bytes = "{\"name\":\"owner-depth\",\"colors\":{\"mdLink\":\"#abc\",\"mdCode\":34,\"syntaxKeyword\":233}}";
    const valid_id = "cfg28-depth-enable";
    const bad_id = "cfg28-depth-bad";
    const auto_id = "cfg28-depth-auto";
    const wrote_valid = "cfg28 owner depth enabled on disk";
    const wrote_bad = "cfg28 invalid depth written on disk";
    const wrote_auto = "cfg28 owner depth auto on disk";

    const Fixture = struct {
        fn paint(c: *Case, tag: []const u8) !Case.Json {
            const content = try std.fmt.allocPrint(c.a, "cfg28 begin {s}\n[{s}](file:never)\n\x60\x60\x60zig\nconst {s} = 1;\n\x60\x60\x60\ncfg28 end {s}", .{ tag, tag, tag, tag });
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .content = content,
                .expect = .{ .streaming = false },
            }, .{}));
        }

        fn writeProfile(c: *Case, value: []const u8, id: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .tool_calls = .{.{ .id = id, .name = "write", .arguments = .{ .path = "agent/settings.json", .content = value } }},
                .expect = .{ .streaming = false },
            }, .{}));
        }

        fn wroteProfile(c: *Case, value: []const u8, id: []const u8, content: []const u8) !Case.Json {
            const receipt = try std.fmt.allocPrint(c.a, "Wrote {d} bytes to agent/settings.json", .{value.len});
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .content = content,
                .expect = .{
                    .streaming = false,
                    .last_contains = receipt,
                    .last_tool_call_id = id,
                    .last_is_error = false,
                },
            }, .{}));
        }

        fn advance(output: []const u8, from: usize, marker: []const u8) !usize {
            try Case.contains(output[from..], marker);
            return from + std.mem.indexOf(u8, output[from..], marker).? + marker.len;
        }
    };

    const Probe = struct {
        tag: []const u8,
        rgb: bool,
        receipt: ?[]const u8 = null,
        reloaded: bool = false,
    };
    const phases = [_]Probe{
        .{ .tag = "depthinitial", .rgb = false },
        .{ .tag = "depthpending", .rgb = false, .receipt = wrote_valid },
        .{ .tag = "depthcommitted", .rgb = true, .reloaded = true },
        .{ .tag = "depthretained", .rgb = true, .receipt = wrote_bad, .reloaded = true },
        .{ .tag = "depthauto", .rgb = false, .receipt = wrote_auto, .reloaded = true },
    };
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("PI_TRUE_COLOR", "0");
    _ = ctx.env.orderedRemove("NO_COLOR");
    try ctx.write(profile, initial);
    try ctx.write(theme_file, theme_bytes);
    try ctx.answersValue([_]Case.Json{
        try Fixture.paint(ctx, phases[0].tag),
        try Fixture.writeProfile(ctx, enabled, valid_id),
        try Fixture.wroteProfile(ctx, enabled, valid_id, wrote_valid),
        try Fixture.paint(ctx, phases[1].tag),
        try Fixture.paint(ctx, phases[2].tag),
        try Fixture.writeProfile(ctx, malformed, bad_id),
        try Fixture.wroteProfile(ctx, malformed, bad_id, wrote_bad),
        try Fixture.paint(ctx, phases[3].tag),
        try Fixture.writeProfile(ctx, automatic, auto_id),
        try Fixture.wroteProfile(ctx, automatic, auto_id, wrote_auto),
        try Fixture.paint(ctx, phases[4].tag),
    });
    const output = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .flags = &.{ "--theme", theme_file, "--use-theme", "owner-depth", "--approve", "--tools", "write" },
        .timeout_ms = 24000,
        .stages = &.{
            .{ .keys = "show initial depth fixture\r" },
            .{ .wait_for = .prompt, .keys = "write enabled depth fixture\r" },
            .{ .wait_for = .prompt, .keys = "show uncommitted depth fixture\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "show committed depth fixture\r" },
            .{ .wait_for = .prompt, .keys = "write malformed depth fixture\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "show retained depth fixture\r" },
            .{ .wait_for = .prompt, .keys = "write auto depth fixture\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "show auto depth fixture\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    }));

    const indexed = "\x1b[38;5;146m";
    const rgb = "\x1b[38;2;170;187;204m";
    var cursor: usize = 0;
    for (phases) |phase| {
        if (phase.receipt) |receipt| cursor = try Fixture.advance(output, cursor, receipt);
        if (phase.reloaded) cursor = try Fixture.advance(output, cursor, "Reloaded:");
        const open = try std.fmt.allocPrint(ctx.a, "cfg28 begin {s}", .{phase.tag});
        const close = try std.fmt.allocPrint(ctx.a, "cfg28 end {s}", .{phase.tag});
        const first = try Fixture.advance(output, cursor, open);
        cursor = try Fixture.advance(output, first, close);
        const paint = output[first .. cursor - close.len];
        const expected = try std.fmt.allocPrint(ctx.a, "{s}[{s}]", .{ if (phase.rgb) rgb else indexed, phase.tag });
        const opposite = try std.fmt.allocPrint(ctx.a, "{s}[{s}]", .{ if (phase.rgb) indexed else rgb, phase.tag });
        try Case.contains(paint, expected);
        try Case.absent(paint, opposite);
        try Case.contains(paint, "\x1b[38;5;233mconst");
        const code = try std.fmt.allocPrint(ctx.a, "const {s} = 1;", .{phase.tag});
        try Case.contains(try stripSgr(ctx, paint), code);
    }
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, output, "Reloaded:"));
    try t.expectEqualStrings(automatic, try ctx.read(profile));
    try t.expectEqualStrings(theme_bytes, try ctx.read(theme_file));
    try t.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn explicitThemeSelectionReload(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const file = "cli032-selection.json";
    const wanted = "cli032-wanted";
    const paired = "\u{a0}" ++ wanted ++ "\u{feff}/\u{feff}" ++ wanted ++ "\u{a0}";
    const present = "{\"name\":\"" ++ wanted ++ "\",\"colors\":{\"accent\":42}}";
    const absent = "{\"name\":\"cli032-renamed\",\"colors\":{\"accent\":67}}";
    const malformed = "{\"name\":\"" ++ wanted ++ "\",\"colors\":{\"accent\":null}}";
    const hide_receipt = "cli032 valid rename receipt";
    const bad_receipt = "cli032 malformed file receipt";
    const restore_receipt = "cli032 restored file receipt";

    const Fixture = struct {
        fn write(c: *Case, bytes: []const u8, id: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .tool_calls = .{.{ .id = id, .name = "write", .arguments = .{ .path = file, .content = bytes } }},
                .expect = .{ .streaming = false },
            }, .{}));
        }

        fn receipt(c: *Case, bytes: []const u8, id: []const u8, marker: []const u8) !Case.Json {
            const exact = try std.fmt.allocPrint(c.a, "Wrote {d} bytes to " ++ file, .{bytes.len});
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .content = marker,
                .expect = .{ .streaming = false, .last_contains = exact, .last_tool_call_id = id, .last_is_error = false },
            }, .{}));
        }

        fn ordered(output: []const u8, markers: []const []const u8) !void {
            var from: usize = 0;
            for (markers) |marker| {
                try Case.contains(output[from..], marker);
                from += std.mem.indexOf(u8, output[from..], marker).? + marker.len;
            }
        }
    };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.write(file, present);
    try ctx.answersValue([_]Case.Json{
        try Fixture.write(ctx, absent, "cli032-hide"),
        try Fixture.receipt(ctx, absent, "cli032-hide", hide_receipt),
        try Fixture.write(ctx, malformed, "cli032-invalid"),
        try Fixture.receipt(ctx, malformed, "cli032-invalid", bad_receipt),
        try Fixture.write(ctx, present, "cli032-restore"),
        try Fixture.receipt(ctx, present, "cli032-restore", restore_receipt),
    });
    const picked = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .flags = &.{ "--no-themes", "--theme", file, "--use-theme", paired, "--approve", "--tools", "write" },
        .timeout_ms = 24000,
        .stages = &.{
            .{ .keys = "/theme cli032-unknown\r" },
            .{ .wait_for = .prompt, .keys = "/theme\r" },
            .{ .wait_for = .{ .saw = "Select theme" }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "Rename the fictional palette.\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Theme: system" }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "Write the malformed fictional palette.\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Theme: system" }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "Restore the fictional palette.\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Theme: " ++ wanted }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/theme\r" },
            .{ .wait_for = .{ .saw = "Select theme" }, .keys = "light\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Theme: light" }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    }));
    try Fixture.ordered(try stripSgr(ctx, picked), &.{
        "UnknownTheme",      "Select theme", hide_receipt,    "Reloaded:",     "Theme: system",
        bad_receipt,         "InvalidColor", "Theme: system", restore_receipt, "Reloaded:",
        "Theme: " ++ wanted, "Select theme", "Theme: light",  "Reloaded:",     "Theme: light",
    });
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, picked, "Reloaded:"));
    try t.expectEqualStrings(present, try ctx.read(file));

    const manual = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .flags = &.{ "--no-themes", "--theme", file, "--use-theme", paired },
        .timeout_ms = 12000,
        .stages = &.{
            .{ .keys = "/theme light\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Theme: light" }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    }));
    try Fixture.ordered(try stripSgr(ctx, manual), &.{ "* light", "Reloaded:", "Theme: light" });
    try t.expectEqualStrings(present, try ctx.read(file));
    try t.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn terminalAppearanceThemes(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    _ = ctx.env.orderedRemove("NO_COLOR");
    const Probe = struct { hint: []const u8, setting: []const u8, flags: []const []const u8 = &.{}, blue: bool };
    for ([_]Probe{
        .{ .hint = "0;7", .setting = "system", .blue = true },
        .{ .hint = "0;8", .setting = "system", .blue = false },
        .{ .hint = "0;15", .setting = "light/dark", .blue = true },
        .{ .hint = "0;default", .setting = "light/dark", .blue = false },
        .{ .hint = "0;15", .setting = "light/dark", .flags = &.{ "--use-theme", "dark" }, .blue = false },
    }) |probe| {
        try ctx.env.put("COLORFGBG", probe.hint);
        const profile_json = try std.fmt.allocPrint(ctx.a, "{{\"theme\":\"{s}\"}}", .{probe.setting});
        try ctx.write("agent/settings.json", profile_json);
        const output = try checkTerm(try terminal.run(ctx, .{
            .no_session = true,
            .flags = probe.flags,
            .keys = "/quit\r",
        }));
        try Case.contains(try stripSgr(ctx, output), "pi (pi-zig)");
        // ConPTY can translate the exact SGR; native unit tests cover both palette values there.
        if (comptime builtin.os.tag != .windows) {
            try Case.contains(output, if (probe.blue) "\x1b[34mpi (pi-zig)" else "\x1b[36mpi (pi-zig)");
            try Case.absent(output, if (probe.blue) "\x1b[36mpi (pi-zig)" else "\x1b[34mpi (pi-zig)");
        }
        try std.testing.expectEqualStrings(profile_json, try ctx.read("agent/settings.json"));
    }
    try ctx.env.put("NO_COLOR", "1");
    const plain = try checkTerm(try terminal.run(ctx, .{ .no_session = true, .keys = "/quit\r" }));
    try Case.contains(try stripSgr(ctx, plain), "pi (pi-zig)");
    try Case.absent(plain, "\x1b[34mpi (pi-zig)");
    try Case.absent(plain, "\x1b[36mpi (pi-zig)");
}

fn truecolor(ctx: *Case) !void {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    try ctx.write("demo.json", "{\"name\":\"demo\",\"colors\":{" ++
        "\"accent\":\"#123456\",\"mdHeading\":\"#abc\",\"mdCode\":233,\"success\":\"okhsl(159 59% 67%)\"," ++
        "\"syntaxKeyword\":221,\"mdLink\":88,\"syntaxNumber\":\"#f50\"}}");
    // The terminal is private; marker is untrusted presentation data and is
    // never emitted to the outside console even if the fixture fails.
    try ctx.answers(&.{"# Example\r\n" ++ "\x60\x60\x60zig\nconst ok = 42;\n\x60\x60\x60\n[label](file:never)\x1b]52;bad\x07"});
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("COLORTERM", "truecolor");
    for ([_]bool{ false, true }) |no_color| {
        if (no_color) try ctx.env.put("NO_COLOR", "1") else _ = ctx.env.orderedRemove("NO_COLOR");
        const out = try checkTerm(try terminal.run(ctx, .{
            .keys = "demo\r/quit\r",
            .no_session = true,
            .flags = &.{ "--theme", "demo.json", "--use-theme", "demo" },
        }));
        for ([_][]const u8{ "\x1b[?2004h", "\x1b[?2004l", "\x1b[?1049h", "\x1b[?1049l", "session entries" }) |required|
            try Case.contains(out, required);
        const plain = try stripSgr(ctx, out);
        try Case.contains(plain, "const ok = 42;");
        try Case.contains(plain, "[label](file:never)");
        try Case.absent(out, "\x1b]");
        for ([_][]const u8{
            "\x1b[38;2;18;52;86m", "\x1b[38;2;170;187;204m", "\x1b[38;5;233m",
            "\x1b[38;5;221mconst", "\x1b[38;5;88m[label]",   "\x1b[38;2;255;85;0m42",
        }) |style| {
            if (no_color) try Case.absent(out, style) else try Case.contains(out, style);
        }
    }
}

fn rawEditor(ctx: *Case) !void {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    try ctx.write("agent/prompts/demo.md", "expanded: $1");
    try ctx.write("keys.json", "{\"app.tools.expand\":\"f5\"}");
    try ctx.answers(&.{ "reply-0", "reply-1", "reply-2", "reply-3", "reply-4", "reply-5", "reply-6", "reply-7" });
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const out = try checkTerm(try terminal.run(ctx, .{
        .session = "tty.jsonl",
        .flags = &.{ "--keybindings", "keys.json" },
        .timeout_ms = 24000,
        .stages = &.{
            .{ .keys = "never-send\x03" },
            .{ .wait_for = .prompt, .keys = "ac\x1b[Db\x05\x17\x19 bad\x1f\r" },
            .{ .wait_for = .prompt, .keys = "\x1b[A!\r" },
            .{ .wait_for = .prompt, .keys = "/de\tvalue\r" },
            .{ .wait_for = .prompt, .keys = "\x1b[200~/quit\r\n/new\x1b[201~\r" },
            .{ .wait_for = .prompt, .keys = "left\x1b\rright\r" },
            .{ .wait_for = .prompt, .keys = "/login openai dummy-marker\r" },
            .{ .wait_for = .prompt, .keys = "\x1b[A?\r" },
            .{ .wait_for = .prompt, .keys = "\x12" },
            .{ .wait_for = .prompt, .keys = "\x10" },
            .{ .wait_for = .prompt, .keys = "\x1b[Z" },
            .{ .wait_for = .prompt, .keys = "\x1b[15~" },
            .{ .wait_for = .prompt, .keys = "\x1bp" },
            .{ .wait_for = .prompt, .keys = "\x04" },
        },
    }));
    try ctx.expectUsers("tty.jsonl", &.{ "abc", "abc!", "expanded: value", "/quit\n/new", "left\nright", "abc!?" });
    try Case.absent(out, "dummy-marker");
    for ([_][]const u8{
        "[hidden]",              "Reloaded:",   "/cycle-model previous", "Thinking (prompt guidance): minimal",
        "Tool output: expanded", "\x1b[?1049l",
    }) |marker| try Case.contains(out, marker);
}

fn cancelStream(ctx: *Case) !void {
    return cancelStreamWithKey(ctx, "\x03");
}

fn interruptAlias(ctx: *Case) !void {
    try ctx.write("agent/keybindings.json", "{\"app.interrupt\":\"f7\"}");
    return cancelStreamWithKey(ctx, "\x1b[18~");
}

fn interruptEscape(ctx: *Case) !void {
    try ctx.write("agent/keybindings.json", "{\"app.interrupt\":\"escape\"}");
    return cancelStreamWithKey(ctx, "\x1b[27u");
}

fn cancelStreamWithKey(ctx: *Case, cancel_key: []const u8) !void {
    var gate: Endpoint.Gate = .{};
    const replies = [_]Endpoint.Reply{
        .{ .content_type = "text/event-stream", .body = "data: {\"choices\":[{\"delta\":{\"content\":\"tentative\"},\"finish_reason\":null}]}\r\n\r\n", .wait_gate = &gate, .gate_ms = 7000, .extra_length = 50 },
        .{ .content_type = "text/event-stream", .body = "data: {\"choices\":[{\"delta\":{\"content\":\"recovered\"},\"finish_reason\":\"stop\"}]}\r\n\r\ndata: [DONE]\r\n\r\n" },
    };
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &replies);
    defer server.destroy();
    defer gate.release();
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"terminal\":{\"showTerminalProgress\":true}}");
    const output = try checkTerm(try terminal.run(ctx, .{
        .fixture_url = url,
        .force_stream = true,
        .timeout_ms = 22000,
        .stage_timeout_ms = 4000,
        .stages = &.{
            .{ .keys = "discard me\r" },
            .{ .wait_for = .{ .saw = "tentative" }, .keys = cancel_key },
            .{ .wait_for = .{ .saw = "Model request cancelled." }, .keys = "keep this\r", .release = &gate.released },
            .{ .wait_for = .{ .saw = "recovered" }, .keys = "/quit\r" },
        },
    }));
    if (comptime builtin.os.tag != .windows) {
        const before = std.mem.indexOf(u8, output, progress_active) orelse return error.MissingFixture;
        const clear = std.mem.indexOf(u8, output, progress_clear) orelse return error.MissingFixture;
        const cancelled = std.mem.indexOf(u8, output, "Model request cancelled.") orelse return error.MissingFixture;
        try std.testing.expect(before < clear and clear < cancelled);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, progress_active));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, progress_clear));
    }
    const rows = try ctx.jsonLines(try ctx.read("windows.jsonl"));
    var contents: std.ArrayList([]const u8) = .empty;
    for (rows) |row| {
        if (row.object.get("content")) |txt| try contents.append(ctx.a, try Case.jsonText(txt));
    }
    try Case.expectStringList(&.{ "keep this", "recovered" }, contents.items);
    const seen = try server.finish();
    try std.testing.expectEqual(@as(usize, 2), seen.len);
    try std.testing.expect(!gate.expired.load(.acquire));
    try Case.absent(seen[1].bytes, "discard me");
    try Case.absent(seen[1].bytes, "tentative");
}

fn toolFixture(ctx: *Case, key: []const u8, color: []const u8) !Case.Json {
    const binding = try std.json.Stringify.valueAlloc(ctx.a, .{ .@"pi.help" = key }, .{});
    const config = try std.json.Stringify.valueAlloc(ctx.a, .{
        .name = "reloaded-custom",
        .colors = .{ .accent = color },
    }, .{});
    const data = try std.json.Stringify.valueAlloc(ctx.a, .{ .tool_calls = .{
        .{ .id = "one", .name = "write", .arguments = .{ .path = "keys.json", .content = binding } },
        .{ .id = "two", .name = "write", .arguments = .{ .path = "theme.json", .content = config } },
    } }, .{});
    return ctx.parse(data);
}

fn reloadAtomic(ctx: *Case) !void {
    try ctx.write("keys.json", "{\"pi.help\":\"f8\"}");
    try ctx.write("theme.json", "{\"name\":\"original\",\"colors\":{\"accent\":\"#123\"}}");
    const reply = [_]Case.Json{
        try toolFixture(ctx, "f7", "invalid"),
        try ctx.parse("{\"content\":\"ok\"}"),
        try toolFixture(ctx, "ctrl+c", "#abc"),
        try ctx.parse("{\"content\":\"bad\"}"),
        try toolFixture(ctx, "f9", "#abc"),
        try ctx.parse("{\"content\":\"fixed\"}"),
    };
    try ctx.answersValue(reply);
    const out = try ctx.pi(&.{ "-i", "--keybindings", "keys.json", "--theme", "theme.json", "--tools", "write", "--no-session" }, .{
        .input = "bad theme\n/reload\n/hotkeys\n/theme\nbad keys\n/reload\n/hotkeys\n/theme\nupdated\n/reload\n/hotkeys\n/theme\n/quit\n",
    });
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.stdout, "f8 -> /help"));
    try Case.absent(out.stdout, "f7 -> /help");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stdout, "f9 -> /help"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.stdout, "original"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stdout, "reloaded-custom"));
}

fn reloadStreamedMarkdownIndent(ctx: *Case) !void {
    // Exact decorated output rows come from the owned POSIX test terminal.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const profile = "agent/settings.json";
    const project = ".pi/settings.json";
    const initial = "{\"markdown\":{\"codeBlockIndent\":\"old| \"}}";
    const changed = "{\"markdown\":{\"codeBlockIndent\":\"next| \"}}";
    const malformed = "{\"markdown\":{\"codeBlockIndent\":false}}";
    const before = "cfg50 stream initial body";
    const pending = "cfg50 stream pending body";
    const committed = "cfg50 stream committed body";
    const retained = "cfg50 stream retained body";
    const wrote_valid = "cfg50 stream owner value written";
    const wrote_bad = "cfg50 stream malformed value written";
    const valid_id = "cfg50-stream-owner-next";
    const bad_id = "cfg50-stream-owner-malformed";

    const Fixture = struct {
        fn fenced(c: *Case, line: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .chunks = [_][]const u8{ "cfg50 reload prose\n~~", "~~\n", line, "\n~~", "~~\ncfg50 reload fence done" },
                .expect = .{ .streaming = true },
            }, .{}));
        }

        fn writeProfile(c: *Case, value: []const u8, id: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .tool_calls = .{.{ .id = id, .name = "write", .arguments = .{ .path = "agent/settings.json", .content = value } }},
                .expect = .{ .streaming = true },
            }, .{}));
        }

        fn wroteProfile(c: *Case, content: []const u8, value: []const u8, id: []const u8) !Case.Json {
            const completion = try std.fmt.allocPrint(c.a, "Wrote {d} bytes to agent/settings.json", .{value.len});
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .chunks = [_][]const u8{content},
                .expect = .{
                    .streaming = true,
                    .last_contains = completion,
                    .last_tool_call_id = id,
                    .last_is_error = false,
                },
            }, .{}));
        }
    };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(profile, initial);
    try ctx.write(project, "{}");
    try ctx.answersValue([_]Case.Json{
        try Fixture.fenced(ctx, before),
        try Fixture.writeProfile(ctx, changed, valid_id),
        try Fixture.wroteProfile(ctx, wrote_valid, changed, valid_id),
        try Fixture.fenced(ctx, pending),
        try Fixture.fenced(ctx, committed),
        try Fixture.writeProfile(ctx, malformed, bad_id),
        try Fixture.wroteProfile(ctx, wrote_bad, malformed, bad_id),
        try Fixture.fenced(ctx, retained),
    });
    const output = try stripSgr(ctx, try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .flags = &.{ "--stream", "--approve", "--tools", "write" },
        .timeout_ms = 19000,
        .stages = &.{
            .{ .keys = "show initial streamed indentation\r" },
            .{ .wait_for = .prompt, .keys = "write owned streamed indentation\r" },
            .{ .wait_for = .prompt, .keys = "show pending streamed indentation\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "show committed streamed indentation\r" },
            .{ .wait_for = .prompt, .keys = "write malformed streamed indentation\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "show retained streamed indentation\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    })));

    for ([_][]const u8{ "old| " ++ before, "old| " ++ pending, "next| " ++ committed, "next| " ++ retained }) |row| {
        try Case.expectLine(output, row);
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, output, row));
    }
    for ([_][]const u8{
        "next| " ++ before,        "next| " ++ pending,        "old| " ++ committed, "old| " ++ retained,
        "old| cfg50 reload prose", "next| cfg50 reload prose", "old| ~~~~",          "next| ~~~~",
    }) |unexpected| try Case.absent(output, unexpected);
    var ordered_cursor: usize = 0;
    for ([_][]const u8{
        "old| " ++ before,     wrote_valid, "old| " ++ pending, "Reloaded:",
        "next| " ++ committed, wrote_bad,   "Reloaded:",        "next| " ++ retained,
    }) |part| {
        try Case.contains(output[ordered_cursor..], part);
        ordered_cursor += std.mem.indexOf(u8, output[ordered_cursor..], part).? + part.len;
    }
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, output, "Reloaded:"));
    try t.expectEqualStrings(malformed, try ctx.read(profile));
    try t.expectEqualStrings("{}", try ctx.read(project));
    try t.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn reloadLocalPresentation(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const initial = "{\"markdown\":{\"mermaid\":\"off\"}}";
    const later = "{\"markdown\":{\"mermaid\":\"final\"}}";
    try ctx.write("agent/settings.json", initial);
    const before = "~~~mermaid\nflowchart LR\nA[Before] --> B[Plain]\n~~~\ninitial diagram done";
    const after = "~~~mermaid\nflowchart LR\nA[After] --> B[Rendered]\n~~~\nlater diagram done";
    const write = try std.json.Stringify.valueAlloc(ctx.a, .{ .tool_calls = .{
        .{ .id = "only", .name = "write", .arguments = .{ .path = "agent/settings.json", .content = later } },
    } }, .{});
    const reply = [_]Case.Json{
        try ctx.parse(try std.json.Stringify.valueAlloc(ctx.a, .{ .content = before }, .{})),
        try ctx.parse(write),
        try ctx.parse("{\"content\":\"owned fictional profile updated\"}"),
        try ctx.parse(try std.json.Stringify.valueAlloc(ctx.a, .{ .content = after }, .{})),
    };
    try ctx.answersValue(reply);
    const output = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .flags = &.{ "--tools", "write" },
        .stages = &.{
            .{ .keys = "first diagram\r" },
            .{ .wait_for = .{ .saw = "initial diagram done" }, .keys = "edit the owned fixture\r" },
            .{ .wait_for = .{ .saw = "owned fictional profile updated" }, .keys = "/reload\r" },
            .{ .wait_for = .{ .saw = "Reloaded:" }, .keys = "last diagram\r" },
            .{ .wait_for = .{ .saw = "later diagram done" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(output, "A[Before] --> B[Plain]");
    try Case.contains(output, "[After] --> [Rendered]");
    try Case.absent(output, "A[After] --> B[Rendered]");
    try std.testing.expectEqualStrings(later, try ctx.read("agent/settings.json"));
}

fn configuredTree(ctx: *Case) !void {
    const startup = "{\"treeFilterMode\":\"labeled-only\"}";
    const project = "{\"treeFilterMode\":\"all\"}";
    try ctx.write("agent/settings.json", startup);
    try ctx.write(".pi/settings.json", project);
    try ctx.answers(&.{ "root answer", "first", "other", "final" });
    const output = try run(ctx, "root\rleft\r/label m4 branch-one\r/tree m2\rright\r/tree\r\r" ++ "last\r/quit\r", false);
    try std.testing.expectEqualStrings(try property(ctx, "first", "id"), try property(ctx, "last", "parentId"));
    try std.testing.expectEqualStrings(try property(ctx, "right", "parentId"), try property(ctx, "left", "parentId"));
    try std.testing.expectEqualStrings(startup, try ctx.read("agent/settings.json"));
    try std.testing.expectEqualStrings(project, try ctx.read(".pi/settings.json"));
    try Case.contains(output, "Branch selected.");
}

fn omittedOwnedTreeFilter(ctx: *Case) !void {
    const archive = "tree-mode-implicit-default.jsonl";
    const profile = "agent/settings.json";
    const source =
        \\{"type":"header","id":"tree-mode-implicit-default","cwd":".","tipId":"m5","next_seq":6}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"root of the implicit tree"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"","stopReason":"stop","piZigLabel":"empty-side"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"custom","customType":"fiction","display":false,"content":"UNPAINTED-TREE-BOOKKEEPING"}
        \\{"type":"message","id":"m4","parentId":"m1","role":"user","content":"current tree question"}
        \\{"type":"message","id":"m5","parentId":"m4","role":"assistant","content":"current tree reply","stopReason":"stop"}
        \\
    ;
    try ctx.write(archive, source);
    try ctx.write(".pi/settings.json", "{}");
    try ctx.answers(&.{"unexpected model call for implicit tree"});
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    for ([_][]const u8{ "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "TMUX", "STY" }) |key| {
        _ = ctx.env.swapRemove(key);
    }
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    for ([_]struct { profile_bytes: []const u8, mode: []const u8 }{
        .{ .profile_bytes = "{}", .mode = " default Filter:" },
        .{ .profile_bytes = "{\"treeFilterMode\":\"all\"}", .mode = " all Filter:" },
    }) |case| {
        try ctx.write(profile, case.profile_bytes);
        const output = try checkTerm(try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ "--no-tools", "--session", archive },
            .stages = &.{
                .{ .keys = "/tree\r" },
                .{ .wait_for = .{ .saw = case.mode }, .keys = "\x03" },
                .{ .wait_for = .prompt, .keys = "/quit\r" },
            },
        }));
        try Case.contains(output, case.mode);
        try Case.contains(output, "current tree reply");
        if (Case.eql(case.profile_bytes, "{}")) {
            try Case.absent(output, " all Filter:");
            try Case.absent(output, "[hidden custom message]");
        } else {
            try Case.absent(output, " default Filter:");
            try Case.contains(output, "[hidden custom message]");
        }
        try Case.absent(output, "empty-side");
        try Case.absent(output, "UNPAINTED-TREE-BOOKKEEPING");
        try Case.absent(output, "Branch selected.");
        try Case.absent(output, "unexpected model call for implicit tree");
        try std.testing.expectEqualStrings(case.profile_bytes, try ctx.read(profile));
        try std.testing.expectEqualStrings(source, try ctx.read(archive));
        try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
    }
}

fn reloadOwnedTreeFilter(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const Stage = @import("terminal_drive.zig").Stage;
    const profile = "agent/settings.json";
    const project = ".pi/settings.json";
    const initial = "{\"treeFilterMode\":\"labeled-only\"}";
    const fresh = "{\"treeFilterMode\":\"user-only\"}";
    const malformed = "{\"treeFilterMode\":false}";
    const omitted = "{}";
    const labeled = " labeled Filter: ";
    const users = " users Filter: ";
    const default_filter = " default Filter: ";
    const archive_text =
        \\{"type":"header","id":"cfg17-owned-tree-only","cwd":".","tipId":"m3"}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"cfg17 original bookmarked question","piZigLabel":"anchor"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"cfg17 original assistant reply","stopReason":"stop"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"user","content":"cfg17 unbookmarked original question"}
        \\
    ;
    const changes = [_]struct { request: []const u8, event: []const u8, id: []const u8, bytes: []const u8 }{
        .{ .request = "set fictional tree preference", .event = "q17 owner preference written", .id = "q17-valid", .bytes = fresh },
        .{ .request = "write fictional invalid tree preference", .event = "q17 invalid preference written", .id = "q17-invalid", .bytes = malformed },
        .{ .request = "omit fictional tree preference", .event = "q17 absent preference written", .id = "q17-absent", .bytes = omitted },
    };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    for ([_]bool{ false, true }) |project_masks| {
        const archive = if (project_masks) "tree-mode-project.jsonl" else "tree-mode-owner.jsonl";
        const project_bytes = if (project_masks) initial else "{}";
        try ctx.write(archive, archive_text);
        try ctx.write(profile, initial);
        try ctx.write(project, project_bytes);
        var replies: [changes.len * 2]Case.Json = undefined;
        var stages: std.ArrayList(Stage) = .empty;
        try stages.appendSlice(ctx.a, &.{
            .{ .keys = "/tree\r" },
            .{ .wait_for = .{ .saw = labeled }, .keys = "\x03" },
        });
        var last: []const u8 = labeled;
        for (changes, 0..) |change, i| {
            replies[2 * i] = try ctx.parse(try std.json.Stringify.valueAlloc(ctx.a, .{
                .tool_calls = .{.{ .id = change.id, .name = "write", .arguments = .{ .path = profile, .content = change.bytes } }},
                .expect = .{ .streaming = false, .last_contains = change.request },
            }, .{}));
            const receipt = try std.fmt.allocPrint(ctx.a, "Wrote {d} bytes to agent/settings.json", .{change.bytes.len});
            replies[2 * i + 1] = try ctx.parse(try std.json.Stringify.valueAlloc(ctx.a, .{
                .content = change.event,
                .expect = .{ .streaming = false, .last_contains = receipt, .last_tool_call_id = change.id, .last_is_error = false },
            }, .{}));
            const submitted = try std.fmt.allocPrint(ctx.a, "{s}\r", .{change.request});
            const next = if (project_masks) labeled else if (i + 1 == changes.len) default_filter else users;
            try stages.appendSlice(ctx.a, &.{
                .{ .wait_for = .prompt, .keys = submitted },
                .{ .wait_for = .{ .saw = change.event }, .keys = "/tree\r" },
                .{ .wait_for = .{ .saw = last }, .keys = "\x03" },
                .{ .wait_for = .prompt, .keys = "/reload\r" },
                .{ .wait_for = .{ .saw = "Reloaded:" }, .keys = "/tree\r" },
                .{ .wait_for = .{ .saw = next }, .keys = "\x03" },
            });
            last = next;
        }
        try stages.append(ctx.a, .{ .wait_for = .prompt, .keys = "/quit\r" });
        try ctx.answersValue(replies);
        const output = try checkTerm(try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ "--approve", "--tools", "write", "--session", archive },
            .timeout_ms = 25000,
            .stages = stages.items,
        }));
        try Case.contains(output, "cfg17 original bookmarked question");
        if (project_masks) {
            try Case.absent(output, users);
            try Case.absent(output, default_filter);
            try Case.absent(output, "cfg17 unbookmarked original question");
        } else {
            try Case.contains(output, "cfg17 unbookmarked original question");
            try Case.contains(output, default_filter);
        }
        try Case.absent(output, "Branch selected.");
        try std.testing.expectEqual(changes.len, std.mem.count(u8, output, "Reloaded:"));
        try std.testing.expectEqualStrings(archive_text, try ctx.read(archive));
        try std.testing.expectEqualStrings(project_bytes, try ctx.read(project));
        try std.testing.expectEqualStrings(omitted, try ctx.read(profile));
        try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
    }
}

fn skillCompletion(ctx: *Case) !void {
    const off = "{\"enableSkillCommands\":false}";
    const on = "{\"enableSkillCommands\":true}";
    const full = "beacon-tulip-rare";
    const skill_body = "A harmless named skill body for this fixture.";
    try ctx.write("agent/skills/" ++ full ++ "/SKILL.md", "---\ndescription: A local skill for autocomplete coverage\n---\n" ++ skill_body);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", off);
    try ctx.answers(&.{"offline visible completion reply"});
    const typed = "/skill:beacon\t\r/quit\r";
    // Assert what Tab actually leaves in the submitted editor. ConPTY may
    // coalesce intermediate frames when Tab and the next key are buffered.
    const hidden = try checkTerm(try terminal.run(ctx, .{ .keys = typed, .session = "hidden.jsonl" }));
    try Case.contains(hidden, "UnknownSkill");
    try Case.absent(hidden, "offline visible completion reply");

    try ctx.write("agent/settings.json", on);
    const visible = try checkTerm(try terminal.run(ctx, .{ .keys = typed, .session = "visible.jsonl" }));
    try Case.absent(visible, "UnknownSkill");
    try Case.contains(visible, "offline visible completion reply");
    try Case.contains(try ctx.read("visible.jsonl"), skill_body);

    try ctx.write("agent/settings.json", off);
    try ctx.answers(&.{"offline explicit skill reply"});
    const explicit = try checkTerm(try terminal.run(ctx, .{ .keys = "/skill:" ++ full ++ "\r/quit\r", .session = "explicit.jsonl" }));
    try Case.contains(explicit, "offline explicit skill reply");
    try Case.contains(try ctx.read("explicit.jsonl"), skill_body);
    const rpc = try ctx.rpc("{\"type\":\"get_commands\"}\n", &.{"--no-session"});
    const commands = try Case.field(try Case.data(rpc[0]), "commands");
    try std.testing.expect(commands == .array);
    try std.testing.expect((try ctx.pick(commands.array.items, "name", "skill:" ++ full)).len == 1);
    try std.testing.expectEqualStrings(off, try ctx.read("agent/settings.json"));
}

fn viewportLimits(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.answers(&.{"not dispatched by typing or cancelling"});
    for ("abcdef") |suffix| {
        const path = try std.fmt.allocPrint(ctx.a, "agent/prompts/picker-{c}.md", .{suffix});
        try ctx.write(path, "Harmless offline prompt template.");
    }
    try ctx.write("agent/settings.json", "{\"autocompleteMaxVisible\":3}");
    const compact = try checkTerm(try terminal.run(ctx, .{ .no_session = true, .stages = &.{
        .{ .keys = "/picker-\t" },
        .{ .wait_for = .{ .saw = "/picker-c" }, .keys = "\x03/quit\r" },
    } }));
    try Case.contains(compact, "/picker-c");
    try Case.absent(compact, "/picker-d");
    try Case.absent(compact, "not dispatched by typing or cancelling");

    try ctx.write("agent/settings.json", "{\"autocompleteMaxVisible\":5}");
    const expanded = try checkTerm(try terminal.run(ctx, .{ .no_session = true, .stages = &.{
        .{ .keys = "/picker-\t" },
        .{ .wait_for = .{ .saw = "/picker-e" }, .keys = "\x03/quit\r" },
    } }));
    try Case.contains(expanded, "/picker-e");
    try Case.absent(expanded, "/picker-f");
    try Case.absent(expanded, "not dispatched by typing or cancelling");
}

fn reloadAutocompleteLimit(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const profile = "agent/settings.json";
    const project = ".pi/settings.json";
    const initial = "{\"autocompleteMaxVisible\":3}";
    const changed = "{\"autocompleteMaxVisible\":5.9}";
    const malformed = "{\"autocompleteMaxVisible\":true}";
    const prefixes = [_][]const u8{ "rows-start", "rows-pending", "rows-reloaded", "rows-retained" };
    for (prefixes) |prefix| {
        for ("abcdef") |suffix| {
            const file = try std.fmt.allocPrint(ctx.a, "agent/prompts/{s}-{c}.md", .{ prefix, suffix });
            try ctx.write(file, "Unsubmitted autocomplete choice");
        }
    }
    try ctx.write("agent/prompts/rows-retained-hidden.md", "hidden catalogue entry still available");
    const fixture_tools = struct {
        fn writeProfile(c: *Case, value: []const u8, call_id: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{ .tool_calls = .{
                .{ .id = call_id, .name = "write", .arguments = .{ .path = "agent/settings.json", .content = value } },
            } }, .{}));
        }

        fn marker(c: *Case, prefix: []const u8, suffix: u8) ![]const u8 {
            return std.fmt.allocPrint(c.a, "/{s}-{c}", .{ prefix, suffix });
        }
    };
    for ([_]bool{ false, true }) |project_masks| {
        const project_value = if (project_masks) "{\"autocompleteMaxVisible\":4}" else "{}";
        const start_last: u8 = if (project_masks) 'd' else 'c';
        const changed_last: u8 = if (project_masks) 'd' else 'e';
        try ctx.write(profile, initial);
        try ctx.write(project, project_value);
        try ctx.answersValue([_]Case.Json{
            try fixture_tools.writeProfile(ctx, changed, "owned-menu-change"),
            try ctx.parse("{\"content\":\"owner menu preference written\"}"),
            try fixture_tools.writeProfile(ctx, malformed, "owned-menu-invalid"),
            try ctx.parse("{\"content\":\"owner bad menu preference written\"}"),
            try ctx.parse("{\"content\":\"explicit hidden catalogue entry completed\"}"),
        });
        const archive = if (project_masks) "rows-reload-project.jsonl" else "rows-reload-owner.jsonl";
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .flags = &.{ "--approve", "--tools", "write" },
            .timeout_ms = 19000,
            .stages = &.{
                .{ .keys = "/rows-start-\t" },
                .{ .wait_for = .{ .saw = try fixture_tools.marker(ctx, "rows-start", start_last) }, .keys = "\x03write updated menu value\r" },
                .{ .wait_for = .{ .saw = "owner menu preference written" }, .keys = "/rows-pending-\t" },
                .{ .wait_for = .{ .saw = try fixture_tools.marker(ctx, "rows-pending", start_last) }, .keys = "\x03/reload\r" },
                .{ .wait_for = .{ .saw = "Reloaded:" }, .keys = "/rows-reloaded-\t" },
                .{ .wait_for = .{ .saw = try fixture_tools.marker(ctx, "rows-reloaded", changed_last) }, .keys = "\x03write invalid menu value\r" },
                .{ .wait_for = .{ .saw = "owner bad menu preference written" }, .keys = "/reload\r" },
                .{ .wait_for = .{ .saw = "InvalidAutocompleteSize" }, .keys = "/rows-retained-\t" },
                .{ .wait_for = .{ .saw = try fixture_tools.marker(ctx, "rows-retained", changed_last) }, .keys = "\x03/rows-retained-hidden\r" },
                .{ .wait_for = .prompt, .keys = "/quit\r" },
            },
        }));
        for (prefixes, [_]u8{ start_last, start_last, changed_last, changed_last }) |prefix, last| {
            try Case.contains(output, try fixture_tools.marker(ctx, prefix, last));
            try Case.absent(output, try fixture_tools.marker(ctx, prefix, last + 1));
        }
        try Case.contains(output, "explicit hidden catalogue entry completed");
        try Case.absent(output, "Unsubmitted autocomplete choice");
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, "Reloaded:"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, "InvalidAutocompleteSize"));
        try ctx.expectUsers(archive, &.{ "write updated menu value", "write invalid menu value", "hidden catalogue entry still available" });
        try std.testing.expectEqualStrings(malformed, try ctx.read(profile));
        try std.testing.expectEqualStrings(project_value, try ctx.read(project));
    }

    try ctx.write(profile, changed);
    try ctx.answers(&.{"owned redirected input receipt"});
    const pipe_archive = "rows-reload-pipe.jsonl";
    const pipe = try ctx.pi(&.{ "--session", pipe_archive, "-i", "--tui-mode", "fullscreen", "--approve", "--no-tools" }, .{
        .input = "/reload\nplain\towned redirect\n/quit\n",
    });
    try Case.contains(pipe.stdout, "Reloaded:");
    try Case.contains(pipe.stdout, "owned redirected input receipt");
    try Case.absent(pipe.stdout, "\x1b[?1049h");
    try Case.absent(pipe.stdout, "/rows-start-");
    try ctx.expectUsers(pipe_archive, &.{"plain\towned redirect"});
    try std.testing.expectEqualStrings(changed, try ctx.read(profile));
}

fn ownedOmittedEscapePair(ctx: *Case) !void {
    // The negative phases require a fresh, exact empty compositor row.
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const fixture =
        \\{"type":"header","id":"owned-default-escape","cwd":".","tipId":"response","next_seq":3}
        \\{"type":"message","id":"start","parentId":null,"role":"user","content":"fictional earlier prompt"}
        \\{"type":"message","id":"response","parentId":"start","role":"assistant","content":"fictional current reply"}
        \\
    ;
    const archive = "owned-default-escape.jsonl";
    const profile = "agent/settings.json";
    const project = ".pi/settings.json";
    const tree = "Select branch tip";
    const fork = "Fork before a user turn";
    const pair = "\x1b\x1b";
    const ordinary_prompt = "\r\x1b[2K> ";
    const omitted = "{}";
    const disabled = "{\"doubleEscapeAction\":\"none\"}";

    try ctx.write(archive, fixture);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    for ([_]struct {
        owner_profile: []const u8,
        project_profile: []const u8,
        opens: bool,
        unowned: bool = false,
    }{
        .{ .owner_profile = omitted, .project_profile = disabled, .opens = true },
        .{ .owner_profile = disabled, .project_profile = "{\"doubleEscapeAction\":\"tree\"}", .opens = false },
        .{ .owner_profile = omitted, .project_profile = "{}", .opens = false, .unowned = true },
    }) |case| {
        try ctx.write(profile, case.owner_profile);
        try ctx.write(project, case.project_profile);
        if (case.unowned) try ctx.env.put("SSH_CONNECTION", "fictional nonlocal terminal");
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .flags = &.{ "--approve", "--no-tools" },
            .stages = if (case.opens) &.{
                .{ .keys = pair },
                .{ .wait_for = .{ .saw = tree }, .keys = "\x03" },
                .{ .wait_for = .prompt, .keys = "/quit\r" },
            } else &.{
                .{ .keys = pair },
                .{ .wait_for = .{ .saw = ordinary_prompt }, .keys = "/quit\r" },
            },
        }));
        if (case.opens) {
            try Case.contains(output, tree);
        } else {
            try Case.absent(output, tree);
        }
        try Case.absent(output, fork);
        try Case.absent(output, "Branch selected.");
        try Case.absent(output, "Forked.");
        try std.testing.expectEqualStrings(fixture, try ctx.read(archive));
        try std.testing.expectEqualStrings(case.owner_profile, try ctx.read(profile));
        try std.testing.expectEqualStrings(case.project_profile, try ctx.read(project));
        try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
    }
}

fn configuredEscapePair(ctx: *Case) !void {
    const fixture =
        \\{"type":"header","id":"escape-pair-fixture","cwd":".","tipId":"response","next_seq":3}
        \\{"type":"message","id":"start","parentId":null,"role":"user","content":"synthetic first prompt"}
        \\{"type":"message","id":"response","parentId":"start","role":"assistant","content":"synthetic saved reply"}
        \\
    ;
    const archive = "escape-pair.jsonl";
    try ctx.write(archive, fixture);
    try ctx.write(".pi/settings.json", "{\"doubleEscapeAction\":\"none\"}");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "{\"doubleEscapeAction\":\"tree\"}", "Select branch tip", "Fork before a user turn" },
        .{ "{\"doubleEscapeAction\":\"fork\"}", "Fork before a user turn", "Select branch tip" },
    }) |case| {
        try ctx.write("agent/settings.json", case[0]);
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .flags = &.{"--approve"},
            .stages = &.{
                .{ .keys = "\x1b\x1b" },
                .{ .wait_for = .{ .saw = case[1] }, .keys = "\x03" },
                .{ .wait_for = .prompt, .keys = "/quit\r" },
            },
        }));
        try Case.contains(output, case[1]);
        try Case.absent(output, case[2]);
        try Case.absent(output, "Branch selected.");
        try Case.absent(output, "Forked.");
        try std.testing.expectEqualStrings(fixture, try ctx.read(archive));
    }
}

fn ownedDefaultWhitespaceChooser(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const Stage = @import("terminal_drive.zig").Stage;
    const t = std.testing;
    const archive = "owned-default-whitespace-chooser.jsonl";
    const profile = "agent/settings.json";
    const original = "fictional default chooser root";
    const expected = "[ \u{a0}]";
    const reply = "fictional restored default chooser reply";
    const tree = "Select branch tip";
    const fork = "Fork before a user turn";
    const history =
        \\{"type":"header","id":"owned-default-whitespace-chooser","cwd":".","tipId":"m2","next_seq":3}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"fictional default chooser root"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"fictional default chooser old reply"}
        \\
    ;
    const omitted = "{\"editorPaddingX\":0,\"showHardwareCursor\":false}";
    const disabled = "{\"doubleEscapeAction\":\"none\",\"editorPaddingX\":0,\"showHardwareCursor\":false}";
    const setup = " \u{a0}κ\x1b[D\x0b\x1b[D";
    const caret = "\x1b7\x1b[7m\u{a0}\x1b[27m\x1b8";
    const interior = "\r\x1b[2K>  " ++ caret;
    const yanked = "\r\x1b[2K>  κ" ++ caret;
    const prefix = [_]Stage{
        .{ .keys = setup },
        .{ .wait_for = .{ .saw = interior }, .keys = "\x1b" },
        .{ .wait_for = .{ .saw = interior }, .keys = "\x1b" },
    };
    const opens = prefix ++ [_]Stage{
        // The old picker consumes Ctrl+C, not the next composer's Yank.
        .{ .wait_for = .{ .saw = tree }, .keys = "\x03\x19" },
        .{ .wait_for = .{ .saw = yanked }, .keys = "\x1f" },
        .{ .wait_for = .{ .saw = interior }, .keys = "\x1b[H[\x1b[F]\r" },
        .{ .wait_for = .{ .saw = reply }, .keys = "/quit\r" },
    };
    const stays = prefix ++ [_]Stage{
        // The second resolved Escape must freshly repaint the original
        // ordinary draft instead of opening any picker under explicit none.
        .{ .wait_for = .{ .saw = interior }, .keys = "\x03\x04" },
    };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "0");
    try ctx.env.put("PI_TUI_ESC_TIMEOUT", "35");
    for ([_]bool{ true, false }) |default| {
        const default_whitespace_profile_bytes = if (default) omitted else disabled;
        try ctx.write(profile, default_whitespace_profile_bytes);
        try ctx.write(archive, history);
        try ctx.answers(if (default) &.{reply} else &.{});
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .report_timeout_state = true,
            .stages = if (default) &opens else &stays,
        }));
        const saved = try ctx.read(archive);
        try t.expectEqualStrings(default_whitespace_profile_bytes, try ctx.read(profile));
        try t.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
        try Case.absent(output, fork);
        try Case.absent(output, "Branch selected.");
        try Case.absent(output, "Forked.");
        if (default) {
            try t.expectEqual(@as(usize, 1), std.mem.count(u8, output, tree));
            try Case.contains(output, " default Filter:");
            try ctx.expectUsers(archive, &.{ original, expected });
            var result = try @import("pi_zig").agent.session.Session.parseJsonl(ctx.a, saved);
            defer result.deinit();
            const appended = result.entry("m3") orelse return error.MissingDefaultChooserFixtureMessage;
            try t.expectEqualStrings("m2", appended.parent_id orelse return error.MissingDefaultChooserFixtureParent);
            try t.expectEqualStrings(expected, appended.content);
        } else {
            try Case.absent(output, tree);
            try Case.absent(output, yanked);
            try t.expectEqualStrings(history, saved);
        }
    }
}

fn submitAlias(ctx: *Case) !void {
    try ctx.write("submit-keymap.json", "{\"tui.input.submit\":\"f8\"}");
    try ctx.answers(&.{ "explicit F8 reply", "literal Enter reply" });
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const archive = "submit-keys.jsonl";
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--keybindings", "submit-keymap.json" },
        .stages = &.{
            .{ .keys = "ordinary draft λ\x1b[19~" },
            .{ .wait_for = .{ .saw = "explicit F8 reply" }, .keys = "\x1b[200~literal λ\x1b[201~\x1b[19~!\r" },
            .{ .wait_for = .{ .saw = "literal Enter reply" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(output, "explicit F8 reply");
    try Case.contains(output, "literal Enter reply");
    try ctx.expectUsers(archive, &.{ "ordinary draft λ", "literal λ!" });
}

fn draftClearExitAliases(ctx: *Case) !void {
    try ctx.write("draft-control-keys.json", "{\"app.clear\":\"f9\",\"app.exit\":\"f10\"}");
    try ctx.answers(&.{ "ordinary edited reply", "literal protected reply" });
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const archive = "draft-local-controls.jsonl";
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--keybindings", "draft-control-keys.json" },
        .stages = &.{
            .{ .keys = "discard this before send\x1b[20~" },
            .{ .wait_for = .prompt, .keys = "stay open\x1b[21~ then submit\r" },
            .{ .wait_for = .{ .saw = "ordinary edited reply" }, .keys = "\x1b[200~literal λ\x1b[201~\x1b[20~\x1b[21~!\r" },
            .{ .wait_for = .{ .saw = "literal protected reply" }, .keys = "\x1b[21~" },
        },
    }));
    try Case.contains(output, "ordinary edited reply");
    try Case.contains(output, "literal protected reply");
    try ctx.expectUsers(archive, &.{ "stay open then submit", "literal λ!" });
}

fn transcriptMotionAliases(ctx: *Case) !void {
    const keys =
        \\{"tui.altScreen.pageUp":"f2","tui.altScreen.pageDown":"f3","tui.altScreen.halfPageUp":"f4","tui.altScreen.halfPageDown":"f5","tui.altScreen.lineUp":"f6","tui.altScreen.lineDown":"f7","tui.altScreen.top":"f8","tui.altScreen.bottom":"f9","pi.help":"f8"}
    ;
    try ctx.write("transcript-motion.json", keys);
    var synthetic: std.Io.Writer.Allocating = .init(ctx.a);
    defer synthetic.deinit();
    const w = &synthetic.writer;
    const windows_detail_marker = "M1-DETAIL-7C1A";
    const selected_receipt = if (builtin.os.tag == .windows) windows_detail_marker else "[m1] user excerpt:";
    // Only the detail can contain this final line. The plain browse label
    // ends at byte 256 and its new visible cells are still blank.
    const windows_detail_tail = if (builtin.os.tag == .windows)
        ("\\n" ++ (" " ** 64)) ** 4 ++ "\\n" ++ windows_detail_marker
    else
        "";
    try w.writeAll(
        \\{"type":"header","id":"transcript-motion-fixture","cwd":".","tipId":"hidden","next_seq":40}
        \\
    );
    try w.print(
        "{{\"type\":\"message\",\"id\":\"m1\",\"parentId\":null,\"role\":\"user\",\"content\":\"oldest visible row{s}\"}}\n",
        .{windows_detail_tail},
    );
    try w.writeAll(
        \\{"type":"message","id":"other","parentId":"m1","role":"assistant","content":"never show inactive motion marker"}
        \\
    );
    for (2..17) |i| try w.print("{{\"type\":\"message\",\"id\":\"m{d}\",\"parentId\":\"m{d}\",\"role\":\"assistant\",\"content\":\"visible row {d}\"}}\n", .{ i, i - 1, i });
    try w.writeAll("{\"type\":\"message\",\"id\":\"hidden\",\"parentId\":\"m16\",\"role\":\"user\",\"content\":\"/login mock DO-NOT-SHOW-MOTION\"}\n");
    const archive = "transcript-motion-archive.jsonl";
    try ctx.write(archive, synthetic.written());
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const report = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--keybindings", "transcript-motion.json" },
        .timeout_ms = 16000,
        .report_timeout_state = true,
        .stages = &.{
            .{ .resize = .{ .columns = 85, .rows = 12 }, .confirm_windows_resize = true, .keys = "/session browse\r" },
            .{ .wait_for = .{ .saw = "[1/16] Filter:" }, .keys = "\x1b[13~" },
            .{ .wait_for = .{ .saw = "[9/16] Filter:" }, .keys = "\x1b[15~" },
            .{ .wait_for = .{ .saw = "[13/16] Filter:" }, .keys = "\x1b[17~" },
            .{ .wait_for = .{ .saw = "[12/16] Filter:" }, .keys = "\x1b[12~" },
            .{ .wait_for = .{ .saw = "[4/16] Filter:" }, .keys = "\x1b[18~" },
            .{ .wait_for = .{ .saw = "[5/16] Filter:" }, .keys = "\x1b[14~" },
            .{ .wait_for = .{ .saw = "[1/16] Filter:" }, .keys = "\x1b[20~" },
            .{ .wait_for = .{ .saw = "[16/16] Filter:" }, .keys = "\x1b[19~" },
            .{ .wait_for = .{ .saw = "[1/16] Filter:" }, .keys = "\x1b[20~" },
            .{ .wait_for = .{ .saw = "[16/16] Filter:" }, .keys = "\r" },
            .{ .wait_for = .{ .saw = selected_receipt }, .keys = "\x1b[19~" },
            .{ .wait_for = .{ .saw = "/session [models|history|browse|usage]" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(report, "oldest visible row");
    try Case.contains(report, "# assistant: visible row");
    try Case.contains(report, "| assistant: visible row");
    try Case.absent(report, "never show inactive motion marker");
    try Case.absent(report, "DO-NOT-SHOW-MOTION");
    try std.testing.expectEqualStrings(synthetic.written(), try ctx.read(archive));
}

fn ownedEscapePairBoundaries(ctx: *Case) !void {
    // Ctrl+D is the existing raw composer EOF action, not a PTY HUP.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const archive = "owned-escape-pair-boundaries.jsonl";
    const history =
        \\{"type":"header","id":"owned-escape-boundary","cwd":".","tipId":"m2","next_seq":3}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"known first prompt"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"known sealed reply"}
        \\
    ;
    const profile = "agent/settings.json";
    const readiness_profile_bytes = "{\"doubleEscapeAction\":\"tree\"}";
    const title = "Select branch tip";
    const status = "session id=owned-escape-boundary";

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    try ctx.env.put("PI_TUI_ESC_TIMEOUT", "35");
    try ctx.write(archive, history);
    try ctx.write(profile, readiness_profile_bytes);
    try ctx.answers(&.{});
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .stages = &.{
            // The real old adjacent pair gains the picker only when its
            // second Escape truly expires; no extra key releases this wait.
            .{ .keys = "\x1b\x1b" },
            .{ .wait_for = .{ .saw = title }, .keys = "\x03/session\r" },
            .{ .wait_for = .{ .saw = status }, .keys = "\x1b\x1b\x03/session\r" },
            .{ .wait_for = .{ .saw = status }, .keys = "\x1b\x1b[D/session\r" },
            .{ .wait_for = .{ .saw = status }, .keys = "\x1b\x1b[200~literal draft not submitted\x1b[201~\x03/session\r" },
            .{ .wait_for = .{ .saw = status }, .keys = "\x1b\x1b\x04" },
        },
    }));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, title));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, output, status));
    try Case.absent(output, "Branch selected.");
    try Case.absent(output, "Forked.");
    try std.testing.expectEqualStrings(history, try ctx.read(archive));
    try std.testing.expectEqualStrings(readiness_profile_bytes, try ctx.read(profile));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn escapeTimeoutEditor(ctx: *Case) !void {
    // ConPTY can suppress an identical repaint; the raw POSIX fixture
    // observes the byte boundary without using an arbitrary delay.
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_TUI_ESC_TIMEOUT", "35");
    try ctx.answers(&.{ "lone escape reply", "deliberate alt reply" });
    const archive = "escape-timeout.jsonl";
    const out = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .stages = &.{
            .{ .keys = "abc" },
            .{ .wait_for = .{ .saw = "abc" }, .keys = "\x1b" },
            // Read the fresh repaint after the lone Escape expired, not an
            // estimated wall-clock sleep before sending the printable byte.
            .{ .wait_for = .{ .saw = "abc" }, .keys = "b\r" },
            .{ .wait_for = .prompt, .keys = "one two\x1bbX\r" },
            .{ .wait_for = .{ .saw = "deliberate alt reply" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(out, "lone escape reply");
    try Case.contains(out, "deliberate alt reply");
    try ctx.expectUsers(archive, &.{ "abcb", "one Xtwo" });
}

fn ownedResolvedEscapeTiming(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const archive = "owned-escape-timing.jsonl";
    const history =
        \\{"type":"header","id":"owned-escape-timing","cwd":".","tipId":"m2","next_seq":3}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"synthetic timing prompt"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"synthetic timing reply"}
        \\
    ;
    const profile = "agent/settings.json";
    const resolved_pairs_profile_bytes = "{\"doubleEscapeAction\":\"tree\",\"editorPaddingX\":0,\"showHardwareCursor\":false}";
    const empty_editor = "\r\x1b[2K> \x1b7\x1b[7m \x1b[27m\x1b8";
    const tree = "Select branch tip";
    const status = "session id=owned-escape-timing";
    const Stage = @import("terminal_drive.zig").Stage;

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "0");
    try ctx.write(archive, history);
    try ctx.write(profile, resolved_pairs_profile_bytes);
    try ctx.answers(&.{});
    const next_key: Stage = .{ .wait_for = .{ .saw = empty_editor }, .keys = "\x1b" };
    const fast = [_]Stage{
        .{ .keys = "\x1b" },
        next_key,
        .{ .wait_for = .{ .saw = tree }, .keys = "\x03/session\r" },
        .{ .wait_for = .{ .saw = status }, .keys = "\x04" },
    };
    const late = [_]Stage{
        .{ .keys = "\x1b" },
        next_key,
        .{ .wait_for = .{ .saw = empty_editor }, .keys = "\x04" },
    };
    for ([_]bool{ true, false }) |short| {
        // The second write follows the first fresh expiry repaint. In the
        // negative run its own existing 500 ms poll must also expire before
        // the next repaint. Neither run assumes arbitrary sleeps or raw HUP.
        try ctx.env.put("PI_TUI_ESC_TIMEOUT", if (short) "35" else "500");
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .timeout_ms = 12000,
            .stages = if (short) &fast else &late,
        }));
        if (short) {
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, tree));
            try Case.contains(output, status);
        } else {
            try Case.absent(output, tree);
            try std.testing.expect(std.mem.count(u8, output, empty_editor) >= 3);
        }
        try Case.absent(output, "Branch selected.");
        try Case.absent(output, "Forked.");
        try std.testing.expectEqualStrings(resolved_pairs_profile_bytes, try ctx.read(profile));
        try std.testing.expectEqualStrings(history, try ctx.read(archive));
        try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
    }
}

fn ownedWhitespaceChooser(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const Stage = @import("terminal_drive.zig").Stage;
    const t = std.testing;
    const profile = "agent/settings.json";
    const tree = "Select branch tip";
    const fork = "Fork before a user turn and edit its text";
    const sibling = "whitespacebranchneedle";
    const original = "fictional chooser root";
    const history =
        \\{"type":"header","id":"owned-whitespace-chooser","cwd":".","tipId":"m2","next_seq":4}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"fictional chooser root"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"fictional active reply"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"assistant","content":"whitespacebranchneedle"}
        \\
    ;
    // First cut κ, then stand between the ASCII space and NBSP. At end
    // of line the software caret inverts an ASCII space instead, so this
    // exact interior NBSP cannot be an earlier EOL or startup repaint.
    const setup = " \u{a0}κ\x1b[D\x0b\x1b[D";
    const interior = "\r\x1b[2K>  \x1b7\x1b[7m\u{a0}\x1b[27m\x1b8";
    const delimit_and_submit = "\x1b[H[\x1b[F]\r";

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "0");
    try ctx.env.put("PI_TUI_ESC_TIMEOUT", "35");

    for ([_]struct {
        action: []const u8 = "tree",
        title: []const u8 = tree,
        edit: []const u8 = "",
        expected: ?[]const u8 = null,
        switch_branch: bool = false,
    }{
        .{ .edit = "Q", .expected = "[ Q\u{a0}]" },
        .{ .edit = "\x19", .expected = "[ κ\u{a0}]" },
        .{ .action = "fork", .title = fork, .edit = "\x1f", .expected = "[ \u{a0}κ]" },
        .{ .expected = "fresh chooser branch", .switch_branch = true },
        .{},
    }, 0..) |probe, index| {
        const archive = try std.fmt.allocPrint(ctx.a, "whitespace-chooser-{d}.jsonl", .{index});
        const whitespace_case_profile_bytes = try std.fmt.allocPrint(ctx.a, "{{\"doubleEscapeAction\":\"{s}\",\"treeFilterMode\":\"all\",\"editorPaddingX\":0,\"showHardwareCursor\":false}}", .{probe.action});
        const reply = try std.fmt.allocPrint(ctx.a, "fictional whitespace chooser result {d}", .{index});
        try ctx.write(archive, history);
        try ctx.write(profile, whitespace_case_profile_bytes);
        try ctx.answers(if (probe.expected != null) &.{reply} else &.{});

        var stages: std.ArrayList(Stage) = .empty;
        defer stages.deinit(ctx.a);
        try stages.appendSlice(ctx.a, &.{
            .{ .keys = setup },
            .{ .wait_for = .{ .saw = interior }, .keys = "\x1b" },
            // The second Escape follows a fresh actual first expiry, not
            // the first raw key write and not a guessed sleep.
            .{ .wait_for = .{ .saw = interior }, .keys = "\x1b" },
        });
        if (probe.switch_branch) {
            try stages.appendSlice(ctx.a, &.{
                .{ .wait_for = .{ .saw = probe.title }, .keys = sibling },
                .{ .wait_for = .{ .saw = "[1/1] all Filter: " ++ sibling }, .keys = "\r" },
                .{ .wait_for = .{ .saw = "Branch selected." }, .keys = "\x19fresh chooser branch\r" },
                .{ .wait_for = .{ .saw = reply }, .keys = "/quit\r" },
            });
        } else if (probe.expected != null) {
            // The cancel and next editor's input are in one existing
            // coherent write. The picker must leave the typeahead alone.
            const tail_keys = try std.fmt.allocPrint(ctx.a, "\x03{s}{s}", .{ probe.edit, delimit_and_submit });
            try stages.appendSlice(ctx.a, &.{
                .{ .wait_for = .{ .saw = probe.title }, .keys = tail_keys },
                .{ .wait_for = .{ .saw = reply }, .keys = "/quit\r" },
            });
        } else {
            try stages.appendSlice(ctx.a, &.{
                .{ .wait_for = .{ .saw = probe.title }, .keys = "\x03" },
                .{ .wait_for = .{ .saw = interior }, .keys = "\x03\x04" },
            });
        }

        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .report_timeout_state = true,
            .stages = stages.items,
        }));
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, output, probe.title));
        try Case.absent(output, "Forked.");
        if (!probe.switch_branch) try Case.absent(output, "Branch selected.");
        const saved = try ctx.read(archive);
        try t.expectEqualStrings(whitespace_case_profile_bytes, try ctx.read(profile));
        try t.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
        if (probe.expected) |expected| {
            try ctx.expectUsers(archive, &.{ original, expected });
            var result = try @import("pi_zig").agent.session.Session.parseJsonl(ctx.a, saved);
            defer result.deinit();
            const appended = result.entry("m4") orelse return error.MissingChooserFixtureMessage;
            try t.expectEqualStrings(if (probe.switch_branch) "m3" else "m2", appended.parent_id orelse return error.MissingChooserFixtureParent);
            try t.expectEqualStrings(expected, appended.content);
        } else {
            try t.expectEqualStrings(history, saved);
        }
    }
}

fn resumeNamedPathAliases(ctx: *Case) !void {
    const Fixture = struct {
        const Stage = @import("terminal_drive.zig").Stage;
        const active = "bindings-active.jsonl";
        const Header = struct { path: []const u8, id: []const u8, title: []const u8, seed: []const u8, stamp: i64 };

        fn archive(c: *Case, id: []const u8, title: []const u8, seed: []const u8) ![]const u8 {
            const header = try std.json.Stringify.valueAlloc(c.a, .{
                .type = "header",
                .id = id,
                .cwd = c.root,
                .name = title,
                .tipId = "u1",
                .next_seq = @as(usize, 2),
            }, .{});
            const row = try std.json.Stringify.valueAlloc(c.a, .{
                .type = "message",
                .id = "u1",
                .parentId = @as(?[]const u8, null),
                .role = "user",
                .content = seed,
            }, .{});
            return std.fmt.allocPrint(c.a, "{s}\n{s}\n", .{ header, row });
        }

        fn drive(c: *Case, rows: []const Header, startup: bool, profile: []const u8, first: []const u8, rest: []const Stage) ![]const u8 {
            // Reestablish the same fictional recency before each owned launch.
            for (rows) |row| try c.setSeconds(row.path, row.stamp);
            var stages: std.ArrayList(Stage) = .empty;
            if (!startup) try stages.append(c.a, .{ .keys = "/resume\r" });
            // Even all-root listings start Threaded; use the still-default
            // sort action to establish the explicit Recent path/name control.
            try stages.append(c.a, .{
                .wait_for = if (startup) .initial else .{ .saw = "[1/3] threaded Filter:" },
                .keys = "\x13",
            });
            try stages.append(c.a, .{ .wait_for = .{ .saw = "[1/3] recent Filter:" }, .keys = first });
            try stages.appendSlice(c.a, rest);
            return checkTerm(try terminal.run(c, .{
                .session = active,
                .resume_mode = startup,
                .flags = &.{ "--keybindings", profile, "--no-tools" },
                .stages = stages.items,
            }));
        }
    };

    const fixtures = [_]Fixture.Header{
        .{ .path = "sessions/shared-key-newer.jsonl", .id = "alias-dup-new", .title = "same owned title", .seed = "newer seed", .stamp = 1_700_000_030 },
        .{ .path = "sessions/shared-key-basename-probe-u1.jsonl", .id = "alias-untitled", .title = "", .seed = "untitled seed", .stamp = 1_700_000_020 },
        .{ .path = "sessions/shared-key-older.jsonl", .id = "alias-dup-old", .title = "same owned title", .seed = "older seed", .stamp = 1_700_000_010 },
    };
    for (fixtures) |row| try ctx.write(row.path, try Fixture.archive(ctx, row.id, row.title, row.seed));
    const active = try Fixture.archive(ctx, "alias-active", "original owner", "original seed");
    try ctx.write(Fixture.active, active);
    const aliases = "resume-name-path-aliases.json";
    const disabled = "resume-name-path-disabled.json";
    try ctx.write(aliases,
        \\{"app.session.toggleNamedFilter":["f5","f6"],"app.session.togglePath":["f7","f9"]}
    );
    try ctx.write(disabled,
        \\{"app.session.toggleNamedFilter":[],"app.session.togglePath":[]}
    );
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const before = try Snapshot.save(ctx);
    try std.testing.expectEqual(@as(usize, 3), before.paths.len);

    // A common basename fragment forces a new query receipt in all rows.
    const retired_then_down = "\x0e\x10shared-key\x1b[B";
    const named_a = "\x1b[15~";
    const named_b = "\x1b[17~";
    const path_a = "\x1b[18~";
    const path_b = "\x1b[20~";
    for ([_]bool{ true, false }) |startup| {
        // Old Ctrl+N / Ctrl+P must still leave all three entries and title
        // display. Both alias pairs then change the actual received view.
        const selected = try Fixture.drive(ctx, &fixtures, startup, aliases, retired_then_down, &.{
            .{ .wait_for = .{ .saw = "[2/3] recent Filter: shared-key" }, .keys = named_a ++ path_a },
            .{ .wait_for = .{ .saw = "[2/2] recent named paths Filter: shared-key" }, .keys = named_b ++ path_b },
            .{ .wait_for = .{ .saw = "[3/3] recent Filter: shared-key" }, .keys = "\r/session\r" },
            .{ .wait_for = .{ .saw = "session id=alias-dup-old" }, .keys = "/quit\r" },
        });
        try Case.absent(selected, "session id=alias-dup-new");
        try Case.absent(selected, "session id=alias-untitled");
        try before.verify(ctx, null, true);

        // A basename remains positive search evidence through the disabled
        // map. Use fresh distinct query edits, not an identical repaint.
        const untitled = try Fixture.drive(ctx, &fixtures, startup, disabled, retired_then_down, &.{
            .{ .wait_for = .{ .saw = "[2/3] recent Filter: shared-key" }, .keys = named_a ++ path_a ++ "\x15basename-probe" },
            .{ .wait_for = .{ .saw = "[1/1] recent Filter: basename-probe" }, .keys = named_b ++ path_b ++ "\x15probe-u1.jsonl" },
            .{ .wait_for = .{ .saw = "[1/1] recent Filter: probe-u1.jsonl" }, .keys = "\r/session\r" },
            .{ .wait_for = .{ .saw = "session id=alias-untitled" }, .keys = "/quit\r" },
        });
        try Case.absent(untitled, "named Filter:");
        try Case.absent(untitled, "paths Filter:");
        try Case.absent(untitled, "session id=alias-dup-");
        try before.verify(ctx, null, true);

        // 'sessions' is a directory component in every displayed path,
        // but is not in any searchable title, ID, seed or basename.
        const empty = [_]Fixture.Stage{
            .{ .wait_for = .{ .saw = "[1/3] recent paths Filter: shared-key" }, .keys = "\x15sessions" },
            .{ .wait_for = .{ .saw = "[0/0] recent paths Filter: sessions" }, .keys = "\r" ++ path_b ++ "\x15no-choice-z" },
            .{ .wait_for = .{ .saw = "[0/0] recent Filter: no-choice-z" }, .keys = if (startup) "\x03" else "\x03/session\r" },
            .{ .wait_for = .{ .saw = "session id=alias-active" }, .keys = "/quit\r" },
        };
        const empty_count: usize = if (startup) 3 else empty.len;
        const cancelled = try Fixture.drive(ctx, &fixtures, startup, aliases, path_a ++ "shared-key", empty[0..empty_count]);
        try Case.absent(cancelled, "Session resumed.");
        try Case.absent(cancelled, "session id=alias-dup-");
        try Case.absent(cancelled, "session id=alias-untitled");
        if (startup) try Case.absent(cancelled, "session id=");
        try before.verify(ctx, null, true);
        try std.testing.expectEqualStrings(active, try ctx.read(Fixture.active));
    }
}

fn transcriptScrollbar(ctx: *Case) !void {
    const source =
        \\{"type":"header","id":"scrollbar-small","cwd":".","tipId":"m2","next_seq":3}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"user rail fixture"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"assistant rail fixture"}
        \\
    ;
    const archive = "scrollbar-small.jsonl";
    try ctx.write(archive, source);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    for ([_]struct { []const u8, bool }{
        .{ "{\"fullscreenScrollbar\":\"always\"}", true },
        .{ "{\"fullscreenScrollbar\":\"hidden\"}", false },
        .{ "{\"fullscreenScrollbar\":\"auto\"}", false },
    }) |item| {
        try ctx.write("agent/settings.json", item[0]);
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = archive,
            .stages = &.{
                .{ .keys = "/session browse\r" },
                .{ .wait_for = .{ .saw = "assistant rail fixture" }, .keys = "\r" },
                .{ .wait_for = .{ .saw = "[m2] assistant excerpt:" }, .keys = "/quit\r" },
            },
        }));
        if (item[1]) try Case.contains(output, "# assistant: assistant rail fixture") else try Case.absent(output, "# assistant: assistant rail fixture");
        try Case.absent(output, "| assistant: assistant rail fixture");
        try std.testing.expectEqualStrings(source, try ctx.read(archive));
    }
}

fn reloadComposerHardwareCursor(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const profile = "agent/settings.json";
    const project = ".pi/settings.json";
    const initial = "{\"editorPaddingX\":0}";
    const hard = "{\"showHardwareCursor\":true}";
    const malformed = "{\"showHardwareCursor\":\"false\"}";
    const omitted = "{}";
    const on_request = "write fictional cursor on";
    const bad_request = "write fictional malformed cursor";
    const omit_request = "write fictional absent cursor";
    const on_done = "q40 on profile write finished";
    const bad_done = "q40 malformed profile write finished";
    const omit_done = "q40 omission profile write finished";
    const on_id = "q40-owner-cursor-on";
    const bad_id = "q40-owner-cursor-malformed";
    const omit_id = "q40-owner-cursor-omitted";
    const old_probe = "q40-start-";
    const pending_probe = "q40-pending-";
    const hard_probe = "q40-hard-";
    const retained_probe = "q40-retained-";
    const reset_probe = "q40-default-";
    const move_inside = "Z\x1b[D";
    // One ASCII grapheme under an interior cursor. The same prefix is
    // present in both modes; only software paints the reverse-video cell.
    const hardware = "\x1b7Z\x1b8";
    const software = "\x1b7\x1b[7mZ\x1b[27m\x1b8";
    const software_prompt = "> \x1b7\x1b[7m \x1b[27m\x1b8";

    const Fixture = struct {
        fn writeProfile(c: *Case, request: []const u8, value: []const u8, id: []const u8) !Case.Json {
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .tool_calls = .{.{ .id = id, .name = "write", .arguments = .{ .path = "agent/settings.json", .content = value } }},
                .expect = .{ .streaming = false, .last_contains = request },
            }, .{}));
        }

        fn wroteProfile(c: *Case, response: []const u8, value: []const u8, id: []const u8) !Case.Json {
            const completion = try std.fmt.allocPrint(c.a, "Wrote {d} bytes to agent/settings.json", .{value.len});
            return c.parse(try std.json.Stringify.valueAlloc(c.a, .{
                .content = response,
                .expect = .{ .streaming = false, .last_contains = completion, .last_tool_call_id = id, .last_is_error = false },
            }, .{}));
        }
    };

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "auto");
    try ctx.write(profile, initial);
    try ctx.write(project, "{}");
    try ctx.answersValue([_]Case.Json{
        try Fixture.writeProfile(ctx, on_request, hard, on_id),
        try Fixture.wroteProfile(ctx, on_done, hard, on_id),
        try Fixture.writeProfile(ctx, bad_request, malformed, bad_id),
        try Fixture.wroteProfile(ctx, bad_done, malformed, bad_id),
        try Fixture.writeProfile(ctx, omit_request, omitted, omit_id),
        try Fixture.wroteProfile(ctx, omit_done, omitted, omit_id),
    });
    const output = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .flags = &.{ "--approve", "--tools", "write" },
        .timeout_ms = 19000,
        .report_timeout_state = true,
        .stages = &.{
            .{ .keys = old_probe ++ move_inside },
            .{ .wait_for = .{ .saw = old_probe ++ software }, .keys = "\x03" },
            .{ .wait_for = .{ .saw = software_prompt }, .keys = on_request ++ "\r" },
            .{ .wait_for = .{ .saw = software_prompt }, .keys = pending_probe ++ move_inside },
            .{ .wait_for = .{ .saw = pending_probe ++ software }, .keys = "\x03" },
            .{ .wait_for = .{ .saw = software_prompt }, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = hard_probe ++ move_inside },
            .{ .wait_for = .{ .saw = hard_probe ++ hardware }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = bad_request ++ "\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = retained_probe ++ move_inside },
            .{ .wait_for = .{ .saw = retained_probe ++ hardware }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = omit_request ++ "\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .{ .saw = software_prompt }, .keys = reset_probe ++ move_inside },
            .{ .wait_for = .{ .saw = reset_probe ++ software }, .keys = "\x03" },
            .{ .wait_for = .{ .saw = software_prompt }, .keys = "/quit\r" },
        },
    }));

    // The software mode can paint an ordinary cell while finishing. Check
    // the opposite tuple only before that stage's verified pre-cancel paint.
    var ordered_cursor: usize = 0;
    for ([_]struct { expected: []const u8, opposite: ?[]const u8 = null }{
        .{ .expected = old_probe ++ software, .opposite = old_probe ++ hardware },
        .{ .expected = on_done },
        .{ .expected = pending_probe ++ software, .opposite = pending_probe ++ hardware },
        .{ .expected = "Reloaded:" },
        .{ .expected = hard_probe ++ hardware, .opposite = hard_probe ++ software },
        .{ .expected = bad_done },
        .{ .expected = "Reloaded:" },
        .{ .expected = retained_probe ++ hardware, .opposite = retained_probe ++ software },
        .{ .expected = omit_done },
        .{ .expected = "Reloaded:" },
        .{ .expected = reset_probe ++ software, .opposite = reset_probe ++ hardware },
    }) |phase| {
        const fresh = output[ordered_cursor..];
        try Case.contains(fresh, phase.expected);
        const at = std.mem.indexOf(u8, fresh, phase.expected).?;
        if (phase.opposite) |opposite| try Case.absent(fresh[0..at], opposite);
        ordered_cursor += at + phase.expected.len;
    }
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, output, "Reloaded:"));
    try Case.absent(output, "Turn failed:");
    try Case.absent(output, "Model request cancelled.");
    try std.testing.expectEqualStrings(omitted, try ctx.read(profile));
    try std.testing.expectEqualStrings("{}", try ctx.read(project));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn drawnCaret(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"showHardwareCursor\":false}");
    try ctx.answers(&.{"visible caret reply"});
    const soft = try checkTerm(try terminal.run(ctx, .{
        .session = "drawn-caret.jsonl",
        .stages = &.{
            // A complete software caret ends after the restored cursor, not a bare prompt.
            .{ .wait_for = if (builtin.os.tag == .windows) .initial else .{ .saw = "\x1b7\x1b[7m \x1b[27m\x1b8" }, .keys = "abλ\x1b[D" },
            .{ .wait_for = .{ .saw = "λ" }, .keys = "X\r" },
            .{ .wait_for = .{ .saw = "visible caret reply" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(soft, "\x1b[?25l");
    try Case.contains(soft, "\x1b[?25h");
    try ctx.expectUsers("drawn-caret.jsonl", &.{"abXλ"});
    try ctx.answers(&.{"piped caret reply"});
    const piped = try ctx.pi(&.{"--no-session"}, .{ .input = "piped plain input\n" });
    try Case.contains(piped.stdout, "piped caret reply");
    try Case.absent(piped.stdout, "\x1b[?25l");
}

fn stableEditorRebind(ctx: *Case) !void {
    const config =
        \\{"$schema":"https://pi.dev/schemas/keybindings.schema.json",
        \\"tui.editor.cursorLineStart":"ctrl+w","tui.editor.cursorLeft":[],
        \\"tui.editor.deleteCharBackward":[],"tui.input.newLine":[]}
    ;
    try ctx.write("stable-editor-keymap.json", config);
    try ctx.answers(&.{ "first chord fixture reply", "second chord fixture reply", "third chord fixture reply" });
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const archive = "stable-editor.jsonl";
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--keybindings", "stable-editor-keymap.json" },
        .stages = &.{
            .{ .keys = "first second\x17!\r" },
            .{ .wait_for = .{ .saw = "first chord fixture reply" }, .keys = "ab\x1b[DX\x7f!\r" },
            .{ .wait_for = .{ .saw = "second chord fixture reply" }, .keys = "one\x1b[106;5utwo\r" },
            .{ .wait_for = .{ .saw = "third chord fixture reply" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(output, "first chord fixture reply");
    try Case.contains(output, "second chord fixture reply");
    try Case.contains(output, "third chord fixture reply");
    try ctx.expectUsers(archive, &.{ "!first second", "abX!", "onetwo" });
}

fn confirmedDisplayPolicy(ctx: *Case) !void {
    const original = "{\"preserve\":{\"n\":9007199254740993},\"terminal\":{\"trueColor\":\"auto\"}}";
    try ctx.write("agent/settings.json", original);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    for ([_]bool{ false, true }) |save| {
        const output = try checkTerm(try terminal.run(ctx, .{
            .no_session = true,
            .stages = &.{
                .{ .keys = "/settings\r" },
                .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\x1b[A\r" },
                .{ .wait_for = .{ .saw = "Display defaults (user profile)" }, .keys = "\x1b[A\r" },
                .{ .wait_for = .{ .saw = "Choose default: Condensed changelog" }, .keys = "\x1b[A\r" },
                .{ .wait_for = .{ .saw = "Save Condensed changelog: On?" }, .keys = if (save) "\x1b[A\r" else "\r" },
                .{ .wait_for = .{ .saw = if (save) "Saved to your user profile for future starts." else "Profile unchanged." }, .keys = "/quit\r" },
            },
        }));
        const persisted = try ctx.read("agent/settings.json");
        if (!save) {
            try Case.contains(output, "Profile unchanged.");
            try std.testing.expectEqualStrings(original, persisted);
        } else {
            try Case.contains(output, "Saved to your user profile for future starts.");
            const snapshot = try std.json.parseFromSliceLeaky(std.json.Value, ctx.a, persisted, .{ .parse_numbers = false });
            try std.testing.expect(snapshot.object.get("collapseChangelog").?.bool);
            try std.testing.expectEqualStrings("9007199254740993", snapshot.object.get("preserve").?.object.get("n").?.number_string);
            try std.testing.expectEqualStrings("auto", snapshot.object.get("terminal").?.object.get("trueColor").?.string);
        }
    }
}

fn displayExactRange(ctx: *Case) !void {
    try ctx.write("agent/settings.json", "{\"fullscreenWheelScrollLines\":6,\"untouched\":\"kept\"}");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const output = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .stages = &.{
            .{ .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Display defaults (user profile)" }, .keys = "transcript mouse wheel\r" },
            .{ .wait_for = .{ .saw = "Choose default: Transcript mouse wheel" }, .keys = "100 rows\r" },
            .{ .wait_for = .{ .saw = "Save Transcript mouse wheel: 100 rows?" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Saved to your user profile for future starts." }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(output, "Saved to your user profile for future starts.");
    const data = try ctx.read("agent/settings.json");
    const profile = try std.json.parseFromSliceLeaky(std.json.Value, ctx.a, data, .{});
    try std.testing.expectEqual(@as(i64, 100), profile.object.get("fullscreenWheelScrollLines").?.integer);
    try std.testing.expectEqualStrings("kept", profile.object.get("untouched").?.string);
}

fn confirmedStartupChoice(ctx: *Case) !void {
    const start = "{\"defaultProvider\":\"mock\",\"defaultThinkingLevel\":\"low\",\"untouched\":true}";
    try ctx.write("agent/settings.json", start);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    for ([_]bool{ false, true }) |save| {
        const output = try checkTerm(try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ "--thinking", "high" },
            .stages = &.{
                .{ .keys = "/settings\r" },
                .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\r" },
                .{ .wait_for = .{ .saw = "Save startup conversation defaults" }, .keys = "Current default thinking guidance\r" },
                .{ .wait_for = .{ .saw = "Save startup thinking guidance: high?" }, .keys = if (save) "\x1b[A\r" else "\r" },
                .{ .wait_for = .{ .saw = if (save) "Startup choice saved to your user profile." else "Profile unchanged." }, .keys = "/quit\r" },
            },
        }));
        const current = try ctx.read("agent/settings.json");
        if (!save) {
            try Case.contains(output, "Profile unchanged.");
            try std.testing.expectEqualStrings(start, current);
        } else {
            try Case.contains(output, "Startup choice saved to your user profile.");
            const file = try std.json.parseFromSliceLeaky(std.json.Value, ctx.a, current, .{});
            try std.testing.expectEqualStrings("high", file.object.get("defaultThinkingLevel").?.string);
            try std.testing.expectEqualStrings("mock", file.object.get("defaultProvider").?.string);
            try std.testing.expect(file.object.get("untouched").?.bool);
        }
    }
}

fn draftSelection(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    _ = ctx.env.orderedRemove("PI_CLIPBOARD_OSC52");
    // A capture-only POSIX PTY is the sole positive clipboard witness.
    if (comptime builtin.os.tag != .windows) try ctx.env.put("PI_CLIPBOARD_OSC52", "1");
    try ctx.write("agent/keybindings.json", "{\"tui.input.copy\":\"f8\"}");
    try ctx.answers(&.{"selection reply"});
    const archive = "draft-selection.jsonl";
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .stages = &.{
            .{ .keys = "abπz\x1b[D\x1b[1;2D" },
            .{ .wait_for = .{ .saw = "π" }, .keys = "\x1b[19~X\r" },
            .{ .wait_for = .{ .saw = "selection reply" }, .keys = "/quit\r" },
        },
    }));
    try ctx.expectUsers(archive, &.{"abXz"});
    if (comptime builtin.os.tag != .windows) {
        try Case.contains(output, "\x1b[4mπ\x1b[24m");
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, "\x1b]52;c;z4A=\x1b\\"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, "\x1b]52;"));
    } else {
        try Case.absent(output, "\x1b]52;");
    }
}

fn autoCopyDraft(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const experiments = [_]struct { profile: bool, consent: bool, archive: []const u8 }{
        .{ .profile = false, .consent = true, .archive = "copy-disabled.jsonl" },
        .{ .profile = true, .consent = false, .archive = "copy-no-terminal-consent.jsonl" },
        .{ .profile = true, .consent = true, .archive = "copy-enabled.jsonl" },
    };
    for (experiments) |case| {
        try ctx.write("agent/settings.json", if (case.profile) "{\"fullscreenCopyOnSelect\":true}" else "{}");
        _ = ctx.env.orderedRemove("PI_CLIPBOARD_OSC52");
        // Only the capture-only POSIX PTY can witness a positive clipboard
        // frame; never rely on or modify a real system clipboard in CI.
        if (comptime builtin.os.tag != .windows) if (case.consent) try ctx.env.put("PI_CLIPBOARD_OSC52", "1");
        try ctx.answers(&.{"copy test reply"});
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = case.archive,
            .stages = &.{
                .{ .keys = "abπz\x1b[D\x1b[1;2D" },
                .{ .wait_for = .{ .saw = "π" }, .keys = "X\r" },
                .{ .wait_for = .{ .saw = "copy test reply" }, .keys = "/quit\r" },
            },
        }));
        try ctx.expectUsers(case.archive, &.{"abXz"});
        const wanted: usize = @intFromBool(case.profile and case.consent and builtin.os.tag != .windows);
        try std.testing.expectEqual(wanted, std.mem.count(u8, output, "\x1b]52;"));
        try std.testing.expectEqual(wanted, std.mem.count(u8, output, "\x1b]52;c;z4A=\x1b\\"));
    }
}

fn conversationPresets(ctx: *Case) !void {
    const profile_path = "agent/settings.json";
    const start = "{\"queueMode\":\"one-at-a-time\",\"compaction\":{\"contextWindow\":32768,\"reserveTokens\":8192},\"retained\":42}";
    try ctx.write(profile_path, start);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const output = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Save startup conversation defaults" }, .keys = "queue and local\r" },
            .{ .wait_for = .{ .saw = "Conversation defaults (user profile)" }, .keys = "follow-up queue\r" },
            .{ .wait_for = .{ .saw = "Choose default: Follow-up queue" }, .keys = "all pending\r" },
            .{ .wait_for = .{ .saw = "Save Follow-up queue: All pending?" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Saved to your user profile for future starts." }, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Save startup conversation defaults" }, .keys = "queue and local\r" },
            .{ .wait_for = .{ .saw = "Conversation defaults (user profile)" }, .keys = "local automatic compaction\r" },
            .{ .wait_for = .{ .saw = "Choose default: Local automatic compaction" }, .keys = "on\r" },
            .{ .wait_for = .{ .saw = "Save Local automatic compaction: On?" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Saved to your user profile for future starts." }, .keys = "/quit\r" },
        },
    }));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "Saved to your user profile for future starts."));
    const profile = try std.json.parseFromSliceLeaky(std.json.Value, ctx.a, try ctx.read(profile_path), .{});
    try std.testing.expectEqualStrings("all", profile.object.get("followUpMode").?.string);
    try std.testing.expectEqualStrings("one-at-a-time", profile.object.get("queueMode").?.string);
    try std.testing.expect(profile.object.get("steeringMode") == null);
    try std.testing.expectEqual(@as(i64, 42), profile.object.get("retained").?.integer);
    const budget = profile.object.get("compaction").?.object;
    try std.testing.expect(budget.get("enabled").?.bool);
    try std.testing.expectEqual(@as(i64, 32768), budget.get("contextWindow").?.integer);
    try std.testing.expectEqual(@as(i64, 8192), budget.get("reserveTokens").?.integer);
}

fn heldFollowUps(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/keybindings.json", "{\"app.message.followUp\":\"f9\",\"app.message.dequeue\":\"f10\"}");
    try ctx.answers(&.{ "first dispatch reply", "restored review reply" });
    const archive = "follow-up-review.jsonl";
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "first-held\x1b[20~" },
            .{ .wait_for = .{ .saw = "Follow-up draft held locally; not sent." }, .keys = "/tree\x1b[20~" },
            .{ .wait_for = .{ .saw = "Follow-up draft held locally; not sent." }, .keys = "/follow-up send\r" },
            .{ .wait_for = .{ .saw = "first dispatch reply" }, .keys = "\x1b[21~" },
            .{ .wait_for = .{ .saw = "| /tree" }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "restored review reply" }, .keys = "/quit\r" },
        },
    }));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "Follow-up draft held locally; not sent."));
    try Case.contains(output, "Recovered follow-up draft for review.");
    try ctx.expectUsers(archive, &.{ "first-held", "/tree" });
}

fn compatibleFollowUpChords(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/keybindings.json",
        \\{"app.message.followUp":["alt+enter","ctrl+q"],"app.message.dequeue":["alt+up","alt+q"]}
    );
    try ctx.answers(&.{ "first literal reply", "second literal reply" });
    const archive = "follow-up-compatibility.jsonl";
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .timeout_ms = 16000,
        .report_timeout_state = true,
        .stages = &.{
            .{ .keys = "first chord\x1b\r" },
            .{ .wait_for = .{ .saw = "Follow-up draft held locally; not sent." }, .keys = "\x1b[1;3A" },
            .{ .wait_for = .{ .saw = "| first chord" }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "first literal reply" }, .keys = "/tree\x11" },
            .{ .wait_for = .{ .saw = "Follow-up draft held locally; not sent." }, .keys = "\x1bq" },
            .{ .wait_for = .{ .saw = "| /tree" }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "second literal reply" }, .keys = "/quit\r" },
        },
    }));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "Follow-up draft held locally; not sent."));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "Recovered follow-up draft for review."));
    try ctx.expectUsers(archive, &.{ "first chord", "/tree" });
}

fn cancelledFollowUpReview(ctx: *Case) !void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;

    const source =
        \\{"type":"header","id":"dequeue-cancel-owner","cwd":".","tipId":"m1","next_seq":2}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"original dequeue fixture entry"}
        \\
    ;
    const archive = "dequeue-cancel-review.jsonl";
    const bindings = "{\"app.message.followUp\":\"f9\",\"app.message.dequeue\":\"f10\"}";
    const older = "q74-older";
    const latest = "q74-latest";
    const hold = "\x1b[20~";
    const dequeue = "\x1b[21~";
    try ctx.write(archive, source);
    try ctx.write("agent/keybindings.json", bindings);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");

    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{"--no-tools"},
        .timeout_ms = 16000,
        .report_timeout_state = true,
        .stages = &.{
            .{ .keys = older ++ hold },
            .{ .wait_for = .prompt, .keys = latest ++ hold },
            .{ .wait_for = .prompt, .keys = dequeue },
            .{ .wait_for = .{ .saw = "| " ++ latest }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = dequeue },
            // This is a new raw frame after cancel and another F10, not the earlier review.
            .{ .wait_for = .{ .saw = "| " ++ latest }, .keys = "\x15\r" },
            .{ .wait_for = .prompt, .keys = dequeue },
            .{ .wait_for = .{ .saw = "| " ++ older }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    }));

    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "Follow-up draft held locally; not sent."));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, output, "Recovered follow-up draft for review."));
    try Case.absent(output, "No follow-up draft is queued.");
    try Case.absent(output, "Turn failed:");
    try Case.absent(output, "Model request cancelled.");
    try Case.absent(output, "hello"); // First reply of the existing unused offline fixture.
    try std.testing.expectEqualStrings(source, try ctx.read(archive));
    try ctx.expectUsers(archive, &.{"original dequeue fixture entry"});
    try std.testing.expectEqualStrings(bindings, try ctx.read("agent/keybindings.json"));
}

fn followUpCompletionOwnership(ctx: *Case) !void {
    const bindings = "{\"app.message.followUp\":\"alt+enter\",\"app.message.dequeue\":\"alt+q\"}";
    const key_file = "completion-owner-keys.json";
    const first = "fc-owner-a";
    const selected = "fc-owner-b";
    const menu = ">/" ++ first;
    const draft = "> /" ++ selected;
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(key_file, bindings);
    try ctx.write("agent/prompts/" ++ first ++ ".md", "Unselected fixture $1");
    try ctx.write("agent/prompts/" ++ selected ++ ".md", "Selected fixture $1");

    for ([_]struct {
        archive: []const u8,
        to_first_enter: []const u8,
        argument: []const u8,
        answer: []const u8,
    }{
        .{
            .archive = "completed-after-follow-up.jsonl",
            .to_first_enter = "\x1b[B\x1b\r\r",
            .argument = "late-hold-argument",
            .answer = "offline hold completion receipt",
        },
        .{
            .archive = "completed-after-dequeue.jsonl",
            .to_first_enter = "\x1b[B\x1bq\r",
            .argument = "late-dequeue-argument",
            .answer = "offline dequeue completion receipt",
        },
    }) |arm| {
        try ctx.answers(&.{arm.answer});
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = arm.archive,
            .flags = &.{ "--keybindings", key_file },
            .timeout_ms = 16000,
            .stages = &.{
                .{ .keys = "/fc-owner-\t" },
                // The live menu renders ">/". Down selects the other row
                // before the configured intent and the first ordinary Enter.
                .{ .wait_for = .{ .saw = menu }, .keys = arm.to_first_enter },
                // Only the editable composer renders "> /". The argument did
                // not exist when Enter accepted the selected completion.
                .{ .wait_for = .{ .saw = draft }, .keys = arm.argument },
                .{ .wait_for = .{ .saw = arm.argument }, .keys = "\r" },
                .{ .wait_for = .{ .saw = arm.answer }, .keys = "/quit\r" },
            },
        }));
        const menu_at = std.mem.indexOf(u8, output, menu) orelse return error.ExpectedSubstring;
        const draft_at = std.mem.indexOf(u8, output, draft) orelse return error.ExpectedSubstring;
        const argument_at = std.mem.indexOf(u8, output, arm.argument) orelse return error.ExpectedSubstring;
        const answer_at = std.mem.indexOf(u8, output, arm.answer) orelse return error.ExpectedSubstring;
        try std.testing.expect(menu_at < draft_at and draft_at < argument_at and argument_at < answer_at);
        for ([_][]const u8{ "Follow-up draft held locally; not sent.", "Recovered follow-up draft for review.", "UnknownSkill" }) |marker|
            try Case.absent(output, marker);

        // Even a finishing paint can resemble a draft. If the first Enter
        // sent it, this later argument cannot be in that one archived input.
        const expected = try std.fmt.allocPrint(ctx.a, "Selected fixture {s}", .{arm.argument});
        try ctx.expectUsers(arm.archive, &.{expected});
    }
    try std.testing.expectEqualStrings(bindings, try ctx.read(key_file));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn modelThinkingAndTheme(ctx: *Case) !void {
    const initial = "{\"defaultProvider\":\"openai\",\"defaultThinkingLevel\":\"medium\",\"modelThinkingLevels\":{\"openai/gpt-4o-mini\":\"minimal\"}}";
    try ctx.write("agent/settings.json", initial);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const Loopback = @import("loopback.zig");
    var fixture: Loopback = undefined;
    const endpoint = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const out = try checkTerm(try terminal.run(ctx, .{
        .fixture_url = endpoint,
        .no_session = true,
        .flags = &.{ "--model", "gpt-4o", "--thinking", "high" },
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Save startup conversation defaults" }, .keys = "save thinking for the current model\r" },
            .{ .wait_for = .{ .saw = "Save thinking high for openai/gpt-4o?" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Startup choice saved to your user profile." }, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Save startup conversation defaults" }, .keys = "startup color theme\r" },
            .{ .wait_for = .{ .saw = "Choose a startup color theme" }, .keys = "light\r" },
            .{ .wait_for = .{ .saw = "Save startup theme: light?" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Startup choice saved to your user profile." }, .keys = "/quit\r" },
        },
    }));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "Startup choice saved to your user profile."));
    try std.testing.expectEqual(@as(usize, 0), (try fixture.finish()).len);
    const file = try std.json.parseFromSliceLeaky(std.json.Value, ctx.a, try ctx.read("agent/settings.json"), .{});
    try std.testing.expectEqualStrings("openai", file.object.get("defaultProvider").?.string);
    try std.testing.expectEqualStrings("light", file.object.get("theme").?.string);
    try std.testing.expectEqualStrings("medium", file.object.get("defaultThinkingLevel").?.string);
    const levels = file.object.get("modelThinkingLevels").?.object;
    try std.testing.expectEqualStrings("high", levels.get("openai/gpt-4o").?.string);
    try std.testing.expectEqualStrings("minimal", levels.get("openai/gpt-4o-mini").?.string);
}

fn saveProfileThemePair(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"unchanged\":\"retain\"}");
    try ctx.write("agent/themes/read-light.json", "{\"name\":\"read-light\",\"colors\":{\"accent\":29}}");
    try ctx.write("agent/themes/read-dark.json", "{\"name\":\"read-dark\",\"colors\":{\"accent\":34}}");
    const output = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Save startup conversation defaults" }, .keys = "startup color theme\r" },
            .{ .wait_for = .{ .saw = "Choose a startup color theme" }, .keys = "choose two profile palettes\r" },
            .{ .wait_for = .{ .saw = "Palette on a light terminal" }, .keys = "read-light\r" },
            .{ .wait_for = .{ .saw = "Palette on a dark terminal" }, .keys = "read-dark\r" },
            .{ .wait_for = .{ .saw = "Save startup theme: read-light/read-dark?" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Startup choice saved to your user profile." }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(output, "Startup choice saved to your user profile.");
    const profile = try std.json.parseFromSliceLeaky(std.json.Value, ctx.a, try ctx.read("agent/settings.json"), .{});
    try std.testing.expectEqualStrings("read-light/read-dark", profile.object.get("theme").?.string);
    try std.testing.expectEqualStrings("retain", profile.object.get("unchanged").?.string);
}

fn mermaidFinal(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const answer = "before diagram\n~~~mermaid\nflowchart LR\nA[Start] --> B[Done]\n~~~\nafter diagram";
    const archive = "mermaid-final.jsonl";
    try ctx.write("agent/settings.json", "{\"markdown\":{\"mermaid\":\"final\"}}");
    try ctx.answersValue(.{.{ .content = answer, .expect = .{ .streaming = false } }});
    const rendered = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .stages = &.{
            .{ .keys = "show a diagram\r" },
            .{ .wait_for = .{ .saw = "after diagram" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(rendered, "before diagram");
    try Case.contains(rendered, "[Start] --> [Done]");
    try Case.absent(rendered, "flowchart LR");
    const journal = try ctx.jsonLines(try ctx.read(archive));
    const saved_answers = try ctx.pick(journal, "role", "assistant");
    try std.testing.expectEqual(@as(usize, 1), saved_answers.len);
    try std.testing.expectEqualStrings(answer, try Case.text(saved_answers[0], "content"));

    const piped = try ctx.pi(&.{ "-i", "--no-session" }, .{ .input = "show a diagram\n/quit\n" });
    try Case.contains(piped.stdout, "A[Start] --> B[Done]");
    try ctx.answersValue(.{.{ .content = answer, .expect = .{ .streaming = true } }});
    const live = try checkTerm(try terminal.run(ctx, .{
        .keys = "show a diagram\r/quit\r",
        .no_session = true,
        .flags = &.{"--stream"},
    }));
    try Case.contains(live, "A[Start] --> B[Done]");

    try ctx.answers(&.{"~~~mermaid\nsequenceDiagram\nA --> B\n~~~\nunsupported diagram"});
    const unsupported = try checkTerm(try terminal.run(ctx, .{ .keys = "diagram\r/quit\r", .no_session = true }));
    try Case.contains(unsupported, "sequenceDiagram");
    try Case.absent(unsupported, "[A] --> [B]");
}

fn mermaidStreaming(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const answer = "before native stream\n~~~mermaid\nflowchart LR\nA[Start] --> B[Done]\n~~~\nafter native stream";
    const archive = "mermaid-streaming.jsonl";
    try ctx.write("agent/settings.json", "{\"markdown\":{\"mermaid\":\"streaming\"}}");
    try ctx.answersValue(.{.{
        .chunks = &.{ "before native stream\n~~~mer", "maid\nflowchart LR\nA[Start]", " --> B[Done]\n~~", "~\nafter native stream" },
        .expect = .{ .streaming = true },
    }});
    const rendered = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{"--stream"},
        .stages = &.{
            .{ .keys = "diagram please\r" },
            .{ .wait_for = .{ .saw = "after native stream" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(rendered, "before native stream");
    try Case.contains(rendered, "[Start] --> [Done]");
    try Case.absent(rendered, "flowchart LR");
    const journal = try ctx.jsonLines(try ctx.read(archive));
    const saved = try ctx.pick(journal, "role", "assistant");
    try std.testing.expectEqual(@as(usize, 1), saved.len);
    try std.testing.expectEqualStrings(answer, try Case.text(saved[0], "content"));

    const piped = try ctx.pi(&.{ "-i", "--stream", "--no-session" }, .{ .input = "diagram please\n/quit\n" });
    try Case.contains(piped.stdout, "A[Start] --> B[Done]");
    try Case.absent(piped.stdout, "[Start] --> [Done]");

    try ctx.answersValue(.{.{
        .content = "~~~mermaid\nsequenceDiagram\nC --> D\n~~~\n~~~mermaid\nflowchart TD\nE --> F\nstill unclosed",
        .expect = .{ .streaming = true },
    }});
    const literal = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .flags = &.{"--stream"},
        .stages = &.{
            .{ .keys = "diagram please\r" },
            .{ .wait_for = .{ .saw = "still unclosed" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(literal, "sequenceDiagram");
    try Case.contains(literal, "E --> F");
    try Case.absent(literal, "[C] --> [D]");
}

fn mermaidDirectionalComments(ctx: *Case) !void {
    // Fresh complete raw prompt and literal line receipts, not ConPTY deltas.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const profile_file = "agent/settings.json";
    const profile_final = "{\"markdown\":{\"mermaid\":\"final\"}}";
    const profile_stream = "{\"markdown\":{\"mermaid\":\"streaming\"}}";
    const profile_off = "{\"markdown\":{\"mermaid\":\"off\"}}";
    const prompt_text = "draw the fictional route";
    const opening_text = "cfg51 before supported";
    const following_text = "cfg51 after supported";
    const ordinary_comment = "%% cfg51 ordinary note";
    const edge_source = "A[Dock] --> B[Ferry]";
    const edge_projection = "[Ferry] <-- [Dock]";
    const unfinished_comment = "%% cfg51 unfinished note";
    const unfinished_edge = "C[Pier] --> D[Harbor]";
    const unfinished_projection = "[Harbor] <-- [Pier]";
    // Split opener, ordinary comment and closer as distinct mock deltas.
    // The second diagram has otherwise eligible content, but no closer.
    const delta_one = opening_text ++ "\n~~~mer";
    const delta_two = "maid\nflowchart RL\n%% cfg51";
    const delta_three = " ordinary note\n" ++ edge_source ++ "\n~~";
    const delta_four = "~\n" ++ following_text ++ "\n~~~mermaid\nflowchart RL\n" ++ unfinished_comment ++ "\n" ++ unfinished_edge;
    const assistant_text = delta_one ++ delta_two ++ delta_three ++ delta_four;
    const shots = [_]struct {
        profile: []const u8,
        journal_file: []const u8,
        streaming: bool,
    }{
        .{ .profile = profile_final, .journal_file = "mermaid-rl-final.jsonl", .streaming = false },
        .{ .profile = profile_stream, .journal_file = "mermaid-rl-stream.jsonl", .streaming = true },
    };
    for (shots) |shot| {
        try ctx.write(profile_file, shot.profile);
        if (shot.streaming) {
            try ctx.answersValue(.{.{
                .chunks = &.{ delta_one, delta_two, delta_three, delta_four },
                .expect = .{ .streaming = true },
            }});
        } else {
            try ctx.answersValue(.{.{ .content = assistant_text, .expect = .{ .streaming = false } }});
        }
        const wire = try checkTerm(try terminal.run(ctx, .{
            .session = shot.journal_file,
            .flags = if (shot.streaming) &.{ "--stream", "--no-tools" } else &.{"--no-tools"},
            .stages = &.{
                .{ .keys = prompt_text ++ "\r" },
                .{ .wait_for = .prompt, .keys = "/quit\r" },
            },
        }));
        const seen_open = std.mem.indexOf(u8, wire, opening_text) orelse return error.MissingFixture;
        const seen_edge = std.mem.indexOf(u8, wire, edge_projection) orelse return error.MissingFixture;
        const seen_following = std.mem.indexOf(u8, wire, following_text) orelse return error.MissingFixture;
        try std.testing.expect(seen_open < seen_edge and seen_edge < seen_following);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wire, edge_projection));
        try Case.absent(wire, ordinary_comment);
        try Case.absent(wire, edge_source);
        try Case.contains(wire[seen_following..], unfinished_comment);
        try Case.contains(wire[seen_following..], unfinished_edge);
        try Case.absent(wire, unfinished_projection);

        try ctx.expectUsers(shot.journal_file, &.{prompt_text});
        const journal = try ctx.jsonLines(try ctx.read(shot.journal_file));
        const saved_answers = try ctx.pick(journal, "role", "assistant");
        try std.testing.expectEqual(@as(usize, 1), saved_answers.len);
        try std.testing.expectEqualStrings(assistant_text, try Case.text(saved_answers[0], "content"));
    }

    // The last isolated profile and answer script still opt in to streaming.
    // A pipe must show source; off must do the same even on an actual PTY.
    const piped = try ctx.pi(&.{ "-i", "--stream", "--no-session", "--no-tools" }, .{ .input = prompt_text ++ "\n/quit\n" });
    try ctx.write(profile_file, profile_off);
    try ctx.answersValue(.{.{ .content = assistant_text, .expect = .{ .streaming = false } }});
    const disabled = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .flags = &.{"--no-tools"},
        .stages = &.{
            .{ .keys = prompt_text ++ "\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    }));
    for ([_][]const u8{ piped.stdout, disabled }) |wire| {
        try Case.contains(wire, ordinary_comment);
        try Case.contains(wire, edge_source);
        try Case.contains(wire, unfinished_comment);
        try Case.contains(wire, unfinished_edge);
        try Case.absent(wire, edge_projection);
        try Case.absent(wire, unfinished_projection);
    }
}

fn profileMermaidAndImages(ctx: *Case) !void {
    const original = "{\"markdown\":{\"codeBlockIndent\":\"| \"},\"images\":{\"blockImages\":true,\"local\":17}}";
    try ctx.write("agent/settings.json", original);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const cancel = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .stages = &.{
            .{ .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Display defaults (user profile)" }, .keys = "markdown mermaid diagrams\r" },
            .{ .wait_for = .{ .saw = "Choose default: Markdown Mermaid diagrams" }, .keys = "while streaming\r" },
            .{ .wait_for = .{ .saw = "Save Markdown Mermaid diagrams: While streaming?" }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "Profile unchanged." }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(cancel, "Profile unchanged.");
    try std.testing.expectEqualStrings(original, try ctx.read("agent/settings.json"));

    const output = try checkTerm(try terminal.run(ctx, .{
        .no_session = true,
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Display defaults (user profile)" }, .keys = "markdown mermaid diagrams\r" },
            .{ .wait_for = .{ .saw = "Choose default: Markdown Mermaid diagrams" }, .keys = "while streaming\r" },
            .{ .wait_for = .{ .saw = "Save Markdown Mermaid diagrams: While streaming?" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Saved to your user profile for future starts." }, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Save startup conversation defaults" }, .keys = "image attachment preferences\r" },
            .{ .wait_for = .{ .saw = "Image attachment defaults (user profile)" }, .keys = "resize explicit png attachments\r" },
            .{ .wait_for = .{ .saw = "Choose default: Resize explicit PNG attachments" }, .keys = "on\r" },
            .{ .wait_for = .{ .saw = "Save Resize explicit PNG attachments: On?" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Saved to your user profile for future starts." }, .keys = "/quit\r" },
        },
    }));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "Saved to your user profile for future starts."));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ctx.a, try ctx.read("agent/settings.json"), .{});
    const md = parsed.object.get("markdown").?.object;
    const images = parsed.object.get("images").?.object;
    try std.testing.expectEqualStrings("streaming", md.get("mermaid").?.string);
    try std.testing.expectEqualStrings("| ", md.get("codeBlockIndent").?.string);
    try std.testing.expect(images.get("autoResize").?.bool and images.get("blockImages").?.bool);
    try std.testing.expectEqual(@as(i64, 17), images.get("local").?.integer);
}

fn deniedClipboardImageKeepsDraft(ctx: *Case) !void {
    try ctx.write("agent/keybindings.json", "{\"app.clipboard.pasteImage\":\"f6\"}");
    _ = ctx.env.orderedRemove("PI_CLIPBOARD_IMAGE");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.answers(&.{"reviewed without an attachment"});
    const archive = "clipboard-no-consent.jsonl";
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .stages = &.{
            .{ .keys = "keep the draft\x1b[17~" },
            .{ .wait_for = .{ .saw = "Clipboard image capture is off; the draft was kept." }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "reviewed without an attachment" }, .keys = "/quit\r" },
        },
    }));
    try Case.absent(output, "Clipboard PNG staged locally.");
    try ctx.expectUsers(archive, &.{"keep the draft"});
}

fn explicitTerminalAttachment(ctx: *Case) !void {
    const b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+Xc4sAAAAASUVORK5CYII=";
    const decoder = std.base64.standard.Decoder;
    const bytes = try ctx.a.alloc(u8, try decoder.calcSizeForSlice(b64));
    try decoder.decode(bytes, b64);
    try ctx.write("tile 1.png", bytes);
    const replies = [_]Endpoint.Reply{
        .{ .content_type = "text/event-stream", .body = "data: {\"choices\":[{\"delta\":{\"content\":\"owned picture accepted\"},\"finish_reason\":\"stop\"}]}\r\n\r\ndata: [DONE]\r\n\r\n" },
        .{ .content_type = "text/event-stream", .body = "data: {\"choices\":[{\"delta\":{\"content\":\"ordinary reply\"},\"finish_reason\":\"stop\"}]}\r\n\r\ndata: [DONE]\r\n\r\n" },
    };
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &replies);
    defer server.destroy();
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const archive = "manual-image.jsonl";
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .fixture_url = url,
        .flags = &.{ "--model", "gpt-4o", "--no-tools" },
        .force_stream = true,
        .timeout_ms = 18000,
        .stages = &.{
            .{ .keys = "/attach add ../private.png\r" },
            .{ .wait_for = .{ .saw = "AttachmentMustBeLocalPng" }, .keys = "/attach add tile 1.png\r" },
            .{ .wait_for = .{ .saw = "PNG staged locally." }, .keys = "/attach clear\r" },
            .{ .wait_for = .{ .saw = "No PNG is staged." }, .keys = "/attach send refused\r" },
            .{ .wait_for = .{ .saw = "No PNG is staged." }, .keys = "/attach add tile 1.png\r" },
            .{ .wait_for = .{ .saw = "PNG staged locally." }, .keys = "/attach send image proof dedicated\r" },
            .{ .wait_for = .{ .saw = "owned picture accepted" }, .keys = "next plain\r" },
            .{ .wait_for = .{ .saw = "ordinary reply" }, .keys = "/quit\r" },
        },
    }));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "PNG staged locally."));
    const requests = try server.finish();
    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try Case.contains(requests[0].bytes, "data:image/png;base64," ++ b64);
    try Case.contains(requests[0].bytes, "image proof dedicated");
    try Case.absent(requests[0].bytes, "tile 1.png");
    try Case.absent(requests[0].bytes, "../private.png");
    try Case.absent(requests[0].bytes, "refused");
    try Case.contains(requests[1].bytes, "next plain");
    try Case.absent(requests[1].bytes, "data:image/png;base64,");
    try ctx.expectUsers(archive, &.{ "image proof dedicated\n[1 image attachment(s) omitted from history]", "next plain" });
    try Case.absent(try ctx.read(archive), b64);
}

fn modelStartupSaveKeys(ctx: *Case) !void {
    const original = "{\"defaultProvider\":\"openai\",\"unchanged\":true}";
    try ctx.write("agent/settings.json", original);
    try ctx.write("agent/keybindings.json", "{\"app.models.save\":\"f8\"}");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const Loopback = @import("loopback.zig");
    var fixture: Loopback = undefined;
    const endpoint = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    const output = try checkTerm(try terminal.run(ctx, .{
        .fixture_url = endpoint,
        .no_session = true,
        .flags = &.{ "--model", "gpt-4o", "--models", "gpt-4o:high,gpt-4o-mini:low" },
        .timeout_ms = 16000,
        .stages = &.{
            .{ .keys = "/model\r" },
            .{ .wait_for = .{ .saw = "f8 review startup save" }, .keys = "gpt-4o-mini" },
            .{ .wait_for = .{ .saw = "Filter: gpt-4o-mini" }, .keys = "\x1b[19~" },
            .{ .wait_for = .{ .saw = "Save model openai/gpt-4o-mini as a startup default?" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Startup choice saved to your user profile." }, .keys = "/scoped-models\r" },
            .{ .wait_for = .{ .saw = "f8 review startup save" }, .keys = "\x1b[19~" },
            .{ .wait_for = .{ .saw = "Save an ordered startup cycle of 2 openai models?" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Startup choice saved to your user profile." }, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "model=gpt-4o provider=openai" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(output, "model=gpt-4o provider=openai");
    try std.testing.expectEqual(@as(usize, 0), (try fixture.finish()).len);
    const file = try std.json.parseFromSliceLeaky(std.json.Value, ctx.a, try ctx.read("agent/settings.json"), .{});
    try std.testing.expect(file.object.get("unchanged").?.bool);
    try std.testing.expectEqualStrings("openai", file.object.get("defaultProvider").?.string);
    try std.testing.expectEqualStrings("gpt-4o-mini", file.object.get("defaultModel").?.string);
    const scope = file.object.get("enabledModels").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), scope.len);
    try std.testing.expectEqualStrings("gpt-4o:high", scope[0].string);
    try std.testing.expectEqualStrings("gpt-4o-mini:low", scope[1].string);
}

fn thinkingStartupSaveKeys(ctx: *Case) !void {
    const initial = "{\"defaultThinkingLevel\":\"low\"}";
    try ctx.write("agent/settings.json", initial);
    try ctx.write("agent/keybindings.json", "{\"app.thinking.save\":\"f6\"}");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    for ([_]bool{ false, true }) |save| {
        const output = try checkTerm(try terminal.run(ctx, .{
            .no_session = true,
            .flags = &.{ "--thinking", "high" },
            .stages = &.{
                .{ .keys = "/thinking\r" },
                .{ .wait_for = .{ .saw = "f6 review startup save" }, .keys = "\r" },
                .{ .wait_for = .{ .saw = "Thinking (prompt guidance): high" }, .keys = "/thinking\r" },
                .{ .wait_for = .{ .saw = "f6 review startup save" }, .keys = "\x1b[17~" },
                .{ .wait_for = .{ .saw = "Save startup thinking guidance: high?" }, .keys = if (save) "\x1b[A\r" else "\r" },
                .{ .wait_for = .{ .saw = if (save) "Startup choice saved to your user profile." else "Profile unchanged." }, .keys = "/quit\r" },
            },
        }));
        try Case.contains(output, "Thinking (prompt guidance): high");
        const current = try ctx.read("agent/settings.json");
        if (!save) try std.testing.expectEqualStrings(initial, current) else {
            const file = try std.json.parseFromSliceLeaky(std.json.Value, ctx.a, current, .{});
            try std.testing.expectEqualStrings("high", file.object.get("defaultThinkingLevel").?.string);
        }
    }
}

fn mappedThinkingSelection(ctx: *Case) !void {
    const t = std.testing;
    const driving = @import("terminal_drive.zig");
    const profile = "agent/settings.json";
    const initial = driving.mapped_thinking_profile;
    const bindings = driving.mapped_thinking_bindings;
    try ctx.write(profile, initial);
    try ctx.write("agent/keybindings.json", bindings);
    try ctx.write(driving.mapped_thinking_catalogue_path, driving.mapped_thinking_catalogue);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const before = try ctx.sessionFiles();

    // This isolated synthetic catalogue exercises the real TUI without a
    // mock provider, first-party metadata override, or network request.
    const runtime = try checkTerm(try terminal.run(ctx, .{
        .mapped_thinking_fixture = .runtime,
        .no_session = true,
        .timeout_ms = 20000,
        .report_timeout_state = true,
        .stages = driving.mappedThinkingStages(.runtime),
    }));
    try Case.contains(runtime, "[0/0] Filter: off");
    try Case.contains(runtime, "[1/1] Filter: high");
    try Case.contains(runtime, "Thinking (prompt guidance): high");
    try t.expectEqualStrings(initial, try ctx.read(profile));

    // Starting outside the map, the first real picker selection is minimal.
    // A confirmed startup save must not change the current runtime choice.
    const saved = try checkTerm(try terminal.run(ctx, .{
        .mapped_thinking_fixture = .saved,
        .no_session = true,
        .timeout_ms = 16000,
        .report_timeout_state = true,
        .stages = driving.mappedThinkingStages(.saved),
    }));
    try Case.contains(saved, "Thinking (prompt guidance): minimal");
    try Case.contains(saved, "Thinking (prompt guidance): low");
    const configured = try ctx.parse(try ctx.read(profile));
    try t.expectEqualStrings(driving.mapped_thinking_provider, try Case.text(configured, "defaultProvider"));
    try t.expectEqualStrings("medium", try Case.text(configured, "defaultThinkingLevel"));
    try t.expect(try Case.truth(configured, "unchanged"));
    try t.expectEqualStrings(bindings, try ctx.read("agent/keybindings.json"));
    try t.expectEqualStrings(driving.mapped_thinking_catalogue, try ctx.read(driving.mapped_thinking_catalogue_path));
    try Case.expectStringList(before, try ctx.sessionFiles());
}

fn profileKeymap(ctx: *Case) !void {
    try ctx.write("agent/keybindings.json", "{\"tui.editor.cursorLeft\":[]}");
    try ctx.write(".pi/keybindings.json", "{\"tui.editor.cursorLeft\":\"right\"}");
    try ctx.write("explicit-keymap.json", "{}");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    for ([_]struct { archive: []const u8, flags: []const []const u8, expected: []const u8 }{
        .{ .archive = "profile-keys.jsonl", .flags = &.{"--approve"}, .expected = "ab!" },
        .{ .archive = "explicit-keys.jsonl", .flags = &.{ "--approve", "--keybindings", "explicit-keymap.json" }, .expected = "a!b" },
    }) |item| {
        try ctx.answers(&.{"keymap profile fixture reply"});
        const output = try checkTerm(try terminal.run(ctx, .{
            .session = item.archive,
            .flags = item.flags,
            .stages = &.{
                .{ .keys = "ab\x1b[D!\r" },
                .{ .wait_for = .{ .saw = "keymap profile fixture reply" }, .keys = "/quit\r" },
            },
        }));
        try Case.contains(output, "keymap profile fixture reply");
        try ctx.expectUsers(item.archive, &.{item.expected});
    }
}

fn scopedTranscriptWheel(ctx: *Case) !void {
    const archive = "wheel-only-active.jsonl";
    const history =
        \\{"type":"header","id":"wheel-receipt","cwd":".","tipId":"m6","next_seq":7}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"oldest entry"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"second entry"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"user","content":"third entry"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"assistant","content":"fourth entry"}
        \\{"type":"message","id":"m5","parentId":"m4","role":"user","content":"fifth entry"}
        \\{"type":"message","id":"m6","parentId":"m5","role":"assistant","content":"latest entry"}
        \\
    ;
    try ctx.write(archive, history);
    try ctx.write("agent/settings.json", "{\"fullscreenWheelScrollLines\":2,\"collapseChangelog\":true}");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .stages = &.{
            .{ .keys = "/session browse\r" },
            .{ .wait_for = .{ .saw = "[1/6] Filter:" }, .keys = "\x1b[<65;18;4M" },
            .{ .wait_for = .{ .saw = "[3/6] Filter:" }, .keys = "\x1b[1;5H" },
            .{ .wait_for = .{ .saw = "[1/6] Filter:" }, .keys = "\x1b[<73;18;4M" },
            .{ .wait_for = .{ .saw = "[6/6] Filter:" }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "[m1] user excerpt:" }, .keys = "/changelog\r" },
            .{ .wait_for = .{ .saw = "pi-zig releases:" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(output, "oldest entry");
    try Case.absent(output, "pi-zig changelog (summary):");
    try std.testing.expectEqualStrings(history, try ctx.read(archive));
}

fn reloadOwnedTranscriptWheel(ctx: *Case) !void {
    // Exact raw wheel-scope and fresh selector receipts are POSIX PTY evidence.
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const archive = "wheel-owner-reload.jsonl";
    const history =
        \\{"type":"header","id":"wheel-owner-reload","cwd":".","tipId":"m8","next_seq":9}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"wheel oldest original"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"wheel second original"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"user","content":"wheel third original"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"assistant","content":"wheel fourth original"}
        \\{"type":"message","id":"m5","parentId":"m4","role":"user","content":"wheel fifth original"}
        \\{"type":"message","id":"m6","parentId":"m5","role":"assistant","content":"wheel sixth original"}
        \\{"type":"message","id":"m7","parentId":"m6","role":"user","content":"wheel seventh original"}
        \\{"type":"message","id":"m8","parentId":"m7","role":"assistant","content":"wheel latest original"}
        \\
    ;
    const profile = "agent/settings.json";
    const fixture_down = "\x1b[<65;18;4M";
    const first = "[1/8] Filter:";
    const before = "[7/8] Filter:";
    const after = "[8/8] Filter:";
    const saved = "Saved to your user profile for future starts.";
    const wheel_on = "\x1b[?1000h\x1b[?1006h";
    const wheel_off = "\x1b[?1006l\x1b[?1000l";

    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");
    try ctx.write(archive, history);
    try ctx.write(profile, "{\"fullscreenWheelScrollLines\":6,\"untouched\":\"kept\"}");
    try ctx.answers(&.{});
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .stages = &.{
            .{ .keys = "/session browse\r" },
            .{ .wait_for = .{ .saw = first }, .keys = fixture_down },
            .{ .wait_for = .{ .saw = before }, .keys = "\r" },
            .{ .wait_for = .prompt, .keys = "/settings\r" },
            .{ .wait_for = .{ .saw = "Runtime settings (this process only)" }, .keys = "\x1b[A\x1b[A\r" },
            .{ .wait_for = .{ .saw = "Display defaults (user profile)" }, .keys = "transcript mouse wheel\r" },
            .{ .wait_for = .{ .saw = "Choose default: Transcript mouse wheel" }, .keys = "100 rows\r" },
            .{ .wait_for = .{ .saw = "Save Transcript mouse wheel: 100 rows?" }, .keys = "\x1b[A\r" },
            .{ .wait_for = .prompt, .keys = "/session browse\r" },
            .{ .wait_for = .{ .saw = first }, .keys = fixture_down },
            .{ .wait_for = .{ .saw = before }, .keys = "\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "/session browse\r" },
            .{ .wait_for = .{ .saw = first }, .keys = fixture_down },
            .{ .wait_for = .{ .saw = after }, .keys = "\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    }));

    var rest = output;
    const earlier = [_][]const u8{ wheel_on, first, before, wheel_off, "[m2] assistant excerpt:", "wheel second original" };
    const committed = [_][]const u8{ wheel_on, first, after, wheel_off, "[m1] user excerpt:", "wheel oldest original" };
    for (earlier ++ [_][]const u8{saved} ++ earlier ++ [_][]const u8{"Reloaded:"} ++ committed) |marker| {
        try Case.contains(rest, marker);
        rest = rest[std.mem.indexOf(u8, rest, marker).? + marker.len ..];
    }
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, output, wheel_on));
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, output, wheel_off));
    try t.expectEqualStrings(history, try ctx.read(archive));
    const persisted = try ctx.parse(try ctx.read(profile));
    try t.expectEqual(@as(i64, 100), try Case.number(persisted, "fullscreenWheelScrollLines"));
    try t.expectEqualStrings("kept", try Case.text(persisted, "untouched"));
    try t.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn transcriptSearchEntry(ctx: *Case) !void {
    const archive = "active-search-hotkey.jsonl";
    const history =
        \\{"type":"header","id":"search-entry","cwd":".","tipId":"m3","next_seq":5}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"launch base"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"needle active receipt"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"user","content":"latest active user"}
        \\{"type":"message","id":"m4","parentId":"m1","role":"assistant","content":"needle excluded branch"}
        \\
    ;
    try ctx.write(archive, history);
    try ctx.write("active-search-keymap.json", "{\"tui.altScreen.search\":\"f2\",\"tui.altScreen.searchClose\":\"f3\"}");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--keybindings", "active-search-keymap.json" },
        .stages = &.{
            .{ .keys = "\x1b[12~" },
            .{ .wait_for = .{ .saw = "[1/3] Search:" }, .keys = "needle" },
            .{ .wait_for = .{ .saw = "[1/1] Search: needle" }, .keys = "\x1b[13~" },
            .{ .wait_for = .{ .saw = "[2/3] Filter:" }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "[m2] assistant excerpt:" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(output, "needle active receipt");
    try Case.absent(output, "needle excluded branch");
    try std.testing.expectEqualStrings(history, try ctx.read(archive));
}

fn transcriptPromptSearch(ctx: *Case) !void {
    const history =
        \\{"type":"header","id":"prompt-search","cwd":".","tipId":"m5","next_seq":6}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"first active pin"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"unmatched reply"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"user","content":"middle active pin"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"assistant","content":"quoted pin response"}
        \\{"type":"message","id":"m5","parentId":"m4","role":"user","content":"latest active"}
        \\
    ;
    const keys =
        \\{"tui.altScreen.previousPrompt":"f2","tui.altScreen.nextPrompt":"f3","tui.altScreen.searchNext":"f4","tui.altScreen.searchPrevious":"f5","tui.altScreen.searchClose":"f6"}
    ;
    const archive = "prompt-search.jsonl";
    try ctx.write(archive, history);
    try ctx.write("prompt-search-keys.json", keys);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const output = try checkTerm(try terminal.run(ctx, .{
        .session = archive,
        .flags = &.{ "--keybindings", "prompt-search-keys.json" },
        .stages = &.{
            .{ .keys = "/session browse\r" },
            .{ .wait_for = .{ .saw = "[1/5] Filter:" }, .keys = "\x1b[12~" },
            .{ .wait_for = .{ .saw = "[3/5] Filter:" }, .keys = "\x1b[13~" },
            .{ .wait_for = .{ .saw = "[1/5] Filter:" }, .keys = "pin" },
            .{ .wait_for = .{ .saw = "[1/3] Filter: pin" }, .keys = "\x1b[14~" },
            .{ .wait_for = .{ .saw = "[2/3] Filter: pin" }, .keys = "\x1b[15~" },
            .{ .wait_for = .{ .saw = "[1/3] Filter: pin" }, .keys = "\x1b[17~" },
            .{ .wait_for = .{ .saw = "[2/5] Filter:" }, .keys = "\r" },
            .{ .wait_for = .{ .saw = "[m4] assistant excerpt:" }, .keys = "/quit\r" },
        },
    }));
    try Case.contains(output, "quoted pin response");
    try Case.absent(output, "[m5] user excerpt:");
    try std.testing.expectEqualStrings(history, try ctx.read(archive));
}
