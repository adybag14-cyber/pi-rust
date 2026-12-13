# pi-zig

A native **Zig 0.16.0** coding assistant based on [earendil-works/pi](https://github.com/earendil-works/pi). The repository name is historical: the executable and library use Zig, not Rust. A single `pi` executable runs without Node, Python or an external search program. This is a **partial, independent port**, not an official Pi release or a source-compatible TypeScript SDK. See the [compatibility and verification notes](docs/zig-port-verification.md) before using it with existing Pi data.

## Build and try it offline

```sh
zig version                          # 0.16.0
zig build
zig build test                       # native unit tests
zig build check                      # unit + executable tests; Python 3.10+ for tests only
```

Use `-Dpython=python3` to choose the interpreter. The binary is `zig-out/bin/pi` (`pi.exe` on Windows). Add its directory to your path for the examples below, or run `zig build run -- --help`. For a deterministic demo, save this as `answers.json`:

```json
[{"content":"Hello from the offline fixture."}]
```

```sh
pi --offline --mock-script answers.json --no-tools --no-session -p "hello"
pi --list-models
pi --help
```

`PI_OFFLINE=1`, `true` or `yes` is equivalent to `--offline` in this port: provider calls require a script. A scripted response is consumed per model turn. Running out of answers is an error. **Offline selects a mock provider, not a sandbox.** The default tools are `read,bash,edit,write`. They run automatically with the OS privileges of the process, including absolute paths and shell access. Do not run untrusted scripts or prompts with these defaults. `--no-tools` disables built-in tools. `--read-only --tools '*'` enables only `read,grep,find,ls`; this does not restrict file paths, prevent session saves, or keep file contents out of a request. Use an isolated account or sandbox when appropriate.

From this repository root, try an offline tool round trip that checks the result rather than only printing a scripted success:

```sh
pi --offline --mock-script examples/offline-read.json --tools read --no-session --stream -p "Check the title"
```

[The example](examples/offline-read.json) requires exactly one advertised tool, inspects the first line of this README and verifies the tool-call ID and returned content. Scripts are bounded to 4 MiB and validated in full before the first tool executes. Per turn use `content` or `chunks` (joined unless streaming), optional `tool_calls` with object or JSON-string arguments, and optional `usage`. The `expect` fields check an ordered role suffix, last-message text, `last_tool_call_id`, `last_is_error`, `last_images` or the exact advertised `tools`. Mismatches report a category, not the private request. A scripted `failure` can simulate `rate_limit`, `unavailable` or `interrupted` after provisional chunks, without network access. Such a step never releases tool calls.

## Models and input

- Choose `--provider openai|anthropic|google` and `--model ID`, or a combined `--model provider/ID`. The bundled catalog is a short list, not a live query. Switching models within a session stays on the same provider.
- Use the matching `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GOOGLE_API_KEY` or `GEMINI_API_KEY`. The generic override `PI_API_KEY` applies across providers; prefer provider-specific keys. `PI_PROVIDER` and `PI_MODEL` supply defaults. `PI_MOCK_SCRIPT` overrides provider selection.
- OpenAI defaults to Responses. OpenAI-compatible custom URLs default to Chat Completions. Override via `--api openai-responses` or `--api openai-completions`. Custom endpoints require HTTPS or loopback and an explicit key. Prefer `--provider openai --base-url URL --api-key-env MY_LOCAL_KEY` to supplying credentials on the command line. With `OPENAI_BASE_URL` in the environment, a key variable also requires an explicit `--base-url`. Requests do not follow redirects.
- `-p` runs once. Piped stdin is prepended to the prompt; use `-i` for a scripted interactive session. Attach UTF-8 text or an image with `@file`. Put literal option-like text after `--`. `--stream` emits incremental text from provider SSE. `--mode json` emits compact native JSONL events. Add `--event-format pi` for a Pi-style session header and agent, turn, message and tool lifecycle events. `--max-turns N` caps provider calls, not wall time or token cost.
- `--tools +grep,+find,+ls` extends the selected set. `--exclude-tools bash` excludes tools after selection. Tool filters apply to both advertised schemas and execution.
- File tools treat a leading `@` as part of the filename (e.g. `@types/global.d.ts`). `read` supports one-based offset and limit. `edit` accepts `edits:[{oldText,newText}]` against one original file; changes must be unique and non-overlapping. Untouched bytes (including mixed line endings and a UTF-8 BOM) are preserved. New lines in replacement text follow the file’s initial newline style. `grep` supports `literal`, `ignoreCase`, `glob`, `context` and a bounded byte-oriented regex subset. This includes anchors, groups, alternation, `(?:...)`, `\b`/`\B`, counted repeats (`{n}`, `{n,m}`, `{n,}`) and lazy forms. A pattern is limited to 512 bytes and 1,536 compiled states; regex evaluation has a shared 134,217,728-state visit limit per search, reported as an error on exhaustion. Use `literal` for exact strings. Case folding and word boundaries are ASCII; dot and character classes match bytes, not Unicode scalars. `find` supports path globs with `**`.

Successful edits provide a bounded, context-free preview of the submitted spans: up to 8 KiB, 512 bytes of text per line. This is not an applicable patch. See `tool_execution_end.result.details` in typed RPC or Pi events; compact JSON puts `diff`, `firstChangedLine` and `truncated` on the tool result. Use `--verbose` to view previews in a terminal. The preview is not appended to the model’s tool result or saved as a second copy. The original edit **arguments** may still contain sensitive content.

Shell commands run via `cmd.exe /D /C` on Windows or `sh -c` on POSIX. On Windows, the shell path comes from the OS system directory rather than the project or user-configurable shell lookup. The child environment defaults `POWERSHELL_TELEMETRY_OPTOUT` to `1` if unset, including for commands invoking `pwsh`. Explicit values are preserved; no process-wide or machine settings change. The CLI omits its five provider-key variables and the selected key variable from the child environment, but the shell can still access other environment variables and local files. The optional `timeout` in seconds covers waiting for command output; it is not a process-tree lifetime guarantee. Each stream has a 1 MiB capture limit, with a bounded text tail returned to the model. Text-mode output replaces unsafe control characters. `NO_COLOR` or `TERM=dumb` disables renderer colors.

`--max-output-tokens 500` or global `{"maxOutputTokens":500}` requests a ceiling for each provider call, limited by the selected catalog model’s `maxTokens`. The CLI takes precedence over global settings; projects cannot raise the limit. The request uses `max_output_tokens` (Responses), `max_completion_tokens` (Chat Completions), `max_tokens` (Messages) or `generationConfig.maxOutputTokens` (Gemini). Without a setting, Messages still requests 8192 and the others retain provider defaults. Older compatible gateways may reject the field. This is not a spending limit: it does not cap input, the number of calls, or what a service bills. Scripted replies are never truncated.

## Retry policy

`--request-timeout-ms 30000` asks Pi to cancel an individual model attempt after 30 seconds. The optional limit is 1 to 3,600,000 ms; it is not a total turn deadline. Timeouts are not retried. Cancellation joins the current request before the next one can start. OS, client or output operations that cannot be interrupted may delay the return. Cancelling cannot retract transmitted data or guarantee that a provider stops billing.

`--max-request-bytes N` caps the serialized HTTP JSON body of every model attempt, including tool definitions, prior messages and encoded attachments. The lower of this cap and the selected model’s `inputLimits.maxRequestBytes` applies before opening a socket. `inputLimits.images.maxPerRequest` also applies to all messages combined. These checks do not replace global image restrictions, cap memory while preparing a request, count HTTP headers or enforce billing limits. Scripted replies have no HTTP body. Inspect the effective byte limit with `/settings` or RPC `get_state`.

`--list-models --mode json` includes published `thinkingLevelMap` and input limits when available. In RPC `get_available_thinking_levels`, `modelLevels` reports known catalog support (omitted if unknown); `levels` remains the CLI’s list of prompt-guidance levels, not a guarantee of provider-side effort. The published projection excludes image resize settings, credentials and URLs.

No automatic provider retries by default. Opt in with `--retries 2 --retry-delay-ms 2000`, global `{"retry":{"enabled":true,"maxRetries":2,"baseDelayMs":2000}}`, or RPC `set_auto_retry`. Trusted project settings cannot turn retries on. Attempts count against `--max-turns`. Retrying a request can increase cost. The limit is five retries per model call with exponential backoff capped at 60 seconds. Only explicit 429 and provider-unavailable status responses are eligible. Timeouts, authorization errors, partial streams and malformed responses are not replayed. A service-specified `Retry-After` stops automatic replay; the caller should respect that cooldown. During async RPC backoff, `abort_retry` cancels the pending attempt without starting another request.

A provider rejection or abort before a completed assistant response removes the pending input from the local context, so the next prompt cannot silently replay it. This does not retract data already sent to a provider. Completed tool batches stay in the transcript, and their effects are not rolled back. Pi-style events close the tool turn before a subsequent request or retry; an immediate rejection still emits a separate failed turn. If Pi detects that this event stream cannot be written, it stops scheduling further tools and requests. The interactive REPL reports transient failures and accepts another prompt; one-shot mode still returns a nonzero exit code.

## Explicit image input

Attach a local PNG, JPEG, GIF or WebP on the command line (`@picture.png`), or use the Pi `images` array on `prompt`, `steer` or `follow_up` RPC requests. For each item, supply `type: "image"`, `mimeType` and standard base64 `data`. No URLs are fetched. The transport checks the encoded data, MIME signature and limits, not full image validity. The service and selected model must support the format. No resizing or metadata stripping occurs: send only images you intend the selected provider to see.

Limit: 4 images, 2 MiB each, 4 MiB combined per input; 16 MiB encoded across one active run. Raw image inputs accompany the current run and its tool/queued turns only; native history, transcript exports and events use an omission marker. Reattach on a later prompt if needed. `--no-images` or global `{"images":{"blockImages":true}}` prevents image submission, even when a project tries to override it. This is not a content filter for text or shell tools.

## Local model catalog and cycling

`pi --offline --list-models --mode json` prints one descriptor per line without using a provider or credentials. It includes the 82 chat entries under OpenAI Responses, Anthropic Messages and Google Generative AI in [Pi AI 1.10.0](https://www.npmjs.com/package/@earendil-works/pi-ai/v/1.10.0), plus native defaults and the scripted provider. This is a pinned, offline **metadata** snapshot, not a guarantee that a given model, feature, quota or price is available. The package version matches the comparison checkout; the release archive does not identify a git commit. The optional `cost` object is catalog pricing per million tokens, never substituted for recorded usage. To reproduce: `python3 tools/project_pi_models.py --check pi-ai-1.10.0.tgz` verifies the registry SHA-512 and projects JSON only. See [license](LICENSES/pi.txt).

Custom descriptors may specify `input` (`["text"]` or `["text","image"]`), `reasoning`, `contextWindow`, `maxTokens` and `cost`. Text-only declarations block image requests, including after a model change. `--no-images` always wins. Prices and limits of first-party presets are not attributed to endpoints overridden via `--base-url`. The JSON inventory and RPC never report custom endpoint URLs or credentials.

`--models 'gpt-4o:low,gpt-4o-mini:high'` or the `enabledModels` array in settings defines an ordered, deduplicated cycle on the active provider. Use `/models`, `/cycle-model [previous]`, or RPC `cycle_model`. Exact IDs, `provider/id`, simple `*` / `?` globs and case-insensitive partial matches are supported. A nonempty scope with no match fails. Model choices can append a prompt-guidance level; an explicit `--thinking` wins at startup. `--list-models` is a local query and does not check entitlement.

To use your own compatible service, provide an **explicit** `--models-file`. Example `models.json`:

```json
{"providers":{"lab":{"baseUrl":"http://127.0.0.1:8080/v1","api":"openai-completions","models":[{"id":"local-8b","name":"Local 8B"}]}}}
```

Use `pi --models-file models.json --provider lab --list-models` to inspect it. Select `--model lab/local-8b --api-key-env LOCAL_LAB_KEY` with the same file for a request. Explicit provider selection is required. One API per configured provider: `openai-completions`, `openai-responses`, `anthropic-messages` or `google-generative-ai`. Built-ins cannot be replaced. Inline credentials, extra headers and routing overrides are rejected. Other metadata such as prices and token limits is not used. The file is not executed or automatically discovered.

## Sessions and project resources

The default agent profile is `~/.pi/agent`. Use `--agent-dir DIR` before or after a subcommand to isolate settings, credentials, resources and the default session store. The native `PI_AGENT_DIR` / `PI_SESSION_DIR` environment variables override the upstream `PI_CODING_AGENT_DIR` / `PI_CODING_AGENT_SESSION_DIR` aliases. CLI paths take priority; an explicit session directory (flag, environment or settings) is independent of the profile. Paths accept a leading `~/`. Prompts, tool results and exports can contain sensitive information. The optional `/login` stores **plaintext** in `credentials`; prefer environment variables. `/logout [provider]` removes a stored credential, not an environment variable.

- `--list-branches FILE` displays only terminal entry IDs and the active tip (use `--mode json` for JSONL). Add `--session-leaf ID` to `--session`, `--fork`, `--export` or `--export-jsonl` to select a specific ancestry. The RPC equivalent is `switch_session` with `sessionPath` and `entryId`. Explicit selection always creates a derived session when persisted, even for native input. This prevents a branch selection from overwriting siblings. Only edits on the selected Pi ancestry apply.
- `--session-id Review.1` opens an exact **case-sensitive** ID in the selected session directory or creates it. Labels are at most 128 ASCII letters, digits, dots, underscores or hyphens, starting and ending with a letter or digit. Use `--fork SOURCE --session-id FRESH` to name a new fork, including from a read-only upstream archive. Ambiguous or occupied fork IDs fail rather than overwriting. With `--no-session`, the ID labels an in-memory session and does not load its saved namesake.
- `--list-sessions` (optionally `--mode json`) works without a provider. `--resume` opens a searchable saved-session picker on a supported fullscreen terminal, or prompts for a number or ID in line mode; use `-i` for a scripted picker. With redirected stdin and no `-i`, resume only lists sessions. Storage precedence is `--session-dir`, `PI_SESSION_DIR`, `PI_CODING_AGENT_SESSION_DIR`, `sessionDir` in settings, then the per-working-directory default.
- Use `--continue`, `--session PATH_OR_ID`, `--fork PATH_OR_ID` or `--no-session`. In the REPL, try `/help`, `/session`, `/tree`, `/fork`, `/clone`, `/compact`, `/resume`, `/new` and `/export`. Unless persistence is disabled, each completed tool batch is checkpointed before the next provider request. Compaction is a local extractive summary, not a call to another model.
- `pi --export session.jsonl view.html` and `pi --export-jsonl session.jsonl exchange.jsonl` are local operations. A `.jsonl` destination also selects Pi v3 with `--export`. Use `--session ID --export view.html` or `--continue --export view.html` for saved sessions. Only an explicit `-p MSG --export OUT.html` runs a model first. Both formats project **only the active branch**. Keep the original for full history. Fork and clone record a local parent path, and RPC new_session accepts parentSession as metadata only. The program never follows that pointer or includes it in portable exports. Pi v1, v2 and v3 imports are read-only: subsequent saves use a separate native file. The exchange format omits some fields, see the [notes](docs/zig-port-verification.md).
- `--system-prompt @instructions.md` replaces the default system message. Repeat `--append-system-prompt @more.md` or provide literal text. Use `@@` to start a literal with `@`. Unlike upstream, a plain string is **never** read as a file just because the name exists. Explicit files must be ordinary UTF-8 files up to 1 MiB, and are read again on `/reload`. In each selected context directory `AGENTS.override.md` wins over `AGENTS.md`, then `CLAUDE.md`; uppercase `.MD` alternatives are recognized.
- Global `settings.json`, skills and prompts live under the agent directory. Project settings, instructions and resources are **off by default**. `--approve` trusts local resources, including ancestor instructions. This is not per-tool approval. Use `--no-context-files`, `--no-skills` or `--no-prompt-templates` as needed. Explicit `--skill` and `--prompt-template` accept local resources. `/reload` refreshes resources; `/commands` lists commands.
- Local Markdown packages only: `pi install path:./my-package`, `pi list`, `pi update`, `pi remove NAME`. Add `--local` for project scope. Update validates references and does not download, run package scripts or execute extensions.

`/session` and RPC `get_session_stats` report the source conversation across branches separately from the active context. Native compaction labels retained copies and summaries so they never count as new calls or inflate the usage total. For newly completed chat responses with reported counts and matching prices, `usage.cost` records a **USD estimate**, not a bill. Rates per million come from the bundled snapshot (`estimateSource: pi_ai_1_10_0`) or a local descriptor (`local`). The highest strictly crossed `inputTokensAbove` threshold, counting cache reads and writes, prices the whole request. A one-hour cache write costs twice the tier input rate. Missing required rates, unknown counts and image output are not priced. Existing charges are not overwritten, and old sessions are not repriced. `costBasis` distinguishes `reported`, `estimated`, `mixed` and `unknown`; any unpriced assistant message makes the session total unknown.

`/compact [focus terms]` and RPC `compact.customInstructions` select historical excerpts locally, using up to 12 case-insensitive keywords, not a paid summarization call or free-form instruction following. The original tree remains available. Interactive `/export PATH.jsonl` selects the Pi v3 archive format.

Use `/backup copy.jsonl` for a **native** backup of all persisted branches, bookmarks and the selected tip. It only creates new files. Keep backups outside the active session directory to avoid duplicate ID headers. This is different from the Pi v3 `/export` format, which exchanges only one branch. Backups can include inactive private conversations; they do not include in-memory attachment bytes or opaque provider continuations.

`/import FILE` copies a native backup (or a Pi v1–v3 active projection) using its exact valid session ID. If that ID already exists or is unsuitable, `/import-copy FILE` uses a fresh ID. The source is not overwritten. The archived working directory stays **metadata**: neither command changes the execution directory, permissions, model or loaded resources. Unlike upstream, this does not switch project trust or load arbitrary extensions. Imported history may be sent with your next prompt; inspect untrusted archives first.

For new assistant messages, `timestamp` is the wall-clock start of the successful request attempt. `durationMs` measures its elapsed time with a monotonic clock, including stream processing but not earlier retries, backoff, subsequent tools or session saves. The ISO row timestamp is recorded separately at append time. These are client timings, not server performance or billing measurements.

HTML transcripts work offline without scripts, remote assets or a server. Jump to labelled entries, review escaped code fences and tool arguments, and see per-message UTC times and recorded token usage. The active-branch summary marks missing counts as unknown or partial. Hidden tools and metadata remain in the file; display filters do **not** redact private information.

Mark a branch point with `/label m2 Ready for review`, list bookmarks with `/labels` and select by ID with `/tree m2`. Clear with `/label m2 -`. Native RPC adds `get_labels`, `set_entry_label` (entryId, label string or null) and `set_leaf` (entryId; refuses queued work). Labels appear on `get_tree` nodes and in Pi v3 exchange for the selected branch only. They are navigation metadata, not provider input, and never add billable messages. Compaction leaves bookmarks attached to originals rather than duplicating them on replay copies. Treat labels as part of an exported archive when sharing it.

Provider replay follows the selected branch only. If a leaf cuts through a tool batch, missing results become temporary `No result provided` errors; archived calls are **never executed again**. Duplicate, unmatched or incorrectly named results fail before transmission. Prior system records do not set runtime authority, and interrupted Pi assistant messages do not enter replay.

`/context` and RPC `get_context_usage` estimate **current context**, not lifetime billed tokens. A matching assistant usage record anchors the estimate; subsequent text is counted at approximately four UTF-16 units/token. Without such a record the estimate also includes the system text and tool schemas. Pending images count as approximately 1,200 tokens each. This is not a tokenizer, and provider framing, cached context, tool formatting and changed system prompts can all affect the true count.

Local auto-compaction is **off by default**. Use `--auto-compact` or e.g. `{"compaction":{"enabled":true,"contextWindow":32768,"reserveTokens":4096,"keepRecentTokens":8000}}` in settings. `--context-window N` overrides the configured window, capped at known model capacity. `--no-auto-compact` overrides settings. Before the next prompt, if the estimated window minus reserve would be exceeded, Pi tries to replace an older prefix with a bounded local digest without splitting a tool exchange or adding any provider call. It leaves history alone if no useful cut fits. The defaults are 16,384 tokens reserved (at most a quarter on smaller models) and 20,000 recent tokens (at most half the threshold). Without any known window the fallback is 80 messages, keeping at least the latest 20. Keep your own originals; this is not provider-side overflow recovery.

Pi v2–v3 message IDs survive active-branch projection, native persistence, RPC `get_entries.since` and re-export. Parent links skip omitted and metadata-only rows. The RPC entry’s UTC `timestamp` preserves a valid source row time even when the nested message has a different millisecond timestamp. If only a valid message time is known, its UTC representation is used. Projection does not restore private, deleted or inactive history.

An existing transcript is checked for external edits before a new run, on receiving a provider response and again when saving. `SessionChanged` means reload the session and review what changed. A rejected rename, compaction, bookmark, leaf change or fork destination does not silently replace the active session. These are optimistic checks, **not a lock**. Keep to one writer; an update racing a local action or the last check can still require manual reconciliation. Completed filesystem or shell effects are not undone.

## Read-only MCP diagnostics

`pi mcp list` inspects **names and configuration status only** in the agent's `mcp.json`; use `--config FILE` to select another file or `--json` for JSONL. `/mcp` is the interactive equivalent. No server starts or connects automatically. `--no-mcp` and `--no-extensions` disable interactive inspection. This build has no JavaScript extension runtime.

To inspect a trusted local test server, explicitly supply both its configured name and port, e.g. `pi mcp list --config fixture.json --probe demo --port 8080`. Only a matching `{"mcpServers":{"demo":{"url":"http://127.0.0.1:8080/mcp"}}}` entry is eligible. The port must be 1024–65535. The [Streamable HTTP](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports) subset sends `initialize`, `notifications/initialized` and paginated `tools/list` only. It accepts JSON or single-response SSE, with a five-second probe deadline, 256 KiB per response, eight pages and 256 tool names. No external hosts, redirects, credentials, stdio processes, resource content, model exposure, tools/call or server-supplied instructions. Offline mode disables probing.

## Interactive terminal

Use `/paste` to enter a literal multi-line prompt. Finish with `/send` or discard with `/cancel` on their own lines. On supporting terminals, bracketed paste also groups a multi-line block into one literal message. Slash commands inside the block are not run locally. Pasted `/login` commands are rejected to avoid forwarding a key; this is not a general secret detector.

Regular mode keeps the terminal's scrollback. `--tui-mode fullscreen` (also `tuiMode` in settings) uses an alternate screen, a model/session status line and a keyboard editor on supported terminals. It temporarily changes input mode during editing and provider waits, restoring the prior mode before local commands and tools. During a provider wait or retry delay, a leading Ctrl+C cancels that request and returns to the editor. Buffered text stays queued; a Ctrl+C behind it belongs to that draft. Cancellation depends on the underlying I/O and cannot undo completed tools or retract a billed request. Redirected sessions never switch screens. With `NO_COLOR` set, output has no color styling. Windows console I/O uses Unicode without changing the user's code page. Regular and unsupported terminals retain line input.

In the fullscreen editor, arrows move by Unicode scalar or recall prompts. Home/end, Ctrl+A/E, Ctrl+left/right, Backspace, Delete and Ctrl+U/K/W edit the draft. Tab completes slash names including loaded Markdown resources. Alt+Enter inserts a literal newline; Ctrl+C discards the input. With an empty draft, Ctrl+D exits, Ctrl+P cycles models, Ctrl+R reloads resources. Shift+Tab cycles thinking guidance, Ctrl+L opens the model picker, Alt+P cycles backward and Ctrl+O toggles tool output for future turns. See `/hotkeys`. History is in-memory only, up to 40 short typed prompts, excluding slash commands and pasted messages. The editor is single-row, not a full grapheme-aware document view.

On a supported fullscreen terminal, `/model`, `/tree`, `/resume` and `/fork` without arguments open searchable pickers. Type a substring, use Up/Down to navigate, Ctrl+U to clear, Enter to select or Ctrl+C to cancel. `/tree` selects a tip without deleting siblings. `/fork` selects a past user turn, creates a branch **before** it and puts its text in the editor for review. It does not send anything automatically: Enter sends the edited text as a literal prompt; Ctrl+C discards the draft. Imported slash text never runs as a command. The picker previews at most 256 bytes per item and supports up to 20,000 entries; a draft must be valid UTF-8, at most 64 KiB and free of terminal escapes, NULs and login commands. Plain, redirected and explicit-argument commands keep their non-picker behavior.

`/settings` separates currently active permissions, model and flags from startup defaults. `/trust` reports the current project's status and never saves an approval. The upstream-only `/share` and `/bug` commands do not publish and cannot be shadowed by local Markdown prompts. Lines beginning with a `/login` command are also rejected in noninteractive prompts, queued RPC inputs and template expansions. This is a guard against accidental forwarding of local commands, not general secret scanning.

`/reload` stages the explicit keymap alongside themes and prompt resources. Invalid files leave the previous keymap, palette and prompts in place. Supply `--keybindings keys.json` for a local, fixed-action keymap. For example `{"app.model.select":["ctrl+l","f2"],"app.tools.expand":"f5","pi.reload":[]}`. Supported actions: `app.model.cycleForward`, `app.model.cycleBackward`, `app.model.select`, `app.thinking.cycle`, `app.tools.expand`, `app.session.tree`, `pi.help` and `pi.reload`. Keys: `ctrl+p/r/l/o/n/t/x` (one letter per binding), `alt+p`, `shift+tab`, `ctrl+shift+p`, `f1` to `f12`. Keys must reach the terminal; some programs intercept them. Explicit entries replace the action's defaults. No external commands, ambiguous assignments or overrides of cancel/exit are accepted.

`/scoped-models` shows the current cycling list. Supply a comma-separated model pattern list, `*` for all current-provider models, or `reset` for the startup selection. A scope change only affects cycling, not the live model or saved settings. `/reload` stages new theme files alongside Markdown resources; a broken explicit theme does not replace the live palette.

Use `/theme` to list colors, `/theme NAME` to switch or `--use-theme NAME` to select on startup. The default `dark` and `light` schemes are native presets. The optional `theme` setting selects by name. Load Pi JSON files with `--theme FILE` or `--theme DIR` (repeatable; flat directory, 64 files total, 64 KiB each). Automatic discovery checks the agent's `themes/` and, only with `--approve`, the project's `.pi/themes/`. Explicit paths override discovered names. `--no-themes` skips all file loading. Theme colors support indices 0–255, `#RGB`, `#RRGGBB`, OKHSL, OKLCH and `vars` references. Header, prompt, tools, headings, quotes, list items and fenced code consume a subset of Pi color roles. Non-streamed replies preserve literal Markdown. This is not a complete Pi widget, keybinding or Markdown renderer.

## JSONL RPC

RPC emits paired `compaction_start` / `compaction_end` records for attempted manual and threshold digests. A successful result includes the local summary and an estimated token count; a skipped cut has no result. Interrupted Pi streams close their open message/turn with an empty, transient `error` or `aborted` assistant record. This is not a model answer or a saved message. Use `get_messages` for the committed context.

Run `pi --mode rpc --no-session --no-tools --offline --mock-script answers.json` and send one object per line:

```json
{"id":"s","type":"get_state"}
{"id":"q","type":"prompt","message":"hello"}
{"id":"m","type":"get_messages"}
```

In typed RPC and `--mode json --event-format pi` with `--stream`, each text update carries both `assistantMessageEvent.delta` and the cumulative `assistantMessageEvent.partial` (also `message`). Use one representation, not both. A first chunk is sent immediately; after 256 bytes, updates may be coalesced until the prefix grows by 25% or the response finishes. Only `message_end` with a successful stop reason is final. Interim numeric usage/cost fields are placeholders marked unknown. Tools are assembled and validated before execution, not streamed as executable fragments.

The default server processes commands in order. With `--rpc-async`, clients can query state, `steer`, `follow_up`, `get_queue`, `clear_queue` and `abort` while a prompt runs. Match responses by ID and consume interleaved events. Acknowledgement is not completion: wait for the terminal agent event before changing session or model. Async abort wakes a pending provider request, including while awaiting the first response or next stream byte. It still relies on cancellation support in the underlying I/O. It does not kill a model-initiated shell command already running or roll back completed tools. The old `{id,method,params}` envelope is also accepted. This is a local stdin/stdout protocol, **not** a network service.

Direct `{"type":"bash","command":"echo hello"}` requires **`--rpc-shell`** plus an enabled `bash` tool. Only use trusted stdin clients: they can execute local commands with your privileges. The tool uses the platform shell (`cmd.exe` on Windows, `sh` on POSIX), filters known credential variables, limits captured output and sets a 30-second output deadline, not a process-tree lifetime limit. Responses contain sanitized, labelled output, exit code and truncation/cancellation flags. By default this runs outside the conversation. Only `"excludeFromContext":false` saves output as a labelled user message for future model requests. In `--rpc-async` mode, `abort_bash` targets just the current direct command, not other applications, the worker's descendants or the model's own tools.

## Embedding in Zig

`zig build example` builds and runs [a two-turn program](examples/embedded.zig) with a deterministic in-memory client. `zig build test-sdk` checks its exact output and is part of `zig build check`. The `pi_zig` module exports `sdk.createAgentSession`:

```zig
var session = try pi.sdk.createAgentSession(gpa, io, .{ .client = model.client() });
defer session.deinit();
var answer = try session.prompt("Say hello", null);
defer answer.deinit(gpa);
```

This is a **native Zig API**, not the JavaScript SDK. The supplied model client must outlive the session. It chooses transport, credentials and billing; the facade does not discover providers or read global settings. Prompts are literal text. Transcript persistence and tool access are disabled by default. Supply `.directory` and `.id` for an exact named session; opt into read tools individually with `.tools = &.{.ls, .read}`. Read access is not a filesystem sandbox.

One owner calls `prompt` synchronously. An optional listener can observe borrowed deltas, queue `steer` or `followUp` text and request cooperative `abort`. Copy callback data before retaining it. No recursive runs, background worker or implicit tool approval. Between prompts use `stats`, `contextUsage`, `setSessionName`, `label` or `clearQueue`. The caller frees `exportJsonl` and `exportHtml` bytes with the allocator it supplied.

`getMessages(allocator)` copies the active ancestry. `getEntries(allocator)` copies the entire tree, including inactive branches and compaction projections. Call `deinit()` on each returned history. The copies outlive session replacement and exclude provider-private continuation data, but can contain sensitive prompt text, tool arguments and output. In contrast, `stats()` and `compact(options)` borrow strings until the next mutation.

Use `newSession` for a fresh tree, `cloneSession` for an independent copy, `selectLeaf` to navigate, or `forkBefore(allocator, user_entry_id)` to copy the preceding ancestry and get an unsent draft to review and free. `switchSession(id)` only opens an existing, unambiguous native ID inside the configured directory, not a path or prefix. Tree changes and compaction require an idle session and an empty input queue. Permissions, working directory and client do not change when switching sessions.

## Source

`src/root.zig` exposes the `pi_zig` module. `src/ai/` implements provider codecs, streaming and transport; `src/agent/` handles turns, tools, queues and the session tree; `src/coding_agent/` handles modes, resources, commands and exports; `src/tui/` contains the terminal renderer. `tests/cli.py` drives the installed executable. See the [verification notes](docs/zig-port-verification.md) for build targets and limitations.
