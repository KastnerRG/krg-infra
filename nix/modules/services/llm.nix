# krg.llm — a local LLM server on a compute host (waiter): llama-swap in front of a
# pinned CUDA llama.cpp, serving an OpenAI-compatible API on LOOPBACK only.
#
# Shape:
#   - llama-swap (nixpkgs service) owns the port and starts/stops one llama-server per
#     model ON DEMAND; a model unloads after `ttl` idle seconds, which hands its GPUs
#     back to researchers. Cold starts are accepted (weights stay hot in page cache).
#   - Each model is pinned to explicit GPUs (CUDA_VISIBLE_DEVICES). Researchers'
#     default `cuda:0` starts at the LOW end, so models are placed from the HIGH end.
#   - Researchers come first (`yieldGpus`, on by default): the llm-gpu-yield daemon
#     unloads a model within seconds of another process starting on one of its GPUs,
#     and a gate in front of each llama-server refuses to load onto a GPU in use.
#     `llm-gpus` shows who holds what.
#   - Weights live on node-local NVMe (`modelDir`, default /local/llm — off the
#     impermanence rollback, never overflowed like /scratch). They are NOT nix store
#     paths (tens of GB each); `llm-model-fetch` downloads them from Hugging Face at a
#     pinned commit and verifies each file's sha256 before publishing it.
#
# Access: loopback only, no API key (yet). Anyone logged into the host can reach the
# port; that was accepted for the single-user start. Reach it from a laptop with
#   ssh -N -L 11080:127.0.0.1:11080 waiter
# then point clients at http://localhost:11080/v1 (llama-server's own chat UI is at
# http://localhost:11080/upstream/<model>/). See docs/llm-server.md.
#
# DEPLOY SAFETY (CLAUDE.md "merging IS applying"):
#   - Nothing here runs unless `krg.llm.enable`.
#   - The model download is NOT started by a switch: a timer starts it shortly after
#     activation/boot, so a slow or failed download can never fail the switch (and
#     with it the fleet deploy). llama-swap itself only starts its proxy at boot; no
#     model is loaded until the first request.
#   - Between an NVIDIA driver bump and the reboot, host CUDA can't work; llama-swap
#     is SKIPPED then (krg.nvidia.driverMatch), not failed — same guard as the CDI
#     generator and display manager.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib; let
  cfg = config.krg.llm;

  nvidiaOn = config.krg.nvidia.enable or false;

  # --- llama.cpp ----------------------------------------------------------------
  # nixpkgs' llama-cpp (1.0.0, build 12359) predates both models' architectures, so
  # pin a newer upstream build tag. Build only for the host's GPU generation
  # (cudaArchitectures): every extra arch multiplies the (long) CUDA kernel build.
  #
  # The chat UI: upstream moved it to ui/apps/chat (a multi-package npm workspace) and
  # otherwise downloads a prebuilt copy at build time, which the sandbox can't do. So
  # skip npm and drop upstream's published prebuilt UI for the same build tag into
  # ui/apps/chat/dist, which scripts/ui-assets.cmake embeds first ("priority 1").
  # Its hash equals upstream's own dist.tar.gz.sha256 for that tag.
  llamaUi = pkgs.fetchurl {
    name = "llama-ui-b${toString cfg.llamaCpp.build}-dist.tar.gz";
    url = "https://huggingface.co/buckets/ggml-org/llama-ui/resolve/b${toString cfg.llamaCpp.build}/dist.tar.gz?download=true";
    hash = cfg.llamaCpp.uiHash;
  };

  llamaCpp = let
    base = pkgs.llama-cpp.override {cudaSupport = true;};
  in
    base.overrideAttrs (old: {
      version = "0-b${toString cfg.llamaCpp.build}";
      src = pkgs.fetchFromGitHub {
        owner = "ggml-org";
        repo = "llama.cpp";
        tag = "b${toString cfg.llamaCpp.build}";
        hash = cfg.llamaCpp.hash;
      };
      # No npm: see llamaUi above. (With __structuredAttrs every attribute is a build
      # input, so npmDeps must go too, not just its hook.)
      nativeBuildInputs = filter (p: !(elem p [pkgs.nodejs_latest pkgs.npmHooks.npmConfigHook])) old.nativeBuildInputs;
      npmDeps = null;
      npmRoot = null;
      npmDepsHash = null;
      # Newer ggml-cuda includes <nvml.h> (it dlopen()s libnvidia-ml.so.1 at run
      # time, from the driver, so only the header is needed at build time).
      buildInputs = old.buildInputs ++ [pkgs.cudaPackages.cuda_nvml_dev];
      preConfigure = ''
        mkdir -p ui/apps/chat/dist
        tar -xzf ${llamaUi} -C ui/apps/chat/dist
        test -f ui/apps/chat/dist/index.html
      '';
      cmakeFlags =
        map (
          f:
            if hasPrefix "-DCMAKE_CUDA_ARCHITECTURES" f
            then "-DCMAKE_CUDA_ARCHITECTURES:STRING=${cfg.llamaCpp.cudaArchitectures}"
            else if hasPrefix "-DLLAMA_BUILD_NUMBER" f
            then "-DLLAMA_BUILD_NUMBER:STRING=${toString cfg.llamaCpp.build}"
            else if hasPrefix "-DLLAMA_BUILD_COMMIT" f
            then "-DLLAMA_BUILD_COMMIT:STRING=b${toString cfg.llamaCpp.build}"
            else f
        )
        old.cmakeFlags;
      # The upstream test suite is CPU-only and adds build time; the server is
      # exercised for real on first load.
      doCheck = false;
    });
  llamaServer = getExe' llamaCpp "llama-server";

  # --- GPU yielding (llm/gpu-yield.py) ------------------------------------------
  # Researchers come first. `watch` (the llm-gpu-yield service) unloads any model
  # whose GPUs another process starts using; `gate` wraps each model's command and
  # refuses to load it onto a GPU that is in use. A process belongs to the LLM if it
  # runs in llama-swap's cgroup; everything else on a GPU is a researcher's.
  yieldOn = cfg.yieldGpus.enable;
  gpuYieldConfig = pkgs.writeText "llm-gpu-yield.json" (builtins.toJSON {
    api = "http://127.0.0.1:${toString cfg.port}";
    nvidia_smi = getExe' config.hardware.nvidia.package.bin "nvidia-smi";
    cgroup = "/system.slice/llama-swap.service";
    models = mapAttrs (_: m: m.gpus) enabledModels;
  });
  # Stdlib-only, like scratch/*.py: writePython3Bin gives a build-time syntax check;
  # ruff (ruff.toml) is the real lint gate, so style-only flake8 rules are off.
  gpuYield = pkgs.writers.writePython3Bin "llm-gpu-yield" {
    libraries = [];
    flakeIgnore = ["E203" "E501" "E226" "W503" "W504"];
  } (builtins.readFile ./llm/gpu-yield.py);
  gpuYieldCmd = "${gpuYield}/bin/llm-gpu-yield --config ${gpuYieldConfig}";

  # --- models -------------------------------------------------------------------
  enabledModels = filterAttrs (_: m: m.enable) cfg.models;

  # Every file a model needs, as { repo, revision, path, sha256 }.
  filesOf = m:
    map (f: {
      inherit (m) repo revision;
      inherit (f) path sha256;
    })
    (filter (f: f != null) ([m.model] ++ m.extraFiles ++ [m.draft m.mmproj]));
  allFiles = concatLists (mapAttrsToList (_: filesOf) enabledModels);

  localPath = m: f: "${cfg.modelDir}/${m.repo}/${f.path}";

  # Disk prompt cache (llama.cpp --cache-disk, experimental upstream): prompts that
  # fall out of the RAM cache, and those still held at shutdown, are written here and
  # loaded back by a later request, across unloads and restarts. One directory for
  # every model: each file is tagged with the model + build it belongs to, and the
  # size cap counts all of them. Holds conversation state, so it is private to llm.
  diskCache = cfg.promptCacheDisk;
  diskCacheDir = "${cfg.modelDir}/prompt-cache";

  manifest = pkgs.writeText "llm-models.manifest" (concatMapStrings (f: "${f.repo} ${f.revision} ${f.path} ${f.sha256}\n") allFiles);

  fetchModels = pkgs.writeShellApplication {
    name = "llm-model-fetch";
    runtimeInputs = with pkgs; [coreutils curl];
    text = builtins.readFile ./llm/fetch-models.sh;
  };

  serverArgs = m:
    [
      "--host"
      "127.0.0.1"
      "--port"
      "\${PORT}" # llama-swap macro: the port it assigns this instance
      "--model"
      (localPath m m.model)
      "--ctx-size"
      (toString m.contextSize)
      "--parallel"
      (toString m.parallel)
      # One KV pool for all slots: a lone request can use the whole contextSize,
      # and concurrent ones share it (when it fills, llama-server pauses the
      # newest request and resumes it later: --kv-unified-preempt, on by default).
      # Without this, an explicit --parallel N splits contextSize into N fixed
      # slots of contextSize/N each.
      "--kv-unified"
      # Host-RAM prompt cache. With --kv-unified, a slot that goes idle when another
      # request starts is saved here and then CLEARED from the GPU pool; a session
      # whose state is bigger than this limit is not saved at all, so its next
      # request re-reads the whole context. See the cacheRam option.
      "--cache-ram"
      (toString m.cacheRam)
    ]
    # The disk cache sits behind the RAM cache (llama.cpp requires one for the other).
    ++ optionals (diskCache.enable && m.cacheRam > 0) [
      "--cache-disk"
      diskCacheDir
      "--cache-disk-max-size"
      (toString diskCache.maxSize)
    ]
    # Every layer on the GPUs, unless the model asks llama.cpp to place it
    # (fitToGpus): an explicit --n-gpu-layers turns llama.cpp's --fit off.
    ++ (
      if m.fitToGpus
      then ["--fit" "on"]
      else ["--n-gpu-layers" "999"]
    )
    ++ [
      "--flash-attn"
      "on"
      "--jinja"
    ]
    ++ optionals (m.mmproj != null) (["--mmproj" (localPath m m.mmproj)] ++ optional (!m.mmprojOnGpu) "--no-mmproj-offload")
    ++ optionals (m.draft != null) ["--spec-draft-model" (localPath m m.draft) "--spec-type" m.specType]
    ++ m.extraArgs;

  fileType = types.submodule {
    options = {
      path = mkOption {
        type = types.strMatching "[^[:space:]]+";
        description = "File path inside the Hugging Face repo.";
      };
      sha256 = mkOption {
        type = types.strMatching "[0-9a-f]{64}";
        description = "Hex sha256 of the file (the LFS oid Hugging Face shows for it).";
      };
    };
  };

  modelType = types.submodule {
    options = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Serve (and download) this model.";
      };
      repo = mkOption {
        type = types.strMatching "[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+";
        description = "Hugging Face repo, owner/name.";
      };
      revision = mkOption {
        type = types.strMatching "[0-9a-f]{40}";
        description = "Pinned repo commit the files are downloaded from.";
      };
      model = mkOption {
        type = fileType;
        description = "Main GGUF. For a split GGUF, the first shard (…-00001-of-0000N.gguf).";
      };
      extraFiles = mkOption {
        type = types.listOf fileType;
        default = [];
        description = "Further files the model needs beside `model`, downloaded and verified the same way: the other shards of a split GGUF. llama.cpp finds those by name next to the first shard, so give them the same directory.";
      };
      fitToGpus = mkOption {
        type = types.bool;
        default = false;
        description = ''
          For a model too big for its GPUs with the KV cache: instead of every
          layer on the GPUs, let llama.cpp (`--fit`) place them at load time, from
          the GPUs' free memory, leaving 1 GiB free on each. It fills the GPUs
          and keeps the MoE experts that do not fit in host RAM, which is slower
          for those layers. A bigger contextSize leaves room for fewer experts on
          the GPUs, so it costs speed: measure both before changing either.
        '';
      };
      draft = mkOption {
        type = types.nullOr fileType;
        default = null;
        description = "Speculative-decoding sidecar (DFlash drafter, MTP head, ...).";
      };
      specType = mkOption {
        type = types.str;
        default = "draft-simple";
        example = "draft-dflash2";
        description = "llama.cpp --spec-type for the draft sidecar.";
      };
      mmproj = mkOption {
        type = types.nullOr fileType;
        default = null;
        description = "Vision projector GGUF (image/video input).";
      };
      mmprojOnGpu = mkOption {
        type = types.bool;
        default = false;
        description = "Offload the vision projector to the GPU. Off by default to leave VRAM for weights + KV cache.";
      };
      gpus = mkOption {
        type = types.nonEmptyListOf types.ints.unsigned;
        example = [3];
        description = "GPU indices the model may use (CUDA_VISIBLE_DEVICES). Place from the high end.";
      };
      contextSize = mkOption {
        type = types.ints.positive;
        default = 65536;
        description = "Total KV-cache context (tokens), one pool shared by all the parallel slots: a single request may use all of it. Each model was trained on its own maximum context, which caps how far this is useful. The practical limit is GPU memory: check it on the target before raising this, because a model that does not fit fails to load.";
      };
      parallel = mkOption {
        type = types.ints.positive;
        default = 2;
        description = "Concurrent request slots.";
      };
      concurrencyLimit = mkOption {
        type = types.ints.positive;
        # llama-swap's default is 10 per model, and it answers the 11th request
        # with an immediate 429 instead of queueing it. A few coding-agent sessions
        # with subagents passed 10 against nano's 2 slots, and a subagent died
        # on the 429 (waiter, 2026-12-22).
        default = 64;
        description = ''
          Requests llama-swap lets through to the model at once. llama-server runs
          `parallel` of them and queues the rest in order, so above `parallel` this
          sets how many may wait, not how many run. Past it llama-swap answers 429
          at once, which some clients do not retry. A waiting request has no
          timeout: it waits until a slot frees up or the client gives up.
        '';
      };
      cacheRam = mkOption {
        type = types.ints.unsigned;
        # llama.cpp's default is 8192, smaller than one long session's state (a
        # ~400k-token nano session is ~13 GB), so long sessions were dropped and
        # re-read from scratch (~15 min at that length) every time they went idle
        # while another request ran (seen on waiter, 2026-12-20).
        default = 65536;
        description = ''
          Ceiling (MiB) on llama-server's host-RAM prompt cache, where idle and
          evicted sessions are kept so they come back without re-reading their
          context. Nothing is reserved: it grows as sessions are saved, an entry is
          freed when its session resumes (it moves back to the GPU) or when the
          oldest entries make room, and all of it is freed when the model unloads
          (ttl, yield, swap). 0 disables the cache.
        '';
      };
      ttl = mkOption {
        type = types.ints.unsigned;
        default = cfg.defaultTtl;
        defaultText = literalExpression "config.krg.llm.defaultTtl";
        description = "Idle seconds before the model is unloaded and its GPUs released (0 = never).";
      };
      aliases = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Extra model names clients may request.";
      };
      extraArgs = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Extra llama-server arguments (sampling defaults etc.).";
      };
    };
  };
in {
  options.krg.llm = {
    enable = mkEnableOption "the local LLM server (llama-swap + llama.cpp, loopback only)";

    port = mkOption {
      type = types.port;
      # 8080 is already taken on waiter's loopback.
      default = 11080;
      description = "Loopback port llama-swap listens on.";
    };

    modelDir = mkOption {
      type = types.str;
      default = "/local/llm";
      description = "Where model files live. Must be durable node-local storage (off the impermanence rollback).";
    };

    defaultTtl = mkOption {
      type = types.ints.unsigned;
      default = 900;
      description = "Default idle seconds before a model unloads and frees its GPUs.";
    };

    llamaCpp = {
      build = mkOption {
        type = types.ints.positive;
        default = 13526;
        description = "llama.cpp build tag (b<N>) to pin.";
      };
      hash = mkOption {
        type = types.str;
        default = "sha256-zekbQjVK9uAWAMNlfnEW0QouHeKAQPxniXZ2CmmA/og=";
        description = "Source hash of the pinned tag. Update together with `build`.";
      };
      uiHash = mkOption {
        type = types.str;
        default = "sha256-ZLC52fav/JBRrVJxS8YVoKpFcjrmVyo3fqbRZsn9HTg=";
        description = "Hash of upstream's prebuilt chat UI (dist.tar.gz) for the pinned tag. Update together with `build`.";
      };
      cudaArchitectures = mkOption {
        type = types.str;
        default = "89";
        description = "CMAKE_CUDA_ARCHITECTURES. 89 = Ada (waiter's RTX 4500 Ada).";
      };
    };

    models = mkOption {
      type = types.attrsOf modelType;
      default = {};
      description = "Models llama-swap may load; the attribute name is the model id clients request.";
    };

    yieldGpus = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Give GPUs back to researchers: unload a model as soon as a process outside
          llama-swap starts using one of its GPUs, and refuse to load a model onto a
          GPU that is in use (the request fails instead). Researchers win over
          in-flight LLM requests.
        '';
      };
      interval = mkOption {
        type = types.ints.positive;
        default = 2;
        description = "Seconds between GPU checks.";
      };
    };

    promptCacheDisk = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Spill prompt caches to `<modelDir>/prompt-cache` on node-local NVMe, so a
          long session comes back in seconds instead of re-reading its context after
          its RAM entry is evicted or the model unloads (idle ttl, the yield daemon,
          a model swap). On unload llama-server first writes what it still holds;
          llama-swap allows that `unloadTimeout` (10 s) before killing it, so the
          yield daemon's unload can take up to 10 s longer to free the GPUs. When
          llama-swap itself stops (a deploy) the grace is 1 s, so most of that
          final write is lost. If the directory is missing or unwritable,
          llama-server runs without the disk cache.
        '';
      };
      maxSize = mkOption {
        type = types.ints.positive;
        default = 131072;
        description = ''
          Size cap (MiB), enforced by llama-server: saving a new prompt removes the
          least recently used files first. llama.cpp's own default is unlimited,
          and /local is shared with users' /local/<user> caches.
        '';
      };
      maxAge = mkOption {
        type = types.strMatching "[0-9]+[smhdw]";
        default = "7d";
        description = ''
          Files unused for this long are deleted (systemd-tmpfiles, daily).
          llama-server has no age limit of its own, and keeps files from another
          model or llama.cpp build (which it can never load) until the size cap
          pushes them out. Loading a file refreshes its timestamp.
        '';
      };
    };

    package = mkOption {
      type = types.package;
      readOnly = true;
      default = llamaCpp;
      defaultText = literalExpression "pinned CUDA llama.cpp";
      description = "The llama.cpp build in use (for ad-hoc `llama-cli`/`llama-bench` runs).";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = nvidiaOn;
        message = "krg.llm needs krg.nvidia.enable (it is a CUDA build).";
      }
      {
        assertion = enabledModels != {};
        message = "krg.llm.enable is set but no model in krg.llm.models is enabled.";
      }
    ];

    users.users.llm = {
      isSystemUser = true;
      group = "llm";
      description = "Local LLM server (llama-swap)";
    };
    users.groups.llm = {};

    services.llama-swap = {
      enable = true;
      listenAddress = "127.0.0.1";
      inherit (cfg) port;
      openFirewall = false;
      settings = {
        # A cold load of the largest model streams ~55 GB from disk into VRAM.
        healthCheckTimeout = 900;
        # Instance ports, loopback only. Away from llama-swap's default 5800 range,
        # which ad-hoc user servers on a shared box are more likely to grab.
        startPort = 11100;
        models =
          mapAttrs (name: m: {
            # Through the gate when yielding: it execs llama-server, or exits 75 at
            # once (llama-swap answers the request with an error) while a researcher
            # holds one of the model's GPUs.
            cmd = concatStringsSep " " (optionals yieldOn [gpuYieldCmd "gate" name "--"] ++ [llamaServer] ++ serverArgs m);
            # PCI_BUS_ID: number GPUs the way nvidia-smi does. CUDA's default order is
            # "fastest first", which need not match, so `gpus = [3]` could land elsewhere.
            env = [
              "CUDA_DEVICE_ORDER=PCI_BUS_ID"
              "CUDA_VISIBLE_DEVICES=${concatMapStringsSep "," toString m.gpus}"
            ];
            inherit (m) ttl aliases concurrencyLimit;
          })
          enabledModels;
      };
    };

    systemd.services.llama-swap = {
      unitConfig.RequiresMountsFor = [cfg.modelDir];
      # The disk cache dir is created by llm-model-dir. `wants`, not `requires`:
      # if it can't be created, llama-swap still starts, the "-" below skips the
      # missing path, and llama-server runs without the disk cache.
      wants = optional diskCache.enable "llm-model-dir.service";
      after = optional diskCache.enable "llm-model-dir.service";
      serviceConfig = {
        # The nixpkgs unit is ProtectSystem=strict.
        ReadWritePaths = optional diskCache.enable "-${diskCacheDir}";
        # GPU access on this fleet is the `cuda` group (devices root:cuda 0770).
        # A static user + SupplementaryGroups, NOT a membership in /etc/group: the
        # cuda group's members are rewritten from AD every 10 min (ad-group-sync).
        DynamicUser = mkForce false;
        User = "llm";
        Group = "llm";
        SupplementaryGroups = ["cuda"];
        # PrivateUsers maps every group but the unit's own to nobody, which would hide
        # `cuda` and with it the GPU. CUDA's driver also maps executable memory.
        PrivateUsers = mkForce false;
        MemoryDenyWriteExecute = mkForce false;
        # Hand back GPUs promptly: llama-swap stops its llama-servers on SIGTERM.
        TimeoutStopSec = 60;
        # Under memory pressure, earlyoom (profiles/base.nix) should kill the LLM
        # before a researcher's job: llama-server, which inherits this, can hold up
        # to cacheRam of prompt cache on top of its own memory.
        OOMScoreAdjust = 500;
        ExecCondition = mkIf nvidiaOn (config.krg.nvidia.driverMatch "llm-driver-match" "Not starting llama-swap until the reboot.");
        # The gate runs inside this unit and must see researchers' processes. The
        # nixpkgs module's ProtectProc=invisible hides every other user's /proc
        # entry, which would make their GPU use look like it had exited (the gate
        # refuses to load at all if it notices this, rather than fail open).
        ProtectProc = mkIf yieldOn (mkForce "default");
      };
    };

    # The yield daemon. Restarts and stops with llama-swap (partOf). Same user and
    # GPU group, so nvidia-smi works; no ProtectProc, for the reason above.
    systemd.services.llm-gpu-yield = mkIf yieldOn {
      description = "Unload LLMs from GPUs that researchers are using";
      wantedBy = ["multi-user.target"];
      after = ["llama-swap.service"];
      partOf = ["llama-swap.service"];
      serviceConfig = {
        ExecStart = "${gpuYieldCmd} watch --interval ${toString cfg.yieldGpus.interval}";
        ExecCondition = mkIf nvidiaOn (config.krg.nvidia.driverMatch "llm-yield-driver-match" "Not watching GPUs until the reboot.");
        User = "llm";
        Group = "llm";
        SupplementaryGroups = ["cuda"];
        # Errors (nvidia-smi, llama-swap down) are logged and retried inside the loop;
        # this only covers a crash.
        Restart = "always";
        RestartSec = 5;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        LockPersonality = true;
        RestrictRealtime = true;
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
      };
    };

    # Download + verify the pinned model files. Started by its timer, never by a
    # switch (see DEPLOY SAFETY above). Re-runs daily: a no-op once every file's
    # verified marker matches, and it resumes partial downloads.
    #
    # The model dir is created by its own unsandboxed root unit below (re-run before
    # every fetch, so it self-heals), NOT by
    # an ExecStartPre here: systemd builds this unit's mount namespace (incl.
    # ReadWritePaths) before running ANY of its commands, "+"-prefixed ones too, so a
    # missing modelDir fails the whole unit with status 226/NAMESPACE before anything
    # could create it (seen on waiter's first deploy, 2026-12-20). Nor a tmpfiles rule:
    # /local is a `nofail` mount, which systemd does not order before tmpfiles-setup,
    # so at boot the dir could land on the root disk underneath the mount.
    systemd.services.llm-model-dir = {
      description = "Create the LLM model directory";
      unitConfig.RequiresMountsFor = [cfg.modelDir];
      serviceConfig = {
        Type = "oneshot";
        ExecStart =
          ["${pkgs.coreutils}/bin/install -d -m 0755 -o llm -g llm ${escapeShellArg cfg.modelDir}"]
          ++ optional diskCache.enable "${pkgs.coreutils}/bin/install -d -m 0700 -o llm -g llm ${escapeShellArg diskCacheDir}";
      };
    };

    systemd.services.llm-model-fetch = {
      description = "Download and verify pinned LLM model files";
      wants = ["network-online.target"];
      requires = ["llm-model-dir.service"];
      after = ["network-online.target" "llm-model-dir.service"];
      unitConfig.RequiresMountsFor = [cfg.modelDir];
      serviceConfig = {
        Type = "oneshot";
        User = "llm";
        Group = "llm";
        ExecStart = "${getExe fetchModels} ${escapeShellArg cfg.modelDir} ${manifest}";
        Nice = 10;
        IOSchedulingClass = "idle";
        ProtectSystem = "strict";
        ReadWritePaths = [cfg.modelDir];
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };
    # Age out unused disk-cache files (systemd-tmpfiles-clean, daily). `e` only
    # cleans an existing directory, never creates it, so it is harmless while the
    # nofail /local mount is absent (see the model dir comment above).
    systemd.tmpfiles.rules = optional diskCache.enable "e ${diskCacheDir} - - - ${diskCache.maxAge}";

    systemd.timers.llm-model-fetch = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnActiveSec = "2min";
        OnUnitInactiveSec = "1d";
      };
    };

    environment.systemPackages =
      [llamaCpp]
      # `llm-gpus`: who holds each GPU, and which models are loaded or blocked.
      ++ optional yieldOn (pkgs.writeShellScriptBin "llm-gpus" "exec ${gpuYieldCmd} status");
  };
}
