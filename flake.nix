{
  description = "Compressed, app-aware memory and a fast start for NixOS on a slow drive";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      kernelPackages = pkgs.linuxPackages_latest;
    in
    {
      nixosModules = {
        memory = ./modules/memory.nix; # ram-tender, ram-recorder, make-room, ram, launch-time
        core = ./modules/core.nix; # needs the recordings of `memory`
        default.imports = [ ./modules/memory.nix ./modules/core.nix ];
      };

      # nix flake check -L
      checks.x86_64-linux = {
        memory = import ./tests/memory.nix { inherit pkgs kernelPackages; };
        core = import ./tests/core.nix { inherit pkgs kernelPackages; };
        lists = pkgs.runCommandCC "ram-core-lists" { nativeBuildInputs = [ pkgs.gawk ]; } ''
          $CC -O2 -Wall -Werror ${./tools/ram-core.c} -o ram-core -lpthread
          bash ${./tests/ram-core.sh} ./ram-core ${./tools/ram-core-learn.sh}
          touch $out
        '';
      };
    };
}
