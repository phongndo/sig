{
  description = "Sig • programmable audio workstation";
  inputs.nixpkgs.url = "https://flakehub.com/f/DeterminateSystems/nixpkgs-weekly/0.1";

  outputs =
    { nixpkgs, self }:
    let
      each = nixpkgs.lib.genAttrs [
        "aarch64-darwin"
        "x86_64-linux"
        "aarch64-linux"
      ];
      pkgs = system: nixpkgs.legacyPackages.${system};
    in
    {
      packages = each (
        system:
        {
          default = (pkgs system).callPackage ./nix/package.nix { };
        }
        // nixpkgs.lib.optionalAttrs (system == "x86_64-linux") {
          linux-release = (pkgs system).callPackage ./nix/release-linux.nix { };
        }
      );
      checks = each (system: {
        inherit (self.packages.${system}) default;
      });
      devShells = each (system: {
        default = (pkgs system).callPackage ./nix/devshell.nix { };
        quality = (pkgs system).callPackage ./nix/quality.nix { };
        windows = (pkgs system).callPackage ./nix/windows.nix { };
      });
    };
}
