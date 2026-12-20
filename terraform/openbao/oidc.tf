# ── Human login for the lab PKI: Authentik OIDC, authorized by AD group ─────────
#
# A human logs into OpenBao through Authentik (`bao login -method=oidc`, or the web UI)
# and their AD GROUP MEMBERSHIP decides which pki_int issuing roles they may use —
# the same "AD group is the authority" model as host logins (nix krg.adClient) and
# Grafana SSO. Authentik is already the lab's front door (ADR 0013) and syncs every
# KRG.LOCAL group by name, so its stock `profile` scope's `groups` claim carries the
# AD group names this file maps.
#
# WHY NOT LDAP ANY MORE: this used OpenBao's built-in `ldap` auth method (bound to the
# DC as svc-openbao). OpenBao 2.7 (nixos-26.11) removed it from the binary, and
# nixpkgs packages no auth-ldap plugin. OIDC also drops the LDAPS-bootstrap and
# bind-password plumbing (no TF_VAR_ldap_bindpass, no DC CA cert to pin).
#
# Scope split (unchanged):
#   * MACHINES keep authenticating with AppRole (main.tf) — a host is not an AD user.
#   * HUMANS authenticate here to mint their own short-lived CLIENT certs (the `user`
#     role in pki.tf), plus whatever else their group's policy grants.
#
# The client secret is minted by terraform/secrets (openbao.tf) and set on the
# Authentik provider by terraform/authentik (applications_krg.tf, app "openbao"), which
# also gates the app to exactly the groups in var.pki_ad_group_roles (app_access.tf).
# APPLY ORDER: secrets + authentik (both CD) must have run first, so the KV entry and
# the provider exist before this workspace's oidc_discovery_url / secret read.
#
# KEPT OUT OF STATE: the secret is read EPHEMERALLY and handed to the backend's
# WRITE-ONLY oidc_client_secret_wo, so it never lands in this workspace's state or
# plan (the deprecated `data "vault_kv_secret_v2"` stored the whole entry). The
# provider sends the _wo value on every config write while _wo_version is set, so an
# unrelated change to the backend still re-sends the current secret.
# ROTATION: after secrets + authentik have applied the new secret, bump
# openbao_oidc_secret_version below and apply. A write-only value is invisible to the
# plan, so without the bump the backend would keep the old secret.

ephemeral "vault_kv_secret_v2" "openbao_oidc" {
  mount = "secret"
  name  = "krg-prod/authentik-managed/openbao-oidc"
}

locals {
  # Not a secret, and NOT read from the KV entry: an ephemeral value can't feed the
  # plain oidc_client_id / bound_audiences arguments. It must match client_id in
  # terraform/secrets/openbao.tf and terraform/authentik/applications_krg.tf.
  openbao_oidc_client_id = "openbao"
  # Bump on every client-secret rotation (see ROTATION above).
  openbao_oidc_secret_version = 1

  openbao_oidc_issuer = "${var.authentik_url}/application/o/openbao/"
  openbao_oidc_redirect_uris = [
    "http://localhost:8250/oidc/callback",                              # `bao login -method=oidc` (CLI loopback)
    "https://krg-vault.ucsd.edu:8200/ui/vault/auth/oidc/oidc/callback", # web UI
  ]
}

resource "vault_jwt_auth_backend" "oidc" {
  path        = "oidc"
  type        = "oidc"
  description = "Authentik OIDC (AD-synced groups) — human login; authorizes PKI cert issuance"

  # Authentik's issuer carries a trailing slash; discovery must match it exactly.
  oidc_discovery_url            = local.openbao_oidc_issuer
  oidc_client_id                = local.openbao_oidc_client_id
  oidc_client_secret_wo         = ephemeral.vault_kv_secret_v2.openbao_oidc.data["client_secret"]
  oidc_client_secret_wo_version = local.openbao_oidc_secret_version
  bound_issuer                  = local.openbao_oidc_issuer
  default_role                  = "ad-user"

  tune {
    # Show the method on the UI login page (it's unusable if hidden).
    listing_visibility = "unauth"
    default_lease_ttl  = "8h"
    max_lease_ttl      = "24h"
    token_type         = "default-service"
  }
}

resource "vault_jwt_auth_backend_role" "ad_user" {
  backend   = vault_jwt_auth_backend.oidc.path
  role_name = "ad-user"
  role_type = "oidc"

  allowed_redirect_uris = local.openbao_oidc_redirect_uris
  bound_audiences       = [local.openbao_oidc_client_id]
  oidc_scopes           = ["profile", "email"] # `openid` is implicit; profile carries `groups`

  # Entity alias = the AD username (Authentik's `preferred_username`), so tokens,
  # entities and audit entries read `oidc-<user>`, not Authentik's hashed `sub`.
  # Trade-off: renaming a user creates a NEW entity at next login. That costs nothing
  # here, because policies come only from group membership (below), never from the
  # entity. Who can log in at all is gated to AD groups (app_access.tf, "openbao"), and
  # those users' names are AD sAMAccountNames synced into Authentik. Authentik's
  # default (not managed here) stops users renaming themselves. A reused name would
  # only inherit an entity with no policies of its own. The hashed `sub` still goes
  # into metadata, as a stable cross-reference to the Authentik user.
  user_claim   = "preferred_username"
  groups_claim = "groups"
  claim_mappings = {
    sub   = "authentik_sub"
    email = "email"
  }

  # Policies come ONLY from group membership (vault_identity_group below); a token
  # from this role carries just `default` on its own.
  token_policies = []
  token_ttl      = 60 * 60 * 8  # a working session
  token_max_ttl  = 60 * 60 * 24 # re-login daily
}

# One policy per AD group, granting `pki_int/issue/<role>` for exactly the roles
# that group is mapped to (least-privilege, enumerated — same pattern as the
# authentik_secret_rules / pki_*_rules blocks in main.tf). Reading the CA chain
# needs no grant (the /ca and /crl endpoints are public, see pki.tf config_urls).
resource "vault_policy" "pki_ad_group" {
  for_each = var.pki_ad_group_roles
  name     = "pki-ad-${replace(lower(each.key), " ", "-")}"
  policy = join("\n\n", [
    for role in each.value :
    "path \"pki_int/issue/${role}\" {\n  capabilities = [\"create\", \"update\"]\n}"
  ])
}

# Bind each AD group to its policy: an EXTERNAL identity group whose alias on the oidc
# mount is the AD group name as it appears in the `groups` claim (exact, case-
# sensitive). A user whose claim lists the group inherits the policy at login — add a
# group to var.pki_ad_group_roles and it lights up here; no per-user OpenBao config.
#
# Membership is DIRECT AD membership as Authentik syncs it. The old ldap method
# resolved NESTED groups (LDAP_MATCHING_RULE_IN_CHAIN); this does not — add people to
# the mapped group itself, not to a group nested inside it.
resource "vault_identity_group" "pki_ad_group" {
  for_each = var.pki_ad_group_roles
  name     = "ad-${replace(lower(each.key), " ", "-")}"
  type     = "external"
  policies = [vault_policy.pki_ad_group[each.key].name]
  metadata = {
    source   = "authentik-oidc"
    ad_group = each.key
  }
}

resource "vault_identity_group_alias" "pki_ad_group" {
  for_each       = var.pki_ad_group_roles
  name           = each.key
  mount_accessor = vault_jwt_auth_backend.oidc.accessor
  canonical_id   = vault_identity_group.pki_ad_group[each.key].id
}
