# Forgejo dump (db, repos, lfs, package metadata) -> restic in Garage and OVH;
# plus a push mirror to NAS Gitea. Package blobs are in the NAS bucket forgejo-packages,
# not in the dump: forgejo-packages-offsite mirrors that bucket to OVH.
# Recovery runbook: obsidian/113 Backups/Forgejo Recovery.md
{ config, lib, pkgs, ... }:

{
  services.forgejo.dump = {
    enable = true;
    type = "tar.zst";
    interval = "01:30";
  };

  # the module has no option for extra flags; package blobs would add ~4.7 GB a day
  systemd.services.forgejo-dump.serviceConfig.ExecStart =
    lib.mkForce "${lib.getExe config.services.forgejo.package} dump --type tar.zst --skip-package-data";

  systemd.services.forgejo-dump-offsite = {
    description = "Ship the latest Forgejo dump to Garage and OVH";
    after = [ "forgejo-dump.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      EnvironmentFile = "/var/lib/secrets/forgejo-backup.env";
    };
    path = [
      pkgs.restic
      pkgs.coreutils
      pkgs.findutils
      pkgs.gnused
    ];
    script = ''
      set -euo pipefail

      # Per-target result for node_exporter (alerts: vmrule-ops-node.yaml). A target that
      # fails keeps its last success time, so staleness still alerts. Same as vps-backup.sh.
      prom=/var/lib/node-exporter/textfile/forgejo-dump-offsite.prom
      declare -A OK TS
      for t in garage ovh; do
        OK[$t]=0
        TS[$t]=$(sed -n "s/^homelab_ops_backup_timestamp{backup=\"forgejo-dump-offsite\",target=\"$t\"} //p" "$prom" 2>/dev/null || true)
        TS[$t]=''${TS[$t]:-0}
      done
      write_prom() {
        for t in garage ovh; do
          echo "homelab_ops_backup_success{backup=\"forgejo-dump-offsite\",target=\"$t\"} ''${OK[$t]}"
          echo "homelab_ops_backup_timestamp{backup=\"forgejo-dump-offsite\",target=\"$t\"} ''${TS[$t]}"
        done > "$prom.tmp" && mv "$prom.tmp" "$prom"
      }
      trap write_prom EXIT

      dump=$(ls -1t /var/lib/forgejo/dump/*.tar.zst 2>/dev/null | head -1)
      if [ -z "''${dump:-}" ]; then
        echo "no dump found in /var/lib/forgejo/dump — nothing to ship"
        exit 1
      fi
      # Dump runs at 01:30, this at 02:15: an older file means forgejo-dump failed.
      age_min=$(( ($(date +%s) - $(stat -c %Y "$dump")) / 60 ))
      if [ "$age_min" -gt 120 ]; then
        echo "newest dump $dump is $age_min min old (>120) — forgejo-dump did not produce a fresh one"
        exit 1
      fi
      echo "shipping $dump"

      # Same repo layout as the cluster's restic backups. Each target on its own: a dead
      # NAS must not stop the OVH copy. `|| return 1`: set -e is off inside `ship || ...`.
      ship() {  # target key secret password repository
        export AWS_ACCESS_KEY_ID="$2"
        export AWS_SECRET_ACCESS_KEY="$3"
        export RESTIC_PASSWORD="$4"
        export RESTIC_REPOSITORY="$5"

        restic snapshots >/dev/null 2>&1 || restic init || return 1
        restic backup --tag forgejo-ops "$dump" || return 1
        # the default grouping includes the path, and every dump has a new name
        restic forget --tag forgejo-ops --group-by host,tags --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune || return 1
        OK[$1]=1
        TS[$1]=$(date +%s)
      }

      rc=0
      ship garage "$GARAGE_KEY" "$GARAGE_SECRET" "$GARAGE_RESTIC_PASSWORD" \
           "s3:https://s3.example.com/restic-apps/forgejo-ops" || { echo "garage: failed"; rc=1; }

      ship ovh "$OVH_KEY" "$OVH_SECRET" "$OVH_RESTIC_PASSWORD" \
           "s3:https://s3.de.io.cloud.ovh.net/offsite-homelab/restic-apps/forgejo-ops" || { echo "ovh: failed"; rc=1; }

      # Prune only after both copies exist (~675 MB/day fills the disk); 2 days
      # kept in case a shipped dump is unreadable.
      [ "$rc" = 0 ] && find /var/lib/forgejo/dump -name '*.tar.zst' -mtime +2 -delete
      echo "local dumps kept: $(ls -1 /var/lib/forgejo/dump/*.tar.zst 2>/dev/null | wc -l)"
      exit $rc
    '';
  };

  systemd.timers.forgejo-dump-offsite = {
    description = "Daily off-node copy of the Forgejo dump";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "02:15";
      Persistent = true;
      RandomizedDelaySec = "5m";
    };
  };

  systemd.services.forgejo-packages-offsite = {
    description = "Mirror the Forgejo package bucket from the NAS to OVH";
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      # OVH key and rclone crypt passwords
      EnvironmentFile = "/var/lib/secrets/etcd-snapshot.env";
    };
    environment = {
      RCLONE_CONFIG_PACKAGES_TYPE = "s3";
      RCLONE_CONFIG_PACKAGES_PROVIDER = "Other";
      RCLONE_CONFIG_PACKAGES_ENDPOINT = "https://s3.example.com";
      RCLONE_CONFIG_PACKAGES_REGION = "garage";
      RCLONE_CONFIG_PACKAGES_FORCE_PATH_STYLE = "true";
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
    ];
    script = ''
      set -euo pipefail

      prom=/var/lib/node-exporter/textfile/forgejo-packages-offsite.prom
      ok=0
      ts=$(sed -n 's/^homelab_ops_backup_timestamp{.*} //p' "$prom" 2>/dev/null || true)
      write_prom() {
        l='{backup="forgejo-packages-offsite",target="ovh"}'
        printf 'homelab_ops_backup_success%s %s\nhomelab_ops_backup_timestamp%s %s\n' \
          "$l" "$ok" "$l" "''${ts:-0}" > "$prom.tmp" && mv "$prom.tmp" "$prom"
      }
      trap write_prom EXIT

      RCLONE_CONFIG_PACKAGES_ACCESS_KEY_ID=$(cat /var/lib/secrets/forgejo/MINIO_ACCESS_KEY_ID)
      RCLONE_CONFIG_PACKAGES_SECRET_ACCESS_KEY=$(cat /var/lib/secrets/forgejo/MINIO_SECRET_ACCESS_KEY)
      export RCLONE_CONFIG_PACKAGES_ACCESS_KEY_ID RCLONE_CONFIG_PACKAGES_SECRET_ACCESS_KEY

      # a bucket recreated empty must not wipe the only other copy; the whole bucket
      # can be under max-delete, so check for an empty source too
      [ -n "$(rclone lsf packages:forgejo-packages)" ] || { echo "source is empty, not mirrored"; exit 1; }
      rclone sync --fast-list --max-delete 200 packages:forgejo-packages ovhcrypt:forgejo-packages
      ok=1
      ts=$(date +%s)
    '';
  };

  systemd.timers.forgejo-packages-offsite = {
    description = "Daily off-site mirror of the Forgejo package bucket";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "03:00";
      Persistent = true;
      RandomizedDelaySec = "5m";
    };
  };
}
