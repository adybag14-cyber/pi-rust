# Pi Zig: native integration, 14 December 2026

The port is Zig 0.16.0 despite the repository name. This report separates comparisons against source, generated test oracles, native executions and builds for other targets. [Earlier verification](zig-port-verification.md) is historical, not a current parity claim.

## Boundaries and source pins

- Default branch under test: [86900d7](https://github.com/adybag14-cyber/pi-rust/tree/86900d7e589495023854d87c26066ce1357195a7). Previous feature snapshot: [d6c26c0](https://github.com/adybag14-cyber/pi-rust/tree/d6c26c0f60eebe55fe5369f744f42acebc186739).
- Compared [Pi 83fa4f6](https://github.com/earendil-works/pi/tree/83fa4f6645b85435039ea255a0c1eeae862f6e86) with [b008d46](https://github.com/earendil-works/pi/tree/b008d46c1c1fd04c06ba26689613cc7a0b1c58ca). The relevant changes were concentrated in filename lookup, mutation ordering, mixed line endings and their tests. The native port does not run the extension loader. [85c3061](https://github.com/earendil-works/pi/tree/85c30617482d87badba92bc14c7db35561a96561) did not change `packages/{agent,ai,coding-agent,tui}` relative to b008d46.
- The subsequent [e5f16d5](https://github.com/earendil-works/pi/tree/e5f16d57a36b477ccdb2b3b7f835a511d65628ec) checkout also left the four package trees unchanged. Checked again at 06:40 UTC on 14 December.
- On that source, the offline scripts rechecked 58 literal CLI spellings (**56 parsed; two executable-extension flags deliberately refused**), the request and success declarations for 33 RPC commands, and 26 selected edit assertions from [tools.test.ts](https://github.com/earendil-works/pi/blob/b008d46c1c1fd04c06ba26689613cc7a0b1c58ca/packages/coding-agent/test/tools.test.ts). Matching declarations do not establish identical protocol semantics. No upstream code was run. The catalog projection check reads 82 descriptors from a hash-pinned `@earendil-works/pi-ai@1.10.0` archive, not a live service.
- CLI tests isolate the home and session directories and use a scripted provider or local loopback test servers. These tests are not live provider, billing, authentication, marketplace or deployment checks.

## What changed since the previous snapshot

1. **File lookup.** The six native file tools and CLI attachments recognize ordered local candidates. The literal spelling wins; writing a new file never redirects through a fallback. Restricting path spellings is not a filesystem sandbox.
2. **Writes.** Cooperating low-level tool callers can share a mutation queue. Recorded order is registration order, with all possible target spellings reserved together. This is not an OS lock; independent processes, non-cooperating writers, filesystem races and aliases outside the key set remain concerns. Native CLI tool execution is sequential.
3. **Edits.** New lines follow the starting line rather than the first line of the file. An extra LF at a CR/LF splice can be necessary to preserve both logical breaks. Compatibility matching (`--fuzzy-edits`) is an explicit host choice, unlike an unconditional fuzzy fallback. It projects accepted spans onto the original file rather than rewriting unrelated Unicode or whitespace. Refuse ambiguous duplicates, partial expansions and overlap. `pi.sdk.previewEdits` is a dry run, not an applicable patch or a write grant.
4. **Session topology.** `--list-branches FILE --tree` and `pi.sdk.jsonlTree` index source IDs and links, without returning payloads. `getTree` indexes the live session after any projection. Use `childIndices`, `parentIndex` and `branchIndices` to navigate iteratively. Unlike Pi’s recursive presentation, output is flat in file order; invalid parent links fail rather than becoming roots. Metadata validation is not a promise that payloads can be imported.
5. **Read pages.** Hard caps report truncation separately from the tool result sent to the provider. An explicit limit alone gets a continuation notice. The small-file counts refer to normalized text; large-file scans stop at the cutoff rather than claiming guessed totals. Oversize first lines and binary data return errors, not shell suggestions. No image decoding.
6. **Read and history API.** `sdk.previewRead` returns an owned text window with a borrowed `text()` view and a one-based continuation. Hard-cap information is delivered to the embedding callback; Pi-shaped RPC additionally provides successful text reads as `structuredContent`. Nothing duplicates that event data into stored history. New entry, label, child, branch and cursor methods own their snapshots; asking for a branch is not a selection. File-order cursors can include inactive private messages.
7. **Prompt arguments.** Placeholder expansion, positional slices, dollar forms and argument splitting are checked against inert assertions projected from the reviewed [prompt template tests](https://github.com/earendil-works/pi/blob/b008d46c1c1fd04c06ba26689613cc7a0b1c58ca/packages/coding-agent/test/prompt-templates.test.ts). ECMAScript delimiters include BOM and exclude NEL. Delimiter recognition does not grant permission or add a shell parser.
8. **Selector query.** The existing literal query remains the default. The new opt-in search can require terms across eligible fields, normalize phrase whitespace, rank metadata hits and use the bounded grep regex subset. It never joins adjacent messages into one phrase. ASCII case folding, per-message context, bounded work and local ranking can differ from upstream search.
9. **Pi branch explanation.** `sdk.inspectPiProjection` exposes selected context in source terms, with visible-message positions, applied edit ancestry and historical model labels. A separate history owns the projected text. Compare [the source contract](https://github.com/earendil-works/pi/blob/b008d46c1c1fd04c06ba26689613cc7a0b1c58ca/packages/coding-agent/src/core/session-manager.ts) and [its test scenarios](https://github.com/earendil-works/pi/blob/b008d46c1c1fd04c06ba26689613cc7a0b1c58ca/packages/coding-agent/test/session-manager/build-context.test.ts). The Node oracle is independently written, not a live upstream runner. Native policy still rejects malformed links and explicit unknown leaf IDs; imported system authority is never inherited. Prior hidden reasoning and provider signatures are not replayed.
10. **Session presentation and streaming.** Trim only title and last-answer views, not stored messages. New names must also pass native display checks. Optional `--tool-call-deltas` supplies the [Pi update shape](https://github.com/earendil-works/pi/blob/b008d46c1c1fd04c06ba26689613cc7a0b1c58ca/packages/ai/src/types.ts) with one complete, validated JSON delta per eligible call. Partial provider arguments are neither projected nor executed. It is not byte-for-byte packet replay, and large batches can use only a final message. Normal tool authorization is unchanged.
11. **Search overflow.** `grep`, `find` and `ls` distinguish an exact page from a real extra result. Typed details stay out of provider context. The post-limit scan is bounded; inconclusive probes are marked rather than inventing hits. Unlike Pi's permissive numeric coercions, limits remain positive integers, and native sorting and text rendering are intentionally retained.

### Additional native contracts

[The navigation rules](https://github.com/earendil-works/pi/blob/b008d46c1c1fd04c06ba26689613cc7a0b1c58ca/packages/coding-agent/src/core/agent-session.ts#L402) distinguish selecting a message from moving the leaf to its parent. `previewTreeNavigation` and `navigateTree` now return the same unsent draft for that case. Check `custom_display` before presenting private custom content. [Abandoned branches](https://github.com/earendil-works/pi/blob/b008d46c1c1fd04c06ba26689613cc7a0b1c58ca/packages/coding-agent/src/core/compaction/branch-summarization.ts) are reported as IDs ordered from oldest to newest, without invoking extensions or a summarizer. A separate set-based reference verifies 1,024 paths through 128 entries. An explicit empty-root marker avoids reactivating the last saved branch. Older native readers reject the new marker; a subsequent nonempty selection no longer needs it. The Pi tree exporter refuses a nonempty tree with no active message. This is different from an active-only export.

[Pi's post-compaction estimate](https://github.com/earendil-works/pi/blob/b008d46c1c1fd04c06ba26689613cc7a0b1c58ca/packages/coding-agent/test/suite/agent-session-compaction.test.ts#L169) counts projected messages rather than the whole session or the next request. The native report rounds each retained message separately and measures UTF-16 text plus tool names and argument JSON. Manual and automatic executable tests recompute the total independently. Message contents can differ from Pi because native summaries are local and some historical blocks are omitted. A future request also needs the system prompt and schemas. This estimate does not alter billed usage or the conservative preflight budget.

[The RPC fixture](../tests/rpc-commands.json) projects each of the 33 request variants and successful response declarations from [rpc-types.ts](https://github.com/earendil-works/pi/blob/b008d46c1c1fd04c06ba26689613cc7a0b1c58ca/packages/coding-agent/src/modes/rpc/rpc-types.ts). The matching executable test runs one request per command in a single offline process, supplying all 14 required and nine optional command-specific fields. It checks command names, IDs, required and present optional fields, inline types and nullability. Three in-memory controls independently changed a request field type, a state field type and a success payload type; each projection differed from the pin. It permits additional native fields. Imported interfaces are checked as containers, not structurally complete implementations. Neither the fixture nor a green run establishes protocol-level parity.

## Cross-platform regression

The [initial matrix](https://github.com/adybag14-cyber/pi-rust/actions/runs/49208696830) built the earlier integration candidate `57e25f4`. Windows and Linux passed. macOS reported **16 failures and 5 errors** among 207 executable cases. One of those exposed a real edit-target problem: a literal path with a non-directory parent fell through to a different existing spelling on Darwin. The remaining discrepancies involved lexical paths and deferred terminal input processing.

- An alternate edit target must not be selected behind an invalid ancestor or dangling parent link. The negative fixtures check the untouched sibling bytes.
- Temporary project tests need the child's actual physical working-directory spelling (`/private/var` on the affected runner). Production search still compares project paths lexically.
- Darwin may defer work after `ICANON` is restored. The PTY harness asks for the pending byte count via `FIONREAD` before collecting terminal snapshots. It neither reads the input nor filters flags before asserting equality. See [XNU tty.c](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/tty.c).
- [The first follow-up](https://github.com/adybag14-cyber/pi-rust/actions/runs/49212801130), at `eeb95f8`, left three failures on macOS. The original sibling-content assertion also matched the known `/private/var` prefix. The regression now verifies the complete parent path and checks all remaining fields separately. Two other failures revealed that the editor was using its compact layout even at 24 × 80, which affected command completion and multiline rendering.
- The editor now queries the input terminal. Darwin uses the [system ioctl signature](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/ioctl.h) with its unsigned-long request and a pointer to the window size. The POSIX fixture checks the actual dimensions where Python exposes the API. No fallback dimensions were inflated and no editor behavior assertions were disabled.
- [The next matrix](https://github.com/adybag14-cyber/pi-rust/actions/runs/49213323225) checked `e5232f2` on candidate `918129d4944e1364e329727b351f751693d26c81`. Windows passed 205 Zig + 202 CLI cases (six CLI skips). Both macOS and Ubuntu passed 204 Zig + 205 CLI cases (one Zig and three CLI skips). The SDK example and version smoke also passed on all three. This is an intermediate checkpoint, not a substitute for the final matrix.

- At [fced14a](https://github.com/adybag14-cyber/pi-rust/actions/runs/49218587906) all three platforms tested the same integration candidate `eed591e`. Windows passed 215 Zig and 204 CLI cases (six CLI skips), Linux and macOS each passed 214 Zig and 207 CLI cases (one Zig and three CLI skips).
- The [selector matrix](https://github.com/adybag14-cyber/pi-rust/actions/runs/49219385534) at `8232694` surfaced one path-dependent assertion on macOS. The test assumed `task` could match only a title. The four letters can also appear in order in a generated project path. A controlled `t-a-s-k` path reproduced the mismatch locally. The test now explicitly exercises this shared path hit and separately requires a name term that cannot be a subsequence of the path.
- [8a8408b](https://github.com/adybag14-cyber/pi-rust/actions/runs/49220291001) tested `92ce63b`. Windows passed 223 Zig and 212 CLI cases (six CLI skips), Linux and macOS each passed 222 Zig and 215 CLI cases (one Zig and three CLI skips).

## Reproduce in an isolated checkout

```sh
zig version
zig fmt --check build.zig build.zig.zon src examples
zig build check -j1 --summary all
zig build check -Doptimize=ReleaseSafe -j1 --summary all
zig build check -Doptimize=ReleaseFast -j1 --summary all
zig build check -Doptimize=ReleaseSmall -j1 --summary all
(cd examples/consumer && zig build -j1 --summary all)
```

Additional **offline** comparisons use Node with Unicode 17.0, Python 3.10+, the named source snapshots and official Unicode 17.0.0 files. Use the [normalization generator](../tools/project_normalization.py) and [grapheme generator](../tools/project_graphemes.py) for input filenames and pinned digests.

```sh
python -I -B tools/check_cli_options.py /path/to/pi
python -I -B tools/check_rpc_commands.py /path/to/pi
python -I -B tools/check_edit_contracts.py /path/to/pi
python -I -B tools/check_prompt_contracts.py /path/to/pi
python -I -B tools/project_pi_models.py --check /path/to/pi-ai-1.10.0.tgz
python -I -B tools/project_normalization.py --check --verify-cases /path/to/ucd
python -I -B tools/project_graphemes.py --check /path/to/ucd
zig build test-normalization "-Dnormalization-cases=/path/to/ucd/NormalizationTest.txt" -j1 --summary all
zig build test-path-parity test-edit-parity test-grapheme-parity test-projection-parity -j1 --summary all
```

## Qualification

Tested code: [a3f4bf7](https://github.com/adybag14-cyber/pi-rust/tree/a3f4bf79f0a9de69174d9d8cc3d8bba6703314f7). These measurements describe this revision, not every prior commit or a prebuilt download.

### Native Windows x64

| Zig build profile | Zig passed | Zig skipped | CLI passed | CLI skipped |
|---|---:|---:|---:|---:|
| Debug | 229 | 0 | 214 | 6 |
| ReleaseSafe | 229 | 0 | 214 | 6 |
| ReleaseFast | 229 | 0 | 214 | 6 |
| ReleaseSmall | 229 | 0 | 214 | 6 |

Each profile ran `zig build check -Doptimize=<profile> -j1 --summary all`, including the offline embedding example. Extra Debug oracle steps re-import some unit suites and are **not** added to the table. A standalone path consumer and a second consumer built from an isolated Git archive both verified the public API and exact two-turn output.

Selected independent checks:

- 20,034 Unicode 17 normalization rows, five columns and four forms (400,680 comparisons), plus 766 grapheme-break rows and 8,192 generated segmentation cases.
- 2,048 ordered path lists and 3,000 byte-exact edit plans with 6,000 replacements. The 26 separate pinned edit cases check 18 whole files, four substrings, three failures and one success-only result.
- 96 synthetic archives, four selections each (384 projection probes), plus 1,024 navigation paths and 80 substitution and 29 argument-splitting fixtures.

### Hosted integration candidate

[CI run 49227007924](https://github.com/adybag14-cyber/pi-rust/actions/runs/49227007924) used `7c1a2260b6967aded14cd50e7b0e46272942b870` on all three runners. Its parents were the base and the tested code; its Git tree `df6f1ae189c179995623f9764959feea127239ae` matched the feature tree. Unit tests used Debug. The executable, offline end-to-end tests and embedding smoke used ReleaseSafe. These are hosted OS runs; Linux was not tested in a local WSL environment.

| Runner | Zig passed | Zig skipped | CLI passed | CLI skipped |
|---|---:|---:|---:|---:|
| [macos-latest](https://github.com/adybag14-cyber/pi-rust/actions/runs/49227007924/job/151441706052) | 228 | 1 | 217 | 3 |
| [ubuntu-latest](https://github.com/adybag14-cyber/pi-rust/actions/runs/49227007924/job/151441706024) | 228 | 1 | 217 | 3 |
| [windows-latest](https://github.com/adybag14-cyber/pi-rust/actions/runs/49227007924/job/151441705732) | 229 | 0 | 214 | 6 |

### Compiled release targets

Using `zig build -Doptimize=ReleaseSafe -Dtarget=<target> -j1` with separate prefixes, the target format and machine type were checked in the output headers. Only the Windows x64 artifact below was executed locally. It reported the expected version and passed an isolated, read-only offline tool turn with an explicit one-line limit and continuation. Byte sizes are observations, not reproducible-hash guarantees.

| Target | Format | Bytes | Local execution |
|---|---|---:|---|
| `x86_64-windows-gnu` | PE32+ | 3,120,640 | version + read |
| `aarch64-windows-gnu` | PE32+ | 2,662,912 | not run |
| `x86_64-linux-gnu` | ELF64 | 2,813,960 | not run |
| `aarch64-linux-gnu` | ELF64 | 2,457,960 | not run |
| `x86_64-macos` | Mach-O 64 | 2,830,481 | not run |
| `aarch64-macos` | Mach-O 64 | 2,472,304 | not run |

### Checking the package, not the source checkout

With Zig 0.16.0 and Git installed, create an empty sibling directory named `audit` **outside** the checkout. Change each command's example project path to your own. Keep the build manifest and example from the same commit as the archive.

```sh
# Start in a clean checkout with an empty ../audit directory.
git archive --format=tar --prefix=pi-zig-source/ -o ../audit/pi-source.tar HEAD
cp examples/consumer/build.zig examples/consumer/build.zig.zon ../audit/
cp examples/embedded.zig ../audit/main.zig
cd ../audit
```

In the copy of `build.zig`, change `pi.path("examples/embedded.zig")` to `b.path("main.zig")`. In the copy of `build.zig.zon` set `.dependencies = .{}` and add `"main.zig"` to `.paths`. Then run:

```sh
zig fetch --save-exact=pi_zig ./pi-source.tar
zig build -j1 --summary all
```

At `a3f4bf7`, Zig identified this archive as `pi_zig-0.2.0-MfL0ew1zHgDuqVy_wDXazqoytkCqnQPtj32-dLq88Efw`. The staged package matched all 111 expected Git blobs by path and content. Only the two workflows and `.gitignore` were omitted. This identifier is for the tested code snapshot: even a documentation change can produce a different package hash.

The consumer compares exact two-turn output; the example also checks subscription, archive and history behavior before printing. A path dependency alone does not prove that `build.zig.zon` includes all required sources. Use a fresh, isolated local and global Zig cache when reproducing an archive check.

## Not covered

This is still a native subset. No full provider/extension matrix, JavaScript ABI, arbitrary plugin execution, general MCP tool host, cloud sharing, browser frontend or exact terminal rendering parity. Platform-specific tests may skip; cross-compilation is not proof that a binary ran. No public binary release was requested or produced.
