# Zig port: compatibility and verification

Reference snapshot for the 2026-12-13 work:

- [Port base 86900d7](https://github.com/adybag14-cyber/pi-rust/tree/86900d7e589495023854d87c26066ce1357195a7).
- [Starting comparison db59616](https://github.com/earendil-works/pi/tree/db59616a6ff116e36e8d43dd711b887f04769428).
- [Refreshed comparison e89292e](https://github.com/earendil-works/pi/tree/e89292e28adaaff5d033bd1e0bbc4d258d65dcc9), coding-agent 1.10.0. Between these pins, the change under the compared coding-agent/agent/ai/tui packages concerned the Windows PowerShell telemetry default. The Zig CLI still uses `cmd.exe` on Windows and now sets the same child-only default when absent. It has no dedicated PowerShell tool.
- [Follow-up comparison d28b92a](https://github.com/earendil-works/pi/tree/d28b92a1e4c10afceee2287f541bcd2ff0be1e45). The additional CLI change caches Windows shell discovery. Zig now resolves the system command interpreter directly via `GetSystemDirectoryW`, with no helper executable lookup. No upstream timing improvement is claimed. File tools also have a regression check for paths beginning with `@`. Changes in the p4 web application are outside this CLI port.
- The checked-in catalog is data projected from the published `@earendil-works/pi-ai@1.10.0` registry archive, not a live provider list. The projection utility checks the archive hash before reading the model descriptors. No provider key or remote metadata refresh is needed to build.

The scope is the native command-line coding agent. This is not a line-for-line translation or a claim of full upstream parity. No upstream code is run by the test suite. Comparisons below are based on reading the reference contracts and exercising the Zig implementation against deterministic fixtures.

## Feature audit

Reference paths below are relative to `packages/coding-agent/src/` unless noted.

| Reference area | Native implementation | Boundary |
|---|---|---|
| `core/session-manager.ts`, `core/compaction/` | Atomic JSONL writes, stale-file preflight, transactional edits, stable IDs, labels, typed tree navigation, named sessions, fork, clone, resume, full native tree backups, exact-ID restore, continuation, extractive compaction and context budgets. | A digest is not a lock. Prefer a single writer. Budgeting uses provider counters plus local estimates, not a tokenizer. Extractive summaries are local, not equivalent to model-generated ones. |
| `core/session-export.ts`, `core/export-html/` | Pi v1–v3 active-branch import and v3 exchange, including structured calls, results, summaries, context edits, labels and model/usage metadata. Optional two-way message tree conversion for unedited forks. Offline escaped HTML with no script or remote assets. | Ordinary exports omit inactive branches; explicit tree conversion refuses context edits, compaction and in-context shell records. Hidden reasoning, signatures, binary attachments, arbitrary extension metadata and custom rendering do not round-trip. Required numeric fields absent from the source use archive-only placeholders and unknown flags. Keep originals. |
| `modes/rpc/` | Single-process fixture for all 33 pinned RPC command names. Typed requests, events, stats, model controls, exports, steering, follow-up, bounded retry and interruption of stalled requests. | Name coverage is **not** full protocol parity. Model metadata, error text, extension UI and incremental event payloads differ. One run at a time. Queue: 64 messages / 8 MiB. Partial text can precede an error; incomplete tool calls do not run. |
| `core/tools/` | Seven tools: read, write, multi-edit, shell, grep, find, ls. Bounded reading, exact edits, UTF-8/BOM/CRLF handling and native non-backtracking matching. | No automatic filesystem or shell sandbox. Shell output deadline is not a process-tree guarantee. Regex is byte-oriented with bounded counted repeats, without lookaround or full Unicode semantics. Common ignore rules only. |
| `core/resource-loader.ts`, `core/skills.ts`, `core/prompt-templates.ts`, `core/project-trust.ts` | Opt-in project context, global resources, templates, positional expansions, skill commands, system additions and transactional reload. | Data-only Markdown front matter including description blocks, not full YAML. No dynamic executable prompts. Trust is per invocation. Thinking level is prompt guidance, not guaranteed provider reasoning control. |
| `core/package-manager.ts`, `core/settings-manager.ts`, `packages/mcp` | Settings aliases, agent directories, local package references and manifest discovery; redacted MCP inventory and explicit credential-free loopback diagnostics. | No npm/git package installation, OAuth, secret commands, JS/TS extension runtime or general MCP host. The diagnostic lists tools only. |
| `packages/ai` | 82 published chat descriptors plus native defaults, model scopes, local descriptors, OpenAI Responses/Chat Completions, Anthropic Messages, Google generateContent and scripted mock. JSON/SSE, tool-call assembly, usage, tiered estimates and ordered replay. | Not the full provider matrix. Raw image inputs last for one run; no image tools or resizing. No live credential or billing checks. Google opaque signatures stay in memory. Estimated USD costs do not imply actual charges. |
| `modes/interactive/`, `packages/tui` | Line REPL and opt-in fullscreen terminal mode with Unicode editing, history, literal paste, completion, keybindings, palette themes, model/session/tree/fork pickers, searchable startup resume and cancellation while waiting for a provider. | Up to five logical rows of UTF-8 scalar editing, not full grapheme layout or upstream's full widget and extension UI. No remote sharing, clipboard mutation, web application or image display. |
| `core/sdk.ts` | Native Zig `createAgentSession`, injected client, in-memory or persistent sessions, typed callbacks, queue/abort controls, typed transcript snapshots, branch/session lifecycle, compaction, stats, context, labels and offline exports. | Not a JavaScript/TypeScript ABI. No implicit permissions or client discovery. Embedding tools are disabled by default and opt-in is limited to reads. |

## Reproduce

Use a native Zig 0.16.0 toolchain. `zig build test` does not require Python. `zig build test-cli` builds and runs the installed binary under Python 3.10+ stdlib tests. `zig build check` runs both plus the offline embedding example with exact output verification. The CLI harness creates temporary homes and session stores, removes ambient provider credentials, uses scripted replies and binds fake HTTP/SSE providers only on loopback. It checks request bodies and callback timing, not actual external service compatibility. A loopback-capable test environment is required.

```sh
zig build check -j3 --summary all
zig build check -j3 -Doptimize=ReleaseSafe --summary all
zig build -j2 -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe --prefix out/linux
```

Run the last artifact on Linux, for example `PI_TEST_BIN="$PWD/out/linux/bin/pi" python3 -I -B tests/cli.py`. Build success alone is not runtime verification.

With separate copies of the reference data, run these optional checks:

```sh
python3 -I -B tools/check_rpc_commands.py /path/to/earendil-works/pi
python3 -I -B tools/check_cli_options.py /path/to/earendil-works/pi
python3 -I -B tools/project_pi_models.py --check /path/to/pi-ai-1.10.0.tgz
```

The CLI checker audits 58 literal named switches (aliases included) in the pinned `parseArgs` function against `tests/cli-options.json`. The CLI fixture passes each one separately alongside `--help`. It checks parser acceptance and help text for 56, and explicit refusal of `--extension` and `-e` without loading a module. This does not test every combination or imply identical behavior. For safety, the native CLI rejects unknown options and duplicate tool allowlists, accumulates exclusions, and treats everything following `--` as literal text, including `@files`.

The RPC checker compares the normalized SHA-256 of `rpc-types.ts` and all command names to `tests/rpc-commands.json`. The separate `test_pinned_pi_rpc_commands_round_trip` feeds every name to one native executable over JSONL, matches response IDs and validates representative state transitions and output. The fixture uses an isolated transcript, scripted provider and one trusted `echo` command. It never evaluates the TypeScript source.

## Recorded checkpoints

- Base: 46 native tests.
- Through [23228b1](https://github.com/adybag14-cyber/pi-rust/commit/23228b13d2f84b45a1377677b7dc66d7c6779b13): Windows x86-64 Debug, 78 Zig tests and 41 executable tests passed. Linux x86-64 musl ReleaseSafe binary cross-built and all 41 executable tests passed in WSL Ubuntu. Coverage includes simultaneous RPC steering, abort before pending tool execution, streaming deltas before HTTP completion, rejection of malformed and interrupted provider responses, preservation of Pi input archives, markup escaping, project trust and disabled-tool enforcement.
- [f3de9e6](https://github.com/adybag14-cyber/pi-rust/commit/f3de9e617a71317ce0a54bb41573d8a37891338c): Windows x86-64 Debug and ReleaseSafe each passed 123 Zig tests, the embedded SDK check and 119 CLI tests (four POSIX-only skips). The Linux x86-64 musl Debug Zig suite and SDK sample also passed in WSL. Windows ConPTY and Linux PTY fixtures check actual keyboard behavior, not just parsing. A loopback provider test changes a transcript during a pending call; the stale tool result does not create the requested file, and a fresh session reload succeeds.
- No live provider calls, public package installs, OAuth logins or external accounts were used for verification. Results are for the code at the identified checkpoints, not for every platform or endpoint.
