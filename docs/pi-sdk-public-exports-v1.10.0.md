# Pi SDK entry points: v1.10.0

This [symbol index](pi-sdk-public-exports-v1.10.0.csv) maps the two named-export entry points below to related areas of the [frozen checklist](pi-zig-feature-checklist-20261215.csv). It is a navigation aid, not another completion denominator. The same feature can have many symbols, and many of these APIs have no direct native equivalent.

| Index | Export clauses | Source modules | Type-only | Ordinary | Total |
| --- | ---: | ---: | ---: | ---: | ---: |
| [coding-agent](https://github.com/earendil-works/pi/blob/23b38e60d3506a7fefc2b31db65e680f4d7a8350/packages/coding-agent/src/index.ts) | 44 | 41 | 315 | 158 | 473 |
| [tui](https://github.com/earendil-works/pi/blob/23b38e60d3506a7fefc2b31db65e680f4d7a8350/packages/tui/src/index.ts) | 37 | 37 | 87 | 97 | 184 |
| **Total by entry point** | 81 | 78 | 402 | 255 | 657 |

## Reading the file

- Each row identifies one name as exported from its own index. Read the source column relative to [the pinned Pi revision](https://github.com/earendil-works/pi/tree/23b38e60d3506a7fefc2b31db65e680f4d7a8350). The origin column preserves the module specifier, including the external dependency in the TUI index. A reference lists a related area, not a claim of API or behavior equivalence.
- Type-only means the declaration or individual specifier explicitly uses the TypeScript type modifier. Ordinary means it does not; this does not certify a runtime value or a compatible Zig type. No linker, dynamic loader or declaration generator was invoked.
- The native facade exposes a different interface. Matching a simple name such as Input or Image in Zig is insufficient: an input record is not a text field, and an attachment is not a display component.
- The agent and AI index files use wildcard re-exports and are not counted. This inventory does not count methods, deep imports, external package internals or any development-branch additions. The [behavior checklist](pi-zig-feature-checklist-20261215.csv) covers protocols, CLI and key workflows separately.

## Reproduction

At the pinned revision read both source indexes, enumerate each named re-export in source order and retain its exact line. Check the complete file for unparsed clauses, duplicated public names and aliases. Verify all relative origin paths exist in the same revision. The recorded inputs are Git blob IDs, not commit hashes.

- `packages/coding-agent/src/index.ts`: `bdf46907fc7540f6406e2f86efb9da73b9ea0cd3`
- `packages/tui/src/index.ts`: `c3d6a26ce10d54a88a4e0ddf8fc2a49208c394c2`
