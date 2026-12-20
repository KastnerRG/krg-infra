"""tofu_retrying (deploy/tofu-retry.sh): retry transient API errors, and only those."""

from pathlib import Path
import os
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "deploy/tofu-retry.sh"

# Real error text from Deploy fleet run 50687787542 (the 503 that motivated this),
# and from run 50430920498 (a genuine 500 that must NOT be retried).
AUTHENTIK_STARTING = (
    "Error: HTTP Error '503 Service Unavailable' during request "
    '\'GET /api/v3/providers/oauth2/6/\': "{"error":"authentik starting"}"'
)
SERVER_500 = (
    "Error: HTTP Error '500 Internal Server Error' during request "
    "'POST /api/v3/rbac/permissions/assigned_by_roles/x/assign/'"
)


class TofuRetryTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name)
        # Fake tofu: each call pops the next "<exit code> <message>" line from the
        # script file, prints the message on stderr and exits with that code.
        self.fake = self.path / "tofu"
        self.fake.write_text(
            """#!/usr/bin/env bash
root="$FAKE_ROOT"
echo "$*" >> "$root/calls"
n=$(wc -l < "$root/calls")
line=$(sed -n "${n}p" "$root/script")
code=${line%% *}; msg=${line#* }
echo "$msg" >&2
exit "$code"
"""
        )
        self.fake.chmod(0o755)

    def run_helper(self, outcomes, retries=None):
        (self.path / "script").write_text("".join(f"{c} {m}\n" for c, m in outcomes))
        env = dict(
            os.environ, FAKE_ROOT=str(self.path), TOFU_BIN=str(self.fake), TOFU_TRANSIENT_DELAY="0"
        )
        if retries is not None:
            env["TOFU_TRANSIENT_RETRIES"] = str(retries)
        result = subprocess.run(
            [
                "bash",
                "-c",
                'set -euo pipefail; source "$1"; rc=0; '
                'tofu_retrying apply -auto-approve || rc=$?; echo "RC=$rc"',
                "_",
                str(HELPER),
            ],
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        calls = (self.path / "calls").read_text().splitlines()
        rc = int(result.stdout.strip().splitlines()[-1].removeprefix("RC="))
        return rc, calls, result.stdout

    def test_success_runs_once(self):
        rc, calls, _ = self.run_helper([(0, "Apply complete!")])
        self.assertEqual((rc, len(calls)), (0, 1))
        self.assertEqual(calls[0], "apply -auto-approve")  # args pass through

    def test_transient_503_is_retried_then_succeeds(self):
        rc, calls, out = self.run_helper([(1, AUTHENTIK_STARTING), (0, "Apply complete!")])
        self.assertEqual((rc, len(calls)), (0, 2))
        self.assertIn("::warning::", out)
        self.assertIn("authentik starting", out)  # the error is still in the log

    def test_502_and_504_are_retried(self):
        for code in ("502 Bad Gateway", "504 Gateway Timeout"):
            (self.path / "calls").unlink(missing_ok=True)
            rc, calls, _ = self.run_helper(
                [(1, f"Error: HTTP Error '{code}' during request 'GET /x'"), (0, "ok")]
            )
            self.assertEqual((rc, len(calls)), (0, 2), code)

    def test_500_is_not_retried(self):
        rc, calls, _ = self.run_helper([(1, SERVER_500), (0, "ok")])
        self.assertEqual((rc, len(calls)), (1, 1))

    def test_ordinary_error_is_not_retried(self):
        rc, calls, _ = self.run_helper([(1, "Error: Unsupported argument"), (0, "ok")])
        self.assertEqual((rc, len(calls)), (1, 1))

    def test_persistent_transient_error_gives_up_with_last_exit_code(self):
        rc, calls, _ = self.run_helper([(1, AUTHENTIK_STARTING)] * 2 + [(7, AUTHENTIK_STARTING)])
        self.assertEqual((rc, len(calls)), (7, 3))  # 1 attempt + 2 retries (default)

    def test_retries_zero_disables_retry(self):
        rc, calls, _ = self.run_helper([(1, AUTHENTIK_STARTING), (0, "ok")], retries=0)
        self.assertEqual((rc, len(calls)), (1, 1))


if __name__ == "__main__":
    unittest.main()
