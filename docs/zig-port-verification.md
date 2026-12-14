# Zig port: compatibility and verification

For later changes and platform results, see the [14 December integration report](pi-zig-integration-20261214.md). The measurements below are historical.

Reference snapshot for the 2026-12-13 work:

- [Port base 86900d7](https://github.com/adybag14-cyber/pi-rust/tree/86900d7e589495023854d87c26066ce1357195a7).
- [Starting comparison db59616](https://github.com/earendil-works/pi/tree/db59616a6ff116e36e8d43dd711b887f04769428).
- [Refreshed comparison e89292e](https://github.com/earendil-works/pi/tree/e89292e28adaaff5d033bd1e0bbc4d258d65dcc9), coding-agent 1.10.0. Between these pins, the change under the compared coding-agent/agent/ai/tui packages concerned the Windows PowerShell telemetry default. The Zig CLI still uses `cmd.exe` on Windows and now sets the same child-only default when absent. It has no dedicated PowerShell tool.
- [Follow-up comparison d28b92a](https://github.com/earendil-works/pi/tree/d28b92a1e4c10afceee2287f541bcd2ff0be1e45). The additional CLI change caches Windows shell discovery. Zig now resolves the system command interpreter directly via `GetSystemDirectoryW`, with no helper executable lookup. No upstream timing improvement is claimed. File tools also have a regression check for paths beginning with `@`. Changes in the p4 web application are outside this CLI port.
- [Earlier reference a682bff](https://github.com/earendil-works/pi/tree/a682bff640b56368ad0d6bde37e89824b39595f4), checked 21:41 UTC. From d28b92a, changes under `packages/{ai,agent,coding-agent,tui}` affect Radius legacy catalog handling and its tests/changelog. Radius is not a supported backend in this port, which does not import its gateway cache. The pinned CLI and RPC source hashes still match.
- [Extension reference 83fa4f6](https://github.com/earendil-works/pi/tree/83fa4f6645b85435039ea255a0c1eeae862f6e86), checked 22:49 UTC. Compared with a682bff, no paths changed under `packages/{ai,agent,coding-agent,tui}`. The normalized source hashes, 33 command names and 58 literal CLI spellings matched the pinned fixtures (56 accepted and two deliberately refused).
- The checked-in catalog is data projected from the published `@earendil-works/pi-ai@1.10.0` registry archive, not a live provider list. The projection utility checks the archive hash before reading the model descriptors. No provider key or remote metadata refresh is needed to build.

The scope is the native command-line coding agent. This is not a line-for-line translation or a claim of full upstream parity. No upstream code is run by the test suite. Comparisons below are based on reading the reference contracts and exercising the Zig implementation against deterministic fixtures.

## Feature audit

Reference paths below are relative to `packages/coding-agent/src/` unless noted.

| Reference area | Native implementation | Boundary |
|---|---|---|
| `cli/initial-message.ts`, `modes/print-mode.ts` | Print, stream, native JSONL and Pi-like JSONL. Opt-in `--prompt-sequence` combines stdin, labelled files and the first argument, then submits successive arguments to one scripted conversation. | The sequence flag requires an explicit offline script, disables tools and shares a single turn budget. Ordinary invocations join positional text and do not automatically make a request for each word. |
| `core/session-manager.ts`, `core/compaction/` | Atomic JSONL writes, stale-file preflight, transactional edits, stable IDs, labels, typed tree navigation, named sessions, fork, clone, resume, full native tree backups, exact-ID restore, project-scoped automatic continuation, extractive compaction and context budgets. | Discovery compares stored project paths lexically, not by filesystem identity; explicit paths and IDs can cross projects. A digest is not a lock. Prefer a single writer. Budgeting uses provider counters plus local estimates, not a tokenizer. Extractive summaries are local, not equivalent to model-generated ones. |
| `core/session-export.ts`, `core/export-html/` | Pi v1–v3 active-branch import and v3 exchange, including structured calls, results, summaries, context edits, labels and model/usage metadata. Optional two-way message tree conversion for unedited forks. Offline escaped HTML with no script or remote assets. | Ordinary exports omit inactive branches; explicit tree conversion refuses context edits, compaction and in-context shell records. Hidden reasoning, signatures, binary attachments, arbitrary extension metadata and custom rendering do not round-trip. Required numeric fields absent from the source use archive-only placeholders and unknown flags. Keep originals. |
| `modes/rpc/` | Single-process fixture for all 33 pinned RPC command names. Pending text events and validated tool-call snapshots. Typed requests, events, stats, model controls, exports, steering, follow-up, bounded retry and interruption of stalled requests. | Name coverage is **not** full protocol parity. Model metadata, error text, extension UI and incremental event payloads differ. One run at a time. Queue: 64 messages / 8 MiB. Partial text can precede an error; incomplete tool calls do not run. |
| `core/tools/` | Seven tools: read, write, multi-edit, shell, grep, find, ls. Bounded reading, exact edits, UTF-8/BOM/CRLF handling and native non-backtracking matching. | No automatic filesystem or shell sandbox. Shell output deadline is not a process-tree guarantee. Regex is byte-oriented with bounded counted repeats, without lookaround or full Unicode semantics. Common ignore rules only. |
| `core/resource-loader.ts`, `core/skills.ts`, `core/prompt-templates.ts`, `core/project-trust.ts` | Opt-in project context, global resources, templates, positional expansions, skill commands, system additions and transactional reload. | Data-only Markdown front matter including description blocks, not full YAML. No dynamic executable prompts. Trust is per invocation. Thinking level is prompt guidance, not guaranteed provider reasoning control. |
| `core/package-manager.ts`, `core/settings-manager.ts`, `packages/mcp` | Settings aliases, agent directories, local package references and manifest discovery; redacted MCP inventory and explicit credential-free loopback diagnostics. | No npm/git package installation, OAuth, secret commands, JS/TS extension runtime or general MCP host. The diagnostic lists tools only. |
| `packages/ai` | 82 published chat descriptors plus native defaults, model scopes, local descriptors, OpenAI Responses/Chat Completions, Anthropic Messages, Google generateContent and scripted mock. JSON/SSE, tool-call assembly, usage, tiered estimates and ordered replay. | Not the full provider matrix. Raw image inputs last for one run; no image tools or resizing. No live credential or billing checks. Google opaque signatures stay in memory. Estimated USD costs do not imply actual charges. |
| `modes/interactive/`, `packages/tui` | Line REPL and opt-in fullscreen terminal mode with Unicode editing, undo, cut ring, history, literal paste, completion choices, keybindings, palette themes, model/session/tree/fork pickers, searchable startup resume and cancellation while waiting for a provider. | Up to five logical rows of extended grapheme editing, not exact font layout or upstream's full widget and extension UI. No remote sharing, clipboard mutation, web application or image display. |
| `core/sdk.ts` | Native Zig `createAgentSession`, injected client replacement, in-memory or persistent sessions, typed callbacks, queue and retry cancellation, project header and search snapshots, byte-based branch and usage audits, archive inspection/import, typed history and transcript snapshots, branch/session lifecycle, compaction, stats, context, labels and offline exports. | Not a JavaScript/TypeScript ABI. No implicit permissions or client discovery. Embedding tools are disabled by default and opt-in is limited to reads. |

## Reproduce

Use a native Zig 0.16.0 toolchain. `zig build test` runs the unit suite; `zig build test-cli` runs native executable regressions, including terminal integration. `zig build check` also checks the offline SDK example and maintainer-tool tests. Neither Python nor Node is needed. The CLI harness creates temporary homes and session stores, removes ambient provider credentials, uses scripted replies and binds fake HTTP/SSE providers only on loopback. It checks request bodies and callback timing, not actual external service compatibility. A loopback-capable test environment is required.

```sh
zig build check -j3 --summary all
zig build check -j3 -Doptimize=ReleaseSafe --summary all
zig build -j2 -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe --prefix out/linux
```

Run the black-box runner against the last artifact on a matching Linux host: `zig build test-cli -Dtest-cli-bin=out/linux/bin/pi -j1 --summary all`. Build success alone is not runtime verification.

With separate copies of the reference data, run these optional checks:

```sh
zig build tools -- rpc-contracts /path/to/earendil-works/pi
zig build tools -- cli-contracts /path/to/earendil-works/pi
zig build tools -- model-catalog /path/to/pi-ai-1.10.0.tgz
```

The CLI checker audits 58 literal named switches (aliases included) in the pinned `parseArgs` function against `tests/cli-options.json`. The CLI fixture passes each one separately alongside `--help`. It checks parser acceptance and help text for 56, and explicit refusal of `--extension` and `-e` without loading a module. This does not test every combination or imply identical behavior. For safety, the native CLI rejects unknown options and duplicate tool allowlists, accumulates exclusions, and treats everything following `--` as literal text, including `@files`.

The RPC checker compares the normalized SHA-256 of `rpc-types.ts` and all command names to `tests/rpc-commands.json`. The separate `test_pinned_pi_rpc_commands_round_trip` feeds every name to one native executable over JSONL, matches response IDs and validates representative state transitions and output. The fixture uses an isolated transcript, scripted provider and one trusted `echo` command. It never evaluates the TypeScript source.

## Extension verification

Source: [3e7c384](https://github.com/adybag14-cyber/pi-rust/commit/3e7c384b670d8560820ac2005f45490a270739e6), tree `35e44bf71df4ee3ffd2ead0cf8ed1fee9f6b0fcb`. After pushing, the GitHub commit tree and all 93 blob IDs, modes and paths matched local Git. This note is a separate documentation change, not a release. No GitHub Actions run was returned for the feature branch. The workflows do not run routine tests on a push to this branch.

Compared with [6db2929](https://github.com/adybag14-cyber/pi-rust/commit/6db292959b01ad17ab060aefb9cd87db75ce58e3), this adds:

- Searchable project session listings with bounded opt-in previews and exact match coordinates, read-only projected transcripts, and an active-context versus recorded-usage footer. Hidden Pi custom text remains model context, but not a user draft, search hit, transcript body or HTML body. Raw messages and archives are not redacted.
- Whole-file and exact-ancestry usage by recorded provider/API/model. A seeded 80-node Pi graph tests totals, group membership and transcript row order against a separate parent walk. Missing v2/v3 parent fields fail rather than creating a false zero-cost prefix.
- Reversible model scopes, explicit selections in the fullscreen picker, ordered SDK subscriptions, read-grant introspection, idle custom context, bounded in-memory archive audits, and reversible per-client thinking hints. These are prompt hints, not a provider reasoning budget. Custom context does not run hooks or start a turn.
- Unicode 17 extended grapheme boundaries in the terminal editor. The standard suite checks all 766 published grapheme cases, forward and backward. The optional parity test also passed for 8,192 deterministic mixed strings against Node v24.14.0 (`Intl.Segmenter`, ICU 78.2, Unicode 17). Boundary agreement is not a terminal font-width guarantee.

### Local runtime results

Zig 0.16.0. Windows x86-64 build 26300 with Python 3.14.2; Ubuntu x86-64 under WSL2 6.6.87.2 with Python 3.10.12. Each row reports **per-configuration** counts, not cumulative distinct cases. The 181 Zig cases include the executable identity check. The Python suite has 187 cases.

| Runtime | Configuration | Zig | CLI | SDK sample |
|---|---|---:|---:|---|
| Windows native | Debug, ReleaseSafe, ReleaseFast, ReleaseSmall | 181 passed | 183 passed, 4 skipped | Exact stdout |
| Linux musl | Debug and ReleaseSafe | 180 passed, 1 skipped | 185 passed, 2 skipped | Exact stdout |
| Windows GNU | ReleaseSafe | Not separately run | 183 passed, 4 skipped | Not separately run |
| Linux GNU | ReleaseSafe | Not separately run | 185 passed, 2 skipped | Not separately run |

Windows skips the POSIX process replacement and PTY fixtures; Linux skips the two Windows-specific CLI cases and the Zig test for Windows interpreter resolution. The offline Windows ReleaseSafe smoke test ran the README read and multi-prompt examples, observed exactly one Pi session, two completed turns, one completed read and a final `agent_end`, then verified no session file was created. Both the checked-in standalone dependency consumer and a separate sibling project importing the public module passed the two-line output check. A third consumer used `zig fetch --save-exact=pi_zig ./pi-source.tar` on a local `git archive --format=tar --prefix=pi-zig-source/ -o pi-source.tar 3e7c384` and also passed in Debug. Zig 0.16 reported `pi_zig-0.2.0-MfL0e7YUFgBrC9yzrMuYKj1NjRLU6uITgA3h7wVwR0Vq` for that exact source snapshot. All 90 extracted package blobs matched the Git tree; only the two workflow files and `.gitignore` were excluded. This is a local fixture, not a published package or a hash for later commits.

Two isolated Windows ReleaseSafe boundary probes used only synthetic input. A one-row Pi usage record padded to 33,554,431 and 33,554,432 bytes returned the expected seven tokens. At 33,554,433 bytes it returned `SessionTooLarge`. A linear Pi v3 graph of 131,072 usage rows (one input plus two output tokens each) produced one leaf and 393,216 tokens in its grouped ancestry report. Both branch listing and accounting refused row 131,073. No live billing values were involved.

### Cross-compilation and reproduction

All six targets in `.github/workflows/release.yml` cross-compiled with `zig build -j2 -Dtarget=<target> -Doptimize=ReleaseSafe`. The file format and machine fields of each executable were verified separately. These are measured file lengths, not a signing, packaging or binary-reproducibility claim.

| Target | Bytes | Runtime |
|---|---:|---|
| `x86_64-linux-gnu` | 2,584,872 | WSL2 |
| `aarch64-linux-gnu` | 2,231,080 | Not run |
| `x86_64-windows-gnu` | 2,879,488 | Windows |
| `aarch64-windows-gnu` | 2,423,296 | Not run |
| `x86_64-macos` | 2,601,065 | Not run |
| `aarch64-macos` | 2,242,480 | Not run |

In addition to the commands above and the Linux unit build below, run:

```sh
zig fmt --check build.zig build.zig.zon src examples
zig build check -j3 -Doptimize=ReleaseFast --summary all  # Windows
zig build check -j3 -Doptimize=ReleaseSmall --summary all # Windows
zig build test-grapheme-parity -j2
zig build tools -- graphemes /path/to/unicode17
(cd examples/consumer && zig build -j2)
```

The generator documents the five required local files and checks their SHA-256 values. The model projection check matched 82 records from the SHA-512-pinned published archive. Include the [Unicode notice](../LICENSES/Unicode-3.0.txt) and [Pi notice](../LICENSES/pi.txt) with redistributed builds or their documentation. No JavaScript runtime is used by the CLI. The optional parity step alone uses Node. The black-box checks used only scripted clients or fake loopback HTTP/SSE providers. No live credential, model acceptance, ARM or macOS runtime, physical terminal, upstream service or full semantic parity is claimed.

## Earlier source verification

Tested [5f7e921](https://github.com/adybag14-cyber/pi-rust/commit/5f7e921b04ad05b66a4e0da621c9a9440de814c4), tree `9f0745f1de7e6ca786d10480dfdec6d7c26d301c`. GitHub returned the same tree and all 82 tracked blob IDs, modes and paths as the local source. The verification note is a separate documentation commit. This is branch evidence, not a release or CI attestation. The repository CI runs on main pushes or pull requests targeting main; no CI run was returned for the topic branch.

Zig 0.16.0; Windows x86-64 (build 26300, Python 3.14.2) and Ubuntu x86-64 under WSL2 (kernel 6.6.87.2, Python 3.10.12). Counts are **per configuration**, not additive. The executable suite has 167 cases. The Zig total includes the CLI identity test.

| Runtime | Configuration | Zig | CLI | Embedded sample |
|---|---|---:|---:|---|
| Windows native | Debug and ReleaseSafe | 162 passed | 163 passed, 4 skipped | Exact stdout |
| Linux musl | Debug and ReleaseSafe | 161 passed, 1 skipped | 165 passed, 2 skipped | Exact stdout |
| Windows GNU artifact | ReleaseSafe | Not separately run | 163 passed, 4 skipped | Not separately run |
| Linux GNU artifact | ReleaseSafe | Not separately run | 165 passed, 2 skipped | Not separately run |

On Windows, skipped cases require POSIX shell process replacement or a PTY. Linux skips the ConPTY and Windows shell environment fixtures plus the Zig test for absolute system interpreter resolution. The SDK sample checks streamed and subsequent replies, a fork draft, active JSONL export, inspection and re-import with a new session ID and no extra provider requests.

In an isolated Windows environment, the ReleaseSafe executable also ran the README examples from the source root. The offline read example verified the actual first line of `README.md` and emitted `Verified the title: pi-zig.` The Pi event stream contained one session header, two turns, one completed read and a terminal agent event. The sequence example printed only `Cobalt.` Both responses came from checked-in scripts, not a remote model. Neither command left a saved session.

The six ReleaseSafe targets listed by `.github/workflows/release.yml` also cross-built from the same source. Each executable's file format and machine fields (ELF, PE or Mach-O) matched its target. Sizes are local measurements, not a reproducibility or signing claim.

| Target | Bytes | Runtime tested |
|---|---:|---|
| `x86_64-linux-gnu` | 2,476,504 | WSL2 |
| `aarch64-linux-gnu` | 2,157,744 | No |
| `x86_64-windows-gnu` | 2,772,992 | Windows |
| `aarch64-windows-gnu` | 2,354,176 | No |
| `x86_64-macos` | 2,498,593 | No |
| `aarch64-macos` | 2,160,400 | No |

To reproduce a target, change `target` below. Use the installed file as `PI_TEST_BIN` only on a matching OS and CPU. The Windows filename is `pi.exe`.

```sh
target=x86_64-linux-gnu
zig build -j2 -Dtarget="$target" -Doptimize=ReleaseSafe --prefix "out/$target"
zig build test-cli -Dtest-cli-bin="out/$target/bin/pi" -j1 --summary all  # run on a compatible host
```

For the Linux musl Zig tests and example, compile from the checkout, then run the three files inside Linux with an isolated home and writable test directory. The first command set uses Debug; repeat with `opt=ReleaseSafe`. Unlike `zig build check`, this path does not ask the compiler host to run a foreign binary.

```sh
target=x86_64-linux-musl
mkdir -p out/linux
opt=Debug
zig test src/root.zig -j2 -target "$target" -O"$opt" --test-no-exec -fstrip -femit-bin=out/linux/unit
zig test -j2 -target "$target" -O"$opt" -fstrip --dep pi_zig -Mroot=src/main.zig \
  -target "$target" -O"$opt" -Mpi_zig=src/root.zig --test-no-exec -femit-bin=out/linux/identity
zig build-exe -j2 -target "$target" -O"$opt" -fstrip --dep pi_zig -Mroot=examples/embedded.zig \
  -target "$target" -O"$opt" -Mpi_zig=src/root.zig -femit-bin=out/linux/embedded
```

`zig fmt --check build.zig build.zig.zon src examples`, `git diff --check` against the port base, the model projection check and both reference-source checks passed. Representative black-box cases include shared-store continuation between two working directories, rejected sequence inputs before the first request, a failed second prompt retaining the first, single-header Pi streams, malformed provider completions before tool execution, and the offline read fixture. No public endpoint, actual provider billing, hardware terminal, ARM CPU or macOS runtime is certified by these results.

## Recorded checkpoints

- Base: 46 native tests.
- Through [23228b1](https://github.com/adybag14-cyber/pi-rust/commit/23228b13d2f84b45a1377677b7dc66d7c6779b13): Windows x86-64 Debug, 78 Zig tests and 41 executable tests passed. Linux x86-64 musl ReleaseSafe binary cross-built and all 41 executable tests passed in WSL Ubuntu. Coverage includes simultaneous RPC steering, abort before pending tool execution, streaming deltas before HTTP completion, rejection of malformed and interrupted provider responses, preservation of Pi input archives, markup escaping, project trust and disabled-tool enforcement.
- [f3de9e6](https://github.com/adybag14-cyber/pi-rust/commit/f3de9e617a71317ce0a54bb41573d8a37891338c): Windows x86-64 Debug and ReleaseSafe each passed 123 Zig tests, the embedded SDK check and 119 CLI tests (four POSIX-only skips). The Linux x86-64 musl Debug Zig suite and SDK sample also passed in WSL. Windows ConPTY and Linux PTY fixtures check actual keyboard behavior, not just parsing. A loopback provider test changes a transcript during a pending call; the stale tool result does not create the requested file, and a fresh session reload succeeds.
- The program tests made no live provider calls or OAuth logins. No published package was installed; the optional model audit read a registry archive as data. Results are for the code at the identified checkpoints, not for every platform or endpoint.
