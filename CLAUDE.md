# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Goal

`krg-infra` is the KastnerRG infrastructure monorepo, replacing the old Ansible
infrastructure at [fabricant-prod](https://github.com/KastnerRG/fabricant-prod)
and [waiter](https://github.com/KastnerRG/waiter). Layers are split by
configuration tool (not by guest/host role — some NixOS machines are physical):

- **`nix/`** — every machine configured by **NixOS** (the flake): physical hosts
  (waiter) *and* Proxmox VMs (krg-prod, e4e-prod, krg-ldap). Machines are composed
  from profile modules — no per-host playbooks.
- **`ansible/`** — the **Proxmox/Debian hypervisor hosts** those VMs run on.
- **`terraform/`** — the **OpenTofu layer**: things driven through a Terraform/
  Web-API provider rather than NixOS or Ansible. **One root module (own state +
  creds) per target** — not one combined config (separate blast radius). Targets:
  `e4e-nas/` (Synology DSM), `authentik/` (SSO config), `openbao/` (secrets-engine
  structure + AppRole auth), `grafana/` (dashboards/datasources/SSO) — **all built
  out** (real `.tf`, not stubs). `authentik/` + `openbao/` + `grafana/` manage the
  *config of* services deployed elsewhere (Authentik & Grafana = compose on krg-prod;
  OpenBao = krg-vault), not their deployment. e4e-nas is a *hybrid*: the `synology` provider only
  covers Container Manager / packages / tasks / files / VMs; identity (AD join),
  shares/ACLs, firewall, SSH, snapshots and DSM updates have no API and live in the
  runbook `docs/e4e-nas-dsm.md` (DSM is a proprietary appliance — SSH-level edits
  don't survive DSM updates, so prefer UI settings).

This whole rebuild is incident-response driven: a Proxmox host's root SSH was
dictionary-attacked. The hypervisors had no config management — `ansible/` closes
that gap (secure + up to date by default), and the old AD (inside the blast
radius) is being rebuilt clean as a new Samba AD forest on krg-ldap.

**Target feature set (from the old Ansible repos):**
- **fabricant-prod**: production services — Traefik, Authentik (SSO), Grafana/Prometheus/Loki, Blackbox, PostgreSQL, Outline, MLflow, Label Studio, node/IPMI exporters, firewall, unattended upgrades. (These are the lab-wide tools now on **krg-prod**; E4E project-specific services go on **e4e-prod**.)
- **waiter**: research/compute at 137.110.161.67 — NVIDIA CUDA + Container Toolkit, FPGA tooling (Vivado, Vitis, Verilator; opt-in), XRDP+XFCE desktop (opt-in, gated on FPGA), CrowdSec, native node/IPMI exporters + DCGM exporter (Docker) — blackbox now lives on krg-prod — and **ZFS-on-root** with ZFS auto-snapshots (replacing the old btrfs/snapper). The legacy Ubuntu setup used btrfs + Docker-based node/blackbox; the rebuild moved those to the patterns above.

## Operating principle: IaC-strict

**Every live change against managed infrastructure (NAS, NixOS hosts,
Proxmox, etc.) flows through IaC.** When something needs to change on a
managed machine, the fix is:

1. Extend the spec (`spec/e4e-nas/*.yml`, `nix/...`, `terraform/...`).
2. Extend the role / module / resource that consumes it (apply_*.py
   subcommand, NixOS module, terraform resource).
3. Commit + push.
4. Apply via the appropriate orchestrator (`ansible-playbook`,
   `nixos-rebuild`, `tofu apply`).

**Do not** propose live mutations as the fix itself:

- ❌ "Click here in DSM web → Apply"
- ❌ "Run `synowebapi --exec ... method=set ...` on the NAS to fix it"
- ❌ "Edit `/etc/...` directly via SSH"
- ❌ "Manually create the bucket / share / cert / firewall rule"

Even when the goal is to "just unblock today," the right framing is
"extend the role NOW, it's the same 5 minutes either way." UI-driven or
shell-driven fixes are invisible to the spec → they're drift the moment
they land ([ADR 0001](docs/adr/0001-iac-source-of-truth.md): git is
truth, UI = drift).

**Discovery is the only exception.** Read-only probes, Chrome DevTools
network captures of a wizard click to learn the API shape, `synowebapi
--exec ... method=get`, log greps, etc. are fine — flag them as
discovery, then port the findings into the role / spec / module before
applying. Capturing a wizard's POST shape is research; clicking the
wizard's "Save" as the fix delivery is not.

This applies broadly to nix/, ansible/, terraform/ work — not just the
NAS. The Synology surface had the most run-ins with it because DSM has
the richest "click here to fix it" affordance, but the rule is global.

## Operating principle: merging IS applying

**There is no gap between "landed" and "deployed" in this repo.** A merge
to `main` is a push, which turns CI green, which fires `Deploy fleet`
(`.github/workflows/deploy.yml`), which applies — unattended, within the
hour — the Ansible layer (including the whole `ansible/synology` play),
`nixos-rebuild switch` across the fleet, and the OpenTofu targets
(`authentik grafana e4e-nas temporal incus`). Nobody presses a button in
between.

So the bar for a PR is **not** "is this code correct?" It is:

> If this merges and CD applies it to production in the next 40 minutes
> with nobody watching, what happens?

Ask it about the PR you are about to open, every time. A PR that cannot
answer "nothing bad" is not ready, however good its code is.

**"Safe to apply" is not the same as "feature complete."** Landing a spec
ahead of its mechanism is fine and encouraged — `spec/e4e-nas/vpn.yml`
landed with no role, and applied cleanly because nothing consumed it.
Landing a *mechanism* that errors on first contact is not fine, no matter
how carefully the failure is documented in the file itself.

**Anything not yet reconciled against reality ships OFF, behind a
default-false flag.** The canonical shape is
`synology_vpn_enabled: false` in the role's `defaults/main.yml`, with the
opt-in command in a comment. Gate on this whenever any of these is true:

- API field names / payload shapes are guesses awaiting a first-apply
  capture (the `OUT_KEYS`-flip pattern — the *capture* is the gated run)
- the change needs a credential, keytab, or secret that is not in
  OpenBao yet
- the documented next step is "apply it and iterate" — that sentence is
  the tell that it does not belong in an unattended pipeline
- a new role is composed into a baseline (`synology_base`,
  `profiles/base.nix`, the ansible `base` role) that runs on every host

**Why this is an availability problem, not a tidiness one.** The deploy
is staged: `deploy-pre` (Ansible substrate) → self-update barrier →
`deploy-post` (NixOS systems, tofu config, verify). A failure in an early
phase means the later phases **never run** — so one appliance role that
exits non-zero silently blocks NixOS rollout and every tofu target for
the entire fleet until someone notices. A "harmless" red is not harmless;
it is a stop-the-world on the whole delivery path. (See also
[[nixos-rebuild-exit4-false-deploy-failure]]: the converse trap, where a
red phase hides a *successful* switch.)

**Corollary for error design.** A loud, well-worded failure is the right
behaviour *once something is running* — never silently misconfigure. But
a good error message does not make a failing task safe to merge. Fail
loudly **and** ship gated off; those are two separate obligations, and
satisfying the first has repeatedly felt like satisfying both.

**Precedent:** PR #524 (`synology_vpn`) shipped with unconfirmed DSM
field names, was composed into `synology_base`, and took the fleet deploy
red on merge — the "first apply" its own spec described as an interactive
operator step was in fact executed unattended by CD. The role's
`privilege` subcommand *was* gated (because guessing at an access-control
payload is obviously unsafe); the `openvpn` subcommand was not (because
the danger there was operational rather than semantic). Both questions
have to be asked.

## Common Commands

The flake lives in `nix/`. Run from the repo root with the `./nix` ref shown
below, or `cd nix` and drop the prefix.

```bash
# Validate the flake (Nix syntax + module type checking)
nix flake check ./nix

# Build a system config without deploying
nix build ./nix#nixosConfigurations.krg-prod.config.system.build.toplevel
nix build ./nix#nixosConfigurations.waiter.config.system.build.toplevel

# Inspect a config value
nix eval ./nix#nixosConfigurations.krg-prod.config.networking.hostName

# Deploy to the current machine
sudo nixos-rebuild switch --flake ./nix#krg-prod

# Deploy remotely (new nixos-rebuild: --sudo, not --use-remote-sudo)
nixos-rebuild switch --flake ./nix#krg-prod --target-host krg-admin@krg-prod.ucsd.edu --sudo --ask-sudo-password
nixos-rebuild switch --flake ./nix#waiter   --target-host krg-admin@137.110.161.67 --sudo --ask-sudo-password

# Update flake inputs (run inside nix/)
cd nix && nix flake update          # or: nix flake update nixpkgs

# Format .nix files (alejandra, via treefmt). This is the SAME formatter the
# `nix flake check` gate enforces (checks.formatting), so always format before
# committing — unformatted Nix fails CI.
cd nix && nix fmt

# --- Proxmox hosts (ansible/) ---
cd ansible
ansible-galaxy collection install -r requirements.yml
ansible-playbook playbooks/site.yml --check     # dry run
ansible-playbook playbooks/site.yml
```

## Repository Structure

```
krg-infra/
  CLAUDE.md  README.md  LICENSE  .github/workflows/build.yml
  nix/                             # NixOS machines (physical + Proxmox guests)
    flake.nix                      # inputs + nixosConfigurations (krg-prod, e4e-prod, waiter, kastner-ml, krg-ldap, krg-vault, krg-deploy, krg-nat)
    keys/admins.json               # SHARED admin SSH keys — read by nix + ansible
    networks/trusted.json          # SHARED trusted nets / Proxmox IPSets — read by nix + ansible + PVE cluster.fw
    modules/
      docker.nix  users.nix  nix-ld.nix  impermanence.nix
      zfs.nix                      # ZFS support + auto-scrub + auto-snapshot retention (krg.zfs); WHICH datasets/cadence is per-dataset via com.sun:auto-snapshot props. NixOS hosts run the timers; fabricant (Proxmox) runs the same tool via ansible nfs_server
      nfs-home.nix                 # mount /home from NFS (krg.nfsHome) — AD user homes off the local ZFS root (enables impermanence)
      scratch.nix  scratch/        # /scratch/<lab> on PLAIN ZFS (krg.scratch) — scratchpool (striped HDD + NVMe special/L2ARC); daily cold-file overflow to NFS + self-service scratch-restore (modules/scratch/*.py). Replaced autotier (FUSE; crashed under concurrent training reads)
      local-cache.nix              # node-local /local/<user> (krg.localCache) — IDE servers + cache class OFF the NFS /home (durable NVMe dataset, no FUSE/NFS)
      samba-ad.nix                 # Samba AD domain controller (samba4Full daemon, krb5.conf, DNS/resolver, AD ports)
      sssd-ad-client.nix           # SSSD AD client (krg.adClient) — every host joins KRG.LOCAL; key-only SSH with keys served from AD (sss_ssh_authorizedkeys + OpenSSH-LPK)
      ad-group-sync.nix            # generic AD-group → local-group bridge (krg.adGroupSync) — re-derives a fixed-GID local group's members from one+ AD groups via a oneshot+10-min timer. Consumed by nvidia.nix (cudaAccessGroups → GPU device group) and docker.nix (accessGroups → docker daemon group)
      security/{firewall,crowdsec,crowdsec-bouncer,oec-qualys-trellix}.nix   # firewall is the single switch; crowdsec is the ban layer
      services/{compose-stack,node-exporter,ipmi-exporter}.nix
      services/llm.nix             # krg.llm — llama-swap + pinned CUDA llama.cpp, loopback-only OpenAI API; sha256-pinned HF model fetch; waiter models in hosts/waiter/llm.nix (ON: glimmer default on GPU 3; nano eval-only, all GPUs; qwen3-235b all GPUs + experts partly in RAM, qwen4 GPUs 2-3: the phones' models, at the phones' exact files). Researchers come first: llm-gpu-yield (services/llm/gpu-yield.py) unloads a model when a non-llama-swap process takes one of its GPUs, and gates loads onto busy GPUs; `llm-gpus` shows holders. Runbook: docs/llm-server.md
      edge.nix                     # krg.edge — per-DNS-zone public edge for Incus tenants (ADR 0017 §5): LE-terminate → re-encrypt to krg-nat:<edge_port>, verifying <tenant>.vm by chain. e4e-prod runs it as a native Traefik (*.e4e); krg-prod sets provider = "file" so its existing compose Traefik loads the routes (*.krg)
      tenant.nix                   # nixosModules.tenant — the NixOS half of the tenant contract (lib.mkTenant, ADR 0020): baseline + compose interior + vault-agent <tenant>.vm cert + repo-scoped runner
      hardware/{nvidia,fpga}.nix   desktop/xrdp.nix
    profiles/
      base.nix                     # every host: SSH hardening, auto-upgrade, OEC + CrowdSec + node-exporter + in-guest firewall; isVM enables qemu-guest-agent
      server.nix                   # krg-prod / e4e-prod role (docker, compose, ipmi exporter)
      compute.nix                  # waiter role (physical; NVIDIA/FPGA/XRDP/ZFS)
      directory.nix                # krg-ldap role: Samba AD DC (realm KRG.LOCAL)
    hosts/{krg-prod,e4e-prod,waiter,krg-ldap}/{default,hardware-configuration}.nix
    users/admin.nix                # local break-glass admin (krg-admin/e4e-admin); home /var/lib/<account> (OFF /home, so an NFS /home mount can't shadow it); keys from keys/admins.json; human users come from Samba AD
    docker-compose/                # compose stacks mounted by the flake
      krg-prod/                    # the lab-wide services stack (Traefik, Authentik, Grafana, …) wired into nix/hosts/krg-prod/default.nix
      dcgm-exporter/               # standalone NVIDIA DCGM exporter, wired by modules/hardware/nvidia.nix (krg.nvidia.dcgmExporter) — there is no per-host waiter/ dir, just this
  ansible/                         # Proxmox hypervisor hosts (Debian/PVE)
    ansible.cfg  requirements.yml
    inventory/
      hosts.yml                    # the Proxmox hosts (group: proxmox) — currently one host, "fabricant"
      group_vars/{all,proxmox}.yml # next to the inventory (so ansible-playbook loads it): all.yml = generic baseline (keys/trusted nets via the shared files); proxmox.yml = PVE-specific
      host_vars/fabricant.yml      # fabricant-ONLY vars (NFS shares, ZFS limits, host.fw rules)
    playbooks/site.yml             # all hosts → base; proxmox group → proxmox_firewall; fabricant → zfs_limits + nfs_server
    roles/
      base/                        # THE baseline: OS basics (timezone, packages incl tmux, unattended upgrades, sysctl) + composes the security/monitoring roles below (import_role, ordered: krg_admin → ssh_hardening → crowdsec → monitoring → oec)
      krg_admin/                   # key-only sudo krg-admin (mirrors nix/users/admin.nix)
      ssh_hardening/               # disable password auth, root key-only (the breach fix)
      crowdsec/                    # community CTI + local scenarios — the fleet brute-force/ban layer
      monitoring/                  # node + ipmi exporters (systemd) — on every host via base
      oec_qualys_trellix/          # campus-mandated Qualys + Trellix (set oec_installer) — via base
      proxmox_firewall/            # PVE cluster.fw + per-guest <vmid>.fw + per-node host.fw (host rules eval before cluster rules; proxmox group, separate play)
      zfs_limits/                  # quota/reservation on EXISTING ZFS datasets — caps VM storage so user data wins (fabricant ONLY play)
      nfs_server/                  # NFSv4 exports on ZFS datasets under <pool>/nfs (fabricant ONLY play; NFS tcp/2049 opened via fabricant host.fw); ALSO schedules zfs-auto-snapshot (systemd timers) for the opted-in shares — Proxmox has no NixOS services.zfs.autoSnapshot, so retention here MIRRORS nix krg.zfs.autoSnapshot, scoped opt-in via --default-exclude
  terraform/                       # OpenTofu layer — one root module (own state+creds) per target
    README.md  .gitignore          # layer conventions; .gitignore is top-level (covers all targets: *.tfstate*, *.tfvars)
    e4e-nas/                       # Synology DSM (synology-community/synology): containers/packages/scheduler.tf + FileStation folders; Garage CONFIG lives in the ansible role (ADR 0007), here = just the dirs/folders it needs
    authentik/                     # BUILT (goauthentik/authentik): SSO apps/providers/flows/groups/LDAP-outpost (applications_{krg,e4e}.tf, data.tf, groups.tf, ldap.tf, outpost.tf) + writes generated OIDC client secrets to OpenBao (vault_secrets.tf, roster_secrets.tf)
    openbao/                       # BUILT (was "vault/"; openbao provider): KV-v2 mount + AppRole auth + per-role policies (krg-deploy, krg-prod) — structure not values (main.tf)
    grafana/                       # BUILT (grafana/grafana): dashboards/datasources/folders/teams/SSO — reads grafana-oidc from OpenBao (sso.tf)
    temporal/                      # BUILT (temporal provider): namespaces/config on the lab-wide Temporal cluster (temporalio/server on krg-prod, workflows.krg.ucsd.edu) — declared here, not via one-off tctl
    secrets/                       # BUILT (openbao provider): mints the OIDC client-secrets + DB passwords krg-prod services need at startup into OpenBao (secret/krg-prod/authentik-managed/*) — runs early (before P2 vault-agent renders consume them); fixes the deploy-DAG ordering
  spec/e4e-nas/                     # declarative DSM source of truth (shares/groups/smb-globals/nfs-exports/acls/users/garage/git-lfs) — consumed by ansible synology_* roles; seeded from docs/e4e-nas-dsm.md
  docs/
    creating-a-user.md             # AD user-creation runbook
    e4e-nas-dsm.md                 # DSM runbook: the NAS settings with no API (AD join, shares/ACLs, firewall, SSH, snapshots, updates) — → break-glass once spec/ seeded
    krg-prod-iac.md                # krg-prod IaC architecture + NAS standup plan (how the spec maps onto this repo)
    onboarding-{fishsense,reference-manager,e4e-website}.md  # per-tenant admin runbooks: Incus slot boundary, gates, the flip PR, the DNS ask
    handoff/<tenant>/              # copy-in INTERIOR drafted here for a tenant repo (flake.nix + deploy/incus/* + workflows): fishsense-lite, fishsense-services, reference-manager, e4e-website
    adr/                           # Architecture Decision Records — 0001 IaC-source-of-truth, 0002 Garage, 0003 Garage-on-NAS, 0004 VM-IO-budget, 0005 repo-integration/OpenTofu/krg-deploy, 0006 no-OEC-on-DSM, 0007 DSM-ansible-not-terraform, 0008 e4e-prod-tenant-platform, 0009 lab-internal-PKI-AD, 0010 AD-structure-as-IaC, 0011 cross-layer-deploy-ordering, 0012 endpoint-device-management, 0013 SSO-Authentik-front-door, 0014 proxmox-auth-ldap-outpost, 0015 fleet-wide-container-logs-Loki (Proposed), 0016 developed-apps-one-trust-tier, 0017 incus-nat-self-serve-platform (re-realizes 0008), 0018 monitoring-long-running-vms, 0019 proxmox-to-incus-migration, 0020 tenant-deploy-contract-mkTenant, 0021 tenant-TLS-vault-agent-and-secret-zero, 0022 tenant-runners-github-app-broker (Proposed), 0023 tenant-temporal-client-cert (Proposed), 0024 fleet-update-strategy (Proposed), 0025 post-quantum-crypto-policy
```

> **Naming note:** `fabricant` now refers only to the Proxmox **host** (hypervisor,
> in the ansible inventory). The old nix `fabricant` services config was split into
> `krg-prod` (lab-wide tools) and `e4e-prod` (E4E project services).

## Architecture: Key Patterns

### 0. Firewall ownership (defense-in-depth, split by layer)

Each layer owns the firewall concern it's best at, so they don't drift:
- **In-guest NixOS firewall (`krg.firewall`) — on EVERY host, VMs included.** It
  owns *which ports* a service exposes (e.g. `samba-ad.nix` declares the AD port
  set) and gives **CrowdSec** a backend (the countermeasure to the dictionary
  attack that drove this rebuild). `profiles/base.nix` sets it `mkDefault true`.
- **Proxmox host firewall (`ansible/`) — additive perimeter.** Owns *which
  sources* may reach a VM, plus containment. Services → `ucsd`/`sealab`; compute
  (waiter) → public SSH (protected by key-only + CrowdSec). Does **not** replace
  the in-guest layer.

### 0b. Shared data across layers

Values needed by both nix and ansible live in one file each, under `nix/` (the
flake can only read its own subtree); ansible reads them across the repo:
- `nix/keys/admins.json` — admin SSH public keys (not secret).
- `nix/networks/trusted.json` — trusted nets / Proxmox IPSets + monitoring host.
- `nix/crypto/policy.json` — negotiated-algorithm policy (SSH KEX today; ADR 0025 post-quantum migration).
Edit these, not the per-layer copies.

### 1. NixOS modules vs Docker Compose

Services that were **native systemd** in Ansible (node_exporter, ipmi_exporter) use native NixOS `services.prometheus.exporters.*` modules. Everything else stays as **Docker Compose** stacks managed by `krg.composeStacks`.

The `compose-stack` module runs each stack as a `systemd` oneshot service with `docker compose --project-directory <workingDir> -f <nix-store-path> up -d`. The `--project-directory` flag makes Docker Compose resolve relative volume paths (like `./.secrets/foo.txt`) against the **working directory** (e.g. `/var/lib/krg/krg-prod/`), not the Nix store. The compose files stay read-only in the store; runtime data (databases, secrets, config) lives in the working directory.

### 2. Compose file `include:` and the directory reference pattern

`compose.yml` uses Docker Compose's `include:` directive to pull in sub-stacks. For this to work when the compose files are in the Nix store, the entire `nix/docker-compose/krg-prod/` **directory** must be in the same store path. Always reference the directory, not individual files:

```nix
# In nix/hosts/krg-prod/default.nix — correct pattern
let composeDir = ../../docker-compose/krg-prod; in
{
  krg.composeStacks.krg-prod.composeFiles = [ "${composeDir}/compose.yml" ];
}
# The whole docker-compose/krg-prod/ directory is copied to the store,
# so include: can find compose.authentik.yml etc. alongside compose.yml.
```

### 3. Adding a new machine (NixOS)

1. Run `nixos-generate-config --show-hardware-config` on the target; save as `nix/hosts/<name>/hardware-configuration.nix`
2. Create `nix/hosts/<name>/default.nix` importing the appropriate profile plus any `krg.composeStacks`
3. Add the host to `nix/flake.nix` under `nixosConfigurations`
4. `git add` the new files (a flake only sees git-tracked files), `nix flake check ./nix`, then deploy with `nixos-rebuild switch --flake ./nix#<name> --target-host ...`

### 4. Authentik app icons

**Every third-party application surfaced in Authentik must ship an app-tile icon.**
An iconless tile renders as a generic placeholder and reads as a broken/untrusted
link on the user dashboard. When you add an app to `terraform/authentik/applications_*.tf`,
add its icon in the *same* change: drop the SVG in `nix/docker-compose/krg-prod/authentik/media-icons/`
and set `meta_icon = "krg-icons/<file>.svg"`. If no clean upstream logo exists yet,
record it in that dir's `README.md` "Not yet iconed" list so the gap is tracked, not
forgotten. See `nix/docker-compose/krg-prod/authentik/media-icons/README.md` for the wiring.

## Secrets (Pre-Vault)

Secrets are **not** managed by Nix yet (future: OpenBao/HashiCorp Vault on `krg-vault`). Before starting each compose stack, manually create the required files in the working directory. Each host's `default.nix` lists required secrets in a comment. (Vaultwarden is still in use — the earlier "drop Bitwarden" decision was reversed; it serves `vaultwarden.krg.ucsd.edu`.)

**krg-prod** secrets in `/var/lib/krg/krg-prod/.secrets/`:
- `authentik_postgres_admin_password.txt`
- `authentik_admin_password.env` (`AUTHENTIK_SECRET_KEY=...` and `AUTHENTIK_POSTGRESQL__PASSWORD=...`)
- `authentik_traefik_token.env`
- `gf_admin_password.txt`
- `outline_secrets.env`
- `mlflow.env` (`POSTGRES_PASSWORD`, `OIDC_*` variables)

The `.secrets/` directories are in `.gitignore`.

## Runtime Config Directories

The grafana/prometheus/loki compose services mount config from the working directory. Before starting the krg-prod stack, populate:
- `/var/lib/krg/krg-prod/grafana/` — Grafana config
- `/var/lib/krg/krg-prod/loki/loki-config.yaml` — Loki config
- `/var/lib/krg/krg-prod/loki/config.alloy` — Grafana Alloy log-shipper config (replaced Promtail, EOL 2026-03-02; tails `/var/log` + the systemd journal)
- `/var/lib/krg/krg-prod/prometheus/prometheus.yml` — Prometheus scrape config (targets the renamed hosts; the dead `ansible_deploy_monitor` `:9000` job and the not-yet-provisioned `kastner-ml` targets are the remaining cleanups)
- `/var/lib/krg/krg-prod/blackbox-exporter/blackbox.yml` — copy from `nix/docker-compose/krg-prod/blackbox-exporter/blackbox.yml`

## Pending Items

- [x] **DNS/URL migration for krg-prod** — DONE (machine + CNAME rename plan). Lab-wide services consolidated onto `*.krg.ucsd.edu`: `auth.fabricant`→`auth.krg`, Grafana `dashboard.waiter`/`grafana.krg`→**`monitoring.krg.ucsd.edu`**, `wiki.fabricant`→`docs.krg`, `roster.e4e`→`roster.krg`, `github-sync.e4e`→`github.roster.krg`, `workflows.fishsense.e4e`→`workflows.krg`, `vault.e4e-gateway`→`vaultwarden.krg`. Updated across Traefik router rules (authentik/grafana/outline), the compose.yml traefik aliases, Authentik `AUTHENTIK_HOST`, Outline `URL` + OIDC URIs, `grafana.ini` `root_url`, and the Prometheus probe + scrape targets (`fabricant-prod.ucsd.edu`→`krg-prod.ucsd.edu`). **s3** (`s3.krg.ucsd.edu`) is served by the **fabricant** hypervisor's storage pool, not krg-prod's Traefik (architecture decision — the pool lives there). E4E project APIs (`api.fishsense`, `api.smartfin`) move to **e4e-prod**. **Still external (DNS layer, not this repo):** publishing the actual CNAME records.
- [~] SSSD AD client integration — **built into the baseline on both layers** so every host joins Samba AD (`KRG.LOCAL`) and humans log in with their AD accounts (only `nix/users/admin.nix` break-glass stays local). nix: `krg.adClient` (`nix/modules/sssd-ad-client.nix`), enabled in `profiles/base.nix` (the DC sets `isDomainController`). ansible: `roles/ad_client`, composed into the `base` role. Both: algorithmic ID mapping (auto uid/gid), key-only SSH with keys served from AD (`sss_ssh_authorizedkeys` + the OpenSSH-LPK `sshPublicKey` schema extension), access restricted to `Domain Admins` by default (widen per host). User-creation runbook: `docs/creating-a-user.md`. **Status** (per `docs/joining-a-host-to-the-domain.md`): krg-ldap provisioned + keytab exported; **waiter joined 2026-05-21**; fabricant + krg-prod + e4e-prod still pending domain join + on-box validation. Compute hosts widen via `krg.adClient.allowedGroups` (waiter: `Domain Admins` + `Waiter`). Do NOT import the old domain's password hashes — they're compromised; users get new passwords.
- [x] Real SSH public keys added to `nix/keys/admins.json` (chris, dzuberi, dzube, shperry for krg-admin; chris, shperry, treez for e4e-admin — all ed25519). Shared by both layers.
- [ ] Replace placeholder `hardware-configuration.nix` files for the unbuilt hosts (waiter's is real; krg-prod/e4e-prod/krg-ldap pending first deploy).
- [~] Qualys Cloud Agent + Trellix HX (xagt): nix module `nix/modules/security/oec-qualys-trellix.nix` (enabled for all hosts via `base.nix`); Ansible counterpart `oec_qualys_trellix` role built and composed into the `base` role (runs on every host; set `oec_installer` to the vendor archive, else it no-ops). Installer archive at `/var/lib/krg/oec/oec-qualystrellixinstallers-linux.tgz` (NOT in git — live credentials). **Both sides still need on-box validation.**
- [~] Samba AD domain controller (`krg-ldap`, VMID 100 on the `fabricant` Proxmox host): `nix/modules/samba-ad.nix`, enabled via `nix/profiles/directory.nix` (new forest `KRG.LOCAL`, `SAMBA_INTERNAL` DNS). **Provisioned** on-box (`samba-tool domain provision`) and **keytab exported** to members (`samba-tool domain exportkeytab` — see `docs/joining-a-host-to-the-domain.md`). Still pending: populate AD users/groups (no real principals yet — see [[krg-local-ad-principals-pending]]), and lab-group widening per host.
- [~] Proxmox host hardening (`ansible/`): the `base` role IS the baseline — OS basics + `krg_admin` + `ssh_hardening` + `crowdsec` + `monitoring` (node + ipmi exporters) + `oec_qualys_trellix`, composed in order via `import_role` (secure + up to date + monitored + enrolled by default). `proxmox_firewall` (`cluster.fw` templated from `trusted.json` + per-guest `<vmid>.fw`, e.g. `100.fw` for krg-ldap) is a separate `proxmox`-group play — **it fixes the live cluster.fw finding** (SSH + exporters currently open to `+dc/public`). All roles built; **inputs filled**: `inventory/hosts.yml` has `fabricant` (running in `ansible_connection: local` mode on the PVE host itself), real admin keys are in `nix/keys/admins.json`, and `nix/networks/trusted.json` has real CIDRs/IPSets. **Pending:** point `oec_installer` at the vendor archive on fabricant + on-box validation of the full play.
- [ ] nix in-guest service-SSH restriction (read `ucsd`/`sealab` from `trusted.json` so service hosts restrict 22 in-guest too).
- [~] **Docker published-port firewall bypass.** Docker DNATs published ports through the FORWARD path, bypassing `krg.firewall`'s nftables INPUT rules — so the in-guest firewall can't govern container ports. **Done:** `krg.docker.defaultPublishAddress` (`nix/modules/docker.nix`, default `127.0.0.1`) binds unspecified publishes to loopback fleet-wide, so DBs/exporters (authentik Postgres, loki, blackbox) stay off the external interface; intentionally-public ports opt in with `0.0.0.0:` (Traefik 80/443, dcgm 9400). It also tightens ad-hoc `docker run -p X:Y` on compute boxes to loopback (use `-p 0.0.0.0:…` or an SSH tunnel to expose). **Still open:** ports bound to `0.0.0.0` for *remote* scraping — notably **dcgm 9400 on physical/public waiter** — remain world-reachable; `krg.firewall.monitoringPorts = [9400]` (nvidia.nix) does NOT enforce against the Docker-forwarded port. Needs a `DOCKER-USER`/nftables FORWARD rule restricting 9400 to `monitoringSourceIp` — must match on the external ingress interface (`eno1` on waiter) so container-to-container traffic isn't dropped; wants on-box validation.
- [ ] **Fleet-wide container logs → Loki/Grafana** ([ADR 0015](docs/adr/0015-fleet-wide-container-logs-loki.md), Proposed). Two gaps: (1) Docker has **no `log-driver`** set (`nix/modules/docker.nix`) so it defaults to `json-file` — container app stdout lands in `/var/lib/docker/containers/*-json.log`, **not** the journal Alloy reads, so even on krg-prod the Loki datasource is empty of container content (the `loki/config.alloy` comment claiming otherwise is wrong); (2) Alloy is a krg-prod-only compose service and Loki is loopback-only, so the rest of the fleet has no shipper and no path to Loki. Plan: set the daemon `log-driver = journald` fleet-wide (A), promote Alloy to a native per-host module in `base.nix` + an ansible role with a `host` label (B), expose a Loki push endpoint via Traefik 443 authed by **mTLS over the fleet OpenBao PKI** — not a raw port (Docker-FORWARD bypass above), not a shared basic-auth secret (C), and add Loki retention/compactor before fan-in (D). **[ADR 0017] reshapes it:** the Incus/NAT platform's instances (developed-app tenants *and* self-serve VMs) are extra appliance-like / user-owned log sources whose shipper lives in the **Incus golden template** (*not* `base.nix`), and whose **ephemeral root / TTL-reap makes central shipping the only forensic record** — for OEC-exempt ephemeral self-serve VMs it's a **named compensating control of the 0017 §7 ITS carve-out**, not just observability (part E). Loki stays **single-tenant with a `tenant`/`instance` label** (NOT `X-Scope-OrgID`) — instances are semi-trusted and the Incus VM is the boundary, so cross-instance read isolation is out of the threat model; per-stream rate limits cover noisy-neighbor, org-id reserved per-instance if retention/quota/scoped-view is ever needed. Persistent instances gated on secret-zero-into-persistent-instances (0017 §7); ephemeral self-serve VMs use a template-issued write-only push identity, so they ship first. Sequence A(on krg-prod)→D→C→B→E. *(Supersedes the earlier nested-microVM/`krg.tenants` framing, retired by 0017.)*
- [ ] **REMOVE the temporary Go 1.27 rebuild of the `platacard/temporal` tofu provider** (`nix/hosts/krg-deploy/tofu-temporal-provider.nix` + its import in `nix/hosts/krg-deploy/default.nix` + the lock-version warning in `deploy/deploy-tofu.sh`). It exists only because the registry's v0.26.0 (the latest as of 2026-12-30) was built with go1.26.0, which can't verify the ML-DSA PKI chain planned in ADR 0025 step 7. krg-deploy's runner points tofu at the rebuild via a `dev_overrides` CLI config. **Remove when** `go version` on the registry binary of the version `terraform/temporal/.terraform.lock.hcl` pins prints go1.27 or newer. Until then, after every Renovate bump of the provider, rebuild the override at the new version (the deploy logs a `::warning::` when the lock and the override disagree).
- [ ] TOTP 2FA on the PVE realm; PVE web-UI brute-force jail (needs `filter.d/proxmox.conf`); PVE patching + persistence hunting (post-breach).
- [ ] Add Vault for secrets management (replacing manual `.secrets/` population).
- [x] **waiter NFS `/home` + impermanence — DONE + validated on-box (2026-05-21).** `/home` is served from fabricant (`rpool/nfs/home`, ansible `nfs_server`) and mounted on waiter via `krg.nfsHome` (`modules/nfs-home.nix`), moving user homes OFF the rolled-back root. `krg.impermanence.enable = true` (PR #12), validated across two reboots (rollback fires each boot; `/persist` preserves keytab/host-keys/machine-id + the break-glass admin home `/var/lib/<account>`; `/home`, AD, 0 failed units). Two boot bugs were fixed to get here: the `/home` mount is now a plain `nofail` mount (NOT `x-systemd.automount`, which wedged early boot — PR #9), and `modules/impermanence.nix` reseeds `/usr/bin/env` in initrd to survive systemd 258's empty-`/usr` PID1 freeze (PR #11). Recovery if a blanked root ever freezes: GRUB `boot.debug1mounts` → recreate `/usr/bin/env`. (Docker has its own `nvmepool/docker` dataset, durable regardless.)
- [x] **Gate AD logins on the NFS `/home` mount (impermanence data-loss window) — DONE (PR #13).** The window: with impermanence + the `nofail` `/home` mount, if fabricant (NFS) is down at boot `/home` is left unmounted; an SSSD-cached AD login then triggers `pam_mkhomedir` to create an ephemeral home on the rolled-back root, wiped on the next reboot. Closed by `krg.nfsHome.requireMountForLogin` (default **on**) in `nix/modules/nfs-home.nix`: a `pam_exec` **account** check (added to sshd + login) denies any user whose home is **under the NFS mountpoint** when that mount is not active, relaying the reason to the user; break-glass `krg-admin` (home `/var/lib/<account>`, off `/home`) matches nothing and logs in normally, so the box stays recoverable while NFS is down. Enabled on waiter (it doesn't override the default). (The newer `krg.scratch` per-user dirs apply the same fail-closed guard for `/scratch`: created only while the mount is active.)
- [ ] **Second AD DC (remove the krg-ldap SPOF).** Today every host's login depends on the single `krg-ldap` VM on the `fabricant` hypervisor. Plan: stand up a second Samba AD DC on **another Proxmox host** before go-live. When it lands, let members fail over — either drop the pinned `krg.adClient.server`/`serverIp` so SSSD uses DNS SRV autodiscovery, or extend the module to list both DCs (and pin both in `/etc/hosts`). Until then, the SSSD offline cache (`cache_credentials=true`) + local break-glass `krg-admin` are the only continuity if krg-ldap is down.
- [~] **e4e-nas (Synology DSM) under IaC management — PR #8 (built, pending bring-up).** Three-layer surface: **terraform/e4e-nas/** (community `synology` provider for Container Manager / packages / scheduler / VMs — scaffolded, resources commented pending provider-attr verification + DSM API creds); **spec/e4e-nas/*.yml** (20 declarative spec files — shares, ACLs, SMB, NFS, users, groups, DSM web/system, security, notifications, app portal, SSH, AD, dsm-updates, security-advisor, external-access, quotas, snapshots, hyper-backup); **ansible/synology/** (self-contained subtree — 20 roles + composer + own ansible.cfg/inventory/group_vars; `rm -rf ansible/synology/` is the decommission). Roles wrap synowebapi/synouser/synoshare/synoacltool via `script:`+`raw` (DSM py3.8 is below ansible's module floor). **synology_base** composer enforces a load-bearing order: dsm_system → users → ssh → security → external_access → dsm_web → services → notifications → security_advisor → dsm_updates → ad (AD last, anti-lockout). Hardening: e4e-admin break-glass + key-only SSH + Telnet/SFTP off, QuickConnect/UPnP off, autoblock 3/24h/permanent, SMB3-min/NTLMv1-off, FTP/AFP off, SNMPv3 (krg-monitor), TLS Modern profile, Security Advisor weekly, hotfix-security DSM auto-updates. Per-share Btrfs snapshot retention; Hyper Backup declarative (jobs:[] today — destination decision open). **AD join** to KRG.LOCAL (winbind, idmap reconciled to match SSSD's algorithmic range so the fabricant-prod NFS export works). ADR 0006 (no Qualys/Trellix on DSM — DSM-native Security Advisor replaces it; compliance carve-out filing owed to UCSD ITS). 160/160 tests green; reviewed by Copilot + a full code review (4577021512), all H/M/Low items addressed. **Bring-up gates** (docs/e4e-nas-dsm.md): pre-flight live captures (Hyper Backup jobs + AppPortal lists + network — declarative sync deletes anything not in spec), .dss config backup off-box, rig validation to flip OUT_KEYS field-name mismatches, Phase 1 (Mode 2 reset → wizard → re-enter static IP → e4e-admin + NOPASSWD sudo) → Phase 3 `--check --diff` then incremental apply. **Follow-ups** (own PRs): #75 `secret/e4e-nas/users/*` AppRole in OpenBao + `synouser --setpw` task, #77 NAS in Grafana (SNMP exporter + dashboard), #85 synology-apply systemd timer on krg-deploy.
- [x] **`/scratch` — GREENFIELD ZFS-native rebuild — DEPLOYED on waiter.** Supersedes the autotier design (PR #14): autotier (FUSE) **crashed (SIGABRT) under concurrent training reads** — it wrote a RocksDB record per file open/close — and is unmaintained; removed entirely. Design (`docs/scratch-greenfield.md`, `nix/modules/scratch.nix`, `nix/hosts/waiter/disko-config.nix`): **one `scratchpool`** = 2× HDD **striped** data (~29 TiB, no redundancy, regenerable) + NVMe **special** vdev (metadata-only, striped) + NVMe **L2ARC** (striped). `nvmepool` (RAIDZ1, 4× NVMe `os` partitions) keeps OS/`/tools`/`/local`. `/scratch/krg` is a **plain ZFS mount** (no FUSE): ZFS serves hot reads from ARC→L2ARC→HDD in-kernel. **Lab isolation:** real `3770` (setgid+sticky) `Kastner Research Group` (no FUSE, no o+x hack; sticky stops members deleting each other's per-user dirs). **Snapshots OFF** on scratch-krg (regenerable + they'd pin blocks the overflow frees); cold copies on fabricant NFS stay snapshotted. **`relatime`** so the mover can pick least-recently-accessed files. **Per-user dirs** via the same `pam_exec` hook, guarded on the mount. **Overflow (capacity backstop + TTL GC, OUT of the read path):** daily `scratch-overflow` timer (Python, `modules/scratch/scratch-overflow.py`) demotes files to fabricant NFS (`/srv/scratch-cold/krg`) for two reasons, both by last-access (relatime): a **TTL sweep** moves anything idle >`maxIdleDays` (180 = 6mo on waiter) every run regardless of fullness (GC of abandoned data; active files never evicted), and a **capacity sweep** moves the coldest files when `scratchpool` >85% (down to 75%, floored at minAgeDays=14). **Fail-closed** (copy→fsync→verify size+sha256→atomic symlink-swap; `RequiresMountsFor` both mounts so it won't run if NFS is down; a local file is never unlinked until its NFS copy verifies; manifest records the sweep reason); `scratch-restore` (Python) pulls a file back self-service. Tooling is **Python on purpose** (correctness-critical but researcher-maintainable, no compile, no new toolchain; round-trip unit-tested). **Concurrency knobs (waiter, 377 GiB RAM):** ARC cap 96 GiB (~25%), `earlyoom` (systemd-oomd off), `smartd` (striped pool = no redundancy → need disk-failure warning). **Post-deploy fixes:** PR #66 (`fix(scratch): re-assert /scratch lab perms after tmpfiles-resetup`) bound the `krg-scratch-perms-<lab>` oneshot to `systemd-tmpfiles-resetup.service` after the nightly nixos-upgrade left `/scratch/krg` as `drwxr-xr-x root root` in the wild. ansible `nfs_server` exports `rpool/nfs/scratch-krg` (`no_root_squash`) as the cold overflow target; the old `bulk` cleanup (`zfs destroy rpool/nfs/bulk`) still stands. **e4e later:** add a `projects.e4e` (scratchpool/scratch-e4e is reserved scaffolding) with e4e-nas as its overflow target. **Follow-up (accepted, documented in docs/scratch-greenfield.md):** a residual restore TOCTOU — a symlinked parent-dir component swapped after `scratch-restore`'s containment checks could redirect the publish; only bites an admin running restore as ROOT on a crafted `/scratch` path (normal restores run as the owner; bytes are the user's own). Full fix = per-component `openat`/`dir_fd` traversal; deferred as disproportionate vs the tool's simple/maintainable goal (Copilot review round 15, left as a tracked follow-up not a blocker).
- [x] **node-local `/local/<user>` fast cache — DEPLOYED on waiter.** The counterpart to scratch: `krg.localCache` (`nix/modules/local-cache.nix`) moves regenerable, hot, NODE-local per-user state OFF the NFS `/home` onto a plain durable NVMe dataset (`nvmepool/local` → `/local`, legacy mount, off the `@blank` rollback — so NO `/persist` bind needed, like `/var/lib/docker`). Two kinds move: (1) **IDE remote servers** `~/.vscode-server` + `~/.cursor-server` via a login-time **symlink** into `/local/<user>/`; (2) the **cache class** — `XDG_CACHE_HOME`, `HF_HOME`, `TORCH_HOME`, `CONDA_PKGS_DIRS`, `npm_config_cache` — via `environment.shellInit` exports computed with `id -un` (only when `/local/<user>` exists). Only **caches** move; conda **envs**/real data stay in `/home`. **Why not `/home`:** small-file/watch-heavy IDE + cache I/O is exactly NFS's worst case (inotify doesn't cross NFS → polling watchers), and it's regenerable so it doesn't deserve durable network home space. **Why not `/scratch`:** scratch DEMOTES cold files to NFS when the pool fills (opposite of what you want for a dev cache) — `/local` is the deliberately boring pure-NVMe path that never overflows. **Per-user dir** auto-created by a `pam_exec` session hook (order 13500, `optional` so it never blocks login), guarded on `/local` being mounted; the **symlink is never created over an existing real path** (so an existing `~/.vscode-server` on NFS is untouched). On **waiter** (`krg.localCache.enable + perUser.enable`). **MIGRATION:** existing users opt in once with `rm -rf ~/.vscode-server` (then next login symlinks it). **Post-deploy fix:** PR #68 (`fix(local-cache): self-heal dangling IDE-server symlinks`) made the login hook recover when `/local` is reprovisioned (e.g. disko repartition) and the home-side symlink is left dangling — observed in the wild as `mkdir: cannot create directory '~/.vscode-server': File exists` on Remote-SSH connect.
- [x] **reference-manager tenant (`bib.krg.ucsd.edu`) — LIVE 2026-10-07, the first krg-zone Incus slot.** E4E reference manager (UCSD-E4E/e4e-reference-manager, PUBLIC) on an Incus slot exactly like fishsense (10.100.0.11, krg-nat:30444, fronted by krg-prod's `krg.edge` with `provider = "file"`, whose routes hot-reload with no stack restart). Runbook + bring-up log + verify results: `docs/onboarding-reference-manager.md`; original copy-in interior `docs/handoff/reference-manager/` (the app repo is now its source of truth). Remaining: a human browser login + PDF upload (the server-side storage path, CORS and OIDC wiring are verified). **Gotchas learned:** (1) Garage CORS `AllowedHeaders` is case-sensitive and browsers send `access-control-request-headers` lowercase (`synology_garage` lowercases since #561; test preflights lowercase). (2) **One Incus network forward per listen address**: every exposed tenant is a port in the ONE shared `incus_network_forward.edge` (#563); a per-tenant forward broke at the 2nd tenant. (3) On first converge the freshly-registered runner grabs any QUEUED app Deploy job and races the manual switch; cancel queued runs first, or reset-failed the selfupdate unit + restart the runner after. (4) translation-server 2.0.4's entrypoint `git pull`s translators its Node 10 can't run; use `entrypoint: ["npm","start"]`. (5) The app releases via release-please (v1.0.0). (6) A "success" Deploy fleet run can be an ~8 s no-downgrade skip; confirm "systems + config + verify" ran. **Platform follow-ups found:** `deploy-authentik-sync.sh` targets container `authentik_worker` but it runs as `krg-prod-authentik_worker-1` (sync fails every deploy, non-fatally); every deploy restarts `openbao-agent` on krg-prod. The full-stack bounce this used to cause is gone (`krg-prod.service` now uses `failClosedOn`, not `requires`, ADR 0024 P1). As of 2026-12-20 a deploy's agent restart re-fires only the Temporal (`temporal`, `temporal-ui`) and `outline-group-sync` reloads; Authentik and the rest stay up.
- [~] **e4e-website tenant — the E4E website publish agent (UCSD-E4E/website2.0), BOOTED (flip PR; gates below were the precondition).** Replaces the retired `deploy@kastner-ml`. Jacobs hosting (`mywebsite.eng.ucsd.edu`) SSH is **campus-only**, so GitHub-hosted CI builds `_site/` and a runner-only krg-nat slot (no edge, no nat_ip) rsyncs it to `e4e@mywebsite:htdocs/` via a root-owned-key `e4e-website-publish` unit the runner may only *start* (key via `LoadCredential`, never visible to workflow code). Landed: `terraform/incus` boundary (`image = ""`), `terraform/openbao` AppRole (needs privileged apply), `terraform/secrets/e4e_website.tf` (generated ed25519 keypair; new `hashicorp/tls` provider). Runbook `docs/onboarding-e4e-website.md`, copy-in interior `docs/handoff/e4e-website/`. **Gates before the flip** (`image = "krg-golden"`): privileged openbao apply; public key installed in `~e4e/.ssh/authorized_keys` on mywebsite (the one non-IaC step: ETS host); website2.0 carries the interior + `flake.lock`; runner GitHub App installed on website2.0; cancel queued `deploy` jobs before first converge.
- [x] **Git LFS server (`lfs.e4e.ucsd.edu`) — giftless on e4e-nas, LIVE 2026-10-22.** `spec/e4e-nas/git-lfs.yml` + `ansible/synology/roles/synology_git_lfs` (`synology_git_lfs_enabled`, on). GitHub-token auth (repo push = LFS write), `restrict_to` UCSD-E4E only, **local storage** in `/volume2/git-lfs-store/giftless` (snapshotted share; Garage S3 is the fallback if streaming through giftless proves slow). Image is `ghcr.io/datopian/giftless` — NOT docker.io (deprecated, different entrypoint → exit 127). The `git-lfs-store` share already holds ~54 GiB of **legacy Dec-2024 LFS objects** (flat oid layout, orphaned uids) — leave them alone. Repos opt in with a `.lfsconfig` (`url = https://lfs.e4e.ucsd.edu/UCSD-E4E/<repo>.git/info/lfs`); users authenticate with a GitHub PAT as the password. **Cert gotcha fixed alongside:** `synology_certificate` now resolves duplicate-CN certs by real SANs before expiry, and `bind-services` moves every ReverseProxy entry its cert covers. Before that, a stale DSM-minted duplicate won and new reverse-proxy entries kept the old cert.
