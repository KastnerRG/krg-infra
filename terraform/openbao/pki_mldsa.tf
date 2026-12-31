# ── ML-DSA-65 issuers (ADR 0025 step 7: re-root) ─────────────────────────────
#
# A second, post-quantum CA hierarchy built NEXT TO the P-256 one, in the SAME
# mounts: pki (root), pki_int and pki_incus (intermediates). Same mounts means
# every policy path (pki_int/issue/<role>) and every consumer URL stays as is.
#
# ADDING THESE CHANGES NOTHING ISSUED. Generating or importing an issuer into a
# mount that already has a default leaves that default alone (tested on OpenBao
# 2.7.4: all three defaults unchanged), so each mount keeps its P-256 default
# and every role keeps issuing from "default", so leaves are what they were. The switch
# is later, per role, once every consumer trusts the new root (the
# trust-overlap step). P-256 signing is disallowed after 2027-12-31 (ADR 0025
# "NIST deadlines").
#
# ML-DSA-65 is NIST's default parameter set. Leaves stay P-384 for now
# (Guacamole's FreeRDP can't verify an ML-DSA leaf) and move to ML-DSA by
# 2028-12-31.
#
# WHY THE KEYS GO THROUGH vault_generic_endpoint: the hashicorp/vault provider
# validates key_type against Vault's spelling ("ml-dsa"), and OpenBao accepts
# only "mldsa" (it rejects "ml-dsa"). So each key is generated through the raw
# API, and the CA resources use it as an EXISTING key (type = "existing" +
# key_ref), for which the provider sends no key type. Each key is generated
# once: the endpoint is write-only (no read, no delete), and a second POST
# with the same key_name fails rather than silently making a new key.

locals {
  mldsa_key_params = { key_type = "mldsa", key_bits = 65 }
}

# ── Root ─────────────────────────────────────────────────────────────────────
resource "vault_generic_endpoint" "root_mldsa_key" {
  path                 = "${vault_mount.pki_root.path}/keys/generate/internal"
  data_json            = jsonencode(merge(local.mldsa_key_params, { key_name = "root-mldsa65" }))
  disable_read         = true
  disable_delete       = true
  ignore_absent_fields = true
  write_fields         = ["key_id"]

  lifecycle {
    prevent_destroy = true # a CA key is never recreated by a plan
  }
}

resource "vault_pki_secret_backend_root_cert" "root_mldsa" {
  backend     = vault_mount.pki_root.path
  type        = "existing"
  key_ref     = vault_generic_endpoint.root_mldsa_key.write_data["key_id"]
  common_name = var.pki_root_mldsa_common_name
  issuer_name = "root-mldsa65"
  ttl         = 60 * 60 * 24 * 3650 # 10y

  lifecycle {
    prevent_destroy = true
  }
}

# ── pki_int intermediate ─────────────────────────────────────────────────────
resource "vault_generic_endpoint" "int_mldsa_key" {
  path                 = "${vault_mount.pki_int.path}/keys/generate/internal"
  data_json            = jsonencode(merge(local.mldsa_key_params, { key_name = "int-mldsa65" }))
  disable_read         = true
  disable_delete       = true
  ignore_absent_fields = true
  write_fields         = ["key_id"]

  lifecycle {
    prevent_destroy = true # a CA key is never recreated by a plan
  }
}

resource "vault_pki_secret_backend_intermediate_cert_request" "int_mldsa" {
  backend     = vault_mount.pki_int.path
  type        = "existing"
  key_ref     = vault_generic_endpoint.int_mldsa_key.write_data["key_id"]
  common_name = var.pki_int_mldsa_common_name
}

resource "vault_pki_secret_backend_root_sign_intermediate" "int_mldsa" {
  backend     = vault_mount.pki_root.path
  issuer_ref  = vault_pki_secret_backend_root_cert.root_mldsa.issuer_id
  csr         = vault_pki_secret_backend_intermediate_cert_request.int_mldsa.csr
  common_name = var.pki_int_mldsa_common_name
  ttl         = 60 * 60 * 24 * 1825 # 5y
  format      = "pem"               # the intermediate only; the root copy is imported separately below
}

resource "vault_pki_secret_backend_intermediate_set_signed" "int_mldsa" {
  backend     = vault_mount.pki_int.path
  certificate = vault_pki_secret_backend_root_sign_intermediate.int_mldsa.certificate
}

# ── pki_incus intermediate ───────────────────────────────────────────────────
resource "vault_generic_endpoint" "incus_mldsa_key" {
  path                 = "${vault_mount.pki_incus.path}/keys/generate/internal"
  data_json            = jsonencode(merge(local.mldsa_key_params, { key_name = "incus-mldsa65" }))
  disable_read         = true
  disable_delete       = true
  ignore_absent_fields = true
  write_fields         = ["key_id"]

  lifecycle {
    prevent_destroy = true # a CA key is never recreated by a plan
  }
}

resource "vault_pki_secret_backend_intermediate_cert_request" "incus_mldsa" {
  backend     = vault_mount.pki_incus.path
  type        = "existing"
  key_ref     = vault_generic_endpoint.incus_mldsa_key.write_data["key_id"]
  common_name = var.pki_incus_mldsa_common_name
}

resource "vault_pki_secret_backend_root_sign_intermediate" "incus_mldsa" {
  backend         = vault_mount.pki_root.path
  issuer_ref      = vault_pki_secret_backend_root_cert.root_mldsa.issuer_id
  csr             = vault_pki_secret_backend_intermediate_cert_request.incus_mldsa.csr
  common_name     = var.pki_incus_mldsa_common_name
  ttl             = 60 * 60 * 24 * 1825 # 5y
  format          = "pem"               # the intermediate only; the root copy is imported separately below
  max_path_length = 0                   # signs leaves only, like the P-256 Incus CA
}

resource "vault_pki_secret_backend_intermediate_set_signed" "incus_mldsa" {
  backend     = vault_mount.pki_incus.path
  certificate = vault_pki_secret_backend_root_sign_intermediate.incus_mldsa.certificate
}

# ── Root copies, names and per-issuer URLs ──────────────────────────────────
# Each intermediate mount also holds a copy of its root (no key), as the P-256
# ones do, so issued leaves carry the full chain in ca_chain (xrdp presents
# it). The intermediate and the root copy are imported SEPARATELY, so each
# import returns exactly one issuer ID and one() can pick it without relying on
# bundle order.
resource "vault_pki_secret_backend_intermediate_set_signed" "int_mldsa_root" {
  backend     = vault_mount.pki_int.path
  certificate = vault_pki_secret_backend_root_cert.root_mldsa.certificate
}

resource "vault_pki_secret_backend_intermediate_set_signed" "incus_mldsa_root" {
  backend     = vault_mount.pki_incus.path
  certificate = vault_pki_secret_backend_root_cert.root_mldsa.certificate
}

# The mount-wide config_urls (pki.tf) point at the DEFAULT issuer's CA and CRL,
# which is the P-256 one. Leaves from the ML-DSA intermediate must point at
# their own, so these issuers carry per-issuer AIA and CRL URLs.
resource "vault_pki_secret_backend_issuer" "int_mldsa" {
  backend                 = vault_mount.pki_int.path
  issuer_ref              = one(vault_pki_secret_backend_intermediate_set_signed.int_mldsa.imported_issuers)
  issuer_name             = "int-mldsa65"
  issuing_certificates    = ["${var.vault_addr}/v1/${vault_mount.pki_int.path}/issuer/int-mldsa65/der"]
  crl_distribution_points = ["${var.vault_addr}/v1/${vault_mount.pki_int.path}/issuer/int-mldsa65/crl/der"]
}

resource "vault_pki_secret_backend_issuer" "incus_mldsa" {
  backend                 = vault_mount.pki_incus.path
  issuer_ref              = one(vault_pki_secret_backend_intermediate_set_signed.incus_mldsa.imported_issuers)
  issuer_name             = "incus-mldsa65"
  issuing_certificates    = ["${var.vault_addr}/v1/${vault_mount.pki_incus.path}/issuer/incus-mldsa65/der"]
  crl_distribution_points = ["${var.vault_addr}/v1/${vault_mount.pki_incus.path}/issuer/incus-mldsa65/crl/der"]
}
