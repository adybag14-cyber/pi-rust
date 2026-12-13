# Zig port: compatibility and verification

Reference snapshot for the 2026-12-13 work:

- [Port base 86900d7](https://github.com/adybag14-cyber/pi-rust/tree/86900d7e589495023854d87c26066ce1357195a7).
- [Upstream db59616](https://github.com/earendil-works/pi/tree/db59616a6ff116e36e8d43dd711b887f04769428). This is a comparison pin, not a claim to implement every later revision.

The scope is the native command-line coding agent. This is not a line-for-line translation or a claim of full upstream parity. No upstream code is run by the test suite. Comparisons below are based on reading the reference contracts and exercising the Zig implementation against deterministic fixtures.

## Feature audit

Reference paths below are relative to `packages/coding-agent/src/` unless noted.

| Reference area | Native implementation | Boundary |
|---|---|---|
| `core/session-manager.ts`, `core/compaction/` | Atomic native JSONL writes with stale-file checks, named sessions, tree navigation, active branch, fork, clone, resume, continuation and extractive compaction. | Single writer recommended; checking a digest is not a lock. Compaction uses local message counts and text, not provider token budgets. |
| `core/session-export.ts`, `core/export-html/` | Pi v1–v3 active-branch import and v3 exchange, including structured calls, results, summaries, context edits and model/usage metadata. Offline escaped HTML with no remote assets. | Not a backup: inactive branches, hidden reasoning, signatures, binary attachments, arbitrary extension metadata and custom rendering do not round-trip. Required numeric fields absent from the source are zero-filled with native availability flags, not measured zeros. Keep originals. |
| `modes/rpc/` | Typed requests, ordered turn events, messages, entries, stats, model/command controls, exports, optional live steering, follow-up, bounded retries and abort. | One active run per server. Queue holds up to 64 messages / 8 MiB. Not full schema/event equivalence; no extension UI bridge. Streaming partial text may precede an error. Incomplete tool calls do not run. |
| `core/tools/` | Built-in read, write, multi-edit, shell, grep, find and ls. Bounded reading, exact edits, UTF-8/BOM/CRLF handling and native non-backtracking matching. | No automatic shell or filesystem sandbox. Regex is byte-oriented without lookaround, counted repeats or full Unicode semantics. Common ignore rules only, not a complete Git ignore engine. |
| `core/resource-loader.ts`, `core/skills.ts`, `core/prompt-templates.ts`, `core/project-trust.ts` | Opt-in project context, global resources, named templates, positional expansions, skill commands, system additions and reload. | Scalar Markdown front matter only. No dynamic executable prompts. Thinking level is prompt guidance, not guaranteed provider reasoning control. |
| `core/package-manager.ts`, `core/settings-manager.ts` | Settings aliases, local package references, manifest and directory discovery, validation, removal; provider-scoped key storage. | No npm, git package manager, OAuth, secret-command evaluation, JS/TS extension runtime or MCP host. |
| `../../ai/catalog/` and `../../ai/src/` (from `packages/`: `ai/`) | Static model presets, ordered model scopes, explicit local provider descriptors, OpenAI Responses and Chat Completions, Anthropic Messages, Google generateContent, scripted provider. Bounded JSON/SSE, tool call assembly, usage and ordered tool-result replay. | Explicit images in CLI and typed RPC; raw inputs live for one agent run only. No image tools, resizing or broad multimodal parity. No live credential or billing checks. Google opaque signatures stay in memory for matching model turns. Cost is unknown if the source does not provide it. |
| `modes/interactive/` | Line-based REPL and slash commands, text/JSON modes, stdin and explicit attachments. | No upstream differential TUI, full keybinding/editor system, image display, web app or TypeScript SDK. |

## Reproduce

Use a native Zig 0.16.0 toolchain. `zig build test` does not require Python. `zig build test-cli` builds and runs the installed binary under Python 3.10+ stdlib tests. `zig build check` runs both. The CLI harness creates temporary homes and session stores, removes ambient provider credentials, uses scripted replies and binds fake HTTP/SSE providers only on loopback. It checks request bodies and callback timing, not actual external service compatibility. A loopback-capable test environment is required.

```sh
zig build check -j3 --summary all
zig build check -j3 -Doptimize=ReleaseSafe --summary all
zig build -j2 -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe --prefix out/linux
```

Run the last artifact on Linux, for example `PI_TEST_BIN="$PWD/out/linux/bin/pi" python3 -I -B tests/cli.py`. Build success alone is not runtime verification.

## Recorded checkpoints

- Base: 46 native tests.
- Through [23228b1](https://github.com/adybag14-cyber/pi-rust/commit/23228b13d2f84b45a1377677b7dc66d7c6779b13): Windows x86-64 Debug, 78 Zig tests and 41 executable tests passed. Linux x86-64 musl ReleaseSafe binary cross-built and all 41 executable tests passed in WSL Ubuntu. Coverage includes simultaneous RPC steering, abort before pending tool execution, streaming deltas before HTTP completion, rejection of malformed and interrupted provider responses, preservation of Pi input archives, markup escaping, project trust and disabled-tool enforcement.
- No live provider calls, public package installs, OAuth logins or external accounts were used for verification. Results are for the code at the identified checkpoints, not for every platform or endpoint.
