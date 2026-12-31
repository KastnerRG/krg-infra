{
  config,
  lib,
  pkgs,
  ...
}:
with lib; let
  cfg = config.krg.nvidia;

  # ExecCondition helper: exit 0 when the loaded NVIDIA kernel module matches the
  # configured driver (or none is loaded). Otherwise print why and exit 1, which
  # systemd treats as "skipped", NOT "failed". Used by units that can't work between
  # a driver bump and the reboot that loads the new module: the CDI generator and
  # the display manager, below.
  driverMatch = name: what: let
    want = config.hardware.nvidia.package.version;
  in "${pkgs.writeShellScript name ''
    f=/proc/driver/nvidia/version
    [ -r "$f" ] || exit 0
    if ${pkgs.gnugrep}/bin/grep -qF -- ' ${want} ' "$f"; then exit 0; fi
    echo "NVIDIA kernel module $(${pkgs.gnugrep}/bin/grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' "$f" | ${pkgs.coreutils}/bin/head -n1) is loaded but the configured driver is ${want}: reboot pending. ${what}"
    exit 1
  ''}";
in {
  imports = [../services/compose-stack.nix ../ad-group-sync.nix];

  options.krg.nvidia = {
    enable = mkEnableOption "NVIDIA CUDA + container toolkit (waiter compute nodes)";

    # Matches waiter: NVreg_DeviceFileGID=65533
    cudaGroupGid = mkOption {
      type = types.int;
      default = 65533;
    };

    # true = nvidia-driver-580-open equivalent (open kernel module)
    openDriver = mkOption {
      type = types.bool;
      default = true;
    };

    # The driver version, pinned here instead of following nixpkgs'
    # nvidiaPackages.stable. A new driver needs a REBOOT to load its kernel module,
    # but `switch` makes its userland (libcuda, libnvidia-ml) live at once, so
    # following nixpkgs let a nightly flake update break CUDA on every GPU host
    # (NVML "Driver/library version mismatch") until someone rebooted: observed
    # 2026-12-31, 620.73.04 -> 620.85.02, which took waiter's LLM server and
    # researchers' new CUDA jobs down overnight. Pinned, the driver changes only
    # when a PR bumps it, merged with a reboot of the GPU hosts planned.
    #
    # To bump: copy `version` and the hashes from the `production` entry of
    # nixpkgs' pkgs/os-specific/linux/nvidia-x11/default.nix (at the flake.lock
    # rev), merge, then reboot waiter and kastner-ml. Between the switch and the
    # reboot the driverMatch guards skip GPU units instead of failing the deploy.
    driver = mkOption {
      type = types.attrsOf types.str;
      default = {
        version = "620.73.04";
        sha256_64bit = "sha256-tfLi1dqENbMlOTBAFbib9+si/grsjNaQW3puip+bjxs=";
        sha256_aarch64 = "sha256-45QZFS3Hs9hN4tKRrfmripADVpZQqksB7pAEZaS+XkA=";
        openSha256 = "sha256-+GPU2bXC/QWZTt0eH3dTvI0bMAta1GCdU2WFI4E4LWE=";
        settingsSha256 = "sha256-Wrv0F7Eo9X/0Xv5DclI9aIe3FcRtbu9okQJuWBjL8es=";
        persistencedSha256 = "sha256-QOndl1q7veD5aB6AfEe0/K2QHR8+ftLsei/aQrUCN3Q=";
      };
      description = "Arguments to nvidiaPackages.mkDriver: the pinned NVIDIA driver (see the comment above for how to bump it).";
    };

    # The driverMatch helper above, exported so other modules' GPU units (e.g.
    # krg.llm's llama-swap) can take the same "skip, don't fail, while a driver
    # reboot is pending" ExecCondition. Call as `driverMatch "<script-name>" "<why>"`.
    driverMatch = mkOption {
      type = types.functionTo (types.functionTo types.str);
      default = driverMatch;
      readOnly = true;
      internal = true;
      description = "ExecCondition script builder: exits 0 iff the loaded NVIDIA module matches the configured driver.";
    };

    # DCGM GPU-metrics exporter, coupled to the driver: no reason to run GPUs without
    # GPU monitoring, so it's on whenever the driver is. Vendor container needing the
    # nvidia runtime → runs as a Docker compose stack (repo rule: native systemd for
    # what NixOS modules cover, Docker for the rest). Scraped on 9400 by Prometheus.
    dcgmExporter.enable = mkOption {
      type = types.bool;
      default = true;
    };

    # AD groups bridged into the local `cuda` group so their members can open
    # /dev/nvidia* (root:cuda, mode 0770 — see cudaGroupGid below). This bridge
    # exists because SSSD algorithmic ID mapping derives an AD group's GID from
    # its SID, so a new AD group can never land on the fixed device GID (65533);
    # instead a boot+timer unit re-derives the local cuda group's members from
    # these AD groups (getent → gpasswd -M). Login (krg.adClient.allowedGroups)
    # gates who may SSH in; this gates who may touch the GPU. See cuda-group-sync.
    cudaAccessGroups = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["GPU Users"];
      description = ''
        AD groups whose members are granted GPU access by bridging them into the
        local `cuda` group. Matched by name via getent (so the group must resolve
        through SSSD). Empty = no AD group gets the GPU (only members the flake
        puts in `cuda` directly, e.g. the local break-glass admin via defaultGroups).
      '';
    };
  };

  config = mkIf cfg.enable {
    services.xserver.videoDrivers = ["nvidia"];

    hardware.nvidia = {
      modesetting.enable = true;
      open = cfg.openDriver;
      nvidiaSettings = true;
      package = config.boot.kernelPackages.nvidiaPackages.mkDriver cfg.driver;
    };

    # Replaces nvidia-container-toolkit_ubuntu.yaml (apt install)
    hardware.nvidia-container-toolkit.enable = true;

    # A driver bump only takes effect on REBOOT. `switch` puts the new userspace
    # (libnvidia-ml etc.) live at once while the OLD kernel module stays loaded, so
    # the CDI generator dies with NVML "Driver/library version mismatch". That one
    # failed unit makes switch-to-configuration exit 4 → the fleet deploy stops at
    # this host (blocking every later host and all tofu targets) and the nightly
    # autoUpgrade leaves a red unit behind — observed 2026-12-12..16 on waiter after
    # 595.71.05 → 595.112.07, and it would recur on every driver bump (e.g. the
    # nixos-26.11 595 → 620 jump). Regenerating the spec in that state is pointless.
    #
    # So: skip (ExecCondition → unit "skipped", not "failed", and docker.service's
    # Requires= on it is still satisfied) while the loaded module's version differs
    # from the configured driver, and KEEP the previous /run/cdi spec across the
    # restart (RuntimeDirectoryPreserve). That spec points at the still-loaded
    # driver's userspace (GC-rooted by /run/booted-system), so GPU containers keep
    # working until the reboot; on boot the versions match and the spec is
    # regenerated normally. Host-native CUDA (via /run/opengl-driver) still sees the
    # new userspace and fails until the reboot — that needs a reboot window, which
    # this guard does not remove. If the module isn't loaded at all, run as usual.
    systemd.services.nvidia-container-toolkit-cdi-generator.serviceConfig = {
      RuntimeDirectoryPreserve = "yes";
      ExecCondition = driverMatch "nvidia-cdi-driver-match" "Keeping the existing CDI spec.";
    };

    # Same window, display manager: the X server needs the NVIDIA userspace to match
    # the loaded module, so after a driver bump lightdm exits ("no screens found"),
    # hits its start limit and stays FAILED. The switch then exits 4, and Deploy
    # fleet stops at this host (2026-12-19, waiter, 595 → 620 in the nixos-26.11
    # deploy; kastner-ml was never reached). Skip it until the reboot instead: the
    # local console has no X until then either way. XRDP is a separate unit and isn't
    # affected by this.
    systemd.services.display-manager = mkIf config.services.xserver.enable {
      serviceConfig.ExecCondition = driverMatch "nvidia-dm-driver-match" "Not starting the display manager until the reboot.";
    };

    hardware.graphics = {
      enable = true;
      enable32Bit = true;
    };

    # Fixed GID matching waiter NVreg_DeviceFileGID kernel param
    users.groups.cuda.gid = cfg.cudaGroupGid;

    # Bridge the cudaAccessGroups AD groups into the local cuda group (GPU device
    # access). The boot+timer sync engine + its fail-safe/union semantics live in the
    # shared modules/ad-group-sync.nix (imported above); this just wires this module's
    # public option into it, producing the `cuda-group-sync` unit. (After a switch
    # there's a <=10min window until the timer re-syncs; run `systemctl start
    # cuda-group-sync` to apply immediately.)
    krg.adGroupSync.cuda.adGroups = cfg.cudaAccessGroups;

    # Match waiter cuda playbook: NVreg_DeviceFileGID + NVreg_DeviceFileMode=0770
    boot.kernelParams = [
      "nvidia.NVreg_DeviceFileGID=${toString cfg.cudaGroupGid}"
      "nvidia.NVreg_DeviceFileMode=0770"
    ];

    environment.systemPackages = with pkgs; [
      cudaPackages.cudatoolkit
    ];

    # GPU-metrics exporter (Docker compose stack), coupled to the driver above.
    krg.composeStacks.dcgm-exporter = mkIf cfg.dcgmExporter.enable {
      description = "NVIDIA DCGM GPU metrics exporter";
      composeFiles = ["${../../docker-compose/dcgm-exporter}/compose.yml"];
      networks = [];
    };

    # Intent: expose the exporter to the Prometheus scraping host only (merges with
    # profile ports). CAVEAT: dcgm is a Docker container publish, and Docker DNATs
    # published ports past krg.firewall's nftables INPUT rules — so this line does
    # NOT actually source-restrict 9400. The dcgm compose binds 0.0.0.0:9400, which
    # on a public-IP box (waiter) is reachable from anywhere. Real enforcement needs
    # a DOCKER-USER/nftables FORWARD rule (CLAUDE.md pending). Kept here so the intent
    # is recorded and so it works if dcgm ever moves to a native (non-Docker) exporter.
    krg.firewall.monitoringPorts = mkIf cfg.dcgmExporter.enable [9400];
  };
}
