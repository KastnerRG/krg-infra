# Authentik configuration for KRG lab services.
# Applied from krg-deploy after Authentik is running.
#
# Bootstrap order:
#   1. Bring up the krg-prod compose stack (Authentik must be healthy)
#   2. Log into https://auth.krg.ucsd.edu as the akadmin account
#   3. Create a long-lived API token: Admin → System → API Tokens
#   4. Store it in vault, alongside the authentik-bind AD account password:
#        bao kv put secret/krg-deploy/authentik-admin-token token=<token>
#        bao kv put secret/krg-prod/authentik-ldap bind_password=<authentik-bind pw>
#   5. Set env vars and apply (deploy/deploy-tofu.sh reads both from the paths above):
#        export TF_VAR_vault_addr="https://krg-vault.ucsd.edu:8200"
#        export VAULT_TOKEN="<vault token>"
#        export TF_VAR_authentik_token="<authentik API token>"
#        export TF_VAR_ldap_bind_password="<authentik-bind password>"
#        tofu init && tofu apply
#
# This workspace both configures Authentik AND writes the generated
# OIDC client secrets into vault so downstream workspaces (grafana/)
# can read them without manual copy-paste.

terraform {
  required_providers {
    authentik = {
      source = "goauthentik/authentik"
      # Keep the provider on the SAME YEAR.MONTH line as the Authentik server image
      # (nix/docker-compose/krg-prod/compose.authentik.yml). A newer provider expects
      # API fields the older server does not return yet: provider 2026.11 against
      # server 2026.8.5 failed every policy/user read ("no value given for required
      # property last_updated / password_locked") and took Phase 3 red. Bump this
      # together with the server's month upgrade, never ahead of it.
      version = "~> 2026.11.0"
    }
    vault = {
      source  = "hashicorp/vault"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
    # Raw Authentik REST for objects goauthentik has no resource for (invitations,
    # collaborator_invites.tf).
    restapi = {
      source  = "Mastercard/restapi"
      version = "~> 3.0"
    }
  }
  # vault provider v5 requires Terraform/OpenTofu >= 1.11.
  required_version = ">= 1.11.0"
}

provider "authentik" {
  url   = var.authentik_url
  token = var.authentik_token
}

provider "vault" {
  address = var.vault_addr
  # Use the supplied token (krg-deploy AppRole) directly. By default the provider
  # mints a short-lived child token via auth/token/create, which the AppRole policy
  # doesn't grant → 403 "failed to create limited child token". The AppRole token is
  # already short-lived (token_ttl 1h), so a child adds nothing here.
  skip_child_token = true
}

provider "random" {}

# Same Authentik API + token as the authentik provider above.
provider "restapi" {
  uri                  = "${var.authentik_url}/api/v3"
  bearer_token         = var.authentik_token
  write_returns_object = true
}
