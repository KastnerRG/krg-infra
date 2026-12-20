# OpenBao human login — OIDC client secret (replaces the AD `ldap` auth method).
#
# OpenBao 2.7 (nixos-26.11) removed the built-in LDAP auth method, so humans log in
# to OpenBao through Authentik OIDC instead (terraform/openbao/oidc.tf). This
# workspace mints the confidential client's secret; BOTH consumers read it back:
#   - terraform/authentik sets it on authentik_provider_oauth2.openbao (CD, Phase 3);
#   - terraform/openbao sets it as the oidc auth backend's oidc_client_secret
#     (privileged, manual apply — CD never applies openbao).
# Lives under the already-applied krg-prod/authentik-managed glob, so writing it needs
# no openbao policy change. Rotating it = taint the random_password, then apply
# secrets → authentik (CD) → openbao (manual, after bumping openbao_oidc_secret_version
# in terraform/openbao/oidc.tf: it reads the secret write-only, so the plan can't see
# a new value) so the two ends agree again.

resource "random_password" "openbao_oidc_client_secret" {
  length  = 64
  special = false
}

resource "vault_kv_secret_v2" "openbao_oidc" {
  mount = "secret"
  name  = "krg-prod/authentik-managed/openbao-oidc"
  data_json = jsonencode({
    client_id     = "openbao"
    client_secret = random_password.openbao_oidc_client_secret.result
    issuer_url    = "${var.authentik_url}/application/o/openbao/"
  })
}
