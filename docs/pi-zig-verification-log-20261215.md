# Pi-Zig: checks since the December 15 baseline

The [feature audit](pi-zig-feature-audit-20261215.md) and [checklist](pi-zig-feature-checklist-20261215.csv) stay pinned to a144c03dd against Pi v1.10.0. This is a separate record of narrower changes on the owner repository, not a regrading of all 771 leaves or a completion percentage. A related ID is not necessarily closed.

This snapshot covers 3 verified merges and 33 distinct related IDs. Each table links to the exact main tree and workflow runs, not a moving branch.

## What changed

| Change | Related baseline IDs | New evidence | What it does not cover | Tests |
| --- | --- | --- | --- | --- |
| [#35](https://github.com/adybag14-cyber/pi-rust/pull/35) | CFG-013, CFG-014, RPC-014, RPC-015 | Configure steering and follow-up batching independently in the global profile; exercise real RPC deliveries and legacy queueMode fallback. | No persisted live setters or project authority over batching. | [35.1](#check-35-1), [35.2](#check-35-2) |
| [#35](https://github.com/adybag14-cyber/pi-rust/pull/35) | ENV-001, ENV-002, ENV-023 | Set child-process identity in a copied environment and remove the terminal-resume token. | Synthetic environment only; no terminal reconnection or shell capability added. | [35.3](#check-35-3) |
| [#36](https://github.com/adybag14-cyber/pi-rust/pull/36) | AUT-003 | Check API-key readiness locally with fixed exits and labels. Verify isolation, literal prompts and non-disclosure. | No remote credential validation, OAuth, executable commands or printing secrets. | [36.1](#check-36-1), [36.2](#check-36-2), [36.3](#check-36-3) |
| [#37](https://github.com/adybag14-cyber/pi-rust/pull/37) | KEY-001 through KEY-024 | Add explicit bindings for 23 editor operations and literal newline; include Unicode and history fixtures. | Allowlisted gestures, not full key replacement. Submit and cancellation stay separate. | [37.1](#check-37-1), [37.2](#check-37-2), [37.3](#check-37-3), [37.5](#check-37-5) |
| [#37](https://github.com/adybag14-cyber/pi-rust/pull/37) | IO-002 | Route a terminal stdin with piped stdout into one-shot output without reading the keyboard. | Real terminal-to-pipe fixture is POSIX only. Windows has mode-selection logic coverage. | [37.4](#check-37-4), [37.6](#check-37-6) |

## Hosted verification

Each platform is **Zig passes+skips / CLI passes+skips**. There were no failures on the linked completed jobs. Required evidence includes checked-out SHA, exact source archive, Python sentinel, both standalone consumers and individually compared CLI case names and statuses. Native tests report aggregate counts; a skipped native case cannot be attributed to an individual test by this summary. The order is Windows, macOS, Ubuntu.

| PR | Main commit | CI | Windows | macOS | Ubuntu |
| --- | --- | --- | --- | --- | --- |
| [#35](https://github.com/adybag14-cyber/pi-rust/pull/35) | [d8bad5a9e](https://github.com/adybag14-cyber/pi-rust/commit/d8bad5a9ef70e5cbf960d44ccb5602bbab68b031) | [PR](https://github.com/adybag14-cyber/pi-rust/actions/runs/49538636588) · [main attempt 2](https://github.com/adybag14-cyber/pi-rust/actions/runs/49539486207) | 297+0 / 258+7 | 296+1 / 262+3 | 296+1 / 262+3 |
| [#36](https://github.com/adybag14-cyber/pi-rust/pull/36) | [d40884a2a](https://github.com/adybag14-cyber/pi-rust/commit/d40884a2a7e780d1b9d5f7a0fad6118cdba1fa6b) | [PR](https://github.com/adybag14-cyber/pi-rust/actions/runs/49547776759) · [main](https://github.com/adybag14-cyber/pi-rust/actions/runs/49550435944) | 298+0 / 260+7 | 297+1 / 264+3 | 297+1 / 264+3 |
| [#37](https://github.com/adybag14-cyber/pi-rust/pull/37) | [5e47d2e6a](https://github.com/adybag14-cyber/pi-rust/commit/5e47d2e6a5adf038e58a944d0cc9172102450c32) | [PR attempt 2](https://github.com/adybag14-cyber/pi-rust/actions/runs/49557449493) · [main](https://github.com/adybag14-cyber/pi-rust/actions/runs/49562538068) | 302+0 / 261+8 | 301+1 / 266+3 | 301+1 / 266+3 |

For #35, the main run required a targeted macOS retry after cancellation before the first step.
For #37, the PR run required a targeted macOS retry after cancellation before the first step.

## Test index

### Check 35-1

[RPC delivery modes are independent and migrate only the missing steering key](https://github.com/adybag14-cyber/pi-rust/blob/d8bad5a9ef70e5cbf960d44ccb5602bbab68b031/src/coding_agent/settings.zig#L688)
Zig unit test. See the platform totals above.

### Check 35-2

[test_rpc_startup_modes_control_real_batches_and_keep_project_and_live_overrides_scoped](https://github.com/adybag14-cyber/pi-rust/blob/d8bad5a9ef70e5cbf960d44ccb5602bbab68b031/tests/native/contract_cli_cases.zig#L10)
Named CLI case. Passed on Windows + macOS + Ubuntu.

### Check 35-3

[child process markers replace stale values without propagating the terminal resume token](https://github.com/adybag14-cyber/pi-rust/blob/d8bad5a9ef70e5cbf960d44ccb5602bbab68b031/src/agent/tools.zig#L506)
Zig unit test. See the platform totals above.

### Check 36-1

[test_auth_check_is_local_redacted_and_has_exact_status_codes](https://github.com/adybag14-cyber/pi-rust/blob/d40884a2a7e780d1b9d5f7a0fad6118cdba1fa6b/tests/native/profile_cases.zig#L20)
Named CLI case. Passed on Windows + macOS + Ubuntu.

### Check 36-2

[test_auth_commands_never_become_prompts_or_emit_secrets](https://github.com/adybag14-cyber/pi-rust/blob/d40884a2a7e780d1b9d5f7a0fad6118cdba1fa6b/tests/native/profile_cases.zig#L21)
Named CLI case. Passed on Windows + macOS + Ubuntu.

### Check 36-3

[local auth argument grammar denies secret output and incidental prompt text](https://github.com/adybag14-cyber/pi-rust/blob/d40884a2a7e780d1b9d5f7a0fad6118cdba1fa6b/src/coding_agent/auth_check.zig#L149)
Zig unit test. See the platform totals above.

### Check 37-1

[editor keys are unambiguous and do not inherit empty-input commands](https://github.com/adybag14-cyber/pi-rust/blob/5e47d2e6a5adf038e58a944d0cc9172102450c32/src/tui/keys.zig#L247)
Zig unit test. See the platform totals above.

### Check 37-2

[mapped editing gestures match native draft, history and literal operations](https://github.com/adybag14-cyber/pi-rust/blob/5e47d2e6a5adf038e58a944d0cc9172102450c32/src/tui/editor.zig#L994)
Zig unit test. See the platform totals above.

### Check 37-3

[editor bindings cannot submit, edit masked input or reinterpret pasted text](https://github.com/adybag14-cyber/pi-rust/blob/5e47d2e6a5adf038e58a944d0cc9172102450c32/src/tui/editor.zig#L1056)
Zig unit test. See the platform totals above.

### Check 37-4

[test_redirected_stdout_with_terminal_stdin_is_one_shot_without_consuming_input](https://github.com/adybag14-cyber/pi-rust/blob/5e47d2e6a5adf038e58a944d0cc9172102450c32/tests/native/terminal_cases.zig#L20)
Named CLI case. Passed on macOS + Ubuntu.

### Check 37-5

[test_fullscreen_keymap_edits_unicode_drafts_history_and_literal_input](https://github.com/adybag14-cyber/pi-rust/blob/5e47d2e6a5adf038e58a944d0cc9172102450c32/tests/native/terminal_cases.zig#L36)
Named CLI case. Passed on Windows + macOS + Ubuntu.

### Check 37-6

[print mode respects either redirected stream without reading a terminal](https://github.com/adybag14-cyber/pi-rust/blob/5e47d2e6a5adf038e58a944d0cc9172102450c32/src/main.zig#L1001)
Zig unit test. See the platform totals above.
