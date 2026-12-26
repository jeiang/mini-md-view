{
  description = "mdv, a Markdown viewer for macOS";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [ "aarch64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      # build.zig.zon holds the one version number.
      version = builtins.head (
        builtins.match ".*\\.version = \"([^\"]+)\".*" (builtins.readFile ./build.zig.zon)
      );
      # The Zig packages from build.zig.zon: tree-sitter and its grammars. Update the hash when
      # the dependencies change. The default fetch skips the lazy dependencies of the packages,
      # which the build does not use.
      depsFor =
        pkgs:
        pkgs.stdenvNoCC.mkDerivation {
          name = "mdv-zig-deps";
          src = self;
          nativeBuildInputs = [ pkgs.zig ];
          dontConfigure = true;
          dontFixup = true;
          buildPhase = ''
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
            zig build --fetch
          '';
          installPhase = "cp -r zig-pkg $out";
          outputHashMode = "recursive";
          outputHashAlgo = "sha256";
          outputHash = "sha256-i1QSK8OKyUu/Oj16cLTBph5NQ8m6Cwnj6HjeZlRZYNs=";
        };
    in
    {
      packages = forAllSystems (pkgs: rec {
        mdv = pkgs.stdenv.mkDerivation {
          pname = "mdv";
          inherit version;
          src = self;
          nativeBuildInputs = [ pkgs.zig.hook ];
          preBuild = ''
            cp -r ${depsFor pkgs} zig-pkg
            chmod -R u+w zig-pkg
            # Zig adds an rpath for every library path in it, which would keep LLVM in the closure.
            unset NIX_LDFLAGS
          '';
          # AppKit enables Liquid Glass only for binaries linked against the macOS 26 SDK or newer.
          buildInputs = [ pkgs.apple-sdk_27 ];
          # nix-darwin links applications from $out/Applications.
          postInstall = ''
            mkdir -p $out/Applications
            mv $out/mdv.app $out/Applications/
          '';
          meta = {
            license = nixpkgs.lib.licenses.mit;
            mainProgram = "mdv";
          };
        };
        default = mdv;
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.zig
            pkgs.zls
          ];
          # AppKit enables Liquid Glass only for binaries linked against the macOS 26 SDK or newer.
          buildInputs = [ pkgs.apple-sdk_27 ];
        };
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}
