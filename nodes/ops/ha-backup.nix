# Home Assistant writes its own encrypted backup to the NAS share ha_backup at 04:30;
# this ships the archives to OVH. The archive key lives in Home Assistant and must be
# kept elsewhere too: without it no copy can be restored.
# Runbook: obsidian/111 Memory/Home Assistant.md
{ pkgs, ... }:

{
  systemd.services.ha-backup-offsite = {
    description = "Ship Home Assistant backups from the NAS to OVH";
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      EnvironmentFile = [
        # OVH key and rclone crypt passwords
        "/var/lib/secrets/etcd-snapshot.env"
        # RCLONE_CONFIG_NAS_USER, RCLONE_CONFIG_NAS_PASS (rclone-obscured),
        # source OpenBao homelab/home-assistant/synology
        "/var/lib/secrets/ha-backup.env"
      ];
    };
    environment = {
      # rclone lsjson prints local time with an offset, jq parses only Z
      TZ = "UTC";
      RCLONE_CONFIG_NAS_TYPE = "smb";
      RCLONE_CONFIG_NAS_HOST = "10.11.12.237";
      # Same remote as etcd-snapshot.nix
      RCLONE_CONFIG_OVHCRYPT_TYPE = "crypt";
      RCLONE_CONFIG_OVHCRYPT_REMOTE = "ovh:offsite-homelab/crypt";
      RCLONE_CONFIG_OVHCRYPT_FILENAME_ENCRYPTION = "off";
      RCLONE_CONFIG_OVHCRYPT_DIRECTORY_NAME_ENCRYPTION = "false";
    };
    path = [
      pkgs.rclone
      pkgs.coreutils
      pkgs.gnused
      pkgs.jq
    ];
    script = ''
      set -euo pipefail

      # Alerts: vmrule-ops-node.yaml. The timestamp is the age of the newest archive, not of
      # this run: Home Assistant that stops making backups goes stale as well.
      prom=/var/lib/node-exporter/textfile/ha-backup-offsite.prom
      declare -A OK TS
      for t in nas ovh; do
        OK[$t]=0
        TS[$t]=$(sed -n "s/^homelab_ops_backup_timestamp{backup=\"ha-backup-offsite\",target=\"$t\"} //p" "$prom" 2>/dev/null || true)
        TS[$t]=''${TS[$t]:-0}
      done
      write_prom() {
        for t in nas ovh; do
          echo "homelab_ops_backup_success{backup=\"ha-backup-offsite\",target=\"$t\"} ''${OK[$t]}"
          echo "homelab_ops_backup_timestamp{backup=\"ha-backup-offsite\",target=\"$t\"} ''${TS[$t]}"
        done > "$prom.tmp" && mv "$prom.tmp" "$prom"
      }
      trap write_prom EXIT

      src=nas:ha_backup
      dst=ovhcrypt:home-assistant

      newest() {
        rclone lsjson --files-only --include '*.tar' "$1" \
          | jq -er 'map(.ModTime | sub("\\.[0-9]+"; "") | fromdateiso8601) | max // error("no archives")'
      }

      TS[nas]=$(newest "$src")
      OK[nas]=1

      # min-age: skip an archive that is still being written
      rclone copy --include '*.tar' --min-age 5m "$src" "$dst"
      TS[ovh]=$(newest "$dst")
      OK[ovh]=1

      # Prune only while new archives arrive, else a silent stop would empty OVH in 30 days
      if [ "$(( $(date +%s) - TS[ovh] ))" -lt 172800 ]; then
        rclone delete --include '*.tar' --min-age 30d "$dst"
      fi
      rclone size "$dst"
    '';
  };

  systemd.timers.ha-backup-offsite = {
    description = "Daily off-site copy of the Home Assistant backup";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Node-local time; Home Assistant writes at 04:30.
      OnCalendar = "05:15";
      Persistent = true;
      RandomizedDelaySec = "5m";
    };
  };
}
