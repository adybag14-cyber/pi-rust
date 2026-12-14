# Pi Zig: offline model discovery, 14 December 2026

This is a follow-up to the [native integration](pi-zig-integration-20261214.md).
It adds discovery and reference diagnostics. It does **not** add a login,
change which model is selected for a prompt, or test entitlement to any model.

## Scope and contract

- **Search:** the existing literal filter remains the default. The explicit
  `--model-search list|selector|scope` views and fullscreen pickers search
  inert descriptors. Unknown capabilities remain unknown. Ranked choices
  retain indices into the original catalog; labels do not become model IDs.
- **Resolve:** `--explain-model` is a native diagnostic, not an upstream CLI
  spelling. In JSON mode it reports `resolved`, `ambiguous` or `not-found`
  without emitting endpoints or repeating an unknown query. A known
  provider on a miss is not permission to create a fallback model.
- **Embed:** `searchModels`, `distinctModelName` and `resolveModelReference`
  work without a client. The resolver can use caller-supplied provider
  preferences to disambiguate. It neither reads credentials nor supplies
  any. See [the consumer](../examples/embedded.zig) and [options](../README.md#explain-a-model-reference-without-running-it).
- **Regression:** a suffix such as `:high` must not partially match
  another model's tag. A first test run exposed that mistake with a
  catalog containing `foo:high`. The fix still allows a whole literal
  ID to win before parsing suffixes. Other checks cover provider names
  containing slashes, unknown targets, non-ASCII boundaries, duplicate
  IDs after lowercasing, failed allocations and conflicting CLI modes.

## Reference checks

[Pi source](https://github.com/earendil-works/pi/tree/b008d46c1c1fd04c06ba26689613cc7a0b1c58ca) is a comparison input, not a runtime dependency.
At 08:51 UTC the [then-current Pi commit](https://github.com/earendil-works/pi/tree/eb3cdcda99ff8ff9dccc8aebb8a6c3ce00b93fe4)
had the same Git trees for `packages/{agent,ai,coding-agent,tui}`.
No changes from the separate Chord package were imported.

[The projection script](../tools/project_model_references.py) verifies
eight LF-normalized source hashes and extracts **22 descriptors and 38
cases** from [the upstream test](https://github.com/earendil-works/pi/blob/b008d46c1c1fd04c06ba26689613cc7a0b1c58ca/packages/coding-agent/test/model-resolver.test.ts).
Each case ran in both catalog orders. That is 76 checks of 38 expectations,
not 76 independent upstream fixtures. A separate local negative check
changed each pinned input in memory; all eight changes were rejected.
No TypeScript or third-party agent was executed.

[The offline JavaScript oracle](../tests/model_reference.mjs) is a
separate implementation using Node's Unicode 17.0 data. It checked 384
inputs in three styles (1,152 searches), 2,304 names and a digest of
classification and isolated lowercase mappings across 1,112,064 Unicode
scalars. This is neither live Pi execution nor proof of complete Unicode
equivalence. Matching preserves scalar boundaries; deterministic byte
ordering is not locale-aware collation. The local inventory is bounded.
Full upstream authentication, provider selection, plugin execution and
terminal equivalence remain out of scope.

## Executed checks

Tested code: [9b3f7f7](https://github.com/adybag14-cyber/pi-rust/commit/9b3f7f7059722277d1f881b620d8090890bc4ec2), based on [fa78178](https://github.com/adybag14-cyber/pi-rust/commit/fa78178255f84efdf4afdd3ced7d88dc6d729553).
The [hosted matrix](https://github.com/adybag14-cyber/pi-rust/actions/runs/49237261825) checked the integration
candidate `ba4258f45c6c81a91e6de3b5c4f05f4b5f6ff9ed`, with the same Git tree as that code.
Numbers are **passed / collected** per run. Unrun cases were platform
skips, not passes.

| Execution | Zig | CLI |
| --- | ---: | ---: |
| Local Windows x64: Debug, ReleaseSafe, ReleaseFast, ReleaseSmall (each) | 243 / 243 | 221 / 227 |
| Hosted Windows | 243 / 243 | 221 / 227 |
| Hosted Ubuntu | 242 / 243 | 224 / 227 |
| Hosted macOS | 242 / 243 | 224 / 227 |

The Windows Debug run additionally included six suites for normalization,
paths, edits, graphemes, prompt projection and model discovery. Some
targets import the same tests; the table does not double-count them.
The SDK example ran through a local path dependency and through an
isolated package made by `git archive` and `zig fetch --save-exact`.
All 122 packaged blobs matched the code commit, excluding exactly the
two GitHub workflows and `.gitignore`. Package identity for that source
snapshot only: `pi_zig-0.2.0-MfL0e74EIQDOIlb6NlBwWw99blW2f7xR2vp0W0NCBSD3`. Later changes to packaged documentation change it.

ReleaseSafe cross-builds produced PE32+, ELF64 and 64-bit Mach-O binaries
for both x86_64 and aarch64. Architecture and executable headers were
checked for all six. Only the Windows x86_64 build was executed locally:
version, offline read-range, ranked inventory and reference diagnostics.
The non-Windows runs in the table are hosted CI, not local WSL or execution
of those cross-built binaries. No release was published.

## Reproduction

Use Zig 0.16.0, Python 3.11+ and Node with Unicode 17.0. Paths below
refer to the pinned Pi checkout and Unicode 17 UCD inputs, not credentials.
See the [prior verification](pi-zig-integration-20261214.md) for the
normalization fixtures. All provider fixtures here are local.

```sh
python -I -B tools/project_model_references.py --check ../pi
python -I -B tools/project_model_words.py --check ../unicode17
zig build check test-normalization test-path-parity test-edit-parity \
  -Dnormalization-cases=../unicode17/NormalizationTest.txt \
  test-grapheme-parity test-projection-parity test-model-parity -j1 --summary all
zig build check -Doptimize=ReleaseSafe -j1 --summary all
zig build check -Doptimize=ReleaseFast -j1 --summary all
zig build check -Doptimize=ReleaseSmall -j1 --summary all
(cd examples/consumer && zig build -j1 --summary all)
```

For a cross-build, use a separate prefix for each target, for example:
`zig build -j1 -Doptimize=ReleaseSafe -Dtarget=aarch64-linux-gnu --prefix out/linux-arm64`.
