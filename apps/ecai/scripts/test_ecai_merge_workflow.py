"""Target locking, dependency handling, manual review and behavioural checks."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from ecai_patch_input import parse_patch

TOOL = Path(__file__).resolve().with_name("ecai-merge")
MODULE = "billing.erl"
BASE = """-module(billing).
-export([submit/0]).
submit() -> attempts() * cost().
attempts() -> 1.
cost() -> 0.
"""


class WorkflowTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.base = self.root / "base"
        self.base.mkdir()
        (self.base / MODULE).write_text(BASE)
        (self.base / "notes").write_bytes(b"old")
        self.initial = self.run_cli("capture", "--source", "base", "--project", "DamageBDD")[0]
        self.check = self.root / "check"
        self.check.write_text("#!/bin/sh\nset -eu\ntest -n \"$ECAI_MERGE_ROOT\"\n")
        self.check.chmod(0o700)

    def run_cli(self, *args, code=0):
        result = subprocess.run([sys.executable, str(TOOL), *args], cwd=self.root,
                                capture_output=True, timeout=90)
        self.assertEqual(result.returncode, code, (args, result.stdout, result.stderr))
        if args[0] == "diff":
            return result.stdout
        return [json.loads(line) for line in result.stdout.splitlines()]

    def pack(self, name, value, *opts):
        self.run_cli("checkout", "--session", "--at", "initial", name)
        (self.root / name / MODULE).write_text(value)
        return self.run_cli("pack", "--name", name, "--from", name, "-o", name + ".ecai",
                            *opts, MODULE)[0]["id"]

    def test_behavior_blocks_combined_feature(self):
        # Each branch compiles and satisfies the invariant in isolation.
        # The merged file would apply two charges. Only the trusted gate sees it.
        self.check.write_text("""#!/bin/sh
set -eu
mkdir _build
erlc -Werror -o _build billing.erl
erl +S 2:2 -no_dot_erlang -noshell -pa _build -eval '
   case billing:submit() =< 1 of true -> halt(0); false -> halt(1) end.'
""")
        left = BASE.replace("-> 1.", "-> 2.")
        right = BASE.replace("-> 0.", "-> 1.")
        self.pack("retry", left)
        rejected = self.pack("payment", right)
        self.run_cli("integrate", "retry.ecai", "payment.ecai", "--preview-dir", "preview")
        self.assertIn("cost() -> 1.", (self.root / "preview" / MODULE).read_text())
        self.assertEqual(self.run_cli("status")[0]["head"], self.initial["revision"])
        rows = self.run_cli("integrate", "retry.ecai", "payment.ecai", "--verify", "./check", code=1)
        self.assertIn("verification exit 1", rows[1]["reason"])
        self.run_cli("review", rejected, "review")
        for side, data in [("base", BASE), ("current", left), ("incoming", right)]:
            self.assertEqual((self.root / "review" / side / MODULE).read_text(), data)
        self.run_cli("checkout", "accepted")
        self.assertEqual((self.root / "accepted" / MODULE).read_text(), left)
        self.run_cli("dismiss", rejected)
        self.assertFalse(self.run_cli("status")[0]["pending"])

    def test_dependency_queue_and_foreign_base(self):
        first = self.pack("a", BASE.replace("-> 1.", "-> 2."))
        second = self.pack("b", BASE.replace("-> 0.", "-> 1."), "--requires", first)
        rows = self.run_cli("integrate", "b.ecai", "--verify", "./check", code=1)
        self.assertEqual("blocked", rows[0]["status"])
        rows = self.run_cli("integrate", "b.ecai", "a.ecai", "--verify", "./check")
        self.assertEqual([first, second], [r["id"] for r in rows[:-1]])
        receipt = self.run_cli("log")[-1]["receipt"]
        self.assertEqual(receipt["requires"], [first])
        for base in ("HEAD", rows[-1]["head"]):
            self.run_cli("pack", "--base", base, "--name", "stale", "--from", "a",
                         "-o", "bad.ecai", MODULE, code=2)
        self.assertFalse((self.root / "bad.ecai").exists())

    def test_diff_round_trip_creates_deletes_and_missing_final_lf(self):
        self.run_cli("checkout", "--session", "edit")
        folder = self.root / "edit"
        (folder / "new").write_bytes(b"x\ny")
        (folder / "empty").write_bytes(b"")
        self.run_cli("pack", "--name", "add", "--from", "edit", "-o", "add.ecai",
                     "--delete", "notes", "new", "empty")
        self.run_cli("integrate", "add.ecai", "--verify", "./check")
        result = parse_patch(self.run_cli("diff"), lambda path: b"old" if path == "notes" else None)
        self.assertEqual(result, {"new": (None, b"x\ny"), "empty": (None, b""),
                                  "notes": (b"old", None)})

    def test_no_symlink_traversal_or_replacing_checkout(self):
        (self.base / "link").symlink_to(self.root, target_is_directory=True)
        self.run_cli("pack", "--name", "outside", "--base", "initial", "--from", "base",
                     "-o", "bad.ecai", "link/check", code=2)
        self.run_cli("checkout", "base", code=2)
        self.assertEqual((self.base / MODULE).read_text(), BASE)
        self.assertFalse((self.root / "bad.ecai").exists())


if __name__ == "__main__":
    unittest.main()
