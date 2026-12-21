"""Tests for llm-gpu-yield (gpu-yield.py).

The part that must not be wrong is the classification: a researcher's process
mistaken for the LLM's means the LLM keeps a GPU someone needs; the LLM's own
process mistaken for a researcher's means every model is unloaded the moment it
loads. So most tests pin down "ours vs foreign" and what the watcher and the gate
do with it. nvidia-smi and llama-swap are faked; stdlib + pytest only.
"""

import argparse
import http.server
import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import threading

import pytest

MODULE_PATH = pathlib.Path(__file__).with_name("gpu-yield.py")
_spec = importlib.util.spec_from_file_location("gpu_yield", MODULE_PATH)
gy = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(gy)

CGROUP = "/system.slice/llama-swap.service"
UUIDS = ["GPU-aaaa", "GPU-bbbb", "GPU-cccc", "GPU-dddd"]
GPUS_CSV = "".join("%d, %s\n" % (i, u) for i, u in enumerate(UUIDS))
MODELS = {"glimmer": [3], "nano": [0, 1, 2, 3]}


def fake_smi(tmp_path, apps_csv, gpus_csv=GPUS_CSV, rc=0):
    (tmp_path / "gpus.csv").write_text(gpus_csv)
    (tmp_path / "apps.csv").write_text(apps_csv)
    smi = tmp_path / "nvidia-smi"
    smi.write_text(
        "#!/bin/sh\n"
        "[ %d -eq 0 ] || { echo 'Failed to initialize NVML: Driver/library version mismatch'; exit %d; }\n"
        'case "$1" in\n'
        "  --query-gpu=*) cat %s ;;\n"
        "  --query-compute-apps=*) cat %s ;;\n"
        "  *) exit 2 ;;\n"
        "esac\n" % (rc, rc, tmp_path / "gpus.csv", tmp_path / "apps.csv")
    )
    smi.chmod(0o755)
    return str(smi)


def fake_proc(tmp_path, procs):
    """procs: {pid: cgroup path}. Writes <root>/<pid>/{cgroup,status,cmdline}."""
    root = tmp_path / "proc"
    procs = dict(procs)
    procs.setdefault(1, "/init.scope")  # pid 1 visible = /proc isn't hiding anyone
    for pid, cg in procs.items():
        d = root / str(pid)
        d.mkdir(parents=True)
        (d / "cgroup").write_text("0::%s\n" % cg)
        (d / "status").write_text("Name:\tx\nUid:\t%d\t%d\t%d\t%d\n" % ((os.getuid(),) * 4))
        (d / "cmdline").write_bytes(b"python\0train.py\0")
    return str(root)


# --- parsing ---------------------------------------------------------------------


def test_parse_gpus_and_apps():
    assert gy.parse_gpus(GPUS_CSV) == {u: i for i, u in enumerate(UUIDS)}
    apps = gy.parse_apps("10, GPU-aaaa, 512\n11, GPU-dddd, [N/A]\n\nNo running processes found\n")
    assert apps == [(10, "GPU-aaaa", 512), (11, "GPU-dddd", None)]
    assert gy.parse_apps("") == []


# --- ours vs foreign --------------------------------------------------------------


def test_is_ours(tmp_path):
    root = fake_proc(
        tmp_path,
        {
            1: CGROUP,
            2: CGROUP + "/child",
            3: "/user.slice/user-1000.slice/session-4.scope",
            4: "/system.slice/llama-swap.service-other",  # prefix but not the unit
        },
    )
    assert gy.is_ours(1, CGROUP, root) is True
    assert gy.is_ours(2, CGROUP, root) is True
    assert gy.is_ours(3, CGROUP, root) is False
    assert gy.is_ours(4, CGROUP, root) is False
    assert gy.is_ours(99, CGROUP, root) is None  # exited


def test_unreadable_cgroup_counts_as_foreign(tmp_path, monkeypatch):
    root = fake_proc(tmp_path, {5: CGROUP})
    real_open = open

    def deny(path, *a, **kw):
        if str(path).endswith("/5/cgroup"):
            raise PermissionError(path)
        return real_open(path, *a, **kw)

    monkeypatch.setattr("builtins.open", deny)
    assert gy.is_ours(5, CGROUP, root) is False


def test_foreign_by_gpu(tmp_path):
    root = fake_proc(tmp_path, {100: CGROUP, 200: "/user.slice/x.scope", 300: "/docker/abc"})
    apps = [
        (100, "GPU-dddd", 20000),  # the LLM on GPU 3
        (200, "GPU-aaaa", 900),  # a researcher on GPU 0
        (300, "GPU-aaaa", 100),  # a container on GPU 0
        (300, "GPU-cccc", 100),  # ...and GPU 2
        (400, "GPU-bbbb", 100),  # exited between nvidia-smi and /proc
        (200, "GPU-zzzz", 100),  # a GPU nvidia-smi didn't list
    ]
    busy = gy.foreign_by_gpu(gy.parse_gpus(GPUS_CSV), apps, CGROUP, root)
    assert busy == {0: [200, 300], 2: [300]}


def test_hidden_proc_is_an_error_not_free_gpus(tmp_path):
    # ProtectProc=invisible: other users' pids (and pid 1) vanish from /proc. Their
    # GPU use must not be read as "exited, GPU free".
    root = tmp_path / "proc"
    (root / "100").mkdir(parents=True)
    (root / "100" / "cgroup").write_text("0::%s\n" % CGROUP)
    with pytest.raises(gy.GpuQueryError, match="ProtectProc"):
        gy.foreign_by_gpu(gy.parse_gpus(GPUS_CSV), [(200, "GPU-dddd", 900)], CGROUP, str(root))


def test_gate_refuses_when_proc_is_hidden(tmp_path, capsys):
    (tmp_path / "proc").mkdir()  # no pid 1
    cfg = {"nvidia_smi": fake_smi(tmp_path, ""), "cgroup": CGROUP, "models": MODELS}
    args = argparse.Namespace(model="glimmer", command=["--", "false"])
    assert gy.cmd_gate(cfg, args, proc_root=str(tmp_path / "proc")) == gy.EX_TEMPFAIL
    assert "ProtectProc" in capsys.readouterr().err


def test_holders_names_each_process_once(tmp_path):
    root = fake_proc(tmp_path, {200: "/user.slice/x.scope", 300: "/docker/abc"})
    text = gy.holders([0, 1], {0: [200, 300], 1: [200]}, root)
    assert text.count("pid 200 ") == 1
    assert "pid 200 (" in text and "on GPU 0,1;" in text
    assert text.endswith("on GPU 0")  # pid 300


def test_conflicts():
    assert gy.conflicts(MODELS, {}) == {}
    assert gy.conflicts(MODELS, {0: [7]}) == {"nano": [0]}
    assert gy.conflicts(MODELS, {3: [7], 1: [8]}) == {"glimmer": [3], "nano": [1, 3]}


# --- watch -----------------------------------------------------------------------


class FakeSwap:
    """A minimal llama-swap: GET /running, POST /api/models/unload/<model>."""

    def __init__(self, running):
        self.running = running
        self.unloaded = []
        owner = self

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                assert self.path == "/running"
                body = json.dumps({"running": owner.running}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self):
                prefix = "/api/models/unload/"
                assert self.path.startswith(prefix)
                owner.unloaded.append(self.path[len(prefix) :])
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"OK")

        self.server = http.server.HTTPServer(("127.0.0.1", 0), H)
        self.url = "http://127.0.0.1:%d" % self.server.server_port
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()


@pytest.fixture
def swap():
    servers = []

    def make(running):
        s = FakeSwap(running)
        servers.append(s)
        return s

    yield make
    for s in servers:
        s.close()


def watch_once(tmp_path, api, apps_csv, procs, dry_run=False, smi_rc=0):
    cfg = {
        "api": api,
        "nvidia_smi": fake_smi(tmp_path, apps_csv, rc=smi_rc),
        "cgroup": CGROUP,
        "models": MODELS,
    }
    args = argparse.Namespace(interval=0.0, dry_run=dry_run, once=True)
    return gy.cmd_watch(cfg, args, proc_root=fake_proc(tmp_path, procs))


def test_watch_unloads_model_on_a_busy_gpu(tmp_path, swap, capsys):
    s = swap([{"model": "nano", "state": "ready"}])
    watch_once(
        tmp_path,
        s.url,
        "100, GPU-aaaa, 19000\n100, GPU-dddd, 22000\n200, GPU-aaaa, 900\n",
        {100: CGROUP, 200: "/user.slice/x.scope"},
    )
    assert s.unloaded == ["nano"]
    out = capsys.readouterr().out
    assert "unloading nano: pid 200 (" in out
    assert "on GPU 0\n" in out
    assert "train.py" in out


def test_watch_unloads_a_model_that_is_still_loading(tmp_path, swap):
    s = swap([{"model": "glimmer", "state": "starting"}])
    watch_once(tmp_path, s.url, "200, GPU-dddd, 900\n", {200: "/user.slice/x.scope"})
    assert s.unloaded == ["glimmer"]


def test_watch_leaves_models_on_other_gpus_alone(tmp_path, swap):
    # A researcher on GPU 0 blocks nano, but glimmer (GPU 3) keeps running.
    s = swap([{"model": "glimmer", "state": "ready"}])
    watch_once(
        tmp_path,
        s.url,
        "100, GPU-dddd, 22000\n200, GPU-aaaa, 900\n",
        {100: CGROUP, 200: "/user.slice/x.scope"},
    )
    assert s.unloaded == []


def test_watch_never_unloads_for_its_own_processes(tmp_path, swap):
    s = swap([{"model": "nano", "state": "ready"}])
    apps = "".join("100, %s, 20000\n" % u for u in UUIDS)
    watch_once(tmp_path, s.url, apps, {100: CGROUP})
    assert s.unloaded == []


def test_watch_ignores_stopped_models(tmp_path, swap):
    s = swap([{"model": "glimmer", "state": "stopping"}])
    watch_once(tmp_path, s.url, "200, GPU-dddd, 900\n", {200: "/user.slice/x.scope"})
    assert s.unloaded == []


def test_watch_dry_run_unloads_nothing(tmp_path, swap, capsys):
    s = swap([{"model": "glimmer", "state": "ready"}])
    watch_once(tmp_path, s.url, "200, GPU-dddd, 900\n", {200: "/user.slice/x.scope"}, dry_run=True)
    assert s.unloaded == []
    assert "would unload glimmer" in capsys.readouterr().out


def test_watch_survives_nvidia_smi_and_api_failures(tmp_path, capsys):
    # Driver/library mismatch (between a driver bump and the reboot).
    assert watch_once(tmp_path, "http://127.0.0.1:9", "", {}, smi_rc=18) == 0
    assert "Driver/library version mismatch" in capsys.readouterr().out
    # llama-swap down while a GPU is busy.
    (tmp_path / "b").mkdir()
    assert (
        watch_once(
            tmp_path / "b", "http://127.0.0.1:9", "200, GPU-aaaa, 1\n", {200: "/user.slice/x.scope"}
        )
        == 0
    )
    assert "error (retrying" in capsys.readouterr().out


# --- gate (a real subprocess: it execs) -------------------------------------------


def own_cgroup():
    with open("/proc/self/cgroup") as f:
        lines = f.read().splitlines()
    v2 = [line for line in lines if line.startswith("0::")]
    return (v2 or lines)[-1].split(":", 2)[-1]


def run_gate(tmp_path, apps_csv, cgroup=CGROUP, smi_rc=0, model="glimmer"):
    cfg = tmp_path / "cfg.json"
    cfg.write_text(
        json.dumps(
            {
                "api": "http://127.0.0.1:9",
                "nvidia_smi": fake_smi(tmp_path, apps_csv, rc=smi_rc),
                "cgroup": cgroup,
                "models": MODELS,
            }
        )
    )
    return subprocess.run(
        [
            sys.executable,
            str(MODULE_PATH),
            "--config",
            str(cfg),
            "gate",
            model,
            "--",
            "sh",
            "-c",
            "echo loaded $0",
            "arg",
        ],
        capture_output=True,
        text=True,
    )


needs_proc = pytest.mark.skipif(not os.path.exists("/proc/self/cgroup"), reason="needs Linux /proc")


@needs_proc
def test_gate_execs_when_gpus_are_free(tmp_path):
    r = run_gate(tmp_path, "")
    assert r.returncode == 0
    assert r.stdout.strip() == "loaded arg"


@needs_proc
def test_gate_refuses_a_busy_gpu(tmp_path):
    # This test's own process stands in for a researcher's (it isn't in CGROUP).
    r = run_gate(tmp_path, "%d, GPU-dddd, 900\n" % os.getpid())
    assert r.returncode == gy.EX_TEMPFAIL
    assert "loaded" not in r.stdout
    assert "not loading glimmer" in r.stderr
    assert "pid %d (" % os.getpid() in r.stderr
    assert "on GPU 3" in r.stderr


@needs_proc
def test_gate_ignores_busy_gpus_the_model_does_not_use(tmp_path):
    r = run_gate(tmp_path, "%d, GPU-aaaa, 900\n" % os.getpid())
    assert r.returncode == 0


@needs_proc
def test_gate_ignores_the_services_own_processes(tmp_path):
    r = run_gate(tmp_path, "%d, GPU-dddd, 900\n" % os.getpid(), cgroup=own_cgroup())
    assert r.returncode == 0


@needs_proc
def test_gate_refuses_when_gpu_state_is_unreadable(tmp_path):
    r = run_gate(tmp_path, "", smi_rc=18)
    assert r.returncode == gy.EX_TEMPFAIL
    assert "can't read GPU state" in r.stderr


@needs_proc
def test_gate_rejects_an_unknown_model(tmp_path):
    assert run_gate(tmp_path, "", model="nope").returncode == 2
