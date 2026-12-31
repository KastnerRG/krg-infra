output "krg_deploy_role_id" {
  description = "AppRole role_id for krg-deploy (non-secret, safe to store)"
  value       = vault_approle_auth_backend_role.krg_deploy.role_id
}

output "krg_prod_role_id" {
  description = "AppRole role_id for krg-prod (non-secret, safe to store)"
  value       = vault_approle_auth_backend_role.krg_prod.role_id
}

output "waiter_role_id" {
  description = "AppRole role_id for waiter (non-secret, safe to store)"
  value       = vault_approle_auth_backend_role.waiter.role_id
}

output "kastner_ml_role_id" {
  description = "AppRole role_id for kastner-ml (non-secret, safe to store)"
  value       = vault_approle_auth_backend_role.kastner_ml.role_id
}

# Intermediate CA cert (PEM) — the trust anchor consumers verify mTLS peers
# against. A public certificate, NOT a secret. Also fetchable unauthenticated at
# ${vault_addr}/v1/pki_int/ca/pem; surfaced here for convenience.
output "pki_int_ca_cert" {
  description = "Lab-internal intermediate CA certificate (PEM, non-secret)"
  value       = vault_pki_secret_backend_root_sign_intermediate.int.certificate
}

output "tenant_role_ids" {
  description = "AppRole role_ids per e4e-prod tenant (non-secret). deploy-nixos.sh stages each + a freshly-minted secret_id into the VM's bootstrap virtiofs share."
  value       = { for k, r in vault_approle_auth_backend_role.tenant : k => r.role_id }
}

# Incus client CA cert (PEM) — what krg-nat runs as its Incus server.ca. Public, NOT a
# secret. Commit it as nix/keys/krg-incus-client-ca.pem after the first apply (also
# fetchable unauthenticated at ${vault_addr}/v1/pki_incus/ca/pem).
output "pki_incus_ca_cert" {
  description = "Incus client CA certificate (PEM, non-secret) — krg-nat's Incus server.ca"
  value       = vault_pki_secret_backend_intermediate_set_signed.incus.certificate
}

# ML-DSA-65 hierarchy (pki_mldsa.tf, ADR 0025 step 7). Non-secret trust anchors,
# committed into the fleet trust store by the trust-overlap step.
output "pki_root_mldsa_ca_cert" {
  description = "ML-DSA-65 lab root CA certificate (PEM, non-secret)"
  value       = vault_pki_secret_backend_root_cert.root_mldsa.certificate
}

output "pki_int_mldsa_ca_cert" {
  description = "ML-DSA-65 lab intermediate CA certificate (PEM, non-secret)"
  value       = vault_pki_secret_backend_root_sign_intermediate.int_mldsa.certificate
}

output "pki_incus_mldsa_ca_cert" {
  description = "ML-DSA-65 Incus client CA certificate (PEM, non-secret)"
  value       = vault_pki_secret_backend_root_sign_intermediate.incus_mldsa.certificate
}
