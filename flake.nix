{
  description = "Development shell and mock tests for nic/monitors Noctalia plugin";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.lune
            pkgs.luau
          ];
        };
      });

      checks = forAllSystems (pkgs: {
        tests = pkgs.runCommand "noctalia-monitor-manager-tests" {
          nativeBuildInputs = [ pkgs.lune ];
        } ''
          cd ${self}
          lune run tests/run.luau
          touch "$out"
        '';
      });
    };
}
