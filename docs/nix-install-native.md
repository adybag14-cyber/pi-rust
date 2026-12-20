# Install Pi Zig with Nix on Linux

This flake defines `x86_64-linux` and `aarch64-linux` targets for building
the native `pi` executable from this checkout. The hosted check covers only
Linux x86_64, not a native ARM64 run or a separate installer. The flake
installs neither the upstream Node/TypeScript package nor a prebuilt Pi binary.

Use Nix with flakes enabled and a clean checkout that includes `flake.nix`
and `flake.lock`. The single Nixpkgs source is the immutable NixOS release
identified in the lock. Its NAR hash is the one published in the
[Nix 2.35.6 lock](https://github.com/NixOS/nix/blob/4c9c2490ff10c6fc30f9675273af989569cf37da/flake.lock).
The build-only Zig 0.16.0 archives are checked against the
[official Zig release index](https://ziglang.org/download/index.json).
The stock `zig build` install has no Zig package downloads. A cold Nix
build can still need the locked input, Zig archive and Nix build dependencies;
the scripted Pi invocation below does not require network or credentials.

## Build and run

```sh
nix flake metadata --no-update-lock-file .
nix build --no-update-lock-file --no-link .#pi
nix run --no-update-lock-file .#pi -- --version
```

The `nix-locked-native-pi-version` smoke control checks that metadata and
build need no lock rewrite, and the last command prints
`pi (pi-zig) coding agent 0.2.0`.

## Install into an isolated profile and try it offline

The following does not modify your default Nix or Pi profile.

```sh
work=$(mktemp -d)
mkdir "$work/home" "$work/agent" "$work/cwd"
nix profile add --no-update-lock-file --profile "$work/profile" .#pi
printf '%s\n' '[{"content":"Hello from the Pi Zig Nix profile."}]' > "$work/answers.json"
reply=$(
  cd "$work/cwd" &&
  env -i HOME="$work/home" NO_COLOR=1 "$work/profile/bin/pi" \
    --agent-dir "$work/agent" --offline --no-approve --no-tools --no-session \
    --no-mcp --no-context-files --no-prompt-templates --no-skills --no-themes \
    --mock-script "$work/answers.json" -p "Native Nix smoke fixture"
)
test "$reply" = "Hello from the Pi Zig Nix profile."
```

`nix-profile-scripted-offline` checks an actual installed `bin/pi` and a
single fictional response. `nix-profile-offline-refuses-without-script`
uses the same isolated invocation without `--mock-script` and its value:
expect `ExpectedMockScript` on stderr, nonzero status, and no answer.
`--offline` selects a scripted provider, not an OS sandbox. No credentials,
tool access, trusted project resources, or session persistence are used
in these examples.
