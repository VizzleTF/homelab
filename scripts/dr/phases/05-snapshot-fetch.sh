#!/usr/bin/env bash
# Phase 05 — pull a fresh OpenBao Raft snapshot from S3 when the DR pack copy is
# stale. Snapshots are files under `snapshots/openbao/raft-*.snap` (CronJob
# openbao/openbao-raft-snapshot): plain on Garage, rclone crypt on OVH
# (`offsite-homelab/crypt/`, key OVH_CRYPT_PASSWORD{,2}); rclone runs in the
# cluster so the operator needs none. Garage first, OVH fallback.

set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "$0")/../lib/common.sh"

require_kubectl
load_bootstrap_env

SNAP="$DR_PACK_DIR/02-vault-raft-snapshot.snap"
MAX_AGE_DAYS="${SNAPSHOT_MAX_AGE_DAYS:-1}"

if [[ -f "$SNAP" ]] && [[ -z "$(find "$SNAP" -mmin "+$((MAX_AGE_DAYS * 1440))" 2>/dev/null)" ]]; then
  log_skip "DR pack snapshot younger than ${MAX_AGE_DAYS}d — keeping it"
  exit 0
fi

log_info "DR pack snapshot missing or older than ${MAX_AGE_DAYS}d — pulling from S3"

TARGET="${DR_RESTIC_TARGET:-garage}"
case "$TARGET" in
  garage)
    require_env GARAGE_SNAPSHOTS_ACCESS_KEY
    require_env GARAGE_SNAPSHOTS_SECRET
    ENDPOINT="https://s3.example.com"; REGION="garage"; SRC="s:snapshots/openbao"
    AK="$GARAGE_SNAPSHOTS_ACCESS_KEY"; SK="$GARAGE_SNAPSHOTS_SECRET"
    CRYPT_ENV=()
    ;;
  ovh)
    require_env OVH_S3_ACCESS_KEY
    require_env OVH_S3_SECRET_KEY
    require_env OVH_CRYPT_PASSWORD
    require_env OVH_CRYPT_PASSWORD2
    ENDPOINT="https://s3.de.io.cloud.ovh.net"; REGION="de"; SRC="c:snapshots/openbao"
    AK="$OVH_S3_ACCESS_KEY"; SK="$OVH_S3_SECRET_KEY"
    # Must match RCLONE_CONFIG_OVHCRYPT_* in argocd/infra/openbao/values.yaml.
    CRYPT_ENV=(
      --env="RCLONE_CONFIG_C_TYPE=crypt"
      --env="RCLONE_CONFIG_C_REMOTE=s:offsite-homelab/crypt"
      --env="RCLONE_CONFIG_C_FILENAME_ENCRYPTION=off"
      --env="RCLONE_CONFIG_C_DIRECTORY_NAME_ENCRYPTION=false"
      --env="RCLONE_CONFIG_C_PASSWORD=$OVH_CRYPT_PASSWORD"
      --env="RCLONE_CONFIG_C_PASSWORD2=$OVH_CRYPT_PASSWORD2"
    )
    ;;
  *) die "unknown DR_RESTIC_TARGET: $TARGET (garage|ovh)" ;;
esac

kubectl create ns dr-fetch 2>/dev/null || true
kubectl -n dr-fetch delete pod snapshot-fetch --ignore-not-found >/dev/null 2>&1

# Same rclone tag as the Renovate-tracked CronJobs.
RCLONE_TAG="$(chart_version infra/tfstate-mirror/values.yaml '[.. | select(.repository? == "rclone/rclone") | .tag][0]')"
kubectl -n dr-fetch run snapshot-fetch --restart=Never --image="rclone/rclone:${RCLONE_TAG}" \
  --env="RCLONE_CONFIG_S_TYPE=s3" \
  --env="RCLONE_CONFIG_S_PROVIDER=Other" \
  --env="RCLONE_CONFIG_S_ENDPOINT=$ENDPOINT" \
  --env="RCLONE_CONFIG_S_REGION=$REGION" \
  --env="RCLONE_CONFIG_S_FORCE_PATH_STYLE=true" \
  --env="RCLONE_CONFIG_S_ACCESS_KEY_ID=$AK" \
  --env="RCLONE_CONFIG_S_SECRET_ACCESS_KEY=$SK" \
  ${CRYPT_ENV[@]+"${CRYPT_ENV[@]}"} \
  --command -- sh -c "set -eu
    latest=\$(rclone lsf $SRC | sort | tail -1)
    echo \"latest: \$latest\"
    rclone copyto \"$SRC/\$latest\" /tmp/raft.snap
    ls -lh /tmp/raft.snap
    sleep 300" >/dev/null

wait_for "snapshot-fetch pod Running" \
  "kubectl -n dr-fetch get pod snapshot-fetch -o jsonpath='{.status.phase}' | grep -q Running" 120
wait_for "snapshot downloaded" \
  "kubectl -n dr-fetch exec snapshot-fetch -- test -s /tmp/raft.snap" 300

mkdir -p "$DR_PACK_DIR"; chmod 700 "$DR_PACK_DIR"
kubectl -n dr-fetch cp snapshot-fetch:/tmp/raft.snap "$SNAP"
kubectl -n dr-fetch delete pod snapshot-fetch --wait=false >/dev/null 2>&1 || true
kubectl delete ns dr-fetch --wait=false >/dev/null 2>&1 || true

[[ -s "$SNAP" ]] || die "snapshot download produced an empty file"
log_ok "phase 05 snapshot-fetch complete — $(ls -lh "$SNAP" | awk '{print $5}') at $SNAP"
