{
  description = "Native Pi Zig coding agent for Linux";

  inputs.nixpkgs.url = "https://releases.nixos.org/nixos/26.05/nixos-26.05.13164.6f06d204d8f2/nixexprs.tar.xz";

  outputs = { self, nixpkgs }:
    let
      zigVersion = "0.16.0";
      toolchains = {
        aarch64-linux = {
          target = "aarch64-linux-musl";
          url = "https://ziglang.org/download/0.16.0/zig-aarch64-linux-0.16.0.tar.xz";
          hash = "sha256-6ksJv7IuxvbGzqxXq2PvtrRuF6sI0h9p86SLOOFTTxc=";
        };
        x86_64-linux = {
          target = "x86_64-linux-musl";
          url = "https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz";
          hash = "sha256-cOSWZKdDdLSLUebz/fv0N/Y5XUJQkFBYi9SavlK6PQA=";
        };
      };
      systems = builtins.attrNames toolchains;
      forSystems = nixpkgs.lib.genAttrs systems;

      package = system:
        let
          pkgs = import nixpkgs { inherit system; };
          toolchain = toolchains.${system};
          zigArchive = pkgs.fetchurl {
            inherit (toolchain) url hash;
          };
        in
        pkgs.stdenvNoCC.mkDerivation {
          pname = "pi-zig";
          version = "0.2.0";
          src = pkgs.lib.fileset.toSource {
            root = ./.;
            fileset = pkgs.lib.fileset.unions [
              ./build.zig
              ./build.zig.zon
              ./src
              ./tests
              ./tools
              ./examples
              ./docs
              ./LICENSES
              ./README.md
            ];
          };
          nativeBuildInputs = [ pkgs.gnutar pkgs.xz ];
          strictDeps = true;
          dontConfigure = true;
          dontStrip = true;

          buildPhase = ''
            runHook preBuild
            export HOME="$TMPDIR/pi-home"
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
            export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"
            mkdir -p "$HOME" "$TMPDIR/zig"
            tar --extract --xz --file="${zigArchive}" --directory="$TMPDIR/zig" --strip-components=1
            zig="$TMPDIR/zig/zig"
            test "$("$zig" version)" = "${zigVersion}"
            "$zig" build -Dtarget=${toolchain.target} -Doptimize=ReleaseSafe -j1
            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall
            install -Dm755 zig-out/bin/pi "$out/bin/pi"
            mkdir -p "$out/share/licenses/pi-zig"
            cp -R LICENSES/. "$out/share/licenses/pi-zig/"
            runHook postInstall
          '';

          meta = {
            description = "Native Zig coding agent";
            mainProgram = "pi";
            platforms = systems;
          };
        };
    in
    {
      packages = forSystems (system: {
        pi = package system;
        default = self.packages.${system}.pi;
      });

      apps = forSystems (system: {
        pi = {
          type = "app";
          program = "${self.packages.${system}.pi}/bin/pi";
        };
        default = self.apps.${system}.pi;
      });
    };
}
