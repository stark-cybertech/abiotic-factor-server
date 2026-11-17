{
  description = "NixOS module for the Abiotic Factor dedicated server OCI image";

  # Optional extra for NixOS users. The product is the Docker image;
  # nothing outside nix/, flake.nix and flake.lock needs Nix.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux"; # the image is amd64-only
      pkgs = nixpkgs.legacyPackages.${system};
    in
    {
      nixosModules.default = import ./nix/module.nix;
      nixosModules.abiotic-factor = self.nixosModules.default;

      checks.${system}.module-eval = import ./nix/tests/eval.nix {
        inherit pkgs;
        inherit (nixpkgs) lib;
        inherit (nixpkgs.lib) nixosSystem;
        module = self.nixosModules.default;
      };

      formatter.${system} = pkgs.nixfmt;
    };
}
