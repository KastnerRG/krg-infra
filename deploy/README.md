# deploy/ — push-to-main continuous deploy

`git` is the single source of truth ([ADR 0001](../docs/adr/0001-iac-source-of-truth.md)).
These scripts apply `main` to the live fleet from the **control node, krg-deploy**
([ADR 0005](../docs/adr/0005-repo-integration-opentofu-krg-deploy.md)) — turning the
pull-based nightly apply (NixOS `system.autoUpgrade` + the krg-deploy `ansible-apply`
timer) into a **push-triggered** apply.

## How it fits together

```
push to main
   │  (build.yml: nix flake check + per-host builds)   ─┐
   │  (tests.yml: pytest helpers + drift detector)     ─┤ ALL must be green
   │  (lint.yml)                                        ─┤
   ▼                                                    │
.github/workflows/deploy.yml  ──(workflow_run, gated)───┘
   │   MULTISTAGE (ADR 0011) — three jobs so the control node can self-update:
   │
   ▼ Job 1  deploy-pre        runs-on [self-hosted, krg-deploy]
 phase 0    deploy-nixos.sh   DEPLOY_NIXOS_HOSTS="krg-vault krg-ldap"  (foundation: OpenBao + AD DC/firewall)
 phase 1    deploy-ansible.sh ansible-playbook site.yml  (substrate: Proxmox + NFS exports; Synology opt-in)
 phase 1.5  deploy-tofu.sh    TOFU_TARGETS=secrets  (generate before use)
 phase 1.9  deploy-self-update.sh  BUILD krg-deploy; if changed, TRIGGER the declarative root switch unit
   │
   ▼ Job 2  await-selfupdate  runs-on ubuntu-latest  (only if a self-update was scheduled)
            await-self-update.sh  wait-loop: watch the runner drop offline → return online (GitHub API)
   │
   ▼ Job 3  deploy-post       runs-on [self-hosted, krg-deploy]  (resumes on the updated control node)
            deploy-self-verify.sh  assert /run/current-system == the target Job 1 built
 phase 2    deploy-nixos.sh   DEPLOY_NIXOS_HOSTS="krg-prod e4e-prod waiter kastner-ml"  (systems: services + compute)
 phase 3    deploy-tofu.sh    tofu apply per target  (config; creds from OpenBao, opt-in via TOFU_TARGETS)
 phase 3.5  deploy-rerender-secrets.sh  reconcile Authentik tokens (required on krg-prod)
            deploy-roster-invitations.sh  fast-forward/build roster main, reload, verify effective API credentials
 phase 3.6  stage-tenant-secret-zero.sh  push each Incus tenant's provision creds — vault-agent secret-zero (ADR 0021 §3) + github-runner registration token (ADR 0022 §3); best-effort
            (mint-runner-token.sh  helper: GitHub App → runner registration token, ADR 0022 §2)
 phase 4    deploy-verify.sh  OEC + AD membership, whole fleet  (the ONLY gates; fatal here)
```

**Why three jobs (control-node self-update).** krg-deploy runs the deploy, so it
can't `nixos-rebuild switch` itself inline — the switch restarts the github-runner
that *is* the job. Historically it was excluded from every phase and only self-updated
via the nightly `autoUpgrade`, so a control-node change (its firewall, `known_hosts`,
resolver, the runner itself) could take a day to land — or strand you if it locked
SSH. The multistage flow fixes that.

The runner is a hardened sandbox (`NoNewPrivileges` + `ProtectSystem=strict`), so it
can neither `sudo` nor run a system switch in its own mount namespace. The switch
therefore lives in a **declarative root, host-context systemd unit** on krg-deploy
(`systemd.services.krg-deploy-selfupdate` in
[`nix/hosts/krg-deploy/default.nix`](../nix/hosts/krg-deploy/default.nix)); a **polkit
rule** authorizes the runner user (krg-admin) to `systemctl start` *only that unit* —
no sudo, hardening intact. Then:

- **Job 1** builds krg-deploy and, if it changed, triggers that unit (`systemctl start
  --no-block`). The unit delays ~45 s (so this job finishes + reports first), stops the
  runner, switches to the flake (same source as the nightly `autoUpgrade`), and restarts
  the runner — detached from the job.
- **Job 2** — a GitHub-hosted "cloud machine", because the self-hosted runner is the
  thing going down — waits for the runner to drop offline and return online (it watches
  the runner-registration API, not a direct ping: the control-node firewall admits only
  UCSD/ops, not a GitHub-hosted IP).
- **Job 3** verifies the switch took (`/run/current-system` == the built target — the
  safety net, since the detached unit can't fail the job that triggered it) and runs
  the rest.

Switch-only — a control-node change that needs a reboot activates but does **not**
reboot unattended. **Bootstrap:** the unit + polkit rule are declarative, so they must
already be on krg-deploy before the push path can trigger them — land them via one
nightly `autoUpgrade` or a manual `nixos-rebuild switch` first (`deploy-self-update.sh`
fails with a clear message until then).

The runner itself is declarative — `services.github-runners.krg-deploy` in
[`nix/hosts/krg-deploy/default.nix`](../nix/hosts/krg-deploy/default.nix). It runs
as `krg-admin`, reusing the control node's existing fleet identity (SSH keys +
`sudoNoPassword` on every host, the same identity the nightly `ansible-apply` timer
uses).

## What each script does

| Script | Applies | Notes |
|---|---|---|
| `deploy-nixos.sh` | the hosts in `DEPLOY_NIXOS_HOSTS` (unset = all: krg-vault, krg-ldap, krg-prod, waiter, kastner-ml) | **Rebuild only — no verification** (OEC/AD checks moved to `deploy-verify.sh`). `--build-host = --target-host` so each host builds its own closure (krg-deploy only evaluates). The phased pipeline calls it **twice** — `DEPLOY_NIXOS_HOSTS="krg-vault krg-ldap"` (phase 0, foundation) then `"krg-prod waiter kastner-ml"` (phase 2, systems); unset rebuilds the full set in dependency order for a manual run. **krg-deploy is excluded** (it runs the job; stays current via nightly `autoUpgrade`). **e4e-prod is omitted** until provisioned. **Stages the OEC installer to each host before the switch** so `oec-install` enrolls on the same run (see *OEC*). **Also stages the vault-agent secret-zero** for any `krg.vaultAgent` host (waiter/kastner-ml/krg-prod): krg-deploy reads the role-id + mints a fresh secret-id via its AppRole and pushes both to `/var/lib/krg/openbao-agent/` before the switch, so `openbao-agent` can authenticate — no hand-placed secret-id (only krg-deploy's own is bootstrapped out-of-band). Needs `terraform/openbao` applied (the host's AppRole + the krg-deploy `+/role-id` read grant). |
| `deploy-ansible.sh` | `ansible/playbooks/site.yml` (Proxmox) | Synology is **opt-in** (`DEPLOY_SYNOLOGY=true`, off by default) — its declarative sync deletes, and bring-up has gates (see [docs/e4e-nas-dsm.md](../docs/e4e-nas-dsm.md)). Galaxy collections (`ansible/requirements.yml`) must be **provisioned on the control node** (not installed per-run — matches the nightly `ansible-apply`); deterministic/Nix-managed collections tracked in #129. **Passes `oec_installer` so the Proxmox hosts enroll the OEC daemons too** (see *OEC*). AD membership **converges in warn-mode** (`ad_require_joined` default-false); the strict gate is phase 4. |
| `deploy-tofu.sh` | the targets named in `TOFU_TARGETS` | **Active; creds from OpenBao, no secrets on disk.** krg-deploy logs into OpenBao with its AppRole (the same `openbao-role-id`/`openbao-secret-id` the Ansible leg uses) and reads each target's creds from KV at apply time (paths below). **Opt-in:** only targets listed in `TOFU_TARGETS` apply (empty by default — like `SYNOLOGY_TAGS` scopes the synology converge); a listed target whose KV secret isn't seeded **skips** with a notice. A ready target with no `TOFU_STATE_PASSPHRASE` **hard-fails** rather than writing plaintext state (ADR 0005). State persists under `TOFU_STATE_ROOT` (CI checkout is ephemeral), always encrypted. **`openbao` is special** — it provisions OpenBao's own auth, so it can't use that AppRole; apply it manually with a privileged `TOFU_OPENBAO_TOKEN` (see below). |
| `deploy-verify.sh` | nothing — **read-only checks** the whole fleet | **Phase 4: the single verification phase.** Asserts the OEC daemons (Qualys + Trellix) are active on every host + the control node, and that every host **configured** as an AD member passes `adcli testjoin` — NixOS hosts (gated on `krg.adClient.enable`, read from the flake) and the Proxmox hosts (ad-hoc against the `proxmox` group). Health gates live **only** here, after every layer has converged, so a gate can't deadlock the stage that satisfies it (ADR 0011). Fatal — any down daemon or broken join fails the deploy. `DEPLOY_VERIFY_AD=false` skips the AD checks for a first total bring-up. |
| `deploy-self-update.sh` | **triggers** krg-deploy's own switch (phase 1.9, Job 1) | **Control-node self-update — build + trigger, never switch inline.** Builds krg-deploy from the CI-green checkout and compares the toplevel to `/run/current-system`. If unchanged → emits `selfupdate=skipped` and the pipeline skips the watcher. If changed → `systemctl start --no-block krg-deploy-selfupdate@<commit>.service`, the declarative root template unit pinned to the checkout's commit, so a merge landing mid-deploy can't move the switch onto a different commit than the one built here. polkit authorizes only full 40-hex instances, with no sudo. The unpinned `krg-deploy-selfupdate.service` (main HEAD) is used only as a bootstrap fallback when the template isn't on the box yet, emitting `selfupdate=scheduled` + `target=<store path>`. Fails with a clear message if that unit isn't present yet (pre-bootstrap). The switch itself — runner stop → `nixos-rebuild switch` → runner start, **switch-only, never reboots**, writing `/var/lib/krg/selfupdate.status` — lives in the nix unit, not here. |
| `await-self-update.sh` | nothing — **the watcher** (Job 2, ubuntu-latest) | The GitHub-hosted "cloud machine" wait-loop. Polls the runner-registration API for the krg-deploy runner going `offline` → `online`, with timeouts (`OFFLINE_TIMEOUT`/`ONLINE_TIMEOUT`). Can't ping the box directly (firewall). **Needs `GH_TOKEN` with `Administration:read`** — minted in-job from the "krg-infra deploy watcher" GitHub App (see *Secrets*); the default `GITHUB_TOKEN` can't read that API. **Preflights** the credential + registration before the wait loops, so a dead token fails in seconds instead of timing out and blaming the switch. |
| `deploy-self-verify.sh` | nothing — **read-only** (head of Job 3) | Safety net: asserts `/run/current-system` == the `target` Job 1 built (`DEPLOY_SELF_TARGET`), dumps `selfupdate.status`, and **fails the deploy** if the scheduled switch didn't take — so the fleet is never deployed from a stale control node. |

`deploy/lib.sh` (sourced, not run) holds the shared host map + SSH setup for the two
NixOS legs (`deploy-nixos.sh` rebuilds, `deploy-verify.sh` checks) so the host list
can't drift between them. The scripts run by hand on krg-deploy too (they only need
the deploy toolchain + the secrets below) — `DEPLOY_NIXOS_HOSTS=… ./deploy/deploy-nixos.sh`,
etc.; a full manual deploy walks phases 0→4 in order, ending with `./deploy/deploy-verify.sh`.

## Gating

`deploy.yml` never runs on `push` directly. It triggers on `workflow_run` after the
CI workflows (**build**, **tests**, **lint**) complete on `main`, and re-checks that
**all three** succeeded for the same commit before applying — so a broken commit never
deploys. A single deploy runs at a time (`concurrency: deploy-fleet`).

**Fail-fast, end to end.** Each script stops on the first failed host/target (it
doesn't push on to the rest), and each workflow phase gates the next (`success() &&
…`), so a failed phase skips the rest rather than deploying on top of a half-broken
fleet.

**Phased pipeline, not a single layer order** ([ADR 0011](../docs/adr/0011-cross-layer-deploy-ordering.md)).
The layers depend on each other in *both* directions — Ansible's NFS exports must
exist before NixOS mounts `/home`, but krg-ldap's NixOS AD firewall must open the DC
ports before the Ansible AD join can validate — so no linear "Ansible → NixOS →
OpenTofu" order satisfies every edge. Instead the deploy runs in **phases**:

| Phase | What | Why here |
|---|---|---|
| 0 foundation | NixOS **krg-vault + krg-ldap** | OpenBao + the AD DC and its in-guest firewall — the shared prerequisite, hoisted ahead of Ansible (removes the NixOS→Ansible back-edge). |
| 1 substrate | **Ansible** (Proxmox, firewall, NFS exports) | the substrate the compute boxes mount as `/home`; can now reach the DC through phase 0's firewall. |
| 2 systems | NixOS **krg-prod + waiter + kastner-ml** | the services OpenTofu configures, and the compute boxes that mount phase 1's exports. |
| 3 config | **OpenTofu** (per `TOFU_TARGETS`) | configures the services through their APIs / OpenBao — they must already exist. |
| 4 verify | **deploy-verify.sh** (OEC + AD, whole fleet) | every health/membership gate, once, *after* the stages that satisfy them — so a gate can't deadlock the deploy. |

Phases 0–3 **converge** (health gates warn, don't fail); phase 4 is the only place
gates are **fatal**. The nightly pull-converge (`system.autoUpgrade` + the
`ansible-apply` timer) remains the backstop for any edge not perfectly ordered in the
push path. See [lab-interdependencies.md](../docs/lab-interdependencies.md) for the
live edge list and the worked deadlock example.

## Rebooting the fleet (manual)

`reboot-fleet.sh` + the **Reboot fleet** workflow
([`.github/workflows/reboot-fleet.yml`](../.github/workflows/reboot-fleet.yml)) are a
push-button reboot, run on the same krg-deploy runner with the same fleet identity.
It's **`workflow_dispatch`-only** (a reboot is never an automatic consequence of a
commit) and shares the `deploy-fleet` concurrency group so it can't overlap a deploy.
It reboots each host sequentially — issuing the reboot, then confirming the box came
back by watching the kernel `boot_id` change — and is **fail-fast**: if a host
doesn't return, the rest are left alone. An optional comma-separated `hosts` input
restricts it to a subset (e.g. `waiter,krg-prod`). Targets the provisioned NixOS
hosts (mirrors `deploy-nixos.sh`) plus
the **e4e-nas** Synology appliance. **`krg-deploy` and `fabricant` are excluded for
now** (the runner can't reboot itself; the hypervisor would drop every guest) —
tracked in [#181](https://github.com/KastnerRG/krg-infra/issues/181).

## Secrets (NOT in git — operator-provisioned)

- `/var/lib/krg-admin/.secrets/github-runner-token` — runner registration token / PAT
  (repo *Administration* scope). Used to register the runner. **Bring-up:** a short-lived
  registration token for now; move to a lab-owned bot-account PAT in OpenBao — see #121.
- `/var/lib/krg-admin/.ssh/id_ed25519` — krg-admin's key to the fleet (already needed
  by `ansible-apply`).
- `/var/lib/krg-admin/.ssh/id_mldsa44_ed25519` — the post-quantum hybrid deploy key (ADR 0025).
  Generated on the box by `krg-admin-pq-key.service`; it is never provisioned by hand.
  `lib.sh`, `reboot-fleet.sh` and cve-scan offer it FIRST to the NixOS hosts, with ed25519
  as the fallback. fabricant and the NAS get ed25519 only, because their OpenSSH can't
  parse the hybrid key type.
- `/var/lib/krg-admin/.ssh/known_hosts` — the fleet's host keys. Host-key checking is
  **strict** by default (NixOS via `StrictHostKeyChecking=yes`, Ansible via
  `ansible.cfg host_key_checking=True`), so this must be provisioned out-of-band. For
  first-time bring-up only, set `DEPLOY_SSH_ACCEPT_NEW=true` to trust-on-first-use.
- `/var/lib/krg-admin/.secrets/openbao-role-id` + `openbao-secret-id` — krg-deploy's
  OpenBao AppRole, **shared with the Ansible leg** (already provisioned for it). The
  tofu leg reuses it: no tofu-specific secret files. Every target's creds are read
  from OpenBao KV at apply time (see *OpenTofu* below for the paths).
- `TOFU_STATE_PASSPHRASE` — repo Actions secret; encrypts OpenTofu state.
  **Required before any target applies** — a ready target with no passphrase
  hard-fails (ADR 0005: state holds live secrets, must not be written in the clear).
- `DEPLOY_WATCHER_APP_ID` + `DEPLOY_WATCHER_APP_PRIVATE_KEY` — repo Actions secrets;
  the **"krg-infra deploy watcher"** GitHub App, used by the `await-selfupdate` job
  (`await-self-update.sh`) to read the self-hosted-runners API and watch krg-deploy
  go offline→online during a self-update. The default `GITHUB_TOKEN` can't be granted
  `Administration:read`, so the job mints a 1h installation token from the App
  (`actions/create-github-app-token`). **Only needed when the control node actually
  self-updates** — a deploy that doesn't change krg-deploy skips the watcher
  entirely, so absence won't break routine deploys.

  > **An App, not a PAT, on purpose.** This credential is exercised *rarely* (only
  > when krg-deploy's own config changes), so a PAT expiry is invisible until the
  > deploy that needs it. That is exactly how run `30758029212` failed: the
  > `DEPLOY_RUNNER_PAT` had expired two days earlier, every poll read back a `401`
  > body instead of a status, the watcher timed out at 300s, and Job 3 never ran — so
  > the fleet went undeployed while krg-deploy itself had switched perfectly.
  >
  > **Do NOT reuse the [ADR 0022](../docs/adr/0022-tenant-runners-github-app-broker.md)
  > runner-broker App** for this. That App holds `Administration:`**`write`** so it can
  > mint runner *registration* tokens, and its private key deliberately never leaves
  > OpenBao. Copying that key into Actions secrets — readable by any workflow on this
  > repo — would turn a read-only watcher into a path to registering a rogue runner
  > and capturing deploy jobs. The watcher App is a separate identity scoped to
  > `Administration:read` on this repo only.

  Rotating / re-creating it: generate a private key on the App's settings page, then
  `gh secret set DEPLOY_WATCHER_APP_ID` and
  `gh secret set DEPLOY_WATCHER_APP_PRIVATE_KEY < <the .pem>`. Actions secrets are
  write-only, so keep the `.pem` escrowed (Vaultwarden/OpenBao) and delete the local
  copy. Verify without waiting for a self-update:
  `GITHUB_REPOSITORY=KastnerRG/krg-infra GH_TOKEN=<token> OFFLINE_TIMEOUT=10 ./deploy/await-self-update.sh`
  — the `preflight:` line proves the credential reads the API; the timeout after it is
  expected when no switch is in flight.
- `/var/lib/krg-admin/.secrets/oec-qualystrellixinstallers-linux.tgz` — the
  campus-mandated **OEC** (Qualys + Trellix) vendor archive, holding live enrollment
  creds (gitignored). Both deploy scripts **fail if it's absent** (`OEC_INSTALLER`
  overrides the path) — see *OEC* below.

## OEC (campus-mandated Qualys + Trellix) — enforced

The Qualys Cloud Agent + Trellix HX (xagt) endpoint agents are **mandatory on every
host** ([#22](https://github.com/KastnerRG/krg-infra/issues/22)), so the deploy treats
them as a hard gate rather than best-effort:

- **NixOS** (`deploy-nixos.sh`): `scp`s the archive to each host's runtime path
  (`/var/lib/krg/oec/…`) **before** `nixos-rebuild switch` — so that switch's
  `oec-install` oneshot ([`modules/security/oec-qualys-trellix.nix`](../nix/modules/security/oec-qualys-trellix.nix))
  enrolls on the same run. **Verification is deferred to phase 4** (`deploy-verify.sh`),
  which checks `qualys-cloud-agent` + `xagt` are `active` on every host once the whole
  fleet has rebuilt.
- **krg-deploy itself** (the control node) is excluded from the rebuild loop — a
  self-`switch` would restart the running github-runner mid-job — so it enrolls via
  its nightly `autoUpgrade` instead, pointed at the archive it already holds in
  `.secrets/` ([`nix/hosts/krg-deploy`](../nix/hosts/krg-deploy/default.nix) sets
  `krg.oecQualysTrellix.installerArchive`). `deploy-verify.sh` checks it **locally**
  (no ssh/rebuild), folded into the same phase-4 gate.
- **Proxmox** (`deploy-ansible.sh`): passes `oec_installer`; the
  [`oec_qualys_trellix`](../ansible/roles/oec_qualys_trellix) role copies + installs
  the archive and asserts both daemons are active during the converge.
- **A missing archive on the control node, or any host where either daemon is not
  active, fails the deploy** — no silently-unhardened machine. (The Ansible role
  still no-ops gracefully when `oec_installer` is unset, so `--check`/local runs are
  unaffected; enforcement lives in the CD path.)
- **Bring-up note:** issue #22 had the nix-ld path validated only on krg-ldap. With
  this gate, deploys now fail until the agents come up on krg-prod / e4e-prod / waiter
  too — that's the intended forcing function, but expect the first push after staging
  the archive to surface any remaining per-host nix-ld/library gaps.

## OpenTofu — creds from OpenBao (no secrets on disk)

`deploy-tofu.sh` reuses the **same OpenBao AppRole as the Ansible leg**
(`openbao-role-id` / `openbao-secret-id` in `.secrets/`) — there is no
tofu-specific secrets file. It logs in, exports `VAULT_ADDR`/`VAULT_TOKEN`, and
reads each target's creds from KV at apply time. Seed these once with `bao kv put`
(part of the OpenBao secrets epic, [#112](https://github.com/KastnerRG/krg-infra/issues/112)):

| Target | KV path → field | Used as |
|---|---|---|
| `grafana` | `secret/krg-prod/grafana-admin` → `password`, `secret/krg-prod/authentik-managed/grafana-oidc` → `client_id` (pre-flighted as a skip-guard; `providers.tf`/`sso.tf` also read them in-config via the vault provider) | `VAULT_TOKEN` only |
| `authentik` | `secret/krg-deploy/authentik-admin-token` → `token` | `TF_VAR_authentik_token` |
| `authentik` | `secret/krg-prod/authentik-ldap` → `bind_password` | `TF_VAR_ldap_bind_password` |
| `e4e-nas` | `secret/e4e-nas/users` → `<dsm_user>` (default `e4e-automation`) | `TF_VAR_dsm_password` |
| `e4e-nas` | `secret/e4e-nas/dsm-otp` → `secret` *(optional)* | `TF_VAR_dsm_otp_secret` |

The krg-deploy AppRole policy grants read on `secret/krg-deploy/*` and
`secret/e4e-nas/*`, read on `secret/krg-prod/grafana-admin` + `secret/krg-prod/authentik-ldap`, and full lifecycle
(create/update/read/delete) on the OIDC + roster paths the `authentik` target
writes back — `secret/krg-prod/{grafana,outline,mlflow,roster,vaultwarden,guacamole}-oidc`,
`secret/krg-prod/{roster,roster-ldap,guacamole}`, and `secret/e4e-nas/{garage-ui,dsm-sso}-oidc`
(`local.authentik_managed_secrets` in `terraform/openbao/main.tf`). It is
**enumerated, not `secret/krg-prod/*`** (#187 least-privilege), so adding a new
`vault_kv_secret_v2` in `terraform/authentik/` requires adding its path to that
local, or the apply 403s. `grafana` reads `grafana-oidc` from this same set, so it
applies only after `authentik` has run at least once to populate it (hence
authentik-before-grafana in `TOFU_TARGETS`). `e4e-nas` works against the policy too.

**`openbao` target** provisions OpenBao's own mount/auth/policies, so it can't
authenticate with the AppRole it's creating. Apply it manually with a privileged
token (root or an admin token), not via the push-CD:

```bash
TOFU_TARGETS=openbao TOFU_OPENBAO_TOKEN="<privileged token>" \
  TOFU_STATE_PASSPHRASE="<same as the Actions secret>" ./deploy/deploy-tofu.sh
```

## Tunables (env)

`DEPLOY_ADMIN` (`krg-admin`) · `DEPLOY_SSH_KEY` · `DEPLOY_SSH_PQ_KEY` · `DEPLOY_SSH_ACCEPT_NEW` (`false`) ·
`DEPLOY_NIXOS_HOSTS` (empty = the full `ORDER`; the pipeline sets it per phase) ·
`DEPLOY_VERIFY_AD` (`true`; `false` = skip AD checks for a first bring-up) ·
`DEPLOY_SYNOLOGY` (`false`) · `OEC_INSTALLER`
(`/var/lib/krg-admin/.secrets/oec-qualystrellixinstallers-linux.tgz`) ·
`TOFU_TARGETS` (empty — explicit opt-in) · `TOFU_OPENBAO_TOKEN` (openbao bootstrap) ·
`TOFU_STATE_ROOT` (`/var/lib/krg-admin/tofu-state`) · `VAULT_ADDR`
(`https://krg-vault.ucsd.edu:8200`) · `OPENBAO_ROLE_ID_FILE` / `OPENBAO_SECRET_ID_FILE`.

For the collaborator invitation token bootstrap, runtime wiring, and merge order,
see [Roster collaborator API](../docs/roster-collaborator-api.md). Required
OpenTofu targets use `TOFU_REQUIRED_TARGETS`; a missing credential is an error
for those targets rather than a successful skip.
