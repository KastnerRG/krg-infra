# 0025. Post-quantum crypto policy — hybrid PQ by default, classical only as a dated exception

**Status:** Accepted · **Date:** 2026-12-19 · **Amended:** 2026-12-30 (NIST deadlines)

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

### NIST deadlines (amended 2026-12-30)

On 2026-12-30 NIST published [Crypto Transitions](https://csrc.nist.gov/projects/crypto-transitions)
([timelines](https://csrc.nist.gov/projects/crypto-transitions/timelines)), whose statuses and
dates "supersede the transition guidelines in SP 800-131A and NIST IR 8547". This ADR adopts
those dates as hard deadlines:

| Algorithm | Now | After 2027-12-31 | After 2028-12-31 | After 2032-12-31 |
|---|---|---|---|---|
| ECDSA / EdDSA / ECDH on curves under 384 bits (P-256, Ed25519) | Deprecated | **Disallowed** (verify: legacy use only) | — | — |
| ECDSA / ECDH on P-384 and P-521, Ed448, RSA ≥ 2048 | Acceptable | Acceptable | **Deprecated** | Disallowed (quantum-vulnerable) |
| Finite-field DH with FIPS 186-type parameters | **Disallowed** | — | — | — |
| ML-KEM, ML-DSA, SLH-DSA | Acceptable | Acceptable | Acceptable | Acceptable |

NIST names **ML-DSA-65** and **ML-KEM-768** as the default parameter sets. Two conditions decide
which of our hybrids survive the 2027-12-31 cutoff:

- **Hybrid key exchange:** a disallowed scheme "can still be one input to an approved composite
  (hybrid)" technique, "such as one that combines it with ML-KEM, as long as another input comes
  from an approved key-establishment scheme". `mlkem768x25519-sha256` and `X25519MLKEM768`
  qualify through ML-KEM. **`sntrup761x25519-sha512` does not**: neither half is NIST-approved
  (the page lists neither X25519 nor NTRU Prime).
- **Dual signatures:** a deprecated algorithm "can still be one component of a dual signature, as
  long as at least one other component algorithm is approved for signature generation".
  `ssh-mldsa44-ed25519` qualifies through ML-DSA-44. That is below NIST's ML-DSA-65 default but
  acceptable in every period. SSH stays on ML-DSA-44 because it is the only ML-DSA key type
  OpenSSH 10.6 offers (no 65 or 87 hybrid). The OpenBao CA has no such limit and uses ML-DSA-65.

What this means for the surfaces above:

| Surface | Deadline | Why |
|---|---|---|
| OpenBao PKI (P-256 CAs and roles) | 2027-12-31 | P-256 signing disallowed. Step 7 replaces it in 2027 H1 |
| P-384 leaves under the ML-DSA CA (step 7 bridge) | 2028-12-31 | P-384 deprecated. Move leaves to ML-DSA by then (needs a Guacamole/FreeRDP that accepts ML-DSA) |
| `sntrup761x25519` in `nix/crypto/policy.json` | 2027-12-31 | No approved component. Drop it once the sshd logs show no client still needs it (OpenSSH 8.5–9.8) |
| Ed25519 / `sk-*` user keys | 2027-03-01 (step 5) | Already ahead of the 2027-12-31 cutoff |
| e4e-nas: SSH (OpenSSH 8.2, Ed25519, classical KEX), TLS (OpenSSL 1.1.1, P-256 leaf), OpenVPN | **2027-12-31** | All classical and below 384 bits. The NAS-behind-NAT move (step 8) must finish by then |
| fabricant / Debian hosts: Ed25519-only admin keys (`krg_admin_key_match`) | **2027-12-31** | Debian 13's OpenSSH 10.0 can't do hybrid keys. Needs OpenSSH ≥ 10.6 or the Incus pivot by then |
| Public edge certs (Let's Encrypt, RSA-4096 leaf) | 2028-12-31 | RSA deprecated. Depends on PQ public WebPKI (the 2027 checkpoint row) |
| Any recorded classical exception (Decision 2) | ≤ 2028-12-31, or ≤ 2027-12-31 below 384 bits | An exception may not outlive NIST's status for its algorithm |

## Decision

1. **Post-quantum or PQ-hybrid by default.** We go straight to PQ rather than through classical
   stopgaps, to avoid migrating twice.
2. **A classical algorithm is allowed only as an exception with an owner and an expiry.**
   Classical here means RSA-3072+ or P-384, and only where no PQ option exists (a DSM appliance,
   PuTTY or Win32-OpenSSH without hybrid keys). The exception is recorded in
   `nix/crypto/policy.json` `exceptions` or next to the per-user/per-host override that grants it.
   Its expiry may not be later than NIST's cutoff for the algorithm: 2027-12-31 below 384 bits,
   2028-12-31 for P-384 and RSA (see "NIST deadlines").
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
| 6 | Traefik: TLS 1.3 minimum, pin the ACME key type; keep the classical KEX fallback on public endpoints until measured; PQ-only on known-client endpoints (Temporal, internal APIs) | Measure the share of non-PQ clients first. Drop `sntrup761x25519` from the SSH policy by **2027-12-31** (no NIST-approved component) |
| 7 | OpenBao PKI: re-root directly to ML-DSA-65 (no P-384 CA interim). P-256 is disallowed after **2027-12-31**; the P-384 leaf bridge ends by **2028-12-31**. Sequence: ML-DSA-65 issuers beside the P-256 ones in the same mounts (`terraform/openbao/pki_mldsa.tf`, changes nothing issued; privileged apply) → trust overlap (every consumer trusts both roots) → switch roles one at a time, leaves P-384 → retire P-256 | Every consumer verifies an ML-DSA chain (Traefik, Temporal, Incus, vault-agent, Go/Python clients). Tested 2026-12-30 (local OpenBao 2.7.4, `key_type = "mldsa"`): Go ≥ 1.27 and OpenSSL 3.5 pass. Blockers found: the `platacard/temporal` tofu provider (go1.26; krg-deploy runs a temporary Go 1.27 rebuild, `nix/hosts/krg-deploy/tofu-temporal-provider.nix`) and the Temporal Python SDK before 1.38.0. Keep leaves P-384: Guacamole's FreeRDP (OpenSSL 3.1) can't handle ML-DSA leaves. Go↔OpenSSL mTLS fails under an ML-DSA CA (Go omits ML-DSA from `signature_algorithms_cert`), so new mTLS pairs stay same-stack |
| 8 | e4e-nas: put SSH, s3, lfs and the VPN behind the edge (DSM can't do PQ) | Tracked with the NAS-behind-NAT plan. **Must finish by 2027-12-31** (everything the NAS negotiates is classical and below 384 bits) |
| 9 | fabricant / Debian hosts: hybrid admin keys (OpenSSH ≥ 10.6) or move the workloads to the Incus/NixOS tier | **2027-12-31**. Until then `krg_admin_key_match` selects Ed25519 only |
| — | Revisit public-web PKI (Merkle Tree Certificates, Cloudflare's public CA). Re-check whether OpenSSH offers an ML-DSA-65 (or larger) hybrid key type; if so, move SSH keys to it | 2027 checkpoint |

## Consequences

- Clients older than OpenSSH 8.5, and any client without sntrup/ML-KEM, can no longer reach
  NixOS hosts. This includes the Windows inbox OpenSSH (9.5, no PQ), PuTTY < 0.78, and libssh2 or
  paramiko builds without PQ key exchange. Windows users switch to the `ssh.exe` bundled with Git for Windows (OpenSSH 10.6).
- KEX failures cannot be excepted per user: key exchange completes before the user is known. A host that must serve such a client needs its own policy override,
  recorded as an exception.
- Hybrid keys and certificates are larger (~1.9 KB SSH public keys, multi-KB ML-DSA
  certificates). Watch storage fields and MTU-sensitive paths.
