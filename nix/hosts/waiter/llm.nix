# waiter's local LLM server (modules/services/llm.nix). Loopback only, reached over
# an SSH tunnel — see docs/llm-server.md.
#
# GPUs: 4× RTX 4500 Ada, 24 GB each, PCIe only (no NVLink; GPU0+1 share a host
# bridge). Researchers default to cuda:0, so the LLM is placed from GPU 3 down.
#
# ON. What a deploy does with this: builds the CUDA llama.cpp on waiter and starts
# llama-swap (a loopback proxy; no model is loaded until a request asks for one),
# then a timer starts the ~82 GB model download into /local/llm. Neither the
# download nor a model load is part of the switch, so neither can fail a deploy.
# To take it down: `enable = false`.
_: {
  krg.llm = {
    enable = true;

    models = {
      # Default. Muse Glimmer 1.5 (Meta, Apache-2.0, Dec 2026): ~30B dense, vision,
      # 1M context. The strongest model that fits ONE 24 GB GPU (AA Intelligence Index
      # 31-34; Terminal-Bench 4.1 34.9). ggml-org's Q4_K_M (attention/embeddings kept
      # at Q8_0) + the DFlash-2 drafter for speculative decoding: ~20.8 GB on GPU 3.
      # The vision projector runs on the CPU to leave room for the KV cache (KV is
      # small here: only 13 of 52 layers are global attention, ~13 KB/token).
      glimmer = {
        repo = "ggml-org/Muse-Glimmer-1.5-30B-GGUF";
        revision = "4d7120d7c9272fb8b6a99856c30d1a551dcbc2aa";
        model = {
          path = "Muse-Glimmer-1.5-30B-Q4_K_M.gguf";
          sha256 = "46f1b94507d91fe7ffe943504e99e6c82dd763ba7cb380de85d9f6cbca16719a";
        };
        draft = {
          path = "dflash-Muse-Glimmer-1.5-30B-Q4_0.gguf";
          sha256 = "ade49be1cfe1eb9c697431ebd0c86533529207ce19bebc8b98d1ecabe755611a";
        };
        specType = "draft-dflash2";
        mmproj = {
          path = "mmproj-Muse-Glimmer-1.5-30B-Q8_0.gguf";
          sha256 = "c4710bf65bd1434e801932207a8912944b0b00153c748949fd76b266f7e5eb48";
        };
        gpus = [3];
        # Shared by both slots. Measured 2026-12-20 on GPU 3 (24.5 GB): 23.0 GB
        # loaded, 23.1 GB peak on a 95k-token prompt. 1.5 GB headroom, so do not
        # raise this without re-measuring. Trained context is 1M.
        contextSize = 262144;
        aliases = ["default"];
        # Meta's recommended sampling (model card "Best Practices").
        extraArgs = ["--temp" "1.0" "--top-p" "0.95" "--top-k" "64"];
      };

      # All four GPUs. Mistral 5 Nano (NemoChonk-Nano-95B-A7B-Preview, Dec 2026):
      # 95B MoE, ~7B active, AA Intelligence Index 33.3. ggml-org's MXFP4 build
      # (53 GB; Ada has no FP4 tensor cores, so llama.cpp dequantizes — benchmark it)
      # + its MTP head for speculative decoding.
      #
      # LICENCE — EVALUATION/TESTING USE ONLY. The "Mistral 5 Ecosystem Open-Weight
      # License" requires a separate commercial licence from Mistral before use by a
      # licensee whose aggregate revenue (with affiliates) exceeds US$1B/yr, as UC's
      # does. It runs here under the §3(a) carve-out: occasional, temporary internal
      # use to test/evaluate the model for specific research goals, not made
      # available to third parties (decided 2026-12-19, c.crutchfield). It is not
      # the everyday model — that's `glimmer`.
      #
      # WHEN ACCESS WIDENS beyond the server's admin: `nano` must stay admin-only.
      # llama-swap's apiKeys are global (every key can use every model), so that
      # needs a gateway in front that allows `nano` only with the admin key.
      nano = {
        enable = true;
        repo = "ggml-org/NemoChonk-Nano-95B-A7B-Preview-GGUF";
        revision = "f3fb9c7ea5b4f026692ac12c81666e7692a6ed2b";
        model = {
          path = "NemoChonk-Nano-95B-A7B-Preview-MXFP4.gguf";
          sha256 = "ddd9c24d20d8d7b0d7c0a0f20a57f547eb09296ad45817645e0c3a2baa1d6347";
        };
        draft = {
          path = "mtp-NemoChonk-Nano-95B-A7B-Preview-MXFP4.gguf";
          sha256 = "36ce093d088dd22895b633231b15a126de621ebe18b4b9d68d5d222734b51b19";
        };
        specType = "draft-mtp";
        mmproj = {
          path = "mmproj-NemoChonk-Nano-95B-A7B-Preview-Q8_0.gguf";
          sha256 = "8684b6ce25ab0206fb4fdcf61d491ad9ae9d685c5f0282b580aee67778061345";
        };
        gpus = [0 1 2 3];
        # Two slots sharing one 786k KV pool, so each session may use half:
        # clients cap nano at 393,216 tokens of context (opencode
        # `limit.context`, output included). Then the two active sessions always
        # fit together and the pool can never overflow. When it does overflow,
        # llama-server pauses the newest request and re-reads its whole prompt
        # later (--kv-unified-preempt): with three slots and long sessions
        # (270k + 317k + 200k), that stalled every session for 10+ minutes at a
        # time (2026-12-20). A third request now waits for a free slot instead,
        # and its session comes back from the prompt cache (cacheRam, disk) in
        # seconds rather than being re-read.
        # Measured 2026-12-20: 22.6 GB loaded, 22.7 GB peak on a 95k-token prompt,
        # on GPU 3 (the fullest of the four); a third slot added ~6 MiB. The full
        # 1M trained context does not fit: the MTP draft context fails to
        # allocate, even with an 8-bit KV cache.
        contextSize = 786432;
        parallel = 2;
      };
    };
  };
}
