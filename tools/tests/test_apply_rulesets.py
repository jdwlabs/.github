"""Tests .github/rulesets/apply.sh against a stand-in for gh.

Nothing here reaches GitHub. The point of most cases is that a failed read must
never end in a write.
"""

import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
APPLY = pathlib.Path(os.environ.get("APPLY", ROOT / ".github/rulesets/apply.sh"))
RULESETS = "repos/o/r/rulesets"

# BY_ID and LIST choose how the two kinds of read behave. LIVE holds the live
# rulesets, which the list returns one per page.
STUB = """#!/usr/bin/env python3
import json, os, signal, sys, time

args = sys.argv[1:]
with open(os.environ["CALLS"], "a") as calls:
    if "-X" in args:
        sys.stdin.read()
        calls.write(args[2] + " " + args[3] + "\\n")
        if args[3] == os.environ.get("FAIL_AT"):
            sys.exit("gh: Server Error (HTTP 502)")
        if args[3] == os.environ.get("INTERRUPT_AT"):
            os.kill(os.getppid(), signal.SIGTERM)
            time.sleep(1)
            sys.exit(1)
        sys.exit(0)
    calls.write("GET " + args[-1] + "\\n")

live = json.loads(os.environ["LIVE"])
listing = "--paginate" in args or args[-1].endswith("/rulesets")
mode = os.environ.get("LIST" if listing else "BY_ID", "ok")

def fail(text):
    print("gh: " + text, file=sys.stderr)
    sys.exit(1)

if mode == "timeout":
    fail('Get "https://api.github.com/": net/http: TLS handshake timeout')
if mode == "forbidden":
    fail("Forbidden (HTTP 403)")
if mode == "server":
    fail("Server Error (HTTP 502)")
if mode == "empty":
    sys.exit(0)
if mode == "garbage":
    print("<html>unavailable</html>")
    sys.exit(0)

if listing:
    omit = os.environ.get("OMIT", "").split()
    pages = [r for r in live if str(r["id"]) not in omit]
    pages = pages if "--paginate" in args else pages[:1]
    for rule in pages or [None]:
        print(json.dumps([rule] if rule else []))
    if mode == "broken":
        fail("Server Error (HTTP 502)")
else:
    wanted = args[-1].rsplit("/", 1)[1]
    for rule in live:
        if str(rule["id"]) == wanted and mode != "notfound":
            print(json.dumps(rule))
            sys.exit(0)
    fail("Not Found (HTTP 404)")
"""


def rule(name, ident=None, enforcement="active"):
    body = {"name": name, "target": "branch", "enforcement": enforcement,
            "source_type": "Repository", "rules": []}
    if ident is not None:
        body["id"] = ident
    return body


class ApplyRulesets(unittest.TestCase):
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        (self.tmp / "bin").mkdir()
        (self.tmp / "sets").mkdir()
        gh = self.tmp / "bin/gh"
        gh.write_text(STUB)
        gh.chmod(0o755)
        self.live = [rule("First", 1, "disabled"), rule("Second", 2, "disabled")]
        self.export("a.json", rule("First", 1))
        self.export("b.json", rule("Second", 2))

    def export(self, filename, body):
        text = body if isinstance(body, str) else json.dumps(body)
        (self.tmp / "sets" / filename).write_text(text)

    def apply(self, *args, **env):
        calls = self.tmp / "calls"
        calls.write_text("")
        result = subprocess.run(
            ["bash", str(APPLY), "--repo", "o/r", "--dir", str(self.tmp / "sets"), *args],
            env={**os.environ, "PATH": f"{self.tmp / 'bin'}{os.pathsep}{os.environ['PATH']}",
                 "CALLS": str(calls), "LIVE": json.dumps(self.live), **env},
            capture_output=True, text=True, timeout=60,
        )
        writes = [line for line in calls.read_text().splitlines() if not line.startswith("GET ")]
        return result.returncode, writes, result.stdout + result.stderr

    def assert_stops(self, text, *args, **env):
        code, writes, output = self.apply(*args, **env)
        self.assertNotEqual(code, 0, output)
        self.assertEqual(writes, [], output)
        self.assertIn(text, output)

    def assert_writes(self, expected, **env):
        code, writes, output = self.apply(**env)
        self.assertEqual(code, 0, output)
        self.assertEqual(writes, expected, output)

    def test_updates_by_id(self):
        self.assert_writes([f"PUT {RULESETS}/1", f"PUT {RULESETS}/2"])

    def test_failed_read_by_id_stops(self):
        for mode in ("timeout", "forbidden", "server", "empty", "garbage"):
            for args in ((), ("--dry-run",)):
                with self.subTest(mode=mode, args=args):
                    self.assert_stops("could not read ruleset 1", *args, BY_ID=mode)

    def test_failed_list_stops(self):
        self.export("b.json", rule("Second"))
        for mode in ("timeout", "forbidden", "server", "empty", "garbage", "broken"):
            for args in ((), ("--dry-run",)):
                with self.subTest(mode=mode, args=args):
                    self.assert_stops("could not list", *args, LIST=mode)

    def test_unknown_id_is_matched_by_name_on_any_page(self):
        self.export("b.json", rule("Second", 99))
        self.assert_writes([f"PUT {RULESETS}/1", f"PUT {RULESETS}/2"])

    def test_name_missing_from_the_list_is_created(self):
        self.export("b.json", rule("Third"))
        self.assert_writes([f"PUT {RULESETS}/1", f"POST {RULESETS}"])

    def test_listed_but_not_readable_stops(self):
        self.export("a.json", rule("First"))
        self.assert_stops("reading it says not found", BY_ID="notfound")

    def test_two_live_rulesets_with_one_name_stop(self):
        self.live.append(rule("Second", 3))
        self.export("b.json", rule("Second"))
        self.assert_stops("more than one ruleset named")

    def test_two_files_with_one_id_stop(self):
        self.export("b.json", rule("Copy", 1))
        self.assert_stops("would both PUT")

    def test_two_files_that_match_one_ruleset_stop(self):
        self.export("b.json", rule("First"))
        self.assert_stops("would both PUT")

    def test_two_files_without_an_id_and_one_name_stop(self):
        self.export("a.json", rule("Twin"))
        self.export("b.json", rule("Twin"))
        self.assert_stops("two rulesets named")

    def test_broken_file_stops(self):
        for body in ("", '{"target":', '{"target":"branch","name":"x","id":"y"}'):
            with self.subTest(body=body):
                self.export("b.json", body)
                self.assert_stops("b.json")

    def test_rename_to_a_name_another_file_keeps_stops(self):
        self.export("b.json", rule("first", 2))
        self.assert_stops("two rulesets named")

    def test_rename_to_a_name_another_file_creates_stops(self):
        self.export("b.json", rule("THIRD", 2))
        self.export("c.json", rule("Third"))
        self.assert_stops("two rulesets named")

    def test_two_renames_to_one_name_stop(self):
        self.export("a.json", rule("Same", 1))
        self.export("b.json", rule("same", 2))
        self.assert_stops("two rulesets named", "--dry-run")

    def test_two_files_that_swap_names_are_applied(self):
        self.export("a.json", rule("Second", 1))
        self.export("b.json", rule("First", 2))
        self.assert_writes([f"PUT {RULESETS}/1", f"PUT {RULESETS}/2"])

    def test_live_name_that_differs_only_in_case_stops(self):
        self.export("b.json", rule("SECOND"))
        self.assert_stops("only in case")

    def test_crlf_from_jq_is_stripped(self):
        jq = self.tmp / "bin/jq"
        jq.write_text('#!/usr/bin/env bash\n"%s" "$@" | sed "s/$/\\r/"\nexit "${PIPESTATUS[0]}"\n'
                      % shutil.which("jq"))
        jq.chmod(0o755)
        self.export("b.json", rule("Second"))
        self.assert_writes([f"PUT {RULESETS}/1", f"PUT {RULESETS}/2"])

    def three_changes(self):
        self.live.append(rule("Third", 3, "disabled"))
        self.export("c.json", rule("Third", 3))

    def assert_half_done(self, reason, **env):
        self.three_changes()
        code, writes, output = self.apply(**env)
        self.assertNotEqual(code, 0, output)
        self.assertEqual(writes, [f"PUT {RULESETS}/1", f"PUT {RULESETS}/2"], output)
        self.assertIn(
            f"apply.sh: {reason}\n"
            "applied:\n  o/r  a.json (PUT)\n"
            "unknown, check on GitHub before re-running:\n  o/r  b.json (PUT)\n"
            "not applied:\n  o/r  c.json (PUT)\n",
            output,
        )

    def test_failed_write_stops_and_lists(self):
        self.assert_half_done("a write failed", FAIL_AT=f"{RULESETS}/2")

    def test_interrupted_write_stops_and_lists(self):
        self.assert_half_done("interrupted", INTERRUPT_AT=f"{RULESETS}/2")

    def test_file_without_target_stops(self):
        self.export("c.json", {"name": "Third"})
        self.assert_stops('no "target"')

    def test_org_policy_is_not_a_ruleset(self):
        self.export("org-policy.json", {"owner": "o"})
        self.assert_writes([f"PUT {RULESETS}/1", f"PUT {RULESETS}/2"])

    def test_list_that_lacks_a_ruleset_just_read_stops(self):
        self.export("b.json", rule("Third"))
        for args in ((), ("--dry-run",)):
            self.assert_stops("the list is incomplete", *args, OMIT="1")

    def test_incomplete_or_failed_list_before_a_rename_stops(self):
        self.export("b.json", rule("Other", 2))
        self.assert_stops("the list is incomplete", OMIT="1")
        self.assert_stops("could not list", LIST="server")

    def test_list_entry_without_a_source_type_stops(self):
        del self.live[1]["source_type"]
        self.export("b.json", rule("Second"))
        self.assert_stops("could not list")

    def test_ids_written_as_fractions_are_one_id(self):
        self.export("b.json", '{"id":1.0,"target":"branch","name":"Copy"}')
        self.assert_stops("would both PUT")
        self.export("b.json", '{"id":2.0,"target":"branch","name":"Second","enforcement":"active",'
                              '"source_type":"Repository","rules":[]}')
        self.assert_writes([f"PUT {RULESETS}/1", f"PUT {RULESETS}/2"])

    def test_id_that_is_not_a_positive_whole_number_stops(self):
        for bad in ("1.5", "0", "-2", "1e300"):
            with self.subTest(bad=bad):
                self.export("b.json", '{"id":%s,"target":"branch","name":"Second"}' % bad)
                self.assert_stops("positive whole number")

    def test_new_file_taking_a_renamed_rulesets_old_name_says_two_runs(self):
        for new_file in ("0.json", "c.json"):
            with self.subTest(new_file=new_file):
                self.export("b.json", rule("Other", 2))
                self.export(new_file, rule("Second"))
                self.assert_stops("Do it in two runs: first with " + new_file)
                (self.tmp / "sets" / new_file).unlink()
        self.assert_writes([f"PUT {RULESETS}/1", f"PUT {RULESETS}/2"])

    def test_rename_onto_a_ruleset_no_file_manages_stops(self):
        self.live.append(rule("Unmanaged", 3))
        self.export("b.json", rule("unmanaged", 2))
        for args in ((), ("--dry-run",)):
            self.assert_stops("no file manages it", *args)


class ApplyOptions(unittest.TestCase):
    """The script sits in a checkout of o/r, as it does when run by hand."""

    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        (self.tmp / "bin").mkdir()
        gh = self.tmp / "bin/gh"
        gh.write_text(STUB)
        gh.chmod(0o755)
        self.own = self.tmp / "checkout/.github/rulesets"
        self.other = self.tmp / "workspace/r/.github/rulesets"
        self.live = [dict(rule("First", 1, "disabled"), rules=[{"type": "deletion"}])]
        for folder in (self.own, self.other):
            folder.mkdir(parents=True)
            (folder / "a.json").write_text(json.dumps(dict(rule("First", 1), rules=[{"type": "deletion"}])))
        shutil.copy(APPLY, self.own / "apply.sh")
        (self.own / "org-policy.json").write_text(json.dumps({"owner": "o", "repos": ["r"]}))
        checkout = str(self.tmp / "checkout")
        subprocess.run(["git", "init", "-q", checkout], check=True)
        subprocess.run(["git", "-C", checkout, "remote", "add", "origin",
                        "https://github.com/o/r.git"], check=True)

    def apply(self, *args):
        calls = self.tmp / "calls"
        calls.write_text("")
        result = subprocess.run(
            ["bash", str(self.own / "apply.sh"), *args], cwd=self.own,
            env={**os.environ, "PATH": f"{self.tmp / 'bin'}{os.pathsep}{os.environ['PATH']}",
                 "CALLS": str(calls), "LIVE": json.dumps(self.live)},
            capture_output=True, text=True, timeout=60,
        )
        return result.returncode, calls.read_text().splitlines(), result.stdout + result.stderr

    def assert_refused(self, *args):
        with self.subTest(args=args):
            code, calls, output = self.apply(*args)
            self.assertNotEqual(code, 0, output)
            self.assertEqual(calls, [], output)
            self.assertIn("apply.sh: ", output)

    def test_value_that_is_missing_empty_or_an_option_is_refused(self):
        for option in ("--repo", "--dir", "--workspace"):
            for before in ((), ("--all",), ("--repo", "o/r")):
                for after in ((), ("",), ("--dry-run",), ("-x",)):
                    self.assert_refused(*before, option, *after)

    def test_workspace_without_all_is_refused(self):
        workspace = str(self.tmp / "workspace")
        self.assert_refused("--workspace", workspace)
        self.assert_refused("--workspace", workspace, "--dry-run")
        self.assert_refused("--repo", "o/r", "--workspace", workspace)

    def test_documented_forms_still_work(self):
        relative = os.path.relpath(self.other, self.own)
        workspace = str(self.tmp / "workspace")
        for args, writes in (
            (("--dry-run",), 0),
            ((), 1),
            (("--repo", "o/r", "--dir", relative), 1),
            (("--all", "--workspace", workspace), 1),
            (("--allow-weakening",), 1),
        ):
            with self.subTest(args=args):
                code, calls, output = self.apply(*args)
                self.assertEqual(code, 0, output)
                self.assertEqual([c for c in calls if not c.startswith("GET ")],
                                 [f"PUT {RULESETS}/1"] * writes, output)

    def test_allow_weakening_is_still_needed_to_drop_a_rule(self):
        (self.own / "a.json").write_text(json.dumps(rule("First", 1)))
        code, calls, output = self.apply()
        self.assertNotEqual(code, 0, output)
        self.assertEqual([c for c in calls if not c.startswith("GET ")], [], output)
        code, calls, output = self.apply("--allow-weakening")
        self.assertEqual(code, 0, output)
        self.assertIn(f"PUT {RULESETS}/1", calls, output)


if __name__ == "__main__":
    unittest.main()
