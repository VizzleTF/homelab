# Guest of nodes/ops/claude-vm/host.nix: runs the Claude Code Remote Control server.
# Update: nixos-rebuild switch --flake .#claude --target-host root@claude
{ lib, pkgs, ownerKeys, ... }:

let
  # writes go through a separate command, plain `bao` stays read-only
  baoAdmin = pkgs.writeShellScriptBin "bao-admin" ''
    BAO_TOKEN=$(<"$HOME/.vault-token-admin") exec ${lib.getExe pkgs.openbao} "$@"
  '';
in
{
  networking.hostName = "claude";
  time.timeZone = "Asia/Nicosia";
  zramSwap.enable = true;
  services.qemuGuest.enable = true;
  boot.kernelParams = [ "console=ttyS0" ];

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
  users.users = {
    root.openssh.authorizedKeys.keys = ownerKeys;
    claude = {
      isNormalUser = true;
      uid = 1000;
      openssh.authorizedKeys.keys = ownerKeys;
    };
  };

  # sessions reach the internet, DNS, Forgejo, the gateways, the Kubernetes API and the
  # hosts they operate; the rest of the private ranges, work networks included, is closed
  networking.nftables = {
    enable = true;
    tables.sessions = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          meta skuid != 1000 accept
          oifname "lo" accept
          ct state established,related accept
          ip daddr 10.11.12.1 meta l4proto { tcp, udp } th dport 53 accept
          ip daddr { 10.11.11.153, 10.11.10.138, 10.11.10.139 } tcp dport 443 accept
          ip daddr 10.11.11.100 tcp dport 6443 accept
          ip daddr { 10.11.11.101-10.11.11.103, 10.11.11.111 } tcp dport 50000 accept comment "Talos API"
          ip daddr { 10.11.11.153, 10.11.12.1 } tcp dport 22 accept comment "ops, router"
          ip daddr 10.11.12.237 tcp dport { 22, 443 } accept comment "NAS"
          ip daddr 10.11.12.160 tcp dport 80 accept comment "Home Assistant"
          ip daddr 10.11.13.118 tcp dport 2222 accept comment "Yandex Station"
          ip daddr { 10.0.0.0/8, 100.64.0.0/10, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16 } reject
          meta nfproto ipv6 reject
        }
      '';
    };
  };

  # scraped by the cluster vmagent (job claude-vm), alerts in vmrule-claude-vm.yaml
  services.prometheus.exporters.node = {
    enable = true;
    enabledCollectors = [ "systemd" ];
    openFirewall = true;
  };

  environment.variables = {
    BAO_ADDR = "https://openbao.example.com";
    BAO_PATH = "homelab/claude-vm/forgejo"; # scripts/forgejo-pr.sh
  };

  # the periodic tokens (openbao-policy*.hcl) die after 32 days without a renewal
  systemd.services.openbao-token-renew = {
    startAt = "weekly";
    environment.BAO_ADDR = "https://openbao.example.com";
    serviceConfig = {
      Type = "oneshot";
      User = "claude";
      ExecStart = [
        "${lib.getExe pkgs.openbao} token renew -format=table"
        "${lib.getExe baoAdmin} token renew -format=table"
      ];
      StandardOutput = "null";
    };
  };
  systemd.timers.openbao-token-renew.timerConfig.Persistent = true;

  # Obsidian vault without Obsidian. The version must match the plugin on the other devices.
  # settings.json (CouchDB login, E2E passphrase) is written by hand; without it nothing starts.
  virtualisation.oci-containers.containers.livesync = {
    image = "ghcr.io/vrtmrz/livesync-cli:0.25.79-cli@sha256:1ad0263504908f7227436aa0793db5c2298663332c56616bfd7c2eda69ad65a5";
    user = "1000:100";
    volumes = [
      "/var/lib/livesync:/data"
      "/home/claude/obsidian:/vault"
    ];
    cmd = [ "--settings" "/data/settings.json" "--vault" "/vault" "daemon" ];
    extraOptions = [ "--network=host" ];
  };
  systemd.services.podman-livesync = {
    # `ready` is created after the first pull was compared with another device
    unitConfig = {
      ConditionPathExists = "/var/lib/livesync/ready";
      StartLimitIntervalSec = 0;
    };
    serviceConfig = {
      # after a power cut the daemon exits until CouchDB in the cluster is up
      Restart = lib.mkForce "always";
      RestartSec = 30;
    };
  };
  systemd.tmpfiles.rules = [
    "d /var/lib/livesync 0700 claude users -"
    "d /home/claude/obsidian 0700 claude users -"
  ];

  environment.systemPackages = with pkgs; [
    age
    baoAdmin
    chezmoi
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
    talosctl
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
      BAO_ADDR = "https://openbao.example.com";
      BAO_PATH = "homelab/claude-vm/forgejo";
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
      MemoryHigh = "7G";
    };
  };

  system.stateVersion = "26.11";
}
