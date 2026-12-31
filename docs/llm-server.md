# Local LLM server on waiter

`krg.llm` ([`nix/modules/services/llm.nix`](../nix/modules/services/llm.nix), waiter's
models in [`nix/hosts/waiter/llm.nix`](../nix/hosts/waiter/llm.nix)) runs an
OpenAI-compatible LLM endpoint on waiter's GPUs, for coding agents, scripts, batch
inference and a chat UI.

- **llama-swap** listens on `127.0.0.1:11080` and starts one **llama.cpp**
  `llama-server` per model when a request names it.
- A model **unloads after 15 idle minutes** (`ttl`), which gives its GPUs back.
  Cold starts take seconds to a minute, because the weights stay in RAM page cache.
- **Researchers come first.** A model unloads as soon as someone else's job starts
  on one of its GPUs, and won't load onto a GPU that's in use. See
  [GPU yielding](#researchers-come-first-gpu-yielding).
- **Loopback only, no API key.** Anyone logged into waiter can use it. Add a key
  before opening it to more people.

## Models

| Model id | Model | GPUs | Status |
|---|---|---|---|
| `glimmer` (alias `default`) | Muse Glimmer 1.5 30B, Q4_K_M + DFlash-2 drafter + vision | 3 | enabled |
| `nano` | Mistral 5 Nano 95B-A7B, MXFP4 + MTP head + vision | 0–3 | enabled, **evaluation/testing only** |
| `qwen3-235b` | Qwen3-235B-A22B-Instruct-2507, UD-Q2_K_XL (~20 GB of its experts in host RAM) | 0–3 | enabled |
| `qwen4` | Qwen4-35B-A3B, UD-Q4_K_XL + vision (11 GB engram table in host RAM) | 2–3 | enabled |

Only one model is loaded at a time: requesting another model unloads the one that is
loaded.

**`qwen3-235b` and `qwen4`** are the two models the junkyard phones run
(frontier-model), pinned to exactly the files the phones use, so their quality can
be compared with `glimmer` here at GPU speed. Both are Apache-2.0. `qwen4` is pinned
to unsloth's commit before their 2026-12-28 re-quant, because that is the file on the
phones.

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

Each model has two request slots, so two requests can run at once (`qwen3-235b` has
one, to leave room for its experts). Up to 64 requests per model may be open at a
time. The ones without a slot wait in line, with no timeout, and start in order as
slots free up. Only the 65th is refused, with `429 Too Many Requests`. The slots
share one pool of context, so a single request can use all of it:

| Model | Context pool | Trained on | Speed (Glimmer, Nano measured 2026-12-20; Qwen 2026-12-30) |
|---|---|---|---|
| `glimmer` | 262,144 tokens | 1,048,576 | 52 tokens/s out, ~1,200 tokens/s in |
| `nano` | 786,432 tokens | 1,048,576 | 82 tokens/s out, ~1,400 tokens/s in |
| `qwen3-235b` | 131,072 tokens, one slot | 262,144 | 24 tokens/s out, ~570 tokens/s in (at 4k; 10 out, ~270 in at 120k) |
| `qwen4` | 786,432 tokens | 1,048,576 | 84 tokens/s out, ~5,000 tokens/s in (63 out, ~4,100 in at 385k) |

The pool sizes are set by GPU memory, not by the models: Glimmer has to fit on one
24 GB GPU, and Nano's full 1M doesn't fit on four. Qwen3-235B doesn't fit four GPUs
together with a useful cache, so llama.cpp keeps about 20 GB of its experts in host RAM, which makes
it the slowest model here; a bigger context would push more experts there and slow it
further. Qwen4's full 1M doesn't fit its two GPUs. If two requests together fill
the pool, the newer one is paused and resumed when space frees up.

**Idle sessions are kept in RAM.** When a session goes idle and another request
starts, its cache is moved out of the GPU pool into a host-RAM prompt cache (up to
64 GiB, `cacheRam`), and restored when the session's next request comes in. Without
that, a long session re-reads its whole context: about 15 minutes for 400k tokens on
`nano`, while every other session's output slows to a crawl. The RAM is freed when
a session resumes, when older sessions make room, or when the model unloads.

**…and on disk.** Sessions pushed out of RAM, and those still held when a model
unloads, are written to `/local/llm/prompt-cache` (`promptCacheDisk`) and loaded
back by the session's next request, even after an unload or restart. Loading ~13 GB
from NVMe takes seconds; re-reading 400k tokens takes 15 minutes. Limits:

- **Size:** 128 GiB. Saving a new prompt removes the least recently used first.
- **Age:** files unused for 7 days are deleted (systemd-tmpfiles, daily).
- **Privacy:** the directory holds conversation state, so only `llm` can read it
  (`0700`).
- **Unloads take up to 10 s longer**, while llama-server writes what it still holds.
  That includes the yield daemon's unloads. A deploy that restarts llama-swap only
  gives it 1 s, so sessions not yet on disk re-read once after a deploy.

llama.cpp marks the disk cache experimental. To turn it off:
`krg.llm.promptCacheDisk.enable = false`. To empty it:
`sudo rm -rf /local/llm/prompt-cache/*` while no model is loaded.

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
  `llm-model-fetch` runs about 2 minutes after activation and downloads about 208 GB
  (Glimmer ~23 GB, Nano ~59 GB, Qwen3-235B ~89 GB, Qwen4 ~37 GB) into `/local/llm`, checking each file's sha256. A
  slow or failed download can't fail the switch, and with it the fleet deploy. It
  re-runs daily: a no-op once everything is verified, and it resumes partial
  downloads. To start it now: `sudo systemctl start --no-block llm-model-fetch`.
  To follow it: `journalctl -fu llm-model-fetch`.
- **NVIDIA driver bumps are deliberate.** The driver is pinned in `krg.nvidia.driver`
  (`nix/modules/hardware/nvidia.nix`), so nightly flake updates no longer change it.
  A bump is a PR, merged with a reboot of waiter and kastner-ml planned: between the
  switch and the reboot host CUDA can't work, and `llama-swap` is *skipped* rather
  than failed, using the same guard as the CDI generator.

### First-time checks after it deploys

1. Wait for `llm-model-fetch` to report `verified` for all eleven files.
2. Through the tunnel, request `glimmer` and watch `nvidia-smi` and
   `journalctl -fu llama-swap` on waiter. It should use about 23 GB on GPU 3 only.
3. Request `nano`. Glimmer unloads, and Nano spreads across all four GPUs (about
   85 GB, 19–23 GB each). On 2026-12-20 it ran at 82 tokens/s, even though
   waiter's GPUs have no native MXFP4 support.
4. Request `qwen3-235b`: about 23 GB on each of the four GPUs, plus about 20 GB of
   experts in host RAM. The first load reads 89 GB from disk and took about 2 min.
5. Request `qwen4`: about 22 GB on GPU 2 and 23 GB on GPU 3.
6. `curl localhost:11080/unload`: every GPU should drop back to about 0 MiB.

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

## Researchers come first: GPU yielding

The LLM gets out of the way of anyone else using waiter's GPUs
(`krg.llm.yieldGpus`, on by default):

- **A model unloads within about 2 seconds** of another process starting on one of
  its GPUs. Requests that model was answering are cut off.
- **A model won't load onto a GPU that's in use.** The request fails at once with
  an error from llama-swap ("upstream command exited prematurely"). It works again
  as soon as the GPU is free; nothing needs resetting.
- **Only the GPUs a model uses count.** A job on GPU 0 blocks `nano` (GPUs 0–3) but
  not `glimmer` (GPU 3).

"In use" means a CUDA compute process that isn't part of the `llama-swap` service,
whoever runs it: a training job, a Jupyter kernel that touched the GPU, a container,
or someone's own `llama-server`. Display processes don't count. An idle Jupyter
kernel that still holds a CUDA context does count, and keeps the model off that GPU
until the kernel exits.

**See who has what** with `llm-gpus` on waiter:

```
GPU 0: in use by researchers
  researcher    900 MiB  pid 41234 (a.user.123: python train.py)
GPU 3: no researchers
  LLM         22694 MiB  pid 882851 (llm: .../llama-server ...)

glimmer    GPUs 3        loaded
nano       GPUs 0,1,2,3  blocked (GPU 0 in use)
```

The daemon logs every GPU it sees taken or freed, and every model it unloads with
the process that caused it: `journalctl -u llm-gpu-yield`. A refused load is
logged by llama-swap (`journalctl -u llama-swap`, or the logs on `/ui`).

**The limit of this.** It reacts to a researcher's process; it can't stop it
starting. A job that starts on a GPU the LLM is using allocates against a nearly
full GPU and can fail with out-of-memory before the model is unloaded. Run it again
and the GPU is free. Researchers who default to GPU 0 rarely meet this: only `nano`
uses GPU 0. If it becomes a problem, the next step is an explicit claim
(`gpu-claim` before a job starts).

**How it works.** `llm-gpu-yield` ([`llm/gpu-yield.py`](../nix/modules/services/llm/gpu-yield.py))
asks `nvidia-smi` every 2 seconds which processes hold each GPU. A process is the
LLM's if it runs in `llama-swap.service`'s cgroup; anything else is a researcher's.
The same tool wraps each model's command in llama-swap's config (`gate`), and
refuses to start the model while one of its GPUs is in use. For that, llama-swap
runs with `ProtectProc=default` instead of nixpkgs' `invisible`, which would hide
other users' processes. The gate notices if they are hidden and refuses to load
anything, so the protection can't fail open.
