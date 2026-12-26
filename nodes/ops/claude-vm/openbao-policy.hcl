# Policy claude-vm: the VM reads its own credentials and nothing else.
# On deploy: bao policy write claude-vm nodes/ops/claude-vm/openbao-policy.hcl
#            bao token create -policy=claude-vm -no-default-policy -orphan -period=768h
path "home/data/homelab/claude-vm/*" {
  capabilities = ["read"]
}
path "home/metadata/homelab/claude-vm/*" {
  capabilities = ["read", "list"]
}
path "auth/token/renew-self" {
  capabilities = ["update"]
}
path "auth/token/lookup-self" {
  capabilities = ["read"]
}
