{
  description = "ops — out-of-cluster host for the GitOps source of truth";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { nixpkgs, disko, ... }:
    {
      nixosConfigurations.ops = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          disko.nixosModules.disko
          ./disko.nix
          ./configuration.nix
          ./forgejo.nix
          ./forgejo-backup.nix
          ./etcd-snapshot.nix
          ./watchdog.nix
          ./netbird.nix
          ./metrics.nix
          ./runner.nix
          ./wazuh.nix
          ./home-assistant.nix
          ./ha-backup.nix
        ];
      };
    };
}
