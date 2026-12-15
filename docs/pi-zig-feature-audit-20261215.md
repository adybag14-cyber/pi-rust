# Pi-Zig compatibility: what works and what still needs testing

**Frozen baseline · 15 December 2026.** [Open the 771-row checklist](pi-zig-feature-checklist-20261215.csv). This is an audit of [the native Zig tree at a144c03d](https://github.com/adybag14-cyber/pi-rust/tree/a144c03ddc8de948e5d82f7096b039cdc2b0645d) against [Pi v1.10.0 at 23b38e60](https://github.com/earendil-works/pi/tree/23b38e60d3506a7fefc2b31db65e680f4d7a8350). A later change does not rewrite the starting score. Look at subsequent PRs and their test runs for improvements since this snapshot.

The executable, SDK and standard tests are native Zig. The strongest evidence covers offline prompts, bounded file operations, branch-aware history, terminal editing and fault handling in four simulated model protocols. **This does not make the port a replacement for the TypeScript SDK or its extension runtime.** Projects depending on executable extensions, provider sign-in, MCP tool execution or identical streamed events should not assume compatibility.

## How to read the checklist

The sheet has **155 Verified, 207 Partial, 395 Missing and 14 Not applicable** rows. It measures distinct acceptance questions, not engineering hours or a percentage complete. A single missing extension host blocks many callbacks. A working tool can have several independent data-safety tests. Commands, settings, default gestures and rebinding are intentionally separate. Do not weight these equally or add the number of passing tests to this denominator.

- **Verified**: only the named behavior under the listed fixtures and platforms. It does not certify every variant of the containing feature.
- **Partial**: a related implementation or positive example exists; defaults, data, integration, negative cases or proof remain incomplete. It can also flag code whose behavior depends on an untested platform.
- **Missing**: no corresponding behavior at the named native entry point, or it explicitly declines the operation. A passing rejection test is not a passing feature. Intentional non-execution is not a recommendation to enable untrusted code.
- **Not applicable**: outside this independent CLI/SDK contract, a separate product or an inapplicable vendor-specific mechanism. The last column explains the boundary.
- **P0–P3**: resolve before relying on that path (P0), core interoperability work (P1), broader product support or dependency work (P2), and preserve or explicitly exclude (P3). Priority is local judgment, not a security ranking.

Columns F and G use immutable starting revisions. Append the upstream path to [the upstream tree](https://github.com/earendil-works/pi/tree/23b38e60d3506a7fefc2b31db65e680f4d7a8350) and the native path to [the owner tree](https://github.com/adybag14-cyber/pi-rust/tree/a144c03ddc8de948e5d82f7096b039cdc2b0645d); for a direct line link use `blob/<commit>/<path>#L<n>`. The portion after `::` is the case ID, code symbol or CI step. A named test may be a deliberately narrower positive or negative example: read the limit column before citing it. **W**, **M**, **L** mean Windows, macOS and Ubuntu with an actual pass for that named CLI case or CI step; omitted OSes did not qualify. **source only** means an inspection point, not an individual pass claim. This includes SDK unit cases where CI reports totals but not a named receipt. No live account, provider or subscription is certified.

| Area | Verified | Partial | Missing | N/A | Rows |
| --- | ---: | ---: | ---: | ---: | ---: |
| CLI Options and short aliases | 7 | 34 | 1 | 0 | 42 |
| RPC Typed commands | 0 | 33 | 0 | 0 | 33 |
| CMD Interactive slash commands | 1 | 21 | 2 | 0 | 24 |
| CFG Documented settings keys | 5 | 17 | 53 | 0 | 75 |
| KEY Rebindable action identifiers | 0 | 9 | 81 | 0 | 90 |
| PRV First-class provider and credential adapters | 0 | 3 | 37 | 0 | 40 |
| SUB Plan-specific subscription sign-in or key | 0 | 0 | 10 | 0 | 10 |
| EXT Extension runtime events and API | 0 | 0 | 120 | 0 | 120 |
| PKG Package and update subcommands | 1 | 6 | 9 | 0 | 16 |
| AUT Authentication commands and storage | 1 | 1 | 8 | 0 | 10 |
| MCP Model Context Protocol | 2 | 2 | 13 | 0 | 17 |
| ENV Environment and process boundaries | 0 | 5 | 24 | 1 | 30 |
| BLD Build, distribution and consumer contracts | 3 | 7 | 3 | 2 | 15 |
| IO Invocation, framing and process outcomes | 8 | 5 | 2 | 2 | 17 |
| MOD Profile, models and routing | 8 | 6 | 3 | 2 | 19 |
| RUN Provider streams, agent loop and recovery | 30 | 2 | 1 | 0 | 33 |
| TLS Built-in tools, exactness and permissions | 22 | 4 | 3 | 0 | 29 |
| SES Sessions, migrations, privacy and context | 30 | 5 | 2 | 0 | 37 |
| TUI Terminal editing, rendering and accessibility | 27 | 4 | 4 | 1 | 36 |
| RES Context, templates, skills and resource packages | 9 | 3 | 4 | 0 | 16 |
| SDK Embeddable session facade | 1 | 20 | 2 | 0 | 23 |
| APP Sibling front ends and product boundaries | 0 | 0 | 0 | 6 | 6 |
| DSH Additional documented slash commands | 0 | 1 | 1 | 0 | 2 |
| EVT Documented JSON and RPC stream events | 0 | 19 | 12 | 0 | 31 |
| **Total** | 155 | 207 | 395 | 14 | 771 |

## Evidence and scope

1. Compared the [CLI parser](https://github.com/earendil-works/pi/blob/23b38e60d3506a7fefc2b31db65e680f4d7a8350/packages/coding-agent/src/cli/args.ts), [RPC declarations](https://github.com/earendil-works/pi/blob/23b38e60d3506a7fefc2b31db65e680f4d7a8350/packages/coding-agent/src/modes/rpc/rpc-types.ts), slash registry and [public reference](https://github.com/earendil-works/pi/blob/23b38e60d3506a7fefc2b31db65e680f4d7a8350/packages/coding-agent/docs/index.md). The 42 CLI rows group short aliases and include the `--` separator. [The native fixture](../tests/cli-options.json) has 56 accepted spellings and explicitly rejects 2 extension spellings. Help/parser coverage is not feature parity. Checked the fixture's [older CLI source](https://github.com/earendil-works/pi/blob/d28b92a1e4c10afceee2287f541bcd2ff0be1e45/packages/coding-agent/src/cli/args.ts) against the stable file: identical text.
2. All 33 [documented RPC commands](https://github.com/earendil-works/pi/blob/23b38e60d3506a7fefc2b31db65e680f4d7a8350/packages/coding-agent/docs/rpc-commands.md) have a [native wire fixture](../tests/native/wire_cases.zig) and [recorded shapes](../tests/rpc-commands.json). The fixture's [older RPC types](https://github.com/earendil-works/pi/blob/e89292e28adaaff5d033bd1e0bbc4d258d65dcc9/packages/coding-agent/src/modes/rpc/rpc-types.ts) match the text of the stable file. The evidence proves selected responses, not every interleaving, negative response or event. The 24 built-in slash registry names are supplemented by [two additional documented commands](https://github.com/earendil-works/pi/blob/23b38e60d3506a7fefc2b31db65e680f4d7a8350/packages/coding-agent/docs/slash-commands.md): `/llama` and `/mcp`.
3. Enumerated all 75 settings-table keys, all 90 documented action IDs and 35 provider environment rows plus five cloud configuration paths. A fixed keystroke is not a rebindable action. An entry in a static model catalogue is not a transport, login flow or proof of entitlement. Grouped extension events and API names were split into distinct items where listed together; examples and every object field are not separate features. The SDK rows ask about the corresponding behavior in Zig, not JavaScript syntax.
4. Added user-flow checks for install, streaming, error paths, package scope, session import, branch safety, context management, SDK ownership, terminal state and platform-specific limitations. This is a bounded feature inventory, **not** a formal proof against every possible input or a claim to have ported every upstream test.

### Native baseline CI

[Run 49507735013](https://github.com/adybag14-cyber/pi-rust/actions/runs/49507735013) qualified the exact owner commit above. Each runner checked Python aliases with a positive control, built with Zig 0.16.0, installed a single executable and ran both standalone consumers from a fresh source archive. The standard graph requires neither Python nor Node. Python was actively blocked; Node independence here is based on the build graph, not a separate sentinel. Five optional `.mjs` comparison tools are still present.

| Runner | Zig tests passed / skipped | Named CLI cases passed / skipped | Archive |
| --- | ---: | ---: | --- |
| [Windows](https://github.com/adybag14-cyber/pi-rust/actions/runs/49507735013/job/152414160736) | 295 / 0 | 257 / 7 | 5/5 steps |
| [macOS](https://github.com/adybag14-cyber/pi-rust/actions/runs/49507735013/job/152414161125) | 294 / 1 | 261 / 3 | 5/5 steps |
| [Ubuntu](https://github.com/adybag14-cyber/pi-rust/actions/runs/49507735013/job/152414161561) | 294 / 1 | 261 / 3 | 5/5 steps |

The CLI count includes seven harness/smoke cases and 257 named behavior cases. Windows skipped three POSIX PTY cases, two POSIX process/timeout cases and two unprivileged symlink fixtures; Linux and macOS skipped Windows-specific ConPTY, telemetry and drive-alias checks. The one non-Windows unit skip is not counted as passing. CLI mocks and local loopback fixtures do not establish network availability, provider billing, model quality or cloud authentication.

### Tree inventory, not feature counts

Counts are Git blobs in the recursive tree at each pin. `src/`, `test/` or `tests/`, and Markdown under `docs/` are path filters, not counts of functions or executable tests. The upstream repository has 7,619 blobs in total, including applications and infrastructure. The native tree has 148 Zig files, no Python source, and a different layout.

| Component | All blobs | Source paths | Test paths | Docs .md |
| --- | ---: | ---: | ---: | ---: |
| `packages/agent` | 21 | 6 | 8 | 0 |
| `packages/ai` | 513 | 228 | 217 | 0 |
| `packages/chord` | 1244 | 391 | 777 | 49 |
| `packages/codemode` | 39 | 19 | 10 | 0 |
| `packages/coding-agent` | 903 | 279 | 425 | 43 |
| `packages/durable` | 318 | 113 | 186 | 4 |
| `packages/env` | 84 | 11 | 21 | 4 |
| `packages/evals` | 86 | 5 | 6 | 0 |
| `packages/mcp` | 66 | 33 | 27 | 0 |
| `packages/schema` | 260 | 43 | 211 | 0 |
| `packages/telemetry` | 20 | 8 | 8 | 0 |
| `packages/tui` | 133 | 47 | 64 | 0 |
| `pi-rust` | 178 | 99 | 52 | 4 |

The upstream [p2](https://github.com/earendil-works/pi/tree/23b38e60d3506a7fefc2b31db65e680f4d7a8350/apps/p2) and [p4](https://github.com/earendil-works/pi/tree/23b38e60d3506a7fefc2b31db65e680f4d7a8350/apps/p4) applications and desktop shells are catalogued separately, not treated as required terminal commands. An offline HTML export does not implement a web server.

### Stable versus development

The separate [upstream main sample](https://github.com/earendil-works/pi/compare/23b38e60d3506a7fefc2b31db65e680f4d7a8350...d8a06eec42d7c315a550d0ef6e2848792a42ccba) was 1,436 commits ahead and zero behind the stable pin. Compared the text of ten specific files. CLI arguments, slash command registry, RPC types, keybindings, MCP, CLI guide, providers and AI types matched. Settings added `markdown.showLinkUrls`; extension documentation also changed. The hosting service capped the comparison file list, so this is a sample, **not** a complete review of every later commit. The development branch is not folded into the stable denominator.

## What to address next

| Order | Acceptance target | Dependency and regression guard |
| --- | --- | --- |
| 1 | Queue settings, terminal-child isolation and safe credential-command dispatch | Test synthetic profiles and actual process exit statuses. No credential output, real account, implicit network call or expansion of project permissions. |
| 2 | Piped stdout and stream settlement | Use a real TTY-to-pipe fixture and deterministic event traces. Check cancellation, queued work and retries before final settlement. Keep existing compact output contracts stable. |
| 3 | Session format and compaction | Round-trip independent v1/v2/v3 fixtures including inactive branches and opaque records. Work on copies only; verify failed imports leave the source and active session unchanged. |
| 4 | Profile, keybinding and rendering coverage | Avoid blanket remapping of terminal escape sequences. Exercise both PTY and ConPTY and inspect the focused component and preserved draft. |
| 5 | Additional service adapters, extension host and MCP | Separate credential ownership, permission decisions and transport from registration. Do not convert a rejected operation into silent execution. Use explicit opt-in and isolated fixtures. |

To repeat the native checks on a clean checkout of the selected revision:

```sh
zig version
zig build check -j1 -Doptimize=ReleaseSafe --summary all
```

For the standalone consumer, unpack `git archive HEAD` into a fresh directory, enter `examples/consumer` there and run `zig build -j1 -Doptimize=ReleaseSafe --summary all`. See [the actual workflow](../.github/workflows/ci.yml) for the Python alias controls and per-platform commands. Keep this dated snapshot intact; later updates should name the changed IDs, the implementation revision and fresh evidence, not quietly move the baseline.

## First changes after this baseline

The CSV above stays frozen. [PR #35](https://github.com/adybag14-cyber/pi-rust/pull/35) landed in [d8bad5a9](https://github.com/adybag14-cyber/pi-rust/commit/d8bad5a9ef70e5cbf960d44ccb5602bbab68b031) with the same tree as the local archive and [hosted PR checks](https://github.com/adybag14-cyber/pi-rust/actions/runs/49538636588). The [main checks](https://github.com/adybag14-cyber/pi-rust/actions/runs/49539486207) exercised the merged result on Windows, Ubuntu and macOS. The first macOS job was canceled before executing any steps. A targeted retry of that job completed the proof; Windows and Ubuntu kept their first-attempt results.

- **CFG-013/014:** global RPC startup modes now load independently, with a steering-only legacy fallback. The three-platform CLI case `test_rpc_startup_modes_control_real_batches_and_keep_project_and_live_overrides_scoped` covers batching, project isolation and transient live setters. This is not a new project preference or an interactive settings UI.
- **ENV-001/002/023:** the copied child environment now has the two Pi markers and strips the terminal-only token. The unit case in [tools.zig](https://github.com/adybag14-cyber/pi-rust/blob/d8bad5a9ef70e5cbf960d44ccb5602bbab68b031/src/agent/tools.zig) uses synthetic inputs. No OSC resume protocol or live terminal credential was tested.
