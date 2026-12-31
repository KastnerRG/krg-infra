# 0025. Post-quantum crypto policy — hybrid PQ by default, classical only as a dated exception

**Status:** Accepted · **Date:** 2026-12-19

## Context

In early December 2026 the NSA advised an immediate move to post-quantum cryptography. Its
companion guidance asks operators to inventory "elliptic curves other than P-384 or P-521 for
ECDH or ECDSA, EdDSA". We read that as a signal that **256-bit elliptic curves (X25519, P-256,
Ed25519) may be weakened classically**, not only by a future quantum computer. Rumours implicate
RSA as well, and nothing public is conclusive. The same month, OpenSSH upstream switched
`ssh-keygen`'s default key type from Ed25519 to ECDSA P-384 without giving a reason.

Two threats apply, with different deadlines:

- **Harvest now, decrypt later** applies to key exchange. Traffic recorded today can be
  decrypted once the key exchange falls, so classical KEX already has a cost.
- **Forgery** applies to signatures (SSH user and host keys, the OpenBao PKI). It matters only
  once the algorithm falls, but the reading above may make that soon.

Where we stand (audit, 2026-12-15 to 2026-12-19):

| Surface | Today |
|---|---|
| SSH KEX (NixOS) | Negotiates `mlkem768x25519-sha256`, but still *accepts* classical curve25519 / DH-GEX |
| SSH user and host keys | Ed25519 only, every login |
| Traefik (`*.krg`, `*.e4e` edge) | Negotiates `X25519MLKEM768` and also accepts classical; leaf RSA-4096 |
| OpenBao PKI (`terraform/openbao/pki.tf`) | Every CA and role is ECDSA P-256 |
| e4e-nas (DSM, OpenSSH 8.2) | Classical only: no PQ KEX on SSH or TLS; leaf P-256 |
| fabricant (Debian 13, OpenSSH 10.0) | PQ-capable, but not restricted and not measurable (no `WarnWeakCrypto`) |

The fleet runs NixOS 26.11 (OpenSSH 10.6p2, OpenSSL 3.5, OpenBao 2.7.3). That provides ML-KEM
hybrid key exchange, `ssh-mldsa44-ed25519` hybrid SSH keys and an ML-DSA PKI in OpenBao.

## Decision

1. **Post-quantum or PQ-hybrid by default.** We go straight to PQ rather than through classical
   stopgaps, to avoid migrating twice.
2. **A classical algorithm is allowed only as an exception with an owner and an expiry.**
   Classical here means RSA-3072+ or P-384, and only where no PQ option exists (a DSM appliance,
   PuTTY or Win32-OpenSSH without hybrid keys). The exception is recorded in
   `nix/crypto/policy.json` `exceptions` or next to the per-user/per-host override that grants it.
3. **`nix/crypto/policy.json` is the single source of truth** for negotiated algorithms,
   following the `trusted.json` / `admins.json` pattern. Nix and ansible both read it, so the
   next algorithm change is a one-line diff (crypto agility).
4. **Breaking a client is acceptable when there is a remediation path:**
   - name-based outreach from the sshd logs;
   - a pre-auth `Banner` pointing at a docs page that maps each error to its fix per platform;
   - per-user `Match User` exceptions for signature algorithms;
   - rollback is a single revert of the policy change.

## Rollout (one change at a time, each its own PR)

| Step | What | Gate |
|---|---|---|
| 1 | SSH: hybrid-PQ KEX only on NixOS hosts (`KexAlgorithms` from the policy file) | Reconciled: sshd journal sweep 2026-12-18 found 0 non-PQ logins on service hosts and 2 known waiter users (owner accepted the breakage). Ansible side ships **off** (`ssh_pq_kex_only: false`) |
| 2 | Drop the plain-LDAP `3389` publish on krg-prod's Authentik outpost; replace the EOL zotero translation-server image | — |
| 3 | SSH keys: accept `ssh-mldsa44-ed25519` (+cert) alongside Ed25519; hybrid host keys and krg-deploy pins; machine keys (krg-deploy, cve-scan, e4e-website) hybrid-only | Privileged/machine keys by **2027-01-15** |
| 4 | Users rotate to `ssh-mldsa44-ed25519` (P-384 / RSA-3072 as a per-user exception). Announce ~2027-01-05; soft cutoff ~2027-02-15 | Test a ~1.9 KB hybrid key end to end through AD `sshPublicKey` → SSSD → sshd first |
| 5 | **Hard cutoff: stop accepting Ed25519 / `sk-*` user keys on Monday 2027-03-01** | Admins verified first; fallback `qm guest exec` / BMC console |
| 6 | Traefik: TLS 1.3 minimum, pin the ACME key type; keep the classical KEX fallback on public endpoints until measured; PQ-only on known-client endpoints (Temporal, internal APIs) | Measure the share of non-PQ clients first |
| 7 | OpenBao PKI: re-root directly to ML-DSA (no P-384 interim) | Every consumer verifies an ML-DSA chain (Traefik, Temporal, Incus, vault-agent, Go/Python clients). Tested 2026-12-30 (local OpenBao 2.7.4, `key_type = "mldsa"`): Go ≥ 1.27 and OpenSSL 3.5 pass. Blockers found: the `platacard/temporal` tofu provider (go1.26; krg-deploy runs a temporary Go 1.27 rebuild, `nix/hosts/krg-deploy/tofu-temporal-provider.nix`) and the Temporal Python SDK before 1.38.0. Keep leaves P-384: Guacamole's FreeRDP (OpenSSL 3.1) can't handle ML-DSA leaves. Go↔OpenSSL mTLS fails under an ML-DSA CA (Go omits ML-DSA from `signature_algorithms_cert`), so new mTLS pairs stay same-stack |
| 8 | e4e-nas: put SSH, s3 and lfs behind the edge (DSM can't do PQ) | Tracked with the NAS-behind-NAT plan |
| — | Revisit public-web PKI (Merkle Tree Certificates, Cloudflare's public CA) | 2027 checkpoint |

## Consequences

- Clients older than OpenSSH 8.5, and any client without sntrup/ML-KEM, can no longer reach
  NixOS hosts. This includes the Windows inbox OpenSSH (9.5, no PQ), PuTTY < 0.78, and libssh2 or
  paramiko builds without PQ key exchange. Windows users switch to the `ssh.exe` bundled with Git for Windows (OpenSSH 10.6).
- KEX failures cannot be excepted per user: key exchange completes before the user is known. A host that must serve such a client needs its own policy override,
  recorded as an exception.
- Hybrid keys and certificates are larger (~1.9 KB SSH public keys, multi-KB ML-DSA
  certificates). Watch storage fields and MTU-sensitive paths.
