# krg.crowdsec — fleet-wide CrowdSec Security Engine.
#
# Thin wrapper over upstream services.crowdsec. Implements the fleet
# "no public access — US is the floor" policy (issue #74) reactively:
# CrowdSec reads sshd logs from journalctl (the fleet baseline — every
# host has sshd), evaluates community scenarios + a local trusted-net
# whitelist, and emits DECISIONS (4h IP bans by default) that the
# firewall bouncer picks up and drops at nftables.
#
# Other log sources (e.g. traefik access logs on krg-prod/e4e-prod) are
# OPT-IN per host via `krg.crowdsec.extraAcquisitions` +
# `krg.crowdsec.extraCollections`. NOT enabled by default in this PR;
# wire them up per host when the corresponding service lands.
#
# WHY THIS REPLACES THE STATIC GEOIP SET (closed PR #90):
#   Pre-loading 163K v4 + 254K v6 MaxMind US CIDRs into a single
#   nftables transaction hit netlink ENOBUFS regardless of chunking
#   strategy (named sets, anonymous inline sets, chunked add-element
#   commands all failed). CrowdSec sidesteps the problem entirely:
#   decisions live in a small DYNAMIC ban set populated only by IPs
#   that have actually misbehaved (community-flagged or scenario-
#   tripping locally). No pre-loaded geo data needed — see below for
#   what does the actual filtering.
#
# COVERAGE:
#   * crowdsecurity/linux + crowdsecurity/sshd hub collections:
#     ssh-bf (brute-force), ssh-slow-bf, ssh-cve scenarios — the
#     fleet ban layer. CrowdSec's ssh-bf has lower FPR than a stock
#     sshd brute-force jail because it correlates events across
#     parsers rather than just grep-matching auth.log.
#   * Community blocklists (CrowdSec CAPI): activated by wiring
#     `settings.config.api.server.online_client.credentials_path`
#     (see config block below). The setup
#     script auto-registers each host with api.crowdsec.net on first
#     activation; from then on, the LAPI pulls the global community
#     decision feed (~30K-50K malicious IPs at any moment, refreshed
#     continuously by the worldwide CrowdSec fleet). This is the
#     practical "US floor" — commodity scanners hit thousands of
#     CrowdSec users in parallel, so attacker IPs land in CAPI
#     within minutes of first attack and into our bouncer's drop
#     set on the next 10s poll, usually BEFORE they ever try us.
#   * Local whitelist: ucsd + sealab + ops CIDRs from trusted.json never
#     trigger bans. ops is the manual-override slot for traveling staff
#     (see docs/working-remotely.md).
#
# WHAT'S DELIBERATELY OUT OF SCOPE:
#   * Country-aware scenarios (e.g. "drop non-US first packet to port
#     N"). Would require services.geoipupdate + the
#     crowdsecurity/geoip-enrich parser + a scenario that branches on
#     evt.Enriched.IsoCode. None of those are wired here because no
#     scenario in this PR uses country info — adding them would add
#     operational footprint (MaxMind account, license-key file per
#     host) with zero current benefit. Add later if/when we write a
#     country-aware scenario.
#
# ARCHITECTURAL SHIFT FROM PR #90:
#   PR #90 dropped non-US packets on first arrival. CrowdSec lets the
#   first packet through (a fraction of a second), bans the IP after
#   it trips ANY scenario or matches community CTI. In practice this is
#   STRICTER posture (caught attackers stay banned fleet-wide for 4h;
#   community-shared decisions cover IPs we've never seen), but the
#   failure shape is different — a brand-new well-behaved foreign
#   scanner might land one connection before getting banned. The original
#   docstring called this "attack surface noise reduction"; CrowdSec
#   delivers that goal more effectively than the static set could have.
#
# DEPENDENCIES:
#   * krg.crowdsecBouncer.enable = true (applies decisions to nftables).
#   * trusted.json (read directly here for the local whitelist — no
#     option duplication; same source as krg.firewall.sshSources).
{
  config,
  lib,
  pkgs,
  ...
}:
with lib; let
  cfg = config.krg.crowdsec;
  trusted = builtins.fromJSON (builtins.readFile ../../networks/trusted.json);

  # Flatten ucsd + sealab + ops + machines into the whitelist source set.
  # Same nets as the proxmox perimeter + krg.firewall. If an entry is
  # missing from trusted.json (e.g. ops not yet defined), default to [];
  # the whitelist still works with the present sets.
  #
  # CrowdSec's whitelist parser distinguishes `ip:` (bare host
  # addresses) from `cidr:` (prefixed ranges). trusted.json mixes both
  # — e.g. ucsd has 137.110.0.0/16 (CIDR) alongside 137.110.161.106
  # (bare host). Split here so the parser doesn't choke on a bare IP
  # under `cidr:` or silently drop it.
  whitelistEntries = map (e: e.cidr) (
    (trusted.ipsets.ucsd or [])
    ++ (trusted.ipsets.sealab or [])
    ++ (trusted.ipsets.ops or [])
    ++ (trusted.ipsets.machines or [])
  );
  whitelistBareIPs = filter (e: !(hasInfix "/" e)) whitelistEntries;
  whitelistCidrs = filter (e: hasInfix "/" e) whitelistEntries;
in {
  options.krg.crowdsec = {
    enable = mkEnableOption ''
      CrowdSec Security Engine — reads journalctl, runs community +
      local scenarios, emits ban decisions consumed by the firewall
      bouncer. The sole fleet brute-force/ban layer
    '';

    extraCollections = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["crowdsecurity/traefik"];
      description = ''
        Additional CrowdSec hub collections to install on top of the
        fleet baseline (linux + sshd). Service hosts running Traefik
        should add `crowdsecurity/traefik`; web-app hosts add the
        relevant app collection (e.g. nextcloud, gitea). Browse
        https://hub.crowdsec.net/ for the full catalog.
      '';
    };

    extraAcquisitions = mkOption {
      type = types.listOf (types.attrsOf types.anything);
      default = [];
      example = lib.literalExpression ''
        [{
          source = "file";
          filenames = [ "/var/log/traefik/access.log" ];
          labels.type = "traefik";
        }]
      '';
      description = ''
        Additional log-source specs beyond the fleet-default sshd
        journalctl acquisition. Service hosts running Traefik add the
        traefik access log here; compute hosts typically need nothing.

        Each entry is a raw acquisition spec — see
        https://docs.crowdsec.net/docs/data_sources/intro for the
        shape (source, journalctl_filter / filenames / etc.).
      '';
    };
  };

  config = mkIf cfg.enable {
    services.crowdsec = {
      enable = true;
      # Keep the hub index fresh (daily cscli hub update) so new
      # community scenarios + blocklists land without a fleet redeploy.
      autoUpdateService = true;

      hub = {
        collections =
          # The fleet baseline:
          #   * linux — generic Linux log parsing + meta-scenarios.
          #   * sshd  — ssh-bf, ssh-slow-bf, ssh-cve. The ssh ban layer.
          # Each collection brings its required parsers + scenarios so
          # we don't have to list them piecemeal.
          ["crowdsecurity/linux" "crowdsecurity/sshd"]
          ++ cfg.extraCollections;

        # No parsers listed: country enrichment (crowdsecurity/geoip-enrich)
        # is intentionally NOT installed here — no scenario branches on
        # country, so the enrichment + the mmdb operational footprint
        # (MaxMind account, license-key file per host) would buy nothing.
        # Add via per-host `services.crowdsec.hub.parsers` if/when a
        # country-aware scenario lands.
      };

      # nixos-26.11 rewrote the upstream module: the old `localConfig.*` moved up
      # to `settings.*`, and the daemon config moved from `settings.general` to
      # `settings.config` (rendered to /etc/crowdsec/config.yaml.local over the
      # package's stock config.yaml).
      settings = {
        # Sources. Default fleet acquisition: sshd via journalctl
        # (every host runs sshd, every host runs systemd-journald).
        # Per-host extras (traefik access log, etc.) come from
        # `extraAcquisitions`.
        acquisitions =
          [
            {
              source = "journalctl";
              journalctl_filter = ["_SYSTEMD_UNIT=sshd.service"];
              labels.type = "syslog";
            }
          ]
          ++ cfg.extraAcquisitions;

        # s02-enrich whitelist: events from our trusted nets never
        # raise alerts, so they never produce decisions, so the bouncer
        # never bans them. Same CIDR set as the Proxmox perimeter +
        # krg.firewall.sshSources — single source of truth in
        # nix/networks/trusted.json. ops is the manual-override slot
        # for traveling staff (docs/working-remotely.md): add a CIDR
        # to ops before flying, the whitelist picks it up on the next
        # autoUpgrade rebuild, never get caught in a community ban.
        parsers.s02Enrich = [
          {
            name = "krg/trusted-nets-whitelist";
            description = "Skip alerts from ucsd + sealab + ops + machines (trusted.json)";
            whitelist =
              {
                reason = "trusted KRG network (ucsd/sealab/ops/machines)";
              }
              // (lib.optionalAttrs (whitelistBareIPs != []) {ip = whitelistBareIPs;})
              // (lib.optionalAttrs (whitelistCidrs != []) {cidr = whitelistCidrs;});
          }
        ];

        # Profiles control how alerts → decisions. The upstream module
        # default (4h IP/range ban on Alert.Remediation == true) is fine
        # for the fleet; leave it untouched. Override per host via
        # `services.crowdsec.settings.profiles` if a host needs
        # longer/shorter bans.

        config = {
          # KEEP THE 26.05 STATE LOCATION. The 26.05 module kept all mutable state
          # under /var/lib/crowdsec/state; 26.11 defaults data_dir to
          # /var/lib/crowdsec/data. Moving it would orphan, on every live host, the
          # sqlite DB (and with it the firewall bouncer's registered API key — the
          # bouncer would 403 until re-registered), the installed hub, and the
          # LAPI/CAPI machine registrations (every host would re-register with
          # api.crowdsec.net as a brand-new machine). Pinning data_dir keeps the
          # upgrade an in-place no-op for state; hub_dir, db_path and the LAPI
          # client credentials_path all default relative to it.
          config_paths.data_dir = "/var/lib/crowdsec/state";

          # 26.05 enabled sqlite WAL by default; 26.11's stock config does not.
          # Keep it so the LAPI (writer) and cscli (reader) don't contend on locks.
          db_config.use_wal = true;

          # The LAPI server (127.0.0.1:8080) is on by default in 26.11 (it was
          # opt-in in 26.05, where we enabled it): the bouncer on the same host
          # pulls decisions from it.

          # CAPI (CrowdSec central API) credentials file. Setting this path
          # activates two things:
          #   1. crowdsec-setup runs `cscli capi register` while the file is
          #      empty/missing — contacts api.crowdsec.net, mints a machine ID +
          #      password for THIS host, and writes them here.
          #   2. the community decision feed (~30K-50K malicious IPs, refreshed
          #      continuously by the global CrowdSec fleet) is pulled with these
          #      credentials, and our own observed-attacker decisions are shared.
          # The community feed is the practical "US floor": commodity scanners
          # land in CAPI within minutes of attacking anyone, so most attacker IPs
          # are in our bouncer's drop set BEFORE they ever try us; the local
          # ssh-bf scenario catches first-of-kind attackers within ~5-10 failed
          # auths. FIRST-RUN REQUIREMENT: outbound TCP/443 to api.crowdsec.net.
          # Registration is idempotent (setup skips it once the file is
          # non-empty), so a host that can't reach api.crowdsec.net on first
          # deploy fills the file in on a later start instead of wedging.
          api.server.online_client.credentials_path = "/var/lib/crowdsec/state/online_api_credentials.yaml";
        };
      };
    };

    # crowdsec-setup is the 26.11 oneshot that runs `cscli hub update` (a NETWORK
    # call to cdn-hub.crowdsec.net), installs the hub collections and registers
    # LAPI/CAPI. It runs on every crowdsec start (crowdsec `wants` it), and the same
    # activation batch restarts the resolver stack (resolvconf/nscd/sssd) — so a DNS
    # blip mid-switch fails it. In 26.05 that work was crowdsec's own ExecStartPre
    # and Restart= on the daemon healed it within ~50s; in 26.11 it is a separate
    # oneshot with NO Restart=, so it would stay failed, the deploy's exit-4 settle
    # check (deploy/deploy-nixos.sh) would see a failed unit after 120s, and the
    # whole fleet deploy would stop. Retry it so it self-heals inside that window.
    # Every step is idempotent (hub install/update are no-ops when current; both
    # registrations are gated on their credential file being empty).
    systemd.services.crowdsec-setup = {
      startLimitIntervalSec = 300;
      startLimitBurst = 10;
      serviceConfig = {
        Restart = "on-failure";
        RestartSec = "15s";
      };
    };

    # crowdsec-update-hub (autoUpdateService) reloads the daemon after the daily
    # `cscli hub update`. Upstream 26.11 uses `+systemctl reload crowdsec.service`
    # (the "+" elevation and the daemon's ExecReload are both upstream now — the two
    # bugs that cost deploys in 26.05, runs 27663630406 and 27731137477). Keep
    # try-reload-or-restart anyway: plain `reload` FAILS when crowdsec isn't running
    # (e.g. mid-restart, or after a failed start), and that failed oneshot would turn
    # into a red switch (exit 4). The `try-` form is a no-op in that case.
    systemd.services.crowdsec-update-hub.serviceConfig.ExecStartPost =
      lib.mkForce "+systemctl try-reload-or-restart crowdsec.service";

    # Seed an EMPTY online_api_credentials.yaml before crowdsec-setup runs. cscli
    # treats a MISSING online-credentials file as fatal whenever it loads the Local
    # API, but an EMPTY one only as a soft "missing login field" warning — so on a
    # fresh host the seed keeps every cscli call that loads the LAPI from dying
    # before `cscli capi register` has written the real credentials (the 26.05
    # bootstrap deadlock that rolled back PR #96). 26.11 runs `capi register`
    # first, which should make this unnecessary; keep it as a cheap guard. The
    # parent dir is upstream's data_dir (tmpfiles creates parents first). `f`
    # never truncates, so registered credentials survive.
    systemd.tmpfiles.settings."10-crowdsec-seed-capi" = {
      ${config.services.crowdsec.settings.config.api.server.online_client.credentials_path}.f = {
        user = config.services.crowdsec.user;
        group = config.services.crowdsec.group;
        mode = "0600";
      };

      # Sweep the 26.05 module's local-parser symlinks. 26.05 linked each
      # generation's whitelist as s02-enrich/<storehash>-parsers-s02-enrich.yaml and
      # never removed old ones, so every trusted.json change left another behind
      # (krg-ldap, 2026-12-18: 26 such links, 20 already dangling into GC'd store
      # paths, the other 2 duplicating the live whitelist). 26.11 writes the
      # whitelist as 0-nixos-generated.yaml instead, so ALL legacy-named links are
      # now dead weight — and a dangling parser file is a config-load hazard. `r`
      # takes a glob and removes matching paths (dangling symlinks included); it
      # cannot touch hub-installed parsers (those are named <parser>.yaml).
      "/etc/crowdsec/parsers/s02-enrich/*-parsers-s02-enrich.yaml".r = {};
    };
    # (26.05 also needed an environment.etc."crowdsec/config.yaml" shim so raw
    # `cscli` — the bouncer's register oneshot, operators — found the config. 26.11
    # creates /etc/crowdsec/config.yaml itself via tmpfiles, so the shim is gone;
    # keeping it would fight upstream's tmpfiles symlink.)
  };
}
