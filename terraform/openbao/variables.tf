variable "vault_addr" {
  description = "OpenBao API address"
  type        = string
  default     = "https://krg-vault.ucsd.edu:8200"
}

# ── PKI (lab-internal CA, see pki.tf) ────────────────────────────────────────

variable "pki_root_common_name" {
  description = "Subject CN of the lab-internal ROOT CA"
  type        = string
  default     = "KRG Lab Internal Root CA"
}

variable "pki_int_common_name" {
  description = "Subject CN of the lab-internal INTERMEDIATE CA (issues leaf certs)"
  type        = string
  default     = "KRG Lab Internal Intermediate CA"
}

variable "pki_incus_common_name" {
  description = "Subject CN of the Incus client CA (a second intermediate; issues ONLY incus-client certs and is krg-nat's Incus server.ca)"
  type        = string
  default     = "KRG Lab Incus Client CA"
}

variable "pki_root_mldsa_common_name" {
  description = "Subject CN of the ML-DSA-65 lab-internal ROOT CA (ADR 0025 step 7; pki_mldsa.tf)"
  type        = string
  default     = "KRG Lab Internal Root CA (ML-DSA-65)"
}

variable "pki_int_mldsa_common_name" {
  description = "Subject CN of the ML-DSA-65 lab-internal INTERMEDIATE CA (pki_int; pki_mldsa.tf)"
  type        = string
  default     = "KRG Lab Internal Intermediate CA (ML-DSA-65)"
}

variable "pki_incus_mldsa_common_name" {
  description = "Subject CN of the ML-DSA-65 Incus client CA (pki_incus; pki_mldsa.tf)"
  type        = string
  default     = "KRG Lab Incus Client CA (ML-DSA-65)"
}

variable "temporal_frontend_domains" {
  description = <<-EOT
    Names the temporal-frontend SERVER cert may carry. Must include whatever
    clients verify as the TLS server name: the docker service name `temporal`
    (the UI, internally) AND the public name external workers + the tofu provider
    connect to (`workflows.krg.ucsd.edu` — the gRPC frontend is published to the
    internet on :7233, mTLS-gated).
  EOT
  type        = list(string)
  default     = ["temporal", "temporal.krg.ucsd.edu", "workflows.krg.ucsd.edu"]
}

variable "temporal_client_domains" {
  description = <<-EOT
    Identity names the temporal-client CLIENT certs may carry (cert CN/SAN).
    The frontend only checks the cert is CA-signed, but scoping the issuable
    names keeps the role least-privilege.
  EOT
  type        = list(string)
  default     = ["krg-deploy", "temporal-worker", "temporal-ui"]
}

variable "incus_client_domains" {
  description = <<-EOT
    Identity names the incus-client CLIENT certs may carry (cert CN). krg-deploy's
    terraform/incus provider mints one to authenticate to the krg-nat Incus API.
    krg-nat only checks the cert chains to the fleet CA; scoping the issuable names
    keeps the role least-privilege.
  EOT
  type        = list(string)
  default     = ["krg-deploy"]
}

variable "host_allowed_domains" {
  description = <<-EOT
    Domains the general-purpose `host` SERVER role (pki.tf) may issue under, with
    subdomains allowed. Covers the AD DNS zone and the public lab zone so a host
    can present a cert for either name a peer might verify.
  EOT
  type        = list(string)
  default     = ["krg.local", "krg.ucsd.edu"]
}

variable "ad_upn_suffix" {
  description = <<-EOT
    The AD userPrincipalName suffix (DNS form, lowercase) stamped into the `user`
    client cert's UPN otherName SAN, e.g. alice@krg.local. Match the actual UPN
    suffix configured in KRG.LOCAL.
  EOT
  type        = string
  default     = "krg.local"
}

# ── Human login (Authentik OIDC) — see oidc.tf ──────────────────────────────

variable "authentik_url" {
  description = "Authentik base URL. The OpenBao OIDC issuer is <authentik_url>/application/o/openbao/ (must match terraform/authentik + terraform/secrets)."
  type        = string
  default     = "https://auth.krg.ucsd.edu"
}

variable "pki_ad_group_roles" {
  description = <<-EOT
    AD group → the pki_int issuing roles its members may mint BY HAND after
    `bao login -method=oidc` (Authentik). This is the HUMAN issuance path; machines
    issue via AppRole (main.tf) and never consult these groups. oidc.tf turns each entry
    into a least-privilege policy + an external identity group keyed on the AD group
    name in the `groups` claim. terraform/authentik app_access.tf gates the OpenBao app
    to these same groups — keep both lists in step. Group names must exist in KRG.LOCAL
    (see docs/pki-ad-integration.md "Human cert issuance"). Widen as needs grow —
    e.g. "ARM-PDK" = ["user"].
  EOT
  type        = map(list(string))
  default = {
    # Admins can mint any lab cert by hand (bring-up, debugging, break-glass).
    "Domain Admins" = ["host", "user", "temporal-client"]

    # Temporal users mint their own AD-identity client cert (`user`) to reach the
    # mTLS frontend interactively (CLI/SDK from a workstation). Long-running workers
    # are MACHINES — they get a `temporal-client` cert via AppRole/vault-agent, not
    # this path. RENAME to the real KRG.LOCAL group once AD groups are finalized
    # (the binding matches no one until that group exists).
    "Temporal Users" = ["user"]
  }
}

variable "tenants" {
  description = <<-EOT
    The e4e-prod student-project tenants (mirrors the Nix krg.tenants roster). Each
    gets an AppRole `tenant-<name>` + a least-privilege policy: mint its own
    `tenant-internal` cert and read its own KV path. `kv_prefix` is the path under the
    `secret` kv-v2 mount — it MUST equal the mkTenant contract's `boundary.kvPrefix`
    (`tenants/<name>`, nix/lib/mk-tenant.nix), because the in-VM vault-agent reads
    `secret/<kv_prefix>/*` and this policy is the only thing that grants it. Populated
    as tenants land (an admin copies the tenant's onboarding request in here).
  EOT
  type = map(object({
    kv_prefix = string
    # temporal = true also grants pki_int/issue/temporal-client on this tenant's policy
    # (a "<name>-worker" client cert) and adds "<name>-worker" to the temporal-client
    # role's allowed CNs (pki.tf). Mirrors the mkTenant `temporal` request (ADR 0023).
    temporal = optional(bool, false)
    # EXACT kv-v2 paths (under the `secret` mount, no `data/` prefix, no globs) this
    # tenant may also READ outside its own prefix. For a credential whose source of
    # truth lives elsewhere: an e4e-nas Garage key is minted by the deploy under
    # secret/e4e-nas/garage-keys/<name> (deploy/deploy-ansible.sh, create-once) and
    # IMPORTED into Garage from there, so a copy under tenants/<name>/ would go stale
    # on a rotation. Reading the original keeps one source of truth.
    extra_read_paths = optional(list(string), [])
  }))

  # fishsense — tenant #1 (docs/onboarding-fishsense.md §2a). kv_prefix mirrors
  # mkTenant's boundary.kvPrefix so `secret/tenants/fishsense/*` (the fishsense.vm
  # cert + app secrets its vault-agent renders) is readable by the tenant-fishsense
  # AppRole and nothing else. temporal = true — its workers connect to krg-prod Temporal.
  default = {
    fishsense = {
      kv_prefix = "tenants/fishsense"
      temporal  = true
    }
    # reference-manager — bib.krg.ucsd.edu (docs/onboarding-reference-manager.md §2a).
    # Reads its own tenants/reference-manager/* (the .vm cert's AppRole, the app's
    # generated DB/session secrets, its Authentik OIDC client) plus ONE foreign path:
    # its Garage key, whose source of truth is the e4e-nas key store (see above).
    # A NEW AppRole: CD never applies this target, so land it with a privileged
    # `TOFU_TARGETS=openbao` apply before the slot is booted (the flip PR).
    reference-manager = {
      kv_prefix        = "tenants/reference-manager"
      extra_read_paths = ["e4e-nas/garage-keys/reference-manager"]
    }
    # e4e-website — the E4E website publish agent (docs/onboarding-e4e-website.md).
    # Reads only tenants/e4e-website/*: its .vm cert and the generated mywebsite SSH key
    # (terraform/secrets/e4e_website.tf). A NEW AppRole: land it with a privileged
    # `TOFU_TARGETS=openbao` apply before the slot is booted (the flip PR).
    e4e-website = {
      kv_prefix = "tenants/e4e-website"
    }
  }

  validation {
    condition = alltrue(flatten([
      for t in var.tenants : [
        for p in t.extra_read_paths : can(regex("^[a-z0-9][a-z0-9/_-]*[a-z0-9]$", p)) && !startswith(p, "data/") && !strcontains(p, "*") && !strcontains(p, "+")
      ]
    ]))
    error_message = "Each tenants.*.extra_read_paths entry must be an exact kv-v2 path under the secret mount (no `data/` prefix, no `*`/`+` globs)."
  }
}
