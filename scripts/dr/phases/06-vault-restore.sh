#!/usr/bin/env bash
# Phase 06 — OpenBao install + restore from Shamir bundle + Raft snapshot.

set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
# shellcheck source=../lib/vault-helpers.sh
source "$(dirname "$0")/../lib/vault-helpers.sh"

require_kubectl

helm repo add openbao https://openbao.github.io/openbao-helm >/dev/null 2>&1 || true
helm repo add openbao-autounseal https://vizzletf.github.io/openbao_autounseal >/dev/null 2>&1 || true
helm repo update openbao openbao-autounseal >/dev/null

kubectl create ns openbao 2>/dev/null || true

log_info "installing OpenBao (will start sealed/uninitialized)"
# --wait=false overrides helm_apply: the pods turn Ready only after the unseal below
helm_apply openbao openbao/openbao openbao \
  --version "$(chart_version openbao)" \
  -f "$REPO_ROOT/argocd/infra/openbao/values.yaml" \
  --wait=false

wait_for "openbao-0 Running" \
  "kubectl -n openbao get pod openbao-0 -o jsonpath='{.status.phase}' | grep -q Running" \
  180

# Shamir bundle: gpg -c in the laptop pack, plain in the off-site tarball (encrypted whole).
tmp=$(mktemp)
trap 'shred -u "$tmp" 2>/dev/null || rm -f "$tmp"' EXIT
if [[ -f "$DR_PACK_DIR/00-shamir.json.gpg" ]]; then
  log_info "decrypting Shamir bundle"
  gpg --quiet --batch --output "$tmp" --decrypt "$DR_PACK_DIR/00-shamir.json.gpg" \
    || die "Shamir decrypt failed"
elif [[ -f "$DR_PACK_DIR/00-shamir.json" ]]; then
  log_info "reading Shamir bundle (plain — off-site pack)"
  cat "$DR_PACK_DIR/00-shamir.json" > "$tmp"
else
  die "no 00-shamir.json[.gpg] in $DR_PACK_DIR"
fi

K0=$(jq -r '.unseal_keys_b64[0]' "$tmp")
K1=$(jq -r '.unseal_keys_b64[1]' "$tmp")
K2=$(jq -r '.unseal_keys_b64[2]' "$tmp")
export BAO_TOKEN
BAO_TOKEN=$(jq -r '.root_token' "$tmp")

# `bao status` exits 2 while sealed, which pipefail would turn into an abort
bao_status() { kubectl -n openbao exec openbao-0 -- bao status -format=json 2>/dev/null || true; }
wait_for "openbao-0 API answers" "bao_status | jq -e 'has(\"initialized\")'" 120
is_initialized=$(bao_status | jq -r '.initialized')

if [[ "$is_initialized" = "false" ]]; then
  log_warn "OpenBao reports uninitialized — Raft will be empty, restoring from snapshot will populate it"
  log_info "running bao operator init (NEW cluster — generates throwaway keys, we will restore the snapshot over it)"
  # init is required even when restoring a snapshot (Raft needs an initial
  # leader); its keys are discarded, the DR-pack bundle unseals after restore.
  kubectl -n openbao exec openbao-0 -- bao operator init \
    -key-shares=1 -key-threshold=1 -format=json > /tmp/throwaway-init.json
  trap 'shred -u "$tmp" /tmp/throwaway-init.json 2>/dev/null || rm -f "$tmp" /tmp/throwaway-init.json' EXIT
  TMP_KEY=$(jq -r '.unseal_keys_b64[0]' /tmp/throwaway-init.json)
  TMP_TOKEN=$(jq -r '.root_token' /tmp/throwaway-init.json)
  kubectl -n openbao exec openbao-0 -- bao operator unseal "$TMP_KEY" >/dev/null
  log_info "uploading Raft snapshot — overwrites cluster keyring"
  kubectl -n openbao cp "$DR_PACK_DIR/02-vault-raft-snapshot.snap" openbao/openbao-0:/tmp/snap.gz
  kubectl -n openbao exec openbao-0 -- env BAO_TOKEN="$TMP_TOKEN" BAO_ADDR="$BAO_ADDR_INTERNAL" \
    bao operator raft snapshot restore -force /tmp/snap.gz
  log_info "snapshot restored — cluster keyring now matches DR pack Shamir bundle. Unsealing with original keys."
else
  log_info "OpenBao already initialized — checking if sealed"
fi

# Unseal with the DR-pack keys: the snapshot restored the original keyring.
log_info "unsealing all 3 openbao pods with DR pack Shamir keys"
for pod in openbao-0 openbao-1 openbao-2; do
  for k in "$K0" "$K1" "$K2"; do
    kubectl -n openbao exec "$pod" -- bao operator unseal "$k" >/dev/null 2>&1 || true
  done
done

wait_for "openbao-0 unsealed" \
  "kubectl -n openbao exec openbao-0 -- bao status -format=json 2>/dev/null | jq -re '.sealed == false'" \
  120

# A rerun after a failure between init and restore finds an initialized, unsealed
# and empty OpenBao: only the restored snapshot knows the DR-pack root token.
(wait_for "DR-pack root token accepted" "bao_exec bao token lookup" 60) \
  || die "openbao-0 runs without the restored snapshot. Wipe it and rerun this phase:
    kubectl -n openbao delete sts openbao && kubectl -n openbao delete pvc --all"

# Keys as k8s Secrets for the autounseal controller (future pod restarts).
log_info "creating openbao-keys + openbao-root-token Secrets"
kubectl -n openbao create secret generic openbao-keys \
  --from-literal=key-0="$K0" \
  --from-literal=key-1="$K1" \
  --from-literal=key-2="$K2" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n openbao create secret generic openbao-root-token \
  --from-literal=token="$BAO_TOKEN" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

log_info "installing openbao-autounseal controller"
helm_apply openbao-autounseal openbao-autounseal/openbao-autounseal openbao \
  --version "$(chart_version openbao-autounseal)" \
  -f "$REPO_ROOT/argocd/infra/openbao-autounseal/values.yaml"

log_ok "phase 06 vault-restore complete — Vault holds every other secret now"
