#!/usr/bin/env python3
"""Tests for tools/bump-app-version.sh against a mocked gh and curl.

The script is run for real in a throwaway directory whose PATH starts with
fake `gh` and `curl` executables. The fake gh answers from a JSON scenario and
appends every call to a log, so each test asserts both the outcome and which
API calls were made. No network is touched and no token is ever minted: the
fake curl returns a canned token, and the RSA key is generated per run.

    python3 -m unittest discover -s tools/tests -t tools/tests
"""
import base64
import json
import os
import shutil
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "bump-app-version.sh"
REPO = "acme/deployments"
CHART = "charts/web/Chart.yaml"
FAKE_TOKEN = "ghs_faketokenvalue123"

FAKE_GH = textwrap.dedent(
    '''\
    #!/usr/bin/env python3
    import base64, json, os, sys
    from pathlib import Path

    state = Path(os.environ["FAKE_STATE"])
    scenario = json.loads((state / "scenario.json").read_text())
    args = sys.argv[1:]
    with (state / "calls.log").open("a") as log:
        log.write(" ".join(args) + "\\n")


    def bump(name):
        path = state / name
        n = int(path.read_text()) + 1 if path.exists() else 1
        path.write_text(str(n))
        return n


    def emit(text):
        sys.stdout.write(text)
        sys.exit(0)


    def b64(text):
        return base64.b64encode(text.encode()).decode()


    joined = " ".join(args)
    merged = (state / "merged").exists() or scenario.get("pr_state") == "MERGED"

    if args[0] == "api":
        endpoint = next(a for a in args[1:] if a.startswith("repos/"))
        method = args[args.index("-X") + 1] if "-X" in args else "GET"
        if endpoint.endswith("git/ref/heads/main"):
            emit("mainsha\\n")
        if "rules/branches/main" in endpoint:
            emit(json.dumps(scenario["required"]))
        if "/contents/" in endpoint and method == "PUT":
            emit("{}")
        if "/contents/" in endpoint and endpoint.endswith("ref=main"):
            emit(b64(scenario["landed" if merged else "chart"]))
        if "/contents/" in endpoint:
            emit(json.dumps({"sha": "blobsha", "content": b64(scenario["chart"])}))
        if "git/ref/heads/" in endpoint and method == "GET":
            sys.exit(0 if scenario.get("branch_exists") else 1)
        emit("{}")

    if args[0] == "pr":
        sub = args[1]
        if sub == "list" and "number" in joined:
            emit("1\\n" if scenario.get("pr_open") else "0\\n")
        if sub == "list":
            emit("https://example.test/acme/deployments/pull/7\\n")
        if sub == "create":
            emit("https://example.test/acme/deployments/pull/7\\n")
        if sub == "checks":
            if "--json" not in args:
                emit("human readable checks\\n")
            polls = scenario["checks"]
            n = bump("checks_polls")
            emit(json.dumps(polls[min(n, len(polls)) - 1]))
        if sub == "view":
            emit("MERGED\\n" if merged else "OPEN\\n")
        if sub == "merge":
            n = bump("merge_calls")
            if n <= scenario.get("merge_failures", 0):
                sys.stderr.write("merge failed\\n")
                sys.exit(1)
            (state / "merged").write_text("1")
            emit("")
    sys.exit(0)
    '''
)

FAKE_CURL = textwrap.dedent(
    f'''\
    #!/bin/sh
    case "$*" in
      *access_tokens*) printf '{{"token":"{FAKE_TOKEN}"}}' ;;
      *installation*) printf '{{"id":42}}' ;;
    esac
    '''
)

CHART_OLD = "apiVersion: v2\nname: web\nversion: 0.1.0\nappVersion: \"1.0.0\"\n"
CHART_NEW = "apiVersion: v2\nname: web\nversion: 0.1.0\nappVersion: \"1.1.0\"\n"
PASS = [{"name": "scan", "bucket": "pass"}, {"name": "lint", "bucket": "skipping"}]


class BumpAppVersionTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        for tool in ("bash", "jq", "openssl"):
            if shutil.which(tool) is None:
                raise unittest.SkipTest(f"{tool} not installed")
        cls.keydir = tempfile.mkdtemp()
        key = Path(cls.keydir) / "key.pem"
        subprocess.run(
            ["openssl", "genrsa", "-out", str(key), "2048"],
            check=True, capture_output=True,
        )
        cls.private_key = key.read_text()

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.keydir, ignore_errors=True)

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        for name, body in (("gh", FAKE_GH), ("curl", FAKE_CURL)):
            path = self.bin / name
            path.write_text(body)
            path.chmod(0o755)
        self.state = self.tmp / "state"
        self.state.mkdir()

    def run_script(self, scenario, env=None, args=(CHART, "1.1.0", "web")):
        base = {"chart": CHART_OLD, "landed": CHART_NEW, "required": ["scan", "lint"], "checks": [PASS]}
        (self.state / "scenario.json").write_text(json.dumps({**base, **scenario}))
        full_env = {
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(self.tmp),
            "FAKE_STATE": str(self.state),
            "BUMP_DEPLOYMENTS_REPO": REPO,
            "BUMP_APP_ID": "123",
            "BUMP_APP_PRIVATE_KEY": self.private_key,
            "BUMP_POLL_INTERVAL": "1",
            "BUMP_MERGE_RETRY_DELAY": "0",
            "BUMP_CHECKS_TIMEOUT": "3",
            "BUMP_VERIFY_TIMEOUT": "3",
        }
        full_env.update(env or {})
        return subprocess.run(
            ["bash", str(SCRIPT), *args], env=full_env, capture_output=True, text=True, timeout=60
        )

    def calls(self):
        log = self.state / "calls.log"
        return log.read_text().splitlines() if log.exists() else []

    def mutations(self):
        return [c for c in self.calls() if "-X PATCH" in c or "-X POST" in c or "-X PUT" in c or c.startswith("pr create")]

    def count(self, prefix):
        return sum(1 for c in self.calls() if c.startswith(prefix))

    def test_happy_path(self):
        result = self.run_script({})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("confirmed charts/web/Chart.yaml on main is 1.1.0", result.stdout)
        calls = self.calls()
        self.assertTrue(any("-X POST repos/acme/deployments/git/refs" in c and "chore/web-appversion-1.1.0" in c for c in calls))
        put = next(c for c in calls if "-X PUT" in c)
        self.assertIn("branch=chore/web-appversion-1.1.0", put)
        self.assertIn("sha=blobsha", put)
        new_content = put.split("content=")[1].split(" ")[0]
        self.assertEqual(base64.b64decode(new_content).decode(), CHART_NEW)
        self.assertEqual(self.count("pr create"), 1)
        self.assertEqual(self.count("pr merge"), 1)

    def test_token_is_masked_and_never_printed(self):
        result = self.run_script({})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"::add-mask::{FAKE_TOKEN}", result.stdout)
        leaked = [line for line in (result.stdout + result.stderr).splitlines()
                  if FAKE_TOKEN in line and not line.startswith("::add-mask::")]
        self.assertEqual(leaked, [])
        self.assertNotIn("PRIVATE KEY", result.stdout + result.stderr)

    def test_already_merged_pull_request_counts_as_success(self):
        result = self.run_script({"pr_state": "MERGED"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("is merged.", result.stdout)
        self.assertEqual(self.count("pr merge"), 0)

    def test_merge_succeeds_on_retry(self):
        result = self.run_script({"merge_failures": 2})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count("pr merge"), 3)
        self.assertIn("merge attempt 2/8 failed", result.stderr)

    def test_missing_required_check_times_out_without_merging(self):
        only_one = [[{"name": "scan", "bucket": "pass"}]]
        result = self.run_script({"checks": only_one, "required": ["scan", "lint"]}, env={"BUMP_CHECKS_TIMEOUT": "2"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not all pass within 2s (1 of 2 passed, 1 not finished)", result.stderr)
        self.assertIn("Pull request: https://example.test/acme/deployments/pull/7", result.stderr)
        self.assertIn("Recover: merge https://example.test/acme/deployments/pull/7", result.stderr)
        self.assertEqual(self.count("pr merge"), 0)

    def test_failed_required_check_refuses_to_merge(self):
        failing = [[{"name": "scan", "bucket": "pass"}, {"name": "lint", "bucket": "cancel"}]]
        result = self.run_script({"checks": failing})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("1 of 2 required checks did not pass", result.stderr)
        self.assertEqual(self.count("pr merge"), 0)

    def test_unreadable_required_checks_refuse_to_merge(self):
        result = self.run_script({"required": []})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not read the required status checks", result.stderr)
        self.assertEqual(self.count("pr merge"), 0)

    def test_dry_run_changes_nothing(self):
        result = self.run_script({}, env={"BUMP_DRY_RUN": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("dry run, would open chore/web-appversion-1.1.0", result.stdout)
        self.assertIn('> appVersion: "1.1.0"', result.stdout)
        self.assertEqual(self.mutations(), [])
        self.assertEqual(self.count("pr merge"), 0)

    def test_noop_when_app_version_already_matches(self):
        result = self.run_script({"chart": CHART_NEW})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("already pins 1.1.0; nothing to do", result.stdout)
        self.assertEqual(self.mutations(), [])

    def test_requires_deployments_repo_and_credentials(self):
        result = self.run_script({}, env={"BUMP_DEPLOYMENTS_REPO": ""})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("BUMP_DEPLOYMENTS_REPO", result.stderr)
        result = self.run_script({}, env={"BUMP_APP_ID": "", "BUMP_APP_PRIVATE_KEY": ""})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("BUMP_APP_ID + BUMP_APP_PRIVATE_KEY", result.stderr)

    def test_refuses_empty_version(self):
        result = self.run_script({}, args=(CHART, "  ", "web"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("empty appVersion", result.stderr)
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
