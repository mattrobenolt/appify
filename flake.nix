{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
    };
  };

  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; } {
      # appify builds macOS bundles and shells out to xcodebuild. The
      # baskingspot toolchain only publishes aarch64-darwin binaries, which is
      # also the only architecture the release ships.
      systems = [ "aarch64-darwin" ];

      perSystem =
        { system, ... }:
        let
          pkgs = import inputs.nixpkgs {
            inherit system;
            overlays = [ inputs.baskingspot.overlays.default ];
          };
        in
        {
          formatter = pkgs.nixfmt-tree;

          devShells.default = pkgs.mkShellNoCC {
            packages = with pkgs; [
              (zig-bin.fromBuildZon ./build.zig.zon).complete
              gnutar
              just
              goreleaser
              pinact
            ];

            shellHook = ''
              export PATH="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin:$PATH"
            '';
          };
        };
    };
}
