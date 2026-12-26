# Policy claude-vm-admin: writes application secrets, no access to policies, auth or seal.
# On deploy: bao policy write claude-vm-admin nodes/ops/claude-vm/openbao-policy-admin.hcl
#            bao token create -policy=claude-vm-admin -no-default-policy -orphan -period=768h
path "home/*" {
  capabilities = ["create", "read", "update", "patch", "delete", "list"]
}
path "auth/token/renew-self" {
  capabilities = ["update"]
}
path "auth/token/lookup-self" {
  capabilities = ["read"]
}
