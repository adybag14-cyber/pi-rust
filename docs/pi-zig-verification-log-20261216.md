# Native Pi-Zig verification follow-up

The [771-row starting audit](pi-zig-feature-checklist-20261215.csv) remains frozen at native `a144c03d` against [Pi v1.10.0](https://github.com/earendil-works/pi/tree/23b38e60d3506a7fefc2b31db65e680f4d7a8350). This follow-up distinguishes exact tested source from direct-main execution and reports missing evidence explicitly. Related checklist IDs are not a claim that an entire family is closed, and the count is not a completion percentage. For the preceding three changes, see [the first verification ledger](pi-zig-verification-log-20261215.md).

## What newly qualified

| Change | Related baseline rows | Proof boundary | Still outside that proof |
| --- | --- | --- | --- |
| [#39](https://github.com/adybag14-cyber/pi-rust/pull/39) | SES-007, SDK-018, SDK-023 | Native SDK v1/v2 through v3 archive schema migration; preserves unknown fields and validated branches, copies an already-v3 stream exactly. | No in-place rewrite, live provider, redaction or drop-in TypeScript. |
| [#40](https://github.com/adybag14-cyber/pi-rust/pull/40) | SES-007 (related, not in-place) | Standalone `--migrate-session` validation, optional no-replace output; original remains byte-for-byte even after a refusal. | No session/profile activation, paths, transcript output or provider requests. |
| [#41](https://github.com/adybag14-cyber/pi-rust/pull/41) | CFG-047, TUI-029 | Explicit theme color depth and environment fallback, with operator/profile precedence and no terminal probes. | Windows validates redirection and disabled themes; exact in-PTY ANSI/reload is Linux and macOS. |

## Direct-main native runs

Each platform cell is **Zig passes + expected skips / named CLI passes + expected skips**. All linked direct-main runner steps passed. Each runner verified fresh unpacked source and both external SDK consumers with Zig 0.16.0, tested with the Python aliases blocked, and retained only the expected platform-specific skips. This does not establish TypeScript SDK compatibility, a live account, or that the hosted CI runner itself has no Node installation.

| Change | Verified on main | Pull request CI | Direct-main CI | Windows | macOS | Ubuntu |
| --- | --- | --- | --- | --- | --- | --- |
| [#39](https://github.com/adybag14-cyber/pi-rust/pull/39) | [5db43ddc](https://github.com/adybag14-cyber/pi-rust/commit/5db43ddc16a028b66525d5722a62115a42510438) | [49801701904](https://github.com/adybag14-cyber/pi-rust/actions/runs/49801701904) | [49802695094](https://github.com/adybag14-cyber/pi-rust/actions/runs/49802695094) | 305+0 / 261+8 | 304+1 / 266+3 | 304+1 / 266+3 |
| [#40](https://github.com/adybag14-cyber/pi-rust/pull/40) | [8d887572](https://github.com/adybag14-cyber/pi-rust/commit/8d887572b656afc23efe62f95987cc4f4acdc2d8) | [49846809670](https://github.com/adybag14-cyber/pi-rust/actions/runs/49846809670) | [49852570202](https://github.com/adybag14-cyber/pi-rust/actions/runs/49852570202) | 305+0 / 263+8 | 304+1 / 268+3 | 304+1 / 268+3 |
| [#41](https://github.com/adybag14-cyber/pi-rust/pull/41) | [db4c53ff](https://github.com/adybag14-cyber/pi-rust/commit/db4c53ffa1ed339a0229e1e59383a329e8dd2032) | [49853966193](https://github.com/adybag14-cyber/pi-rust/actions/runs/49853966193) | [49860827225](https://github.com/adybag14-cyber/pi-rust/actions/runs/49860827225) | 309+0 / 264+8 | 308+1 / 269+3 | 308+1 / 269+3 |

The normal macOS run was retried once on #40 and #41 pull requests after a cancelled zero-step attempt. The accepted attempts ran their actual checks. A cancelled run is not treated as a passing test.

### #39 references

- [schema upgrade retains opaque fields and compaction indices without editing source](https://github.com/adybag14-cyber/pi-rust/blob/5db43ddc16a028b66525d5722a62115a42510438/src/agent/session_migration.zig#L180)
- [v2 migration keeps sibling branches and v3 framing is idempotent](https://github.com/adybag14-cyber/pi-rust/blob/5db43ddc16a028b66525d5722a62115a42510438/src/agent/session_migration.zig#L219)
- [migration refuses ambiguous trees, future schema and unrelated compaction targets](https://github.com/adybag14-cyber/pi-rust/blob/5db43ddc16a028b66525d5722a62115a42510438/src/agent/session_migration.zig#L244)
- [main.zig independent consumer round trip](https://github.com/adybag14-cyber/pi-rust/blob/5db43ddc16a028b66525d5722a62115a42510438/examples/consumer/main.zig#L78)

### #40 references

- [test_migrate_session_private_validation_and_copy_preserve_source_and_v3](https://github.com/adybag14-cyber/pi-rust/blob/8d887572b656afc23efe62f95987cc4f4acdc2d8/tests/native/tree_cases.zig#L13)
- [test_migrate_session_declines_invalid_existing_and_mixed_requests](https://github.com/adybag14-cyber/pi-rust/blob/8d887572b656afc23efe62f95987cc4f4acdc2d8/tests/native/tree_cases.zig#L14)

### #41 references

- [test_theme_depth_settings_environment_reload_and_redirected_output](https://github.com/adybag14-cyber/pi-rust/blob/db4c53ffa1ed339a0229e1e59383a329e8dd2032/tests/native/terminal_cases.zig#L11)
- [terminal settings and explicit hints override conservative automatic capability](https://github.com/adybag14-cyber/pi-rust/blob/db4c53ffa1ed339a0229e1e59383a329e8dd2032/src/tui/color_depth.zig#L73)
- [Pi indexed color fallback matches channel boundaries and the entire gray neighborhood](https://github.com/adybag14-cyber/pi-rust/blob/db4c53ffa1ed339a0229e1e59383a329e8dd2032/src/tui/color_depth.zig#L106)

### #42: distinguish identical source proof from a direct-main execution

[#42](https://github.com/adybag14-cyber/pi-rust/pull/42) merged into [838c1ad5](https://github.com/adybag14-cyber/pi-rust/commit/838c1ad5e121670fd707ac8bef62832f7b8fa9f5) after all 27 steps in [PR run 49862572058](https://github.com/adybag14-cyber/pi-rust/actions/runs/49862572058). The pull-request macOS job [153651054407](https://github.com/adybag14-cyber/pi-rust/actions/runs/49862572058/job/153651054407) ran Zig and both archived consumers on synthetic merge `8de482acaafbae1df00d68bca61391bfe387890c`. Its source tree `d051a027e0e06d0b8d4d7e36779368c17851f678` and the same two ordered parents match the actual owner main merge. It verifies the same files, not a direct-main runner execution.

[Direct-main run 49863481155](https://github.com/adybag14-cyber/pi-rust/actions/runs/49863481155) passed Windows and Ubuntu (nine steps each). Both macOS attempts had zero steps, no assigned runner, and ended cancelled 15 minutes and one second after creation. Neither is a macOS test failure or evidence of a passed direct-main check. No further attempt was made.

Related baseline rows: SES-033 and SES-035. Hidden custom messages can no longer change visible local compaction excerpts, omission counts or the older text that fits. This does not claim provider-side compaction or TypeScript extension parity.

### #43: compact old visible context between tool turns

[#43](https://github.com/adybag14-cyber/pi-rust/pull/43) merged into [6bed2530](https://github.com/adybag14-cyber/pi-rust/commit/6bed25309f2b6aaed27d540c8e29ebcda176a85a). Both [the exact pull-request run 49871019090](https://github.com/adybag14-cyber/pi-rust/actions/runs/49871019090) and [the exact direct-main run 49872037617](https://github.com/adybag14-cyber/pi-rust/actions/runs/49872037617) passed all 27 steps across Windows, macOS and Ubuntu. Windows: 313 Zig tests and 265 named CLI passes plus eight expected skips. macOS and Ubuntu: 312 Zig passes plus one expected skip, and 270 named CLI passes plus three expected skips each. Both independent archive SDK consumers passed on each platform.

Related baseline rows: SES-034, RUN-020 and SDK-019. The local planner keeps complete in-flight tool exchanges and the current input, projects only before a later request, and limits itself to one in-turn compaction attempt with a known threshold. The native RPC and SDK fixtures prove offline event order, no extra request or tool replay, and cooperative cancellation; this is not provider-generated summary parity.

The upstream latest stable tag was still [Pi v1.10.0](https://github.com/earendil-works/pi/releases/tag/v1.10.0) when rechecked on December 16. The checklist denominator is unchanged and makes no claim about current upstream HEAD.

## Subsequent evidence and remaining boundaries

The table below is an overlay on the frozen 771-row audit, not a new denominator or an overall completion percentage. Only affected leaves move, and `Partial` deliberately preserves the limits in the right column.

| Change | Affected rows | Evidence status | Native behavior and limit |
| --- | --- | --- | --- |
| [#44](https://github.com/adybag14-cyber/pi-rust/pull/44) | PKG-016 | Missing → Partial | Native install/list/remove/uninstall/update help runs before opening even deliberately invalid registries. No download, package scripts, self-updater or extension runtime. |
| [#45](https://github.com/adybag14-cyber/pi-rust/pull/45) | SES-007 | Partial, further exercised | Recognizes documented retain-none self/index and rejects unknown, future and unrelated references. Independent v3 and no-replace copies preserve source. In-place migration unavailable. |
| [#46](https://github.com/adybag14-cyber/pi-rust/pull/46) | KEY-058–060 and KEY-079–085 | 10 Missing → Partial | Local saved-session and tree filters use specific bounded key names in real menus; default/old press behavior and cancel/query are protected. Not the full upstream modifier/picker ecosystem. |
| [#47](https://github.com/adybag14-cyber/pi-rust/pull/47) | SES-004, SES-021, SES-023 | Verified boundaries strengthened | Early blank lines accepted only within the unchanged 64 KiB raw header read, first invalid distinct row and wrong directories excluded. Listing/preview don't write; explicit external resume keeps original and creates one native copy. |

### Exact CI source versus direct-main execution

A pre-merge job tested the exact respective merge source and both ordered parents. A separate direct-main runner is recorded separately. No cancelled or missing execution is counted as a pass.

| Change | Owner merge | Exact PR CI | Direct-main CI | Direct results |
| --- | --- | --- | --- | --- |
| #44 | [5b6ca7aa](https://github.com/adybag14-cyber/pi-rust/commit/5b6ca7aa3bce8281f4ab4ae6eec3ac8a39a8d983) | [49872730245](https://github.com/adybag14-cyber/pi-rust/actions/runs/49872730245): 27/27 | [49873702530](https://github.com/adybag14-cyber/pi-rust/actions/runs/49873702530) | Windows and Ubuntu: 18/18; macOS job `153690451866` cancelled without assignment or test steps |
| #45 | [af4a0de1](https://github.com/adybag14-cyber/pi-rust/commit/af4a0de18ae2ba9b565a6d4d46f14e08efb6b6c3) | [49873849833](https://github.com/adybag14-cyber/pi-rust/actions/runs/49873849833): 27/27 | [49874788866](https://github.com/adybag14-cyber/pi-rust/actions/runs/49874788866) | Windows, macOS, Ubuntu: 27/27 |
| #46 | [19d92e62](https://github.com/adybag14-cyber/pi-rust/commit/19d92e62c3132303c01876f958428f8c5751d773) | [49876760173](https://github.com/adybag14-cyber/pi-rust/actions/runs/49876760173): 27/27 | [49878464589](https://github.com/adybag14-cyber/pi-rust/actions/runs/49878464589) | Windows and Ubuntu: 18/18; macOS job `153707324784` cancelled without assignment or test steps |
| #47 | [5fee2101](https://github.com/adybag14-cyber/pi-rust/commit/5fee210197d4658c2442a9f1841e00fe03165b3e) | [49880704814](https://github.com/adybag14-cyber/pi-rust/actions/runs/49880704814): 27/27 | [49881801978](https://github.com/adybag14-cyber/pi-rust/actions/runs/49881801978) | Windows, macOS, Ubuntu: 27/27 |

#44's zero-step Mac cancellation coincided with the next direct-main run in the workflow's existing cancel-in-progress group. #46's Mac job was cancelled before the next merge; the job produced no runner setup or test result, so no code fault is inferred. Both corresponding exact PR Mac executors ran and passed. No workflow setting, retry behavior, branch protection, or held PR #38 was changed to obtain this record.

## Additional confirmed parity after #47

This overlay changes 17 previously Missing stable leaves to bounded Partial and strengthens TUI-030 and SES-026 without changing their prior classifications. It does not change the baseline CSV, release pin, 771-row denominator, or unsupported boundaries.

| Change | Baseline rows | Evidence status | Native proof and limits |
| --- | --- | --- | --- |
| [#48](https://github.com/adybag14-cyber/pi-rust/pull/48) | KEY-078 | Missing → Partial | Optional UTC label timestamps in the real tree; exact configured action and encoded Shift+T. No local-time or relative-year rendering, timestamp search, or archive writes. |
| [#49](https://github.com/adybag14-cyber/pi-rust/pull/49) | KEY-075–076 | 2 Missing → Partial | Configured up/down segment navigation on visible branches; no branch switch on folding/movement. No full modifier or mouse equivalence. |
| [#50](https://github.com/adybag14-cyber/pi-rust/pull/50) | KEY-086–090 | 5 Missing → Partial | Fixed native scoped-model scratch controls preserve apply/cancel and work only on the matched rows or active provider. No all-provider changes or settings writes. |
| [#51](https://github.com/adybag14-cyber/pi-rust/pull/51) | KEY-028–031 | 4 Missing → Partial | Fixed real-picker motion/page alternatives. No prompt action, branch write, or unrestricted rebinding. |
| [#52](https://github.com/adybag14-cyber/pi-rust/pull/52) | KEY-077; SES-026 reinforced | 1 Missing → Partial | Tree-only bounded label editing, clear/cancel, atomic single-row write, unchanged branch ancestry. Does not establish an extension API or every terminal chord. |
| [#53](https://github.com/adybag14-cyber/pi-rust/pull/53) | KEY-032–033 | 2 Missing → Partial | Explicit function-key confirmation/cancellation cannot steal Enter/Ctrl+C/EOF or choose a hidden match. No bare Escape integration. |
| [#54](https://github.com/adybag14-cyber/pi-rust/pull/54) | CFG-044 | Missing → Partial | Explicit optional fixed OSC 9;4 active/clear in fullscreen; no timers, detection, plain modes, or canonical raw output on ConPTY (POSIX raw proof). |
| [#55](https://github.com/adybag14-cyber/pi-rust/pull/55) | TUI-030 | Partial, stronger evidence | Next-input native picker viewport resampling with query/selection intact, not asynchronous terminal-wide resize. Windows unit execution order changes only in the aggregate `check`; definitions, timeouts and compiler parallelism unchanged. |
| [#56](https://github.com/adybag14-cyber/pi-rust/pull/56) | PKG-007 | Missing → Partial | Local `pi config` lists and toggles registered Markdown prompt/skill categories, rejects invalid re-enable before mutation. Not the upstream interactive resource chooser, scripts, remote packages, or an extension runtime. |

Each linked pre-merge run completed all 27 real runner steps, including both independent Zig consumers. Each accepted pre-merge archive's native tree and ordered parents match its owner's main merge. Direct-main execution is recorded independently below; an unassigned macOS job never counts as a pass or a test failure.

| Change | Owner merge | Exact PR CI | Direct-main CI | Direct results |
| --- | --- | --- | --- | --- |
| #48 | [6bd00327](https://github.com/adybag14-cyber/pi-rust/commit/6bd00327b534a1e2bddfd5e74585c22e10b3e3e1) | [49885475450: 27/27](https://github.com/adybag14-cyber/pi-rust/actions/runs/49885475450) | [49890005886](https://github.com/adybag14-cyber/pi-rust/actions/runs/49890005886) | 18/18 Windows + Ubuntu; [macOS 153748142847](https://github.com/adybag14-cyber/pi-rust/actions/runs/49890005886/job/153748142847) cancelled unassigned with zero steps |
| #49 | [95c18d05](https://github.com/adybag14-cyber/pi-rust/commit/95c18d05d2a79683752d837ebfb4d60b5bf01b63) | [49890168468: 27/27](https://github.com/adybag14-cyber/pi-rust/actions/runs/49890168468) | [49892020954](https://github.com/adybag14-cyber/pi-rust/actions/runs/49892020954) | 27/27 actual |
| #50 | [d8131e18](https://github.com/adybag14-cyber/pi-rust/commit/d8131e188dd84f028d275b303e854db7f057fc0b) | [49892745639: 27/27](https://github.com/adybag14-cyber/pi-rust/actions/runs/49892745639) | [49897102253](https://github.com/adybag14-cyber/pi-rust/actions/runs/49897102253) | 27/27 actual |
| #51 | [5856d09b](https://github.com/adybag14-cyber/pi-rust/commit/5856d09bff75ee7e837d1743a5a0d38c3cb0df75) | [49897476035: 27/27](https://github.com/adybag14-cyber/pi-rust/actions/runs/49897476035) | [49898518712](https://github.com/adybag14-cyber/pi-rust/actions/runs/49898518712) | 18/18 Windows + Ubuntu; [macOS 153778570673](https://github.com/adybag14-cyber/pi-rust/actions/runs/49898518712/job/153778570673) cancelled unassigned with zero steps (workflow summary: failure) |
| #52 | [140315ef](https://github.com/adybag14-cyber/pi-rust/commit/140315ef8ba93dd6f4bb3849b40747f901c73091) | [49899192449: 27/27](https://github.com/adybag14-cyber/pi-rust/actions/runs/49899192449) | [49901920909](https://github.com/adybag14-cyber/pi-rust/actions/runs/49901920909) | 27/27 actual |
| #53 | [dfa4a513](https://github.com/adybag14-cyber/pi-rust/commit/dfa4a513fe208e24fd0d4b52fa81748d559a31ef) | [49902775291: 27/27](https://github.com/adybag14-cyber/pi-rust/actions/runs/49902775291) | [49907811164](https://github.com/adybag14-cyber/pi-rust/actions/runs/49907811164) | 18/18 Windows + Ubuntu; [macOS 153812364119](https://github.com/adybag14-cyber/pi-rust/actions/runs/49907811164/job/153812364119) cancelled unassigned with zero steps |
| #54 | [7a1f1cb6](https://github.com/adybag14-cyber/pi-rust/commit/7a1f1cb6be11688d8df72e7336560eeeec5179b4) | [49908465958: 27/27](https://github.com/adybag14-cyber/pi-rust/actions/runs/49908465958) | [49909442931](https://github.com/adybag14-cyber/pi-rust/actions/runs/49909442931) | 27/27 actual |
| #55 | [06eb206e](https://github.com/adybag14-cyber/pi-rust/commit/06eb206e15be3016a65e3598954147250a7e4dad) | [49919483927: 27/27](https://github.com/adybag14-cyber/pi-rust/actions/runs/49919483927) | [49923606115](https://github.com/adybag14-cyber/pi-rust/actions/runs/49923606115) | 27/27 actual |
| #56 | [f232e80f](https://github.com/adybag14-cyber/pi-rust/commit/f232e80fab04881ac377ca73f81d8d84eb49481f) | [49923796391: 27/27](https://github.com/adybag14-cyber/pi-rust/actions/runs/49923796391) | [49925350769](https://github.com/adybag14-cyber/pi-rust/actions/runs/49925350769) | 27/27 actual |

#55's original [Windows workflow attempt](https://github.com/adybag14-cyber/pi-rust/actions/runs/49909911933) reached the build and timed out before its six maintainer tests replied. This is a genuine runner/test-execution failure, unlike the zero-step macOS cancellations. Exact cold Windows controls reproduced the concurrent timeout, then a Windows-only full-check dependency order ran the same three groups sequentially after CLI/SDK while retaining normal parallel compilation. Two fresh corrected parallel checks and the isolated archive qualified the accepted source; the ordinary CI then executed it across all three platforms. No timeout changed and the failed run remains in the record.

On #48, #50, #53 and corrected #55, accepted exact pre-merge macOS evidence came from one normal targeted retry after a pre-assignment cancellation. The earlier attempts remain explicitly unverified. No change was made to held #38.

## Updated view of the frozen feature checklist

The [frozen checklist](pi-zig-feature-checklist-20261215.csv) still describes native `a144c03d` against [Pi v1.10.0](https://github.com/earendil-works/pi/tree/23b38e60d3506a7fefc2b31db65e680f4d7a8350). The [machine-readable overlay](pi-zig-feature-overlay-20261216.csv) marks 60 of its formerly Missing leaves as Partial through the normally merged `f232e80f`. Apply only those 60 rows to the original 771 IDs. Do not treat 267 Partial leaves as working in every configuration, or this count as a percentage of implementation work. The other leaves were not regraded.

| Snapshot | Verified | Partial | Missing | Not applicable |
| --- | ---: | ---: | ---: | ---: |
| Frozen native baseline | 155 | 207 | 395 | 14 |
| Overlay through #56 | 155 | 267 | 335 | 14 |

`W`, `M`, and `L` mean the Windows, macOS, and Ubuntu hosted jobs, not every host system. Each linked exact PR job executed the ordinary native check and both independent archived Zig consumers. Raw named outcomes in the CSV name only actually reported passes; the #35 shell-marker case is a unit-source reference plus the aggregate runner gate, not an individually printed named CLI result. The original POSIX terminal-input/piped-output witness did not execute on Windows at this point. The protective removal of a terminal-resume token is not terminal-resume protocol parity. No held or local-only feature is included.

The separate [early verification log](pi-zig-verification-log-20261215.md) and preceding sections preserve narrower regression proofs that do not move a row.


## Verified follow-ups through Pi-Zig PR #62

The CSV overlay retains its original 60 audited updates through PR #56; the 771 fixed v1.10.0 leaves are still the denominator. The later receipts below are separate conservative assessments, not extra checklist leaves or an overall parity score.

| Frozen ID | Assessment and limit | Exact native verification |
|---|---|---|
| TUI-030 | Partial. A multiline literal fullscreen draft reflows after the next physical key; shrink and grow preserved its intended cursor offsets and submitted bytes. Not an assertion of asynchronous redraw or all terminal modes. | [PR #57](https://github.com/adybag14-cyber/pi-rust/pull/57); `test_fullscreen_literal_draft_reflows_at_real_viewport_changes`. |
| MCP-004 / MCP-007 | Redacted inventory remains Partial; its narrow non-execution guarantee remains Verified. Explicit project declarations have local provenance and enablement filtering; no implicit discovery, contact, tool execution or credential output. | [PR #58](https://github.com/adybag14-cyber/pi-rust/pull/58); `test_mcp_project_preview_is_redacted_explicit_and_never_probes`. |
| CFG-050 | Partial. Printable ASCII Markdown code-body indentation is applied only to collected terminal output. It does not rewrite streamed text, language fences, redirected data or provider messages. | [PR #59](https://github.com/adybag14-cyber/pi-rust/pull/59); `test_terminal_markdown_indent_is_limited_to_fenced_bodies`. |
| CFG-031 | Partial. Settings can suppress the existing interactive line-mode startup header and hint without hiding replies; the explicit verbose flag restores normal startup output. This does not qualify every upstream startup announcement or interactive mode. | [PR #61](https://github.com/adybag14-cyber/pi-rust/pull/61); `test_repl_quiet_startup_keeps_replies_and_honours_verbose_override`. |
| CFG-033 | Partial. A bounded active-branch recap or a real saved-session ID can be printed after fullscreen exits. Default `unchanged` and redirected output do not gain an exit message; a volatile session cannot print a saved-session hint. | [PR #62](https://github.com/adybag14-cyber/pi-rust/pull/62); `test_fullscreen_exit_output_is_explicit_bounded_and_active_only`. |
| IO-002 | No new Windows evidence on main. The mixed console/pipe test stays isolated in the unmerged PR: macOS cancelled twice before any steps ran. Existing POSIX proof is unchanged. | [PR #60](https://github.com/adybag14-cyber/pi-rust/pull/60); [original exact run](https://github.com/adybag14-cyber/pi-rust/actions/runs/49935331887). |

The exact [PR #62 merge-tree run](https://github.com/adybag14-cyber/pi-rust/actions/runs/49945340339) genuinely executed the named cases and both freshly archived Zig consumers on Windows, Ubuntu and macOS. Prior historical verification run records are retained, including cancellations; a cancellation is not a passing test.
