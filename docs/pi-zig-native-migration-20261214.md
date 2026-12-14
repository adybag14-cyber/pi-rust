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
