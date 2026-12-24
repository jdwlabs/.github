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


    if "BUMP_APP_PRIVATE_KEY" in os.environ or os.environ.get("GH_TOKEN") != "ghs_faketokenvalue123":
        sys.stderr.write("fake gh: private key leaked into env or wrong token\\n")
        sys.exit(97)

    joined = " ".join(args)
    merged = (state / "merged").exists() or scenario.get("pr_state") == "MERGED"

    if args[0] == "api":
        endpoint = next(a for a in args[1:] if a.startswith("repos/"))
        method = args[args.index("-X") + 1] if "-X" in args else "GET"
        if endpoint.endswith("git/ref/heads/main"):
            emit("mainsha\\n")
        if "rules/branches/main" in endpoint:
            if scenario.get("rules_fail"):
                sys.stderr.write("HTTP 403\\n")
                sys.exit(1)
            emit(json.dumps(scenario["required"]))
        if "/contents/" in endpoint and method == "PUT":
            emit("commitsha\\n")
        if "/contents/" in endpoint and endpoint.endswith("ref=main"):
            emit(b64(scenario["landed" if merged else "chart"]))
        if "/contents/" in endpoint:
            emit(json.dumps({"sha": "blobsha", "content": b64(scenario["chart"])}))
        if "git/ref/heads/" in endpoint and method == "GET":
            sys.exit(0 if scenario.get("branch_exists") else 1)
        emit("{}")

    if args[0] == "pr":
        sub = args[1]
        if sub == "list" and "headRefName" in joined:
            emit("".join(f"chore/web-appversion-{v}\\n" for v in scenario.get("open_pr_versions", [])))
        if sub == "list" and "number" in joined:
            emit("1\\n" if scenario.get("pr_open") else "0\\n")
        if sub == "list":
            emit("https://example.test/acme/deployments/pull/7\\n")
        if sub == "create":
            if scenario.get("create_fails"):
                sys.exit(1)
            emit("https://example.test/acme/deployments/pull/7\\n")
        if sub == "checks":
            if "--json" not in args:
                emit("human readable checks\\n")
            polls = scenario["checks"]
            n = bump("checks_polls")
            emit(json.dumps(polls[min(n, len(polls)) - 1]))
        if sub == "view" and "headRefOid" in joined:
            n = bump("head_polls")
            emit("oldsha\\n" if n <= scenario.get("stale_heads", 0) else "commitsha\\n")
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
    #!/usr/bin/env python3
    import os, sys

    args = sys.argv[1:]
    if any("Bearer" in a or "eyJ" in a for a in args):
        sys.stderr.write("fake curl: JWT in argv\\n")
        sys.exit(99)
    if "BUMP_APP_PRIVATE_KEY" in os.environ:
        sys.exit(98)
    stdin = sys.stdin.read() if "@-" in args else ""
    if not stdin.startswith("Authorization: Bearer eyJ"):
        sys.stderr.write("fake curl: no JWT header on stdin\\n")
        sys.exit(99)
    url = args[-1]
    mode = os.environ.get("FAKE_CURL_MODE", "ok")
    if mode == "bad_key":
        sys.stdout.write('{{"message":"A JSON web token could not be decoded"}}\\n401')
    elif "access_tokens" in url:
        sys.stdout.write('{{"token":"{FAKE_TOKEN}"}}\\n201')
    elif "installation" in url:
        sys.stdout.write('{{"id":42}}\\n200')
    else:
        sys.stdout.write("\\n404")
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
        self.assertIn("check(s) failed on chore/web-appversion-1.1.0: lint", result.stderr)
        self.assertEqual(self.count("pr merge"), 0)

    def test_unreadable_required_checks_refuse_to_merge(self):
        result = self.run_script({"rules_fail": True})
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

    def test_quoted_chart_with_same_version_is_noop(self):
        result = self.run_script({"chart": CHART_NEW.replace('"', "'")})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("already pins 1.1.0; nothing to do", result.stdout)
        self.assertEqual(self.mutations(), [])

    def test_same_precedence_but_different_tag_is_still_bumped(self):
        # The chart value is an image tag, so v1.1.0 and 1.1.0 are different images.
        for old in ("v1.1.0", "1.1.0+build.5"):
            with self.subTest(old=old):
                (self.state / "merged").unlink(missing_ok=True)
                (self.state / "calls.log").unlink(missing_ok=True)
                result = self.run_script({"chart": CHART_NEW.replace("1.1.0", old)})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.count("pr create"), 1)

    def test_verification_waits_for_the_exact_tag(self):
        result = self.run_script({"landed": CHART_NEW.replace("1.1.0", "v1.1.0")})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is still 'v1.1.0', not 1.1.0", result.stdout + result.stderr)

    def test_rerun_with_its_own_pr_open_finishes_the_bump(self):
        result = self.run_script({"open_pr_versions": ["1.1.0"], "pr_open": True, "branch_exists": True})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("nothing to do", result.stdout)
        self.assertEqual(self.count("pr merge"), 1)

    def test_chart_already_current_is_noop_with_an_older_pr_open(self):
        result = self.run_script({"chart": CHART_NEW, "open_pr_versions": ["1.0.5"]})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("nothing to do", result.stdout)
        self.assertEqual(self.mutations(), [])

    def test_older_version_fails_without_opening_a_pr(self):
        result = self.run_script({"chart": CHART_NEW}, args=(CHART, "1.0.9", "web"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("1.0.9", result.stderr)
        self.assertIn("1.1.0", result.stderr)
        self.assertEqual(self.mutations(), [])

    def test_semver_numeric_order_and_chart_v_quotes(self):
        chart = CHART_OLD.replace('"1.0.0"', "'v1.0.9'")
        result = self.run_script({"chart": chart, "landed": CHART_OLD.replace("1.0.0", "1.0.10")},
                                 args=(CHART, "1.0.10", "web"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count("pr create"), 1)

    def test_prerelease_is_older_than_release(self):
        result = self.run_script({"chart": CHART_NEW}, args=(CHART, "1.1.0-rc.1", "web"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("1.1.0-rc.1", result.stderr)
        self.assertIn("1.1.0", result.stderr)
        self.assertEqual(self.mutations(), [])

    def test_newer_open_bump_pr_blocks_stale_release(self):
        result = self.run_script({"open_pr_versions": ["1.2.0"]}, args=(CHART, "1.1.0", "web"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("1.1.0", result.stderr)
        self.assertIn("1.2.0", result.stderr)
        self.assertEqual(self.mutations(), [])

    def test_downgrade_override_allows_rollback(self):
        rollback_chart = CHART_OLD.replace("1.0.0", "1.0.9")
        result = self.run_script({"chart": CHART_NEW, "landed": rollback_chart}, env={"BUMP_ALLOW_DOWNGRADE": "1"},
                                 args=(CHART, "1.0.9", "web"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count("pr create"), 1)

    def test_incomparable_chart_version_fails_without_mutation(self):
        chart = CHART_OLD.replace('"1.0.0"', '"snapshot"')
        result = self.run_script({"chart": chart}, args=(CHART, "1.1.0", "web"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cannot compare", result.stderr)
        self.assertEqual(self.mutations(), [])

    def test_incomparable_requested_version_fails_without_mutation(self):
        result = self.run_script({}, args=(CHART, "nightly", "web"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cannot compare", result.stderr)
        self.assertIn("nightly", result.stderr)
        self.assertEqual(self.mutations(), [])

    def test_incomparable_open_bump_version_fails_without_mutation(self):
        result = self.run_script({"open_pr_versions": ["unknown"]}, args=(CHART, "1.1.0", "web"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cannot compare", result.stderr)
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
        self.assertIn("invalid version", result.stderr)
        self.assertEqual(self.calls(), [])


    def test_pending_checks_pass_on_a_later_poll(self):
        pending = [{"name": "scan", "bucket": "pass"}, {"name": "lint", "bucket": "pending"}]
        result = self.run_script({"checks": [pending, PASS]})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("all 2 required checks passed", result.stdout)
        self.assertEqual(self.count("pr checks"), 2)

    def test_already_open_pull_request_is_reused(self):
        result = self.run_script({"pr_open": True})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("pull request already open", result.stdout)
        self.assertEqual(self.count("pr create"), 0)
        self.assertEqual(self.count("pr merge"), 1)

    def test_existing_branch_is_reset_with_patch(self):
        result = self.run_script({"branch_exists": True})
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls()
        self.assertTrue(any("-X PATCH" in c and "git/refs/heads/chore/web-appversion-1.1.0" in c and "sha=mainsha" in c for c in calls))
        self.assertFalse(any("-X POST" in c and "git/refs" in c for c in calls))

    def test_non_required_failing_check_refuses_to_merge(self):
        checks = [[{"name": "scan", "bucket": "pass"}, {"name": "lint", "bucket": "pass"},
                   {"name": "optional", "bucket": "fail"}]]
        result = self.run_script({"checks": checks})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("failed on chore/web-appversion-1.1.0: optional", result.stderr)
        self.assertEqual(self.count("pr merge"), 0)

    def test_waits_for_pull_request_head_before_reading_checks(self):
        result = self.run_script({"stale_heads": 2})
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls()
        first_checks = next(i for i, c in enumerate(calls) if c.startswith("pr checks"))
        heads = [i for i, c in enumerate(calls) if "headRefOid" in c]
        self.assertEqual(len(heads), 3)
        self.assertLess(max(heads), first_checks)

    def test_merge_is_pinned_to_the_bump_commit(self):
        result = self.run_script({})
        self.assertEqual(result.returncode, 0, result.stderr)
        merge = next(c for c in self.calls() if c.startswith("pr merge"))
        self.assertIn("--match-head-commit commitsha", merge)

    def test_head_that_never_arrives_does_not_merge(self):
        result = self.run_script({"stale_heads": 99}, env={"BUMP_CHECKS_TIMEOUT": "2"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("never reached the bump commit", result.stderr)
        self.assertEqual(self.count("pr merge"), 0)

    def test_injection_attempts_are_rejected_before_any_call(self):
        cases = {
            "version": [(CHART, "1.0/;touch x", "web"), (CHART, "1.0\nappVersion: x", "web"), (CHART, "-rf", "web")],
            "project name": [(CHART, "1.1.0", "Web"), (CHART, "1.1.0", "web;id"), (CHART, "1.1.0", "../web")],
            "chart path": [("../Chart.yaml", "1.1.0", "web"), ("/etc/Chart.yaml", "1.1.0", "web"),
                           ("a/Chart.yaml?ref=x", "1.1.0", "web"), ("a/Chart.yaml#x", "1.1.0", "web"),
                           ("charts/values.yaml", "1.1.0", "web")],
        }
        for label, argsets in cases.items():
            for args in argsets:
                with self.subTest(args=args):
                    result = self.run_script({}, args=args)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(f"invalid {label}", result.stderr)
                    self.assertEqual(self.calls(), [])
        for repo in ("acme", "acme/dep loyments", "acme/../x", "-/x y", "acme/d?x"):
            with self.subTest(repo=repo):
                result = self.run_script({}, env={"BUMP_DEPLOYMENTS_REPO": repo})
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.calls(), [])

    def test_mint_failure_reports_status_and_message(self):
        result = self.run_script({}, env={"FAKE_CURL_MODE": "bad_key"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("HTTP 401: A JSON web token could not be decoded", result.stderr)
        self.assertIn("Recover: fix the cause above and rerun the bump-app-version step", result.stderr)
        self.assertNotIn(str(SCRIPT), result.stderr)
        self.assertEqual(self.calls(), [])

    def test_pull_request_create_failure_prints_recovery(self):
        result = self.run_script({"create_fails": True})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not open a pull request for chore/web-appversion-1.1.0", result.stderr)
        self.assertIn("Recover:", result.stderr)
        self.assertEqual(self.count("pr merge"), 0)

    def test_jwt_is_masked(self):
        result = self.run_script({})
        masks = [line for line in (result.stdout + result.stderr).splitlines() if line.startswith("::add-mask::eyJ")]
        self.assertEqual(len(masks), 1)

    def test_verify_only_mints_reads_the_repo_and_stops(self):
        result = self.run_script({}, env={"BUMP_VERIFY_ONLY": "1"}, args=("", "", ""))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("verify-only", result.stdout)
        self.assertEqual(self.calls(), ["api repos/acme/deployments"])


if __name__ == "__main__":
    unittest.main()
