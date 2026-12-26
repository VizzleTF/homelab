# Guest of nodes/ops/claude-vm/host.nix: runs the Claude Code Remote Control server.
# Update: nixos-rebuild switch --flake .#claude --target-host root@claude
{ lib, pkgs, ... }:

{
  networking.hostName = "claude";
  time.timeZone = "Asia/Nicosia";
  zramSwap.enable = true;
  services.qemuGuest.enable = true;

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
    };
  };

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];
  nixpkgs.config.allowUnfreePredicate = p: lib.getName p == "claude-code";

  # no wheel: sessions run commands as this user
  users.users.claude.isNormalUser = true;

  environment.systemPackages = with pkgs; [
    claude-code
    gh
    git
    gnumake
    jq
    kubectl
    kubernetes-helm
    openbao
    python3
    ripgrep
    yq-go
  ];

  # Before the first start, as claude: clone homelab, run `claude auth login`, then
  # `claude remote-control` once in the clone to accept trust and the Remote Control prompt.
  # The sign-in expires: `claude auth status --text`.
  systemd.services.claude-remote-control = {
    description = "Claude Code Remote Control server";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    unitConfig = {
      ConditionPathExists = "/home/claude/.claude/.credentials.json";
      StartLimitIntervalSec = 0;
    };
    path = [
      "/run/wrappers"
      "/run/current-system/sw"
    ];
    environment = {
      DISABLE_AUTOUPDATER = "1";
      KUBECONFIG = "/home/claude/.kube/config";
    };
    serviceConfig = {
      User = "claude";
      WorkingDirectory = "/home/claude/homelab";
      ExecStart = "${lib.getExe pkgs.claude-code} remote-control --name claude-vm --spawn worktree --capacity 4";
      # the server exits after ~10 minutes without network
      Restart = "always";
      RestartSec = 30;
      MemoryHigh = "5G";
    };
  };

  system.stateVersion = "26.11";
}
