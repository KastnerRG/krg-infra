# Local LLM server on waiter

`krg.llm` ([`nix/modules/services/llm.nix`](../nix/modules/services/llm.nix), waiter's
models in [`nix/hosts/waiter/llm.nix`](../nix/hosts/waiter/llm.nix)) runs an
OpenAI-compatible LLM endpoint on waiter's GPUs, for coding agents, scripts, batch
inference and a chat UI.

- **llama-swap** listens on `127.0.0.1:11080` and starts one **llama.cpp**
  `llama-server` per model when a request names it.
- A model **unloads after 15 idle minutes** (`ttl`), which gives its GPUs back.
  Cold starts take seconds to a minute, because the weights stay in RAM page cache.
- **Loopback only, no API key.** Anyone logged into waiter can use it. Add a key
  before opening it to more people.

## Models

| Model id | Model | GPUs | Status |
|---|---|---|---|
| `glimmer` (alias `default`) | Muse Glimmer 1.5 30B, Q4_K_M + DFlash-2 drafter + vision | 3 | enabled |
| `nano` | Mistral 5 Nano 95B-A7B, MXFP4 + MTP head + vision | 0–3 | enabled, **evaluation/testing only** |

Only one model is loaded at a time: requesting `nano` unloads `glimmer`, and the
other way round.

**`nano` licence.** The Mistral 5 Ecosystem Open-Weight License requires a
commercial licence from Mistral for any licensee with more than US$1B/yr revenue, and
the University of California is well above that. `nano` runs under the licence's
§3(a) exception instead: occasional, temporary internal use to test or evaluate it
for specific research goals, not made available to third parties. `glimmer` is the
everyday model.

**When the server is opened to other people, `nano` must stay admin-only.**
llama-swap's API keys are global (any key can use any model), so this needs a small
gateway in front that allows `nano` only with the admin key.

Researchers' jobs default to GPU 0, so the LLM is placed from GPU 3 down.

## Using it

From your laptop:

```bash
ssh -N -L 11080:127.0.0.1:11080 waiter
```

- **API:** `http://localhost:11080/v1`. Use `glimmer` or `default` as the model name.
  Any OpenAI client works; the API key can be any string.
- **Chat UI:** `http://localhost:11080/upstream/glimmer/`. This is llama-server's own
  UI, and it starts the model if it isn't loaded.
- **Dashboard:** `http://localhost:11080/ui` is llama-swap's own page, with loaded
  models, logs and activity. `http://localhost:11080/running` gives the loaded models
  as JSON.
- **Free the GPUs now:** `curl http://localhost:11080/unload` unloads everything.

Glimmer's reasoning effort is set per request:

```json
{"reasoning_effort": "high"}
```

You can also pass it in `chat_template_kwargs`. The levels are `low`, `medium`,
`high` and `xhigh`; `xhigh` is the default.

## Turning it on

The module ships with `enable = false` in `nix/hosts/waiter/llm.nix`. Turning it on
changes waiter, so do it in its own PR, after an on-box trial.

1. **Trial on waiter.** From a branch with `enable = true`, run
   `nixos-rebuild test --flake ./nix#waiter --target-host krg-admin@137.110.161.67 --sudo`.
   This doesn't survive a reboot.
2. **Wait for the download.** `llm-model-fetch` starts about 2 minutes after
   activation and downloads about 82 GB (Glimmer ~23 GB, Nano ~59 GB) into `/local/llm`, checking each file's
   sha256. Follow it with `journalctl -fu llm-model-fetch`.
3. **Send a request through the tunnel.** Watch `journalctl -fu llama-swap` and
   `nvidia-smi`: the model should load on GPU 3, and unload after 15 idle minutes.
4. **Merge the PR that flips `enable`.**

### What turning it on does to a deploy

- The CUDA llama.cpp is built on waiter during the deploy, for Ada GPUs only.
- The model download is started by a timer, never by the switch itself. A slow or
  failed download therefore can't fail the switch, and with it the fleet deploy.
- **After an NVIDIA driver bump, until waiter reboots:** host CUDA can't work in this
  window. `llama-swap` is *skipped* rather than failed, using the same guard as the
  CDI generator.

## Changing things

### Update llama.cpp

Change three options under `krg.llm.llamaCpp` together:

- **`build`:** the `b<N>` tag.
- **`hash`:** `nix flake prefetch github:ggml-org/llama.cpp/b<N>`.
- **`uiHash`:** the prebuilt chat UI for that tag. Prefetch
  `https://huggingface.co/buckets/ggml-org/llama-ui/resolve/b<N>/dist.tar.gz?download=true`.
  The result must equal upstream's `dist.tar.gz.sha256` for the tag.

### Add a model

Add an entry to `krg.llm.models` with:

- the repo and a pinned commit;
- each file's path and sha256. On Hugging Face this is the LFS oid, from
  `https://huggingface.co/api/models/<repo>/tree/main`;
- its GPUs.

Removing a model doesn't delete its files from `/local/llm`.

### Free GPUs automatically when researchers need them

This is planned as a follow-up: a daemon that unloads a model as soon as another
process starts on its GPU. Until then, models free their GPUs only through `ttl`
or `/unload`.
