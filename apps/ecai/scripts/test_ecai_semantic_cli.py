"""End-to-end ECAI merge tests. No Git checkout or network access required."""
import difflib
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

import ecai_capsule

CLI = Path(__file__).resolve().with_name("ecai-merge")
LEDGER = "apps/demo/src/ledger.erl"
POLICY = "apps/demo/src/policy.erl"
BASE = """-module(ledger).
-export([wallet/0, billing/0]).

wallet() -> old_wallet.
billing() -> old_billing.
"""
WALLET = BASE.replace("old_wallet", "new_wallet")
BILLING = BASE.replace("old_billing", "new_billing")
BOTH = WALLET.replace("old_billing", "new_billing")
POLICY_BASE = "-module(policy).\n-export([limit/0]).\nlimit() -> 3.\n"


class SemanticCliTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="ecai cli ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.base = self.root / "base"
        (self.base / LEDGER).parent.mkdir(parents=True)
        (self.base / LEDGER).write_text(BASE)
        (self.base / POLICY).write_text(POLICY_BASE)
        self.cli("capture", "--source", "base", "--project", "DamageBDD", "--target", "main")
        self.verifier("check", f"test -f {LEDGER} && test -f {POLICY}")
        self.verifier("fail", "exit 1")

    def verifier(self, name, body):
        check = self.root / name
        check.write_text("#!/bin/sh\nset -eu\n" + body + "\n")
        check.chmod(0o700)

    def cli(self, *args, expect=0):
        result = subprocess.run(
            [sys.executable, "-B", str(CLI), "--state", "state", *args],
            cwd=self.root, capture_output=True, text=True, timeout=90)
        evidence = f"{args!r}\n{result.stdout}\n{result.stderr}"
        if expect is None:
            self.assertNotEqual(result.returncode, 0, evidence)
        else:
            self.assertEqual(result.returncode, expect, evidence)
        return result.stdout

    def pack(self, name, changes, reads=()):
        folder = self.root / name
        shutil.copytree(self.base, folder)
        for path, text in changes.items():
            (folder / path).write_text(text)
        options = [opt for path in reads for opt in ("--read", path)]
        self.cli("pack", "--name", name, "--from", name, "--base", "initial",
                 "-o", name + ".ecai", *options, *changes)

    def checkout(self, name, revision=None):
        args = ("--at", revision) if revision else ()
        self.cli("checkout", name, *args)
        return self.root / name

    def test_patch_preview_merge_replay_and_recovery(self):
        self.pack("wallet", {LEDGER: WALLET})
        patch = "".join(difflib.unified_diff(
            BASE.splitlines(True), BILLING.splitlines(True), "a/" + LEDGER, "b/" + LEDGER))
        (self.root / "billing.patch").write_text(patch)
        self.cli("pack", "--name", "add billing", "--patch", "billing.patch",
                 "--base", "initial", "-o", "billing.ecai")
        inputs = ("wallet.ecai", "billing.ecai")
        self.cli("integrate", *inputs)
        self.assertEqual((self.checkout("preview") / LEDGER).read_text(), BASE)
        self.cli("integrate", *inputs, "--verify", "./check")
        self.assertEqual((self.checkout("accepted") / LEDGER).read_text(), BOTH)
        self.cli("status")
        diff = self.cli("diff")
        self.assertIn("new_wallet", diff)
        self.assertIn("new_billing", diff)
        self.cli("integrate", *inputs, "--verify", "./fail")
        self.assertEqual((self.checkout("replayed") / LEDGER).read_text(), BOTH)
        self.assertEqual((self.checkout("initial-source", "initial") / LEDGER).read_text(), BASE)
        self.assertEqual((self.base / LEDGER).read_text(), BASE)

    def test_conflict_rolls_back_whole_feature_then_continues(self):
        self.pack("wallet", {LEDGER: WALLET})
        self.pack("collision", {LEDGER: BASE.replace("old_wallet", "other_wallet"),
                                POLICY: POLICY_BASE.replace("3.", "4.")})
        self.pack("billing", {LEDGER: BILLING})
        self.cli("integrate", "wallet.ecai", "collision.ecai", "billing.ecai",
                 "--verify", "./check", expect=1)
        result = self.checkout("result")
        self.assertEqual((result / LEDGER).read_text(), BOTH)
        self.assertEqual((result / POLICY).read_text(), POLICY_BASE)

    def test_changed_read_precondition_prevents_stale_promotion(self):
        newer = POLICY_BASE.replace("3.", "9.")
        self.pack("policy", {POLICY: newer})
        self.pack("wallet", {LEDGER: WALLET}, reads=[POLICY])
        self.cli("integrate", "policy.ecai", "--verify", "./check")
        self.cli("integrate", "wallet.ecai", "--verify", "./check", expect=1)
        result = self.checkout("result")
        self.assertEqual((result / POLICY).read_text(), newer)
        self.assertEqual((result / LEDGER).read_text(), BASE)

    def test_failed_or_mutating_verifier_cannot_advance_then_retry(self):
        self.pack("wallet", {LEDGER: WALLET})
        self.verifier("edit", f"echo '%% mutated' >> {POLICY}")
        for verifier in ("fail", "edit"):
            self.cli("integrate", "wallet.ecai", "--verify", "./" + verifier, expect=1)
            result = self.checkout("after-" + verifier)
            self.assertEqual((result / LEDGER).read_text(), BASE)
            self.assertEqual((result / POLICY).read_text(), POLICY_BASE)
        self.cli("integrate", "wallet.ecai", "--verify", "./check")
        self.assertEqual((self.checkout("retried") / LEDGER).read_text(), WALLET)

    def test_wrong_project_wrong_target_and_forged_before_image(self):
        self.pack("wallet", {LEDGER: WALLET})
        payload = ecai_capsule.decode((self.root / "wallet.ecai").read_bytes())
        del payload["id"]
        for fields in ({"project": "other"}, {"target": "develop"},
                       {"changes": {LEDGER: (b"forged", WALLET.encode())}}):
            with self.subTest(fields=fields):
                modified = ecai_capsule.encode(**{**payload, **fields})
                (self.root / "foreign.ecai").write_bytes(modified)
                self.cli("integrate", "foreign.ecai", "--verify", "./check", expect=None)
        self.assertEqual((self.checkout("result") / LEDGER).read_text(), BASE)

    def test_late_verifier_cannot_overwrite_concurrent_promotion(self):
        self.pack("wallet", {LEDGER: WALLET})
        self.pack("billing", {LEDGER: BILLING})
        # The first verifier has materialized the wallet candidate and read
        # its parent. Hold it at a barrier until billing has been published.
        self.verifier("slow", """
controls=$(dirname "$0")
touch "$controls/entered"
while [ ! -f "$controls/release" ]; do sleep 0.05; done
""")
        args = [sys.executable, "-B", str(CLI), "--state", "state", "integrate",
                "wallet.ecai", "--verify", "./slow", "--timeout", "30"]
        with subprocess.Popen(args, cwd=self.root, text=True, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as slow:
            try:
                deadline = time.monotonic() + 15
                while not (self.root / "entered").exists():
                    self.assertIsNone(slow.poll(), "slow verifier exited before barrier")
                    self.assertLess(time.monotonic(), deadline, "no verifier marker")
                    time.sleep(0.05)
                self.cli("integrate", "billing.ecai", "--verify", "./check")
            finally:
                (self.root / "release").touch()
                out, err = slow.communicate(timeout=35)
            self.assertEqual(slow.returncode, 1, out + err)
        self.assertEqual((self.checkout("winner") / LEDGER).read_text(), BILLING)
        # Remove the original capsule to prove the deferred one was durably
        # enqueued. A new merge and verification should retain both features.
        (self.root / "wallet.ecai").unlink()
        self.cli("integrate", "--verify", "./check")
        self.assertEqual((self.checkout("retried") / LEDGER).read_text(), BOTH)


if __name__ == "__main__":
    unittest.main()
