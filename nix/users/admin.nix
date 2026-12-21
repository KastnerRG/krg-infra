# Baseline administrative account present on every KRG machine.
# Each host gets exactly one default admin — krg-admin (KastnerRG) or
# e4e-admin (Engineers for Exploration) — selected via `krg.adminAccount`.
# Requires modules/users.nix to be imported on the host.
{
  config,
  lib,
  ...
}:
with lib; let
  account = config.krg.adminAccount;

  # Canonical SSH keys per team admin — single source of truth shared with the
  # Ansible layer. Edit nix/keys/admins.json (public keys, not secret); both the
  # flake (here) and Ansible (ansible/group_vars) read that same file.
  adminKeys = builtins.fromJSON (builtins.readFile ../keys/admins.json);

  # Break-glass CONSOLE password hashes (SHA-512 crypt), keyed by account.
  # SHARED with the Ansible layer: single source of truth in
  # nix/keys/admin-passwords.json (read here AND by ansible group_vars ->
  # roles/krg_admin), so the SAME break-glass password works on every host,
  # NixOS and Debian/PVE alike — mirrors the admins.json key-sharing pattern.
  # Committed DELIBERATELY: SSH is key-only (the breach fix in base.nix), so
  # without a console password NOBODY can log in at the physical console when
  # SSH / network / AD is down — exactly when the break-glass admin is the only
  # way in. A hash in the repo is offline-crackable, so use a STRONG passphrase.
  # Rotate with: nix-shell -p mkpasswd --run 'mkpasswd -m sha-512', then replace
  # the value in admin-passwords.json. Accounts absent from that file stay
  # password-less (console-locked, key-only SSH).
  adminHashedPasswords = builtins.fromJSON (builtins.readFile ../keys/admin-passwords.json);

  # Post-quantum split of admins.json (ADR 0025). admins.json holds BOTH the
  # classical Ed25519 lines (still needed by fabricant + e4e-nas, whose OpenSSH
  # 10.0 / 8.2 can't verify hybrid keys; ansible selects only those) and the hybrid
  # ssh-mldsa44-ed25519 lines. With krg.adminKeysPqOnly, NixOS hosts drop the
  # classical ones.
  isClassical = k: hasPrefix "ssh-ed25519" k || hasPrefix "sk-ssh-ed25519" k;
  allKeys = adminKeys.${account};
  keys =
    if config.krg.adminKeysPqOnly
    then filter (k: !isClassical k) allKeys
    else allKeys;
in {
  options.krg.adminAccount = mkOption {
    type = types.enum ["krg-admin" "e4e-admin"];
    default = "krg-admin";
    description = "Which baseline administrator account this machine gets.";
  };

  options.krg.adminKeysPqOnly = mkOption {
    type = types.bool;
    # OFF until admins.json holds a hybrid key for krg-deploy (the CD identity) and
    # for each admin who needs in: on today's Ed25519-only file this would leave
    # the account keyless. The assertion below refuses that at eval time (CI red)
    # instead of letting CD lock itself out of the host.
    default = false;
    description = ''
      Authorize only the post-quantum hybrid (non-Ed25519) keys from
      nix/keys/admins.json for the break-glass admin (ADR 0025).
    '';
  };

  config = {
    assertions = mkIf config.krg.adminKeysPqOnly [
      {
        assertion = keys != [];
        message = "krg.adminKeysPqOnly: admins.json has no hybrid (non-Ed25519) key for ${account}; the account would be keyless.";
      }
      {
        assertion = any (k: hasSuffix "@krg-deploy" k) keys;
        message = "krg.adminKeysPqOnly: admins.json has no hybrid @krg-deploy key for ${account}; CD would lose SSH access to this host. Commit krg-deploy's /var/lib/krg-admin/.ssh/id_mldsa44_ed25519.pub first.";
      }
    ];
    krg.users.users.${account} = {
      description = "Baseline administrator (${account})";
      groups = ["wheel"];
      sudoNoPassword = true;
      authorizedKeys = keys;
      # Home OFF /home: the break-glass admin must work when /home is a network
      # mount (e.g. waiter mounts /home from NFS via krg.nfsHome). A /home/<admin>
      # home would be shadowed by that mount and unavailable whenever the NFS
      # server is down — defeating the break-glass guarantee. /var/lib/<account>
      # is local and always present (persist it if a host runs impermanence).
      home = "/var/lib/${account}";
      # null for accounts without a hash above -> console-locked, SSH key-only.
      hashedPassword = adminHashedPasswords.${account} or null;
    };
  };
}
