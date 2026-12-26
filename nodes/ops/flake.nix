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
    {
      self,
      nixpkgs,
      disko,
      ...
    }:
    {
      nixosConfigurations.claude = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs.ownerKeys =
          self.nixosConfigurations.ops.config.users.users.ivan.openssh.authorizedKeys.keys;
        modules = [
          ./claude-vm/guest.nix
          # virtio drivers in the initrd
          "${nixpkgs}/nixos/modules/profiles/qemu-guest.nix"
          # the disk layout of the image, kept for later nixos-rebuild runs
          "${nixpkgs}/nixos/modules/virtualisation/disk-image.nix"
          {
            image.format = "qcow2";
            image.efiSupport = true;
          }
        ];
      };

      nixosConfigurations.ops = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs.claudeImage = self.nixosConfigurations.claude.config.system.build.image;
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
          ./home-assistant.nix
          ./ha-backup.nix
          ./claude-vm/host.nix
        ];
      };
    };
}
