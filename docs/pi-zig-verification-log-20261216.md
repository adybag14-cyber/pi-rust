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
