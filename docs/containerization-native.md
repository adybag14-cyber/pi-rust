# Native offline container

This is a Linux x86-64 source build of the native Zig `pi` executable. The
runtime is a non-root `scratch` image with no shell, package manager, toolchain,
workspace bind mount, or bundled credentials. The image defaults to `--help`
and sets `PI_OFFLINE=1`; use the container network boundary as well.

## Build from a clean checkout

Use a recent local Docker/BuildKit linux/amd64 builder. Pre-stage the
[official Zig 0.16.0 linux/amd64 archive](https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz)
in the repository root under its exact name. The recipe checks the archive
against the published [Zig release index](https://ziglang.org/download/index.json)
before extraction or execution. Leave the build context unchanged during the build.

The build stage pins the Docker Official Debian
[linux/amd64 manifest](https://hub.docker.com/layers/library/debian/bookworm-slim/images/sha256-89752e4ca018819124905ecbc6990f385c0e2aab3b7cf7ccb104d7ad3fc5ab5b)
by digest, not by tag. It uses the stock `zig build` install graph targeting
`x86_64-linux-musl`. The build steps have no network; there is no package-manager
install. A fresh builder may still fetch that pinned base image. To build without
registry access, make the exact base available to that builder beforehand and
keep its own egress disabled; the Docker build network option alone governs `RUN`.

```sh
docker build --platform linux/amd64 --pull=false --network=none \
  -f Dockerfile.pi-zig -t pi-zig:offline .
```

The Dockerfile-specific context filter omits `.git`, root dotfiles and other
inputs outside the listed source trees. Use a clean checkout without extra
local data under those trees. No downloaded Zig files belong in a commit.

## Offline smoke controls

Do not pass provider keys, forward an SSH agent or Docker socket, or mount a
host workspace or Pi profile for these controls. No `-i` or `-t` is needed.

**`container-default-help`** reports the native Pi help without starting a
session. The image metadata declares user `65532:65532`.

```sh
docker run --rm --pull=never --network=none --read-only --cap-drop=ALL \
  --security-opt=no-new-privileges=true pi-zig:offline
```

**`container-scripted-print-offline`** succeeds with exactly one fictional
answer, `Hello from the Pi Zig container.` (plus its line ending):

```sh
docker run --rm --pull=never --network=none --read-only --cap-drop=ALL \
  --security-opt=no-new-privileges=true pi-zig:offline \
  --no-approve --no-tools --no-session --no-mcp --no-context-files \
  --no-prompt-templates --no-skills --no-themes \
  --mock-script /opt/pi-zig/answers.json -p "Container smoke fixture"
```

**`container-offline-without-script-refuses`** omits only `--mock-script`
and its operand from the previous example. Expect nonzero status and
`ExpectedMockScript` on stderr, with no answer and no provider request.

This does not deploy an online service, managed sandbox, proxy or extension
runtime. `PI_OFFLINE` selects scripted inference, not a security sandbox;
the examples also explicitly disable tools, mounts and external networking.
