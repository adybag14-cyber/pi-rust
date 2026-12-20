# Pi Zig native tooling migration, 14 December 2026

The installed Pi binary and embeddable SDK were already written in Zig. Python at the previous release of this source was split into a CLI regression harness, a Windows console fixture for that harness, and nine maintenance commands. Standard build, SDK and unit tests did not invoke Python. The combined check target and the hosted CLI test did. The Zig source archive included these files under the package's tests and tools paths, not as a runtime dependency.

## Acceptance gate

The migration changes test and maintenance engineering only; it does not add live provider access or change tool permissions. Compare against the previous owner default branch commit 78ec7fab4a87af439fd22bfdfc98758106ba9806. Its 229 CLI case names, platform conditions and observed results are the baseline: 222 pass and 7 skip on Windows; 226 pass and 3 skip on Ubuntu and macOS. An unchanged Zig unit test total is not evidence of parity with these executable cases.

1. Compile and run the actual Zig executable through the replacement harness, not solely through direct library calls. Give each case a new sandbox root and allowlisted environment.
2. Compare named cases and skip reasons on all three platforms. Preserve checks for behavior, expected failure paths, isolation and privacy; a placeholder with a matched name is not a port.
3. Preserve real Windows ConPTY and real POSIX PTY integration, including actual process exit before capture, a held-open slave, an independently replayed overflow/timeout/error case and restoration of reader blocking mode and terminal state. Exercise loopback provider, retries, cancellation, and EOF with bounded monotonic deadlines.
4. Keep the original Python suite enabled until native coverage matches or exceeds it. A Python-free combined check is only verified after running the exact candidate with fail-on-invocation shims and an explicit environment. The Node comparisons under separate parity targets remain independent references, not part of the ordinary build/test pipeline.
5. Verify source package and CLI entry points. No test binaries belong in the installed runtime. Do not loosen pinned-content or authentication boundaries.

Official Pi reference HEAD snapshot: c4798df6ca0ffbfddc40805e3e4deaa4afca28f4. The coding-agent, agent, AI and TUI package trees are byte-for-byte identical to the previously cited b008d46c1c1fd04c06ba26689613cc7a0b1c58ca; among top-level package trees only Chord changed. Fixture digests remain at their reviewed input pins; a newer upstream HEAD is not a reason to silently repin test data.

Full upstream Pi parity is a separate question. Native test tooling does not provide the TypeScript SDK or extension bridge, third-party package execution, production OAuth/login, universal provider/model support, or complete RPC/TUI behavior. Codec tests and synthetic local responses prove only those exercised behavior contracts. See the prior verification, integration and catalog reports for the exact product scope.


### Original named platform exceptions

| Not applicable on | Original case | Reason |
| --- | --- | --- |
| Windows | test_fullscreen_and_truecolor_are_interactive_only | PTY-backed terminal color test |
| Windows | test_fullscreen_editor_keyboard_history_paste_and_terminal_restore | PTY-backed native key editor |
| Windows | test_fullscreen_pty_already_exited_child_retains_last_bytes | POSIX PTY; Windows uses ConPTY |
| Windows | test_direct_rpc_shell_async_abort_does_not_store_cancelled_output | POSIX shell replaces itself with fixture sleep |
| Windows | test_optional_output_deadline | exec replaces sh with the test process on POSIX |
| Windows | test_dangling_parent_link_never_redirects_reads_or_edits | unprivileged Windows symlink creation is not portable |
| Windows | test_dangling_link_stops_variant_search_even_when_an_alternative_exists | unprivileged Windows symlink creation is not portable |
| Ubuntu and macOS | test_windows_fullscreen_console_uses_unicode_without_changing_code_pages | Windows ConPTY Unicode editor |
| Ubuntu and macOS | test_windows_normal_shell_child_telemetry_default_and_override | Windows shell child environment |
| Ubuntu and macOS | test_windows_drive_aliases_resolve_attachments_in_the_same_fixture | Windows drive aliases |

A Windows host older than build 17763 was separately excluded by the original ConPTY fixtures. This older Windows condition was not exercised by the Windows-latest matrix.

## First migration checkpoint (draft; no dependency cutover)

- At the first native Windows gate, 116 legacy cases and six new runner checks were executed: 115 passed, seven original-platform skips, zero failures. The suite drove actual ConPTY, offline Pi binaries and isolated IPv4 fixture servers. The Windows subprocess regression separately captured both streams, bounded closed and open pipe waits, and stopped overflow on stdout and stderr. This initial receipt does not qualify cases added since that build.
- The draft's 169/229 case IDs and assertions include the native port of eager and bounded terminal tail capture. All remaining original tests still run under the legacy driver. The three-platform CI comparison is deliberately partial and must not be used to justify any deletions by itself.
- Nine native maintainer projections verify the pinned inputs. For a fresh inert fixture directory, run `zig build tools -- verify-fixtures /path/to/pinned-inputs`. The checked inputs are files only, not executable upstream code. The previous Python commands are retained alongside during byte/semantic regeneration and cross-platform qualification.
- Zig 0.16.0 is the only compiler used for this migration. A normal build still installs only Pi. No production modules, package identity, credential store, or permissions have changed here.

## Full named test draft

The native test registry now contains all 229 named legacy cases and six infrastructure tests. GitHub running an exact comparison is required before any dependency changes. Previously hosted Linux and macOS ran 188/196 cases successfully on the 190-case subset (five portability or harness-field failures, three original platform skips), and Windows moved past startup but found Zig 0.16 does not implement Windows directory timestamp mutation. The next qualification uses native file attributes for exact Windows test times, keeps ANSI-colored TTY readiness, fixes fixture JSON and mixed JSON-RPC IDs, preserves the post-exit late-drain and read-only transport tests, and leaves the legacy runner enabled.

## Three-platform comparison before the cutover

[GitHub CI 49293268367](https://github.com/adybag14-cyber/pi-rust/actions/runs/49293268367) ran both drivers and an exact named-result comparison on commit [1b9c546](https://github.com/adybag14-cyber/pi-rust/tree/1b9c546a125f0daf3679150a57fc51a2c0f352fe). The logs retain each case ID and status, and the native comparator and a separate review of the raw logs found no differences:

| Hosted job | Legacy pass / skip / fail | Native pass / skip / fail | Original outcomes matched |
| --- | ---: | ---: | ---: |
| [Windows](https://github.com/adybag14-cyber/pi-rust/actions/runs/49293268367/job/151665943699) | 222 / 7 / 0 | 228 / 7 / 0 | 229 / 229 |
| [Ubuntu](https://github.com/adybag14-cyber/pi-rust/actions/runs/49293268367/job/151665944491) | 226 / 3 / 0 | 232 / 3 / 0 | 229 / 229 |
| [macOS](https://github.com/adybag14-cyber/pi-rust/actions/runs/49293268367/job/151665944312) | 226 / 3 / 0 | 232 / 3 / 0 | 229 / 229 |

The six additional native cases are not counted as replacements. They check final stdout/stderr, child timeout while pipes stay open and after they close, bounded output on either stream, a scripted CLI turn, and a clean provider environment. Tests above do not establish compatibility with an older Windows build.

The follow-up [upstream comparison](https://github.com/earendil-works/pi/compare/c4798df6ca0ffbfddc40805e3e4deaa4afca28f4...e50eeb26727a4c2b21e494f39373ebb72f3c4453) changed 170 files, all in the separate P4 applications, and did not change the four compared packages. The fixture pins do not need to move.

The eleven previous Python files are available in the [archived baseline tree](https://github.com/adybag14-cyber/pi-rust/tree/78ec7fab4a87af439fd22bfdfc98758106ba9806). For the new commands use `zig build tools -- --help`. The nine native projections checked all eleven pinned files in an isolated regeneration comparison. Eight families can write outputs; the CLI syntax inventory is independently checked against its pinned source. Reference sources are read as inert input files; the projections do not import or run Pi or NPM packages.

The follow-up [cutover PR](https://github.com/adybag14-cyber/pi-rust/pull/4/checks) runs `zig build check` with `python`, `python3`, and `py` shadowed by locally built Zig sentinels and runs the independent SDK consumer from a fresh source archive checked for Python files. The former replacement comparison remains available as `zig build tools -- compare-cli LEGACY_LOG NATIVE_LOG` against the historical logs; normal builds never invoke those original drivers.

### Fresh Windows generator receipt

Zig 0.16.0 compiled the final maintainer generator source in ReleaseSafe and executed it without Python. The observed generator SHA-256 was `a5a8a8c7db2df0c567becd60717dcea4a220de8afe809a04b623781701c43851`. `zig build tools -j1 -- verify-fixtures /path/to/pinned-inputs` passed all nine checks. A private scratch copy was then regenerated using each write-enabled command and revalidated. All eleven tracked files matched exactly, including the three updated generator-attribution comments; no other runtime source changes are in this migration. The normalization run checked 20,034 Unicode conformance cases, and grapheme projection checked 766.

```text
ba38286c4798866789416193fb333c1e82bf5db3f9b50254862a03a6be99ee98  tests/cli-options.json
f93a6c0512bc839f9f1085e3e2dcb2fe88e02108771c8792cdb00d1b97b4549e  tests/rpc-commands.json
eedbc317921a2aaf2f0e437c80e1f296fddaa056bcc867fd7010983a778b01fb  tests/edit-cases.json
4706c7b397d3c401a8d476ae325c318b11191290402a41d7e314b6c0322db4c4  src/coding_agent/prompt_cases.json
dec96823875bdaad005a5da80a8f676a6ed0998e671d283711b277afc45ffa72  src/coding_agent/model_reference_cases.json
6270526dfaaf71d08d89282686428b1d209600a06a0a1dc1e6e02681f59c185d  src/coding_agent/pi-models.json
17be0731bc6ef46baba4ab676b08af7fa56924a99eaea420788899e7542d55be  src/tui/model_word_data.zig
9cfc8847bcf7fe8f62b2ea9406b4c7c5ed37e992782af3ca56b56f4207d4a37b  src/tui/grapheme_data.zig
9843821f5c440bc1a7b31559203168c1cc395a3085796c3ee77f9d7a2f9e3671  src/tui/grapheme_cases.txt
e7a93b009565cfce55919a381437ac4db883e9da2126fa28b91d12732bc53d96  LICENSES/Unicode-3.0.txt
87cfd9331dbd4c78e7772258cd10ae8814fa422f4b6a56185d0dd857d78f9733  src/agent/normalization_data.zig
```

## Retained CLI case names

The native test catalogue keeps `tests/native/legacy-case-ids.txt`, the 229 original case names agreed by both drivers in the [three-OS differential](https://github.com/adybag14-cyber/pi-rust/actions/runs/49293268367) (source `1b9c546a125f0daf3679150a57fc51a2c0f352fe`). The runner validates their presence and the uniqueness of all IDs before any filter or case runs. Present does not imply available on every OS: the platform skip conditions and explanations above still apply. Additional cases may be added without changing this historical list.

## Verified native end state (15 December 2026)

The earlier draft checkpoints describe work in progress at those commits. The installed CLI and embeddable SDK were already Zig at the baseline. The completed cutover replaced the eleven Python test and maintenance files, including real Windows ConPTY and POSIX PTY fixtures, without dropping any of the [229 agreed historical case IDs](https://github.com/adybag14-cyber/pi-rust/actions/runs/49293268367). Normal `zig build check` and installed/archive use do not require Python or Node. Hosted checks block Python aliases; a separate guarded Windows run also checked Node aliases. The five independently runnable JavaScript reference oracles remain optional; their frozen fixtures also have [native Zig replay](https://github.com/adybag14-cyber/pi-rust/pull/15).

On [`a144c03d`](https://github.com/adybag14-cyber/pi-rust/commit/a144c03ddc8de948e5d82f7096b039cdc2b0645d), [the exact direct-main matrix](https://github.com/adybag14-cyber/pi-rust/actions/runs/49507735013) produced:

| Hosted platform | Zig unit tests | Named CLI pass / skip / fail |
| --- | ---: | ---: |
| Windows x86_64 | 295 / 295 | 257 / 7 / 0 |
| Ubuntu x86_64 | 294 / 295 | 261 / 3 / 0 |
| macOS ARM64 | 294 / 295 | 261 / 3 / 0 |

The 264 selected CLI cases retain the same platform-specific skip reasons above; the one existing Zig unit skip on Ubuntu and macOS is separate. The archive step stamped the exact source commit and freshly built and ran both native consumer programs on each platform, including [the independently authored public-SDK example](https://github.com/adybag14-cyber/pi-rust/pull/32). [`inspectJsonlTranscript`](https://github.com/adybag14-cyber/pi-rust/pull/33) in that example returns owned, presentation-filtered rows from explicitly supplied archive bytes and a chosen ancestry. That function opens no stored paths and sends nothing. Ordinary retained text can still be sensitive.

This is not release or full upstream parity certification. The TypeScript extension and package ecosystem, production provider/OAuth coverage, general MCP integration, and complete desktop/browser UI behavior remain separate.
