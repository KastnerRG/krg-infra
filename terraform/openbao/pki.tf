# ── PKI: KRG lab-internal certificate authority ──────────────────────────────
#
# A PRIVATE two-tier CA (root → intermediate) for mutual-TLS BETWEEN lab
# services. This is deliberately SEPARATE from the public Let's Encrypt certs
# Traefik issues for browser HTTPS: mTLS client/server certs can't be public-CA
# issued, and these are machine endpoints, not browser ones. Two PKIs, two jobs.
#
# First consumer: the Temporal gRPC frontend on krg-prod. The frontend presents
# a SERVER cert from the `temporal-frontend` role and REQUIRES client auth
# (TEMPORAL_TLS_REQUIRE_CLIENT_AUTH=true), so only holders of a CLIENT cert from
# the `temporal-client` role — the terraform/temporal runner + any worker/UI —
# can reach :7233. See terraform/temporal/ and
# nix/docker-compose/krg-prod/compose.temporal.yml.
#
# Two-tier so the root can stay dormant: the root signs ONLY the intermediate;
# every leaf cert is issued by the intermediate. Rotating leaf-issuing trust
# means replacing the intermediate, never redistributing/regenerating the root.

# ── Root CA ──────────────────────────────────────────────────────────────────
# Long-lived; its only job is to sign the intermediate below.
resource "vault_mount" "pki_root" {
  path                      = "pki"
  type                      = "pki"
  description               = "KRG lab-internal root CA (signs only the intermediate)"
  default_lease_ttl_seconds = 60 * 60 * 24 * 365  # 1y (roots don't issue leaves)
  max_lease_ttl_seconds     = 60 * 60 * 24 * 3650 # 10y
}

resource "vault_pki_secret_backend_root_cert" "root" {
  backend     = vault_mount.pki_root.path
  type        = "internal" # key is generated and STAYS in OpenBao, never exported
  common_name = var.pki_root_common_name
  ttl         = 60 * 60 * 24 * 3650 # 10y
  key_type    = "ec"
  key_bits    = 256
}

# ── Intermediate CA ───────────────────────────────────────────────────────────
# Issues every leaf cert. Standard CSR → root-sign → set-signed dance.
resource "vault_mount" "pki_int" {
  path                      = "pki_int"
  type                      = "pki"
  description               = "KRG lab-internal intermediate CA (issues leaf certs)"
  default_lease_ttl_seconds = 60 * 60 * 24 * 90   # 90d default leaf TTL
  max_lease_ttl_seconds     = 60 * 60 * 24 * 1825 # 5y (the intermediate cert itself)
}

resource "vault_pki_secret_backend_intermediate_cert_request" "int" {
  backend     = vault_mount.pki_int.path
  type        = "internal"
  common_name = var.pki_int_common_name
  key_type    = "ec"
  key_bits    = 256
}

resource "vault_pki_secret_backend_root_sign_intermediate" "int" {
  backend     = vault_mount.pki_root.path
  csr         = vault_pki_secret_backend_intermediate_cert_request.int.csr
  common_name = var.pki_int_common_name
  ttl         = 60 * 60 * 24 * 1825 # 5y
  format      = "pem_bundle"        # bundle includes the issuing chain
}

resource "vault_pki_secret_backend_intermediate_set_signed" "int" {
  backend     = vault_mount.pki_int.path
  certificate = vault_pki_secret_backend_root_sign_intermediate.int.certificate
}

# Embed where to fetch the CA + CRL into issued leaf certs (so verifiers can
# build the chain / check revocation without out-of-band config). The /ca and
# /crl endpoints are UNAUTHENTICATED by design, so no policy grant is needed to
# read them — consumers fetch the trust anchor freely; only ISSUING is gated.
resource "vault_pki_secret_backend_config_urls" "int" {
  backend                 = vault_mount.pki_int.path
  issuing_certificates    = ["${var.vault_addr}/v1/pki_int/ca"]
  crl_distribution_points = ["${var.vault_addr}/v1/pki_int/crl"]
}


# ── Incus client CA (a SECOND intermediate, Incus clients only) ────────────────
# krg-nat's Incus trusts a client cert iff it is DIRECTLY signed by the CA in its
# server.ca (CheckTrustState: cert.CheckSignatureFrom(ca) — no chain building, no
# name/role/EKU check), and a cert that passes is full Incus ADMIN. So the CA Incus is
# given must sign NOTHING but Incus admin identities:
#   * the root (pki) can't be used: it signs only intermediates, so no leaf passes.
#     That only "worked" on Incus <= 7.5 because it matched EVERY presented cert, so
#     the pki_int intermediate riding along in the client's chain passed — a hole
#     (the chain is unauthenticated: any self-made leaf + the public intermediate was
#     admin) that Incus 7.6/7.7 closed by checking PeerCertificates[0] only.
#   * pki_int can't be used: it signs host, user, temporal-* and TENANT certs — tenant
#     VMs mint tenant-internal certs themselves, so every tenant would be platform admin.
# Hence a dedicated intermediate under the same root: its ONLY role is incus-client,
# and its cert is what krg-nat runs as server.ca (nix/keys/krg-incus-client-ca.pem,
# picked up by nix/modules/incus.nix). Who may manage Incus is then decided here, by
# the OpenBao policy on pki_incus/issue/incus-client — not by Incus.
resource "vault_mount" "pki_incus" {
  path                      = "pki_incus"
  type                      = "pki"
  description               = "KRG Incus client CA (issues ONLY incus-client certs; krg-nat server.ca)"
  default_lease_ttl_seconds = 60 * 60             # 1h default leaf TTL
  max_lease_ttl_seconds     = 60 * 60 * 24 * 1825 # 5y (the intermediate cert itself)
}

resource "vault_pki_secret_backend_intermediate_cert_request" "incus" {
  backend     = vault_mount.pki_incus.path
  type        = "internal"
  common_name = var.pki_incus_common_name
  key_type    = "ec"
  key_bits    = 256
}

resource "vault_pki_secret_backend_root_sign_intermediate" "incus" {
  backend     = vault_mount.pki_root.path
  csr         = vault_pki_secret_backend_intermediate_cert_request.incus.csr
  common_name = var.pki_incus_common_name
  ttl         = 60 * 60 * 24 * 1825 # 5y
  format      = "pem_bundle"
  # A CA that may sign only leaves (no further intermediates under it).
  max_path_length = 0
}

resource "vault_pki_secret_backend_intermediate_set_signed" "incus" {
  backend     = vault_mount.pki_incus.path
  certificate = vault_pki_secret_backend_root_sign_intermediate.incus.certificate
}

resource "vault_pki_secret_backend_config_urls" "incus" {
  backend                 = vault_mount.pki_incus.path
  issuing_certificates    = ["${var.vault_addr}/v1/pki_incus/ca"]
  crl_distribution_points = ["${var.vault_addr}/v1/pki_incus/crl"]
}

# ── Issuing roles ─────────────────────────────────────────────────────────────

# temporal-frontend — the gRPC frontend's SERVER identity. krg-prod's vault-agent
# issues against this, renders cert+key to /run tmpfs, and auto-renews. SANs must
# cover whatever name clients verify (the provider's tls.server_name): the docker
# service name `temporal` internally, plus the public name if it's ever fronted.
resource "vault_pki_secret_backend_role" "temporal_frontend" {
  backend            = vault_mount.pki_int.path
  name               = "temporal-frontend"
  allowed_domains    = var.temporal_frontend_domains
  allow_bare_domains = true # permit CN=="temporal" (a bare service name, no dots)
  allow_subdomains   = false
  allow_localhost    = true
  server_flag        = true
  client_flag        = false
  key_type           = "ec"
  key_bits           = 256
  ttl                = 60 * 60 * 24 * 30 # 30d issued
  max_ttl            = 60 * 60 * 24 * 90 # 90d ceiling
}

# temporal-client — CLIENT certs for callers of the frontend: the
# terraform/temporal provider (run by krg-deploy) and any worker/UI. server_flag
# off so these can't masquerade as the frontend.
resource "vault_pki_secret_backend_role" "temporal_client" {
  backend = vault_mount.pki_int.path
  name    = "temporal-client"
  # Static callers (krg-deploy, temporal-worker, temporal-ui) PLUS a per-tenant
  # "<name>-worker" CN for each tenant that opted into Temporal (ADR 0023 §2) — that
  # is the CN the tenant's in-VM vault-agent mints.
  allowed_domains    = concat(var.temporal_client_domains, [for k, v in var.tenants : "${k}-worker" if v.temporal])
  allow_bare_domains = true
  allow_subdomains   = false
  server_flag        = false
  client_flag        = true
  key_type           = "ec"
  key_bits           = 256
  ttl                = 60 * 60 * 24 * 7  # 7d issued (short — callers re-issue)
  max_ttl            = 60 * 60 * 24 * 30 # 30d ceiling
}

# incus-client — CLIENT cert the terraform/incus provider, the golden-template publish
# and the tenant secret-zero staging (all run by krg-deploy) use to authenticate to the
# krg-nat Incus API as ADMIN. Issued by the DEDICATED pki_incus CA above (NOT pki_int):
# krg-nat runs that CA as server.ca with core.trust_ca_certificates, so a cert minted
# here is accepted with NO per-cert `incus config trust add`, and nothing else the lab
# PKI issues is. Minted per run (1h) into an ephemeral config dir (no ~/.config
# drift). server_flag off so a client identity can't masquerade as the API server.
# (Moving it from pki_int replaces the role; the old pki_int/issue/incus-client path
# stops existing.)
resource "vault_pki_secret_backend_role" "incus_client" {
  backend            = vault_mount.pki_incus.path
  name               = "incus-client"
  allowed_domains    = var.incus_client_domains
  allow_bare_domains = true
  allow_subdomains   = false
  server_flag        = false
  client_flag        = true
  key_type           = "ec"
  key_bits           = 256
  ttl                = 60 * 60 * 24 * 7  # 7d issued (short — re-minted per apply)
  max_ttl            = 60 * 60 * 24 * 30 # 30d ceiling
}

# ── General lab roles (AD-aware) ──────────────────────────────────────────────

# host — SERVER cert for any lab host/service presenting TLS that isn't Temporal:
# waiter's XRDP endpoint, future internal services, etc. The host's vault-agent
# issues + renews to /run tmpfs. SAN is the host's FQDN under the AD DNS zone
# (krg.local) and/or the public zone (krg.ucsd.edu). Because every host trusts the
# CA root fleet-wide (nix profiles/base.nix security.pki), peers validate these
# leaves BY CHAIN — so a leaf rotating on each render no longer trips cert-TOFU
# (the impermanence pain it replaces). Server-only: a host identity can't be
# replayed as a client cert.
resource "vault_pki_secret_backend_role" "host" {
  backend          = vault_mount.pki_int.path
  name             = "host"
  allowed_domains  = var.host_allowed_domains
  allow_subdomains = true # e.g. waiter.krg.local, grafana.krg.ucsd.edu
  server_flag      = true
  client_flag      = false
  key_type         = "ec"
  key_bits         = 256
  ttl              = 60 * 60 * 24 * 30 # 30d issued
  max_ttl          = 60 * 60 * 24 * 90 # 90d ceiling
}

# user — CLIENT cert bound to an AD identity. The AD userPrincipalName goes in an
# otherName SAN (OID 1.3.6.1.4.1.311.20.2.3 — the AD/PKINIT UPN extension), so the
# cert IS the AD principal and downstream mTLS authz keys off AD group membership
# instead of a parallel cert-only namespace. Issued via the AD-group-gated policies
# in oidc.tf: a user logs into OpenBao with their KRG.LOCAL account (via Authentik) and mints their
# own short-lived cert. SANs are deliberately PKINIT-ready (if cert-based Kerberos
# logon lands later, no re-issue needed). Client-only + short TTL (re-minted at use).
resource "vault_pki_secret_backend_role" "user" {
  backend            = vault_mount.pki_int.path
  name               = "user"
  allowed_domains    = [var.ad_upn_suffix] # CN/email domain, if used
  allow_bare_domains = true                # CN == bare sAMAccountName
  allow_subdomains   = false
  allowed_other_sans = ["1.3.6.1.4.1.311.20.2.3;UTF8:*@${var.ad_upn_suffix}"]
  server_flag        = false
  client_flag        = true
  key_type           = "ec"
  key_bits           = 256
  ttl                = 60 * 60 * 24 * 1 # 1d issued (short — re-minted at login)
  max_ttl            = 60 * 60 * 24 * 7 # 7d ceiling
}

# tenant-internal — SERVER cert for an e4e-prod tenant microVM's inner Traefik (ADR
# 0008). The edge re-encrypts to the VM over this leaf, validated against the fleet CA
# root. Deliberately SCOPED to the private `.vm` namespace only (allow_subdomains over
# "vm") plus IP SANs (the edge dials the VM by its bridge IP) — so a tenant AppRole can
# mint ONLY its own internal cert, never a cert for a fleet domain (which the broad
# `host` role would allow). Least privilege for a semi-trusted tenant.
resource "vault_pki_secret_backend_role" "tenant_internal" {
  backend          = vault_mount.pki_int.path
  name             = "tenant-internal"
  allowed_domains  = ["vm"]
  allow_subdomains = true # <tenant>.vm
  allow_ip_sans    = true # the bridge IP the edge connects to
  server_flag      = true
  client_flag      = false
  key_type         = "ec"
  key_bits         = 256
  ttl              = 60 * 60 * 24 * 30 # 30d issued
  max_ttl          = 60 * 60 * 24 * 90 # 90d ceiling
}

# ── Policy grants folded into the krg-deploy / krg-prod policies (main.tf) ─────
# Kept here so all PKI specifics live in one file; interpolated via
# ${local.pki_*_rules} into the heredocs in main.tf (same module, same pattern
# as local.authentik_secret_rules). Reading the CA chain needs NO grant (public
# endpoints, see config_urls above) — only certificate ISSUANCE is privileged.
locals {
  # krg-deploy (terraform/temporal runner): mint CLIENT certs to authenticate to
  # the frontend. It applies config; it does not run the server.
  pki_krg_deploy_rules = <<-EOT
    # Issue Temporal mTLS CLIENT certs (terraform/temporal provider auth) — see pki.tf
    path "pki_int/issue/temporal-client" {
      capabilities = ["create", "update"]
    }

    # Issue Incus API mTLS CLIENT certs (Incus ADMIN on krg-nat) from the dedicated
    # Incus client CA — see pki.tf pki_incus
    path "pki_incus/issue/incus-client" {
      capabilities = ["create", "update"]
    }
  EOT

  # krg-prod (vault-agent on the host): mint BOTH the frontend SERVER cert the
  # temporal container presents AND a CLIENT cert for temporal-ui — the UI is a
  # client of the mTLS frontend, so it needs its own cert. Both rendered to /run
  # tmpfs by the agent (see nix/hosts/krg-prod/default.nix krg.vaultAgent).
  pki_krg_prod_rules = <<-EOT
    # Issue the Temporal frontend SERVER cert (vault-agent renders it) — see pki.tf
    path "pki_int/issue/temporal-frontend" {
      capabilities = ["create", "update"]
    }

    # Issue the temporal-ui CLIENT cert (the UI authenticates to the frontend)
    path "pki_int/issue/temporal-client" {
      capabilities = ["create", "update"]
    }
  EOT

  # XRDP hosts (waiter, kastner-ml): each box's vault-agent mints the `host` SERVER
  # cert xrdp presents for RDP TLS (krg.xrdp.tlsCert). Rendered to /run tmpfs and
  # re-issued each boot; clients trust the CA root fleet-wide (profiles/base.nix), so
  # the rotating leaf validates by chain. Same grant for every XRDP host — each has
  # its own AppRole (main.tf) so a box can only mint its own cert.
  pki_xrdp_host_rules = <<-EOT
    # Issue the host's `host` SERVER cert (XRDP TLS; vault-agent renders it) — see pki.tf
    path "pki_int/issue/host" {
      capabilities = ["create", "update"]
    }
  EOT

  # e4e-prod tenant VMs: each tenant's in-VM vault-agent mints ONLY its own
  # `tenant-internal` SERVER cert (`<tenant>.vm`, scoped above) — the inner Traefik
  # serves it and the edge re-encrypts to it. Folded into each tenant policy (tenants.tf).
  pki_tenant_internal_rules = <<-EOT
    # Issue the tenant VM's internal-TLS cert (vault-agent renders it) — see pki.tf
    path "pki_int/issue/tenant-internal" {
      capabilities = ["create", "update"]
    }
  EOT

  # Folded into a tenant policy only when that tenant set temporal = true (tenants.tf).
  # The temporal-client role's allowed CNs include "<name>-worker" (below), so the
  # in-VM vault-agent mints exactly that worker cert (ADR 0023 §2). Shared role — see
  # ADR 0023 §3 / #434 on the (deferred) per-namespace authorizer.
  pki_temporal_client_rules = <<-EOT
    # Issue this tenant's Temporal client cert (vault-agent renders it) — see pki.tf
    path "pki_int/issue/temporal-client" {
      capabilities = ["create", "update"]
    }
  EOT
}
