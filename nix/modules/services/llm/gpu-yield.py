"""llm-gpu-yield: give a compute host's GPUs back to researchers (krg.llm).

The LLM server (llama-swap) loads models on demand onto fixed GPUs. Researchers on
the same box use those GPUs directly, with no scheduler. This tool keeps the LLM
out of their way. A GPU is "in use" while any compute process that is NOT part of
the llama-swap service holds a context on it (nvidia-smi --query-compute-apps).

  watch   The daemon. Every few seconds: if a GPU is in use, unload every loaded
          (or loading) model that uses that GPU, through llama-swap's
          POST /api/models/unload/<model>.
  gate    Wraps a model's llama-server command in llama-swap's config. It refuses
          to start the model (exit 75) while one of its GPUs is in use, so a
          request never stacks a model on top of a researcher's job; the client
          gets an error from llama-swap instead. Otherwise it execs the command.
  status  Human-readable: who holds each GPU, and which models are blocked.

Configuration is one JSON file written by the NixOS module:
  {"api": "http://127.0.0.1:11080", "nvidia_smi": "/nix/store/.../nvidia-smi",
   "cgroup": "/system.slice/llama-swap.service",
   "models": {"glimmer": [3], "nano": [0, 1, 2, 3]}}

"Ours" is decided by cgroup, not by user or binary name: a researcher running their
own llama-server, or anything as the llm user outside the service, still counts as
a researcher. A process whose cgroup can't be read (a permission problem) counts as
foreign, so a doubt always resolves toward yielding.

Stdlib only; the tests are in test_gpu_yield.py.
"""

import argparse
import json
import os
import pwd
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

EX_TEMPFAIL = 75  # sysexits: "try again later"
LOADED_STATES = ("ready", "starting")


class GpuQueryError(Exception):
    pass


def log(msg):
    print(msg, flush=True)


# --- nvidia-smi ------------------------------------------------------------------


def parse_gpus(text):
    """`--query-gpu=index,uuid` CSV -> {uuid: index}."""
    gpus = {}
    for line in text.splitlines():
        parts = [p.strip() for p in line.split(",")]
        if len(parts) != 2 or not parts[0].isdigit():
            continue
        gpus[parts[1]] = int(parts[0])
    return gpus


def parse_apps(text):
    """`--query-compute-apps=pid,gpu_uuid,used_memory` CSV -> [(pid, uuid, MiB|None)]."""
    apps = []
    for line in text.splitlines():
        parts = [p.strip() for p in line.split(",")]
        if len(parts) != 3 or not parts[0].isdigit():
            continue
        mem = int(parts[2]) if parts[2].isdigit() else None
        apps.append((int(parts[0]), parts[1], mem))
    return apps


def run_smi(nvidia_smi, query):
    try:
        out = subprocess.run(
            [nvidia_smi, "--query-" + query, "--format=csv,noheader,nounits"],
            capture_output=True,
            text=True,
            timeout=30,
        )
    except (OSError, subprocess.TimeoutExpired) as e:
        raise GpuQueryError("nvidia-smi: %s" % e)
    if out.returncode != 0:
        detail = (out.stderr or out.stdout).strip().splitlines()
        raise GpuQueryError(
            "nvidia-smi exited %d: %s" % (out.returncode, detail[0] if detail else "")
        )
    return out.stdout


def snapshot(nvidia_smi):
    """-> ({uuid: index}, [(pid, uuid, MiB|None)])."""
    gpus = parse_gpus(run_smi(nvidia_smi, "gpu=index,uuid"))
    if not gpus:
        raise GpuQueryError("nvidia-smi listed no GPUs")
    apps = parse_apps(run_smi(nvidia_smi, "compute-apps=pid,gpu_uuid,used_memory"))
    return gpus, apps


# --- /proc -----------------------------------------------------------------------


def is_ours(pid, cgroup, proc_root="/proc"):
    """True if pid runs in `cgroup` (or below it), False if not, None if it has exited."""
    try:
        with open(os.path.join(proc_root, str(pid), "cgroup")) as f:
            lines = f.read().splitlines()
    except (FileNotFoundError, ProcessLookupError):
        return None
    except OSError:
        return False  # can't tell: treat it as a researcher's
    for line in lines:
        path = line.split(":", 2)[-1]
        if path == cgroup or path.startswith(cgroup + "/"):
            return True
    return False


def describe(pid, proc_root="/proc"):
    """'pid 123 (alice: python train.py)', best effort."""
    user = "?"
    cmd = "?"
    try:
        with open(os.path.join(proc_root, str(pid), "status")) as f:
            for line in f:
                if line.startswith("Uid:"):
                    uid = int(line.split()[1])
                    try:
                        user = pwd.getpwuid(uid).pw_name
                    except KeyError:
                        user = str(uid)
                    break
    except (OSError, ValueError, IndexError):
        pass
    try:
        with open(os.path.join(proc_root, str(pid), "cmdline"), "rb") as f:
            argv = f.read().split(b"\0")
        cmd = " ".join(a.decode(errors="replace") for a in argv if a) or "?"
    except OSError:
        pass
    if len(cmd) > 100:
        cmd = cmd[:97] + "..."
    return "pid %d (%s: %s)" % (pid, user, cmd)


def foreign_by_gpu(gpus, apps, cgroup, proc_root="/proc"):
    """-> {gpu index: sorted [pid]} for GPUs that hold a non-llama-swap compute process.

    A pid listed by nvidia-smi but gone from /proc has exited (an LLM swap stops one
    llama-server just before the gate runs for the next), so it is skipped. That is
    only safe if /proc shows other users' processes at all: under systemd's
    ProtectProc=invisible every researcher would look "exited" and the GPUs free. So
    refuse to answer when pid 1 (root's) is invisible.
    """
    if not os.path.isdir(os.path.join(proc_root, "1")):
        raise GpuQueryError(
            "%s hides other users' processes (ProtectProc=invisible?), so researchers' "
            "GPU use can't be seen" % proc_root
        )
    ours = {}
    busy = {}
    for pid, uuid, _mem in apps:
        if uuid not in gpus:
            continue
        if pid not in ours:
            ours[pid] = is_ours(pid, cgroup, proc_root)
        if ours[pid] is False:
            busy.setdefault(gpus[uuid], set()).add(pid)
    return {gpu: sorted(pids) for gpu, pids in busy.items()}


def conflicts(model_gpus, busy):
    """{model: [gpu]} x {gpu: [pid]} -> {model: [busy gpus it uses]} (only models with any)."""
    out = {}
    for model, gpus in model_gpus.items():
        hit = sorted(g for g in gpus if g in busy)
        if hit:
            out[model] = hit
    return out


def holders(gpus_hit, busy, proc_root="/proc"):
    """'pid 200 (alice: python train.py) on GPU 0,1; ...': each process once."""
    on = {}
    for gpu in gpus_hit:
        for pid in busy[gpu]:
            on.setdefault(pid, []).append(gpu)
    return "; ".join(
        "%s on GPU %s" % (describe(pid, proc_root), ",".join(map(str, gpus)))
        for pid, gpus in sorted(on.items())
    )


# --- llama-swap API --------------------------------------------------------------


def loaded_models(api):
    """Names of models llama-swap has loaded or is loading."""
    with urllib.request.urlopen(api + "/running", timeout=10) as r:
        body = json.load(r)
    return [
        m["model"]
        for m in body.get("running") or []
        if m.get("state") in LOADED_STATES and m.get("model")
    ]


def unload(api, model):
    req = urllib.request.Request(
        api + "/api/models/unload/" + urllib.parse.quote(model, safe=""),
        data=b"",
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=120) as r:
        r.read()


# --- commands --------------------------------------------------------------------


def cmd_watch(cfg, args, proc_root="/proc"):
    """Runs forever. Every error is logged (once per distinct message) and retried."""
    last_error = None
    last_busy = {}
    log(
        "watching GPUs every %gs for models %s%s"
        % (args.interval, json.dumps(cfg["models"]), " (dry run)" if args.dry_run else "")
    )
    while True:
        try:
            gpus, apps = snapshot(cfg["nvidia_smi"])
            busy = foreign_by_gpu(gpus, apps, cfg["cgroup"], proc_root)
            for gpu in sorted(set(busy) | set(last_busy)):
                if gpu not in busy:
                    log("GPU %d is free again" % gpu)
                elif busy[gpu] != last_busy.get(gpu):
                    who = ", ".join(describe(pid, proc_root) for pid in busy[gpu])
                    log("GPU %d in use by %s" % (gpu, who))
            last_busy = busy
            hit = conflicts(cfg["models"], busy)
            if hit:
                for model in loaded_models(cfg["api"]):
                    if model not in hit:
                        continue
                    why = holders(hit[model], busy, proc_root)
                    if args.dry_run:
                        log("would unload %s: %s" % (model, why))
                    else:
                        log("unloading %s: %s" % (model, why))
                        unload(cfg["api"], model)
            last_error = None
        except (GpuQueryError, OSError, ValueError, urllib.error.URLError) as e:
            msg = "%s: %s" % (type(e).__name__, e)
            if msg != last_error:
                log("error (retrying every %gs): %s" % (args.interval, msg))
                last_error = msg
        if args.once:
            return 0
        time.sleep(args.interval)


def cmd_gate(cfg, args, proc_root="/proc"):
    gpus_of = cfg["models"].get(args.model)
    if gpus_of is None:
        print("llm-gpu-yield: unknown model %r" % args.model, file=sys.stderr)
        return 2
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        print("llm-gpu-yield: gate needs a command after --", file=sys.stderr)
        return 2
    try:
        gpus, apps = snapshot(cfg["nvidia_smi"])
        busy = foreign_by_gpu(gpus, apps, cfg["cgroup"], proc_root)
    except GpuQueryError as e:
        print(
            "llm-gpu-yield: not loading %s, can't read GPU state: %s" % (args.model, e),
            file=sys.stderr,
        )
        return EX_TEMPFAIL
    hit = conflicts({args.model: gpus_of}, busy)
    if hit:
        print(
            "llm-gpu-yield: not loading %s, its GPUs are in use by researchers: %s"
            % (args.model, holders(hit[args.model], busy, proc_root)),
            file=sys.stderr,
        )
        return EX_TEMPFAIL
    os.execvp(command[0], command)


def cmd_status(cfg, args, proc_root="/proc"):
    try:
        gpus, apps = snapshot(cfg["nvidia_smi"])
        busy = foreign_by_gpu(gpus, apps, cfg["cgroup"], proc_root)
    except GpuQueryError as e:
        print("can't read GPU state: %s" % e, file=sys.stderr)
        return 1
    try:
        loaded = set(loaded_models(cfg["api"]))
    except (OSError, ValueError, urllib.error.URLError) as e:
        loaded = None
        print("(llama-swap not reachable: %s)" % e)
    by_index = {}
    for pid, uuid, mem in apps:
        if uuid in gpus:
            by_index.setdefault(gpus[uuid], []).append((pid, mem))
    for index in sorted(gpus.values()):
        procs = by_index.get(index, [])
        print(
            "GPU %d: %s" % (index, "in use by researchers" if index in busy else "no researchers")
        )
        for pid, mem in procs:
            owner = "LLM" if pid not in busy.get(index, []) else "researcher"
            print(
                "  %-10s %6s MiB  %s"
                % (owner, mem if mem is not None else "?", describe(pid, proc_root))
            )
    hit = conflicts(cfg["models"], busy)
    print()
    for model, model_gpus in sorted(cfg["models"].items()):
        if model in hit:
            state = "blocked (GPU %s in use)" % ", ".join(map(str, hit[model]))
        elif loaded is not None and model in loaded:
            state = "loaded"
        else:
            state = "available"
        print("%-10s GPUs %-8s %s" % (model, ",".join(map(str, model_gpus)), state))
    return 0


def main(argv=None):
    p = argparse.ArgumentParser(prog="llm-gpu-yield", description=__doc__.splitlines()[0])
    p.add_argument("--config", required=True, help="JSON config written by the NixOS module")
    sub = p.add_subparsers(dest="cmd", required=True)
    w = sub.add_parser("watch", help="unload models whose GPUs researchers are using")
    w.add_argument("--interval", type=float, default=2.0, help="seconds between checks")
    w.add_argument(
        "--dry-run", action="store_true", help="log what would be unloaded, unload nothing"
    )
    w.add_argument("--once", action="store_true", help="check once and exit")
    g = sub.add_parser("gate", help="exec a model's command unless its GPUs are in use")
    g.add_argument("model")
    g.add_argument("command", nargs=argparse.REMAINDER)
    sub.add_parser("status", help="show who holds each GPU and which models are blocked")
    args = p.parse_args(argv)
    with open(args.config) as f:
        cfg = json.load(f)
    cfg["models"] = {m: [int(g) for g in gs] for m, gs in cfg["models"].items()}
    return {"watch": cmd_watch, "gate": cmd_gate, "status": cmd_status}[args.cmd](cfg, args)


if __name__ == "__main__":
    sys.exit(main())
