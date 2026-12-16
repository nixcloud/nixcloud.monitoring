{
  description = "nixcloud.monitoring: register monitoring rules with monitoring.nixcloud.io";

  # nixpkgs is only used by the checks; the module uses the pkgs of the system it is imported into
  # (inputs.nixcloud-monitoring.inputs.nixpkgs.follows = "nixpkgs")
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      # nixcloud.monitoring, see README.md
      nixosModules.nixcloud-monitoring = ./nixcloud.monitoring.nix;
      nixosModules.default = self.nixosModules.nixcloud-monitoring;

      # nix flake check
      checks = forAllSystems (pkgs: {
        eval = import ./tests/eval.nix { inherit pkgs; module = self.nixosModules.default; };
      });
    };
}
