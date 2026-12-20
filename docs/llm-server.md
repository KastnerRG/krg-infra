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

### Context and output length

Each model has two request slots, so two requests can run at once. The slots share
one pool of context, so a single request can use all of it:

| Model | Context pool | Trained on | Speed (measured 2026-12-20) |
|---|---|---|---|
| `glimmer` | 262,144 tokens | 1,048,576 | 52 tokens/s out, ~1,200 tokens/s in |
| `nano` | 786,432 tokens | 1,048,576 | 82 tokens/s out, ~1,400 tokens/s in |

The pool sizes are set by GPU memory, not by the models: Glimmer has to fit on one
24 GB GPU, and Nano's full 1M doesn't fit on four. If two requests together fill
the pool, the newer one is paused and resumed when space frees up.

**Leave room in `max_tokens`.** Both models think before they answer, and the
thinking counts against `max_tokens`. With a small limit (Nano at 1,500, for
example) a model can spend it all thinking and return an empty answer with
`finish_reason: "length"`. Leave `max_tokens` unset, or set it to several
thousand, and use a lower `reasoning_effort` when you want shorter replies. Watch
for clients that set a small default on their own.

## Running it

It is on (`krg.llm.enable = true` in `nix/hosts/waiter/llm.nix`). To take it down,
set `enable = false`.

### What a deploy does

- **Builds the CUDA llama.cpp on waiter**, for Ada GPUs only. CI's "Build waiter"
  job compiles it too, which is slow on GitHub's runners. That happens again after
  any nixpkgs update that changes the compiler or CUDA.
- **Starts `llama-swap`.** It's only a loopback proxy: no model loads until a
  request asks for one, so a CUDA or VRAM problem shows up as a failed request, never
  as a failed deploy.
- **Starts the model download from a timer, never from the switch itself.**
  `llm-model-fetch` runs about 2 minutes after activation and downloads about 82 GB
  (Glimmer ~23 GB, Nano ~59 GB) into `/local/llm`, checking each file's sha256. A
  slow or failed download can't fail the switch, and with it the fleet deploy. It
  re-runs daily: a no-op once everything is verified, and it resumes partial
  downloads. To start it now: `sudo systemctl start --no-block llm-model-fetch`.
  To follow it: `journalctl -fu llm-model-fetch`.
- **After an NVIDIA driver bump, until waiter reboots:** host CUDA can't work in this
  window. `llama-swap` is *skipped* rather than failed, using the same guard as the
  CDI generator.

### First-time checks after it deploys

1. Wait for `llm-model-fetch` to report `verified` for all six files.
2. Through the tunnel, request `glimmer` and watch `nvidia-smi` and
   `journalctl -fu llama-swap` on waiter. It should use about 23 GB on GPU 3 only.
3. Request `nano`. Glimmer unloads, and Nano spreads across all four GPUs (about
   85 GB, 19–23 GB each). On 2026-12-20 it ran at 82 tokens/s, even though
   waiter's GPUs have no native MXFP4 support.
4. `curl localhost:11080/unload`: every GPU should drop back to about 0 MiB.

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
