#!/usr/bin/python3 -I
"""Exercise damage-phone-setup in a temporary tree without real account changes."""

import contextlib
import importlib.machinery
import importlib.util
import os
from pathlib import Path
import secrets
import stat
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).with_name("damage-phone-setup")
loader = importlib.machinery.SourceFileLoader("phone_setup", str(SCRIPT))
module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(module)
# Base58Check test vectors for bytes(range(32)), 32 zero bytes and 31 one bytes.
ACCOUNT = "ak_16qJFWMMHFy3xDdLmvUeyc2S6FrWRhJP51HsvDYdz9d1FsYG"
ZERO = "ak_11111111111111111111111111111111273Yts"
SHORT = "ak_6oyc4rx6KXunVDBdpNtCJDXf646XGDnKVPFUBTXiyT2idvH"
PASSWD = """root:x:0:0::/root:/bin/sh
damage:x:980:980::/var/lib/damage:/usr/bin/nologin
alice:x:1101:1101::/home/alice:/bin/bash
bob:x:1102:1102::/home/bob:/bin/sh
daemon:x:1111:1111::/srv:/usr/bin/nologin
"""


class OwnerSetup(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.directory = root / "config"
        self.owner = self.directory / "owner.config"
        self.passwd = root / "passwd"
        self.passwd.write_text(PASSWD)
        self.defs = root / "login.defs"
        self.defs.write_text("UID_MIN 1000 # normal\nUID_MAX 60000\n")
        self.users = {n: SimpleNamespace(pw_uid=u, pw_name=n) for n, u in
                      [("damage", 980), ("alice", 1101), ("bob", 1102)]}
        by_uid = {account.pw_uid: account for account in self.users.values()}
        pwd = SimpleNamespace(getpwuid=by_uid.__getitem__, getpwnam=self.users.__getitem__)
        group = SimpleNamespace(getgrnam=lambda _: SimpleNamespace(gr_gid=os.getgid()))
        self.state = root / "state"
        self.release = root / "release"
        self.pending = self.directory / module.PENDING
        (self.release / "releases").mkdir(parents=True)
        (self.release / "releases/start_erl.data").write_text("16.1 1.0\n")
        stack.enter_context(patch.multiple(module, CONFIG=self.directory, PASSWD=self.passwd,
                                           STATE=self.state, RELEASE=self.release,
                                           LOGIN_DEFS=self.defs, ROOT_UID=os.getuid(),
                                           pwd=pwd, grp=group))
        stack.enter_context(patch.dict(os.environ, SUDO_UID="1101"))
        stack.enter_context(patch("builtins.print"))

    def test_first_setup_pins_only_generated_public_address(self):
        result = SimpleNamespace(returncode=0, stdout=ACCOUNT.encode() + b"\n")
        password = b"Fixture9!secret"
        with (patch.object(module, "password_prompt", return_value=password),
              patch.object(module, "prepare_state"),
              patch.object(module, "wallet_exists", side_effect=[False, True]),
              patch.object(module.subprocess, "run", return_value=result) as run):
            module.main([])
        args, opts = run.call_args
        self.assertEqual(opts["user"], 980)
        self.assertEqual(opts["group"], os.getgid())
        self.assertEqual(opts["extra_groups"], ())
        self.assertEqual(opts["umask"], 0o077)
        self.assertEqual(opts["input"], password + b"\n")
        self.assertNotIn(password.decode(), str((args, opts["env"])))
        self.assertNotIn("DAMAGE_SECRET_KEY", opts["env"])
        self.assertEqual(self.owner.read_bytes(), module.config_text("alice", 1101, ACCOUNT))
        self.assertFalse(self.pending.exists())
        module.main(["--check"])
        with self.assertRaisesRegex(ValueError, "Refusing to rebind"):
            module.main([])

    def test_no_auto_claim_by_root_or_another_login(self):
        os.environ.pop("SUDO_UID")
        with self.assertRaises(ValueError):
            module.main([])
        with patch.object(module.os, "geteuid", return_value=1102), self.assertRaises(PermissionError):
            module.main([])
        self.assertFalse(self.owner.exists())

    def test_existing_wallet_needs_backup_not_reenrollment(self):
        with (patch.object(module, "wallet_exists", return_value=True),
              patch.object(module, "password_prompt") as prompt):
            for args in ([], [ACCOUNT], [ACCOUNT, "bob"]):
                with self.assertRaisesRegex(ValueError, "Restore the original"):
                    module.main(args)
        prompt.assert_not_called()
        self.assertFalse(self.owner.exists())
        self.assertFalse(self.pending.exists())

    def test_resume_only_for_original_login_with_matching_password(self):
        with (patch.object(module, "password_prompt", return_value=b"Fixture9!"),
              patch.object(module, "prepare_state"),
              patch.object(module, "wallet_exists", return_value=False),
              patch.object(module, "wallet_address", side_effect=ValueError("interrupted")),
              self.assertRaisesRegex(ValueError, "interrupted")):
            module.main([])
        self.assertTrue(self.pending.is_file())
        self.assertFalse(self.owner.exists())
        with patch.dict(os.environ, SUDO_UID="1102"), self.assertRaisesRegex(ValueError, "reserved"):
            module.main([])
        with self.assertRaisesRegex(ValueError, "pending"):
            module.main([ACCOUNT, "bob"])
        with (patch.object(module, "password_prompt", return_value=b"Fixture9!") as prompt,
              patch.object(module, "prepare_state"),
              patch.object(module, "wallet_exists", return_value=True),
              patch.object(module, "wallet_address", return_value=ACCOUNT) as wallet):
            module.main([])
        prompt.assert_called_once_with(True)
        self.assertTrue(wallet.call_args.args[1])
        module.main(["--check"])
        self.assertFalse(self.pending.exists())

    def test_invalid_wallet_reply_never_grants_admin(self):
        for reply in (b"", b"ak_unusable\n", SHORT.encode() + b"\n", ACCOUNT.encode() + b"\nextra\n"):
            result = SimpleNamespace(returncode=0, stdout=reply)
            with (patch.object(module, "wallet_exists", return_value=False),
                  patch.object(module, "prepare_state"),
                  patch.object(module, "password_prompt", return_value=b"Fixture9!"),
                  patch.object(module.subprocess, "run", return_value=result),
                  self.assertRaises(ValueError)):
                module.main([])
            self.assertFalse(self.owner.exists())

    def test_password_input_requires_hidden_terminal_and_confirmation(self):
        with patch.object(module.sys.stdin, "isatty", return_value=False), self.assertRaises(ValueError):
            module.password_prompt(False)
        with (patch.object(module.sys.stdin, "isatty", return_value=True),
              patch.object(module.getpass, "getpass", side_effect=["one", "two"]),
              self.assertRaisesRegex(ValueError, "do not match")):
            module.password_prompt(False)
        with (patch.object(module.sys.stdin, "isatty", return_value=True),
              patch.object(module.getpass, "getpass", side_effect=module.getpass.GetPassWarning),
              self.assertRaisesRegex(ValueError, "hidden password")):
            module.password_prompt(True)

    def test_private_state_and_keystore_links(self):
        def exists():
            return module.wallet_exists(os.getuid())
        module.prepare_state(os.getuid(), os.getgid())
        self.assertFalse(exists())
        self.assertEqual(stat.S_IMODE(self.state.stat().st_mode), 0o700)
        keys = self.state / "keys"
        keys.symlink_to(self.state)
        with self.assertRaises(OSError):
            exists()
        keys.unlink()
        keys.mkdir(mode=0o700)
        key = keys / "damage.key"
        key.symlink_to(self.passwd)
        with self.assertRaises(ValueError):
            exists()
        key.unlink()
        key.write_bytes(b"fixture")
        key.chmod(0o644)
        with self.assertRaises(ValueError):
            exists()
        key.chmod(0o600)
        self.assertTrue(exists())

    @unittest.skipUnless(os.environ.get("PHONE_TEST_RELEASE"), "requires the staged OTP node")
    def test_real_wallet_in_disposable_release_state(self):
        # Execute the packaged VM as the unprivileged builder. Only the uid/gid
        # change is omitted. The release must boot again with the same identity.
        self.assertNotEqual(os.geteuid(), 0)
        self.directory.mkdir(mode=0o750)
        profile = (SCRIPT.parents[1] / "config/sys.config").read_text()
        (self.directory / "sys.config").write_text(
            profile.replace("/var/lib/damage-pinephone", str(self.state)))
        password = b"Fixture!9" + secrets.token_hex(16).encode()
        with patch.object(module, "RELEASE", Path(os.environ["PHONE_TEST_RELEASE"]).resolve()):
            module.prepare_state(os.getuid(), os.getgid())
            self.assertFalse(module.wallet_exists(os.getuid()))
            with self.assertRaisesRegex(ValueError, "8 characters"):
                module.wallet_address(b"weak", False, {})
            address = module.wallet_address(password, False, {})
            self.assertTrue(module.wallet_exists(os.getuid()))
            key = self.state / "keys/damage.key"
            before = key.read_bytes()
            self.assertNotIn(password, before)
            with self.assertRaises(ValueError):
                module.wallet_address(password, False, {})
            with self.assertRaises(ValueError):
                module.wallet_address(b"wrong", True, {})
            self.assertEqual(module.wallet_address(password, True, {}), address)
            self.assertEqual(key.read_bytes(), before)
            self.users["damage"].pw_uid = os.getuid()
            with self.assertRaisesRegex(ValueError, "Restore the original"):
                module.main([address])

    def test_default_and_service_check(self):
        module.main([ACCOUNT])
        self.assertEqual(self.owner.read_text(),
                         '[{damage,[{phone_owner,{1101,"alice"}},{node_admins,[<<"'
                         + ACCOUNT + '">>]}]}].\n')
        self.assertEqual(stat.S_IMODE(self.owner.stat().st_mode), 0o640)
        self.assertEqual(self.owner.stat().st_gid, os.getgid())
        self.assertEqual(self.owner.stat().st_uid, os.getuid())
        with patch.object(module.os, "geteuid", return_value=980):
            module.main(["--check"])
            with self.assertRaises(PermissionError):
                module.main([ZERO, "bob"])

    def test_explicit_owner(self):
        os.environ.pop("SUDO_UID")
        module.main([ZERO, "bob"])
        self.assertIn('{1102,"bob"}', self.owner.read_text())
        module.main(["--check"])

    def test_bad_keys(self):
        for addr in (SHORT, ACCOUNT[:-1] + "H", ACCOUNT[3:], ACCOUNT.replace("k", "l"),
                     "ak_0" + ACCOUNT[4:], "ak_1" + ACCOUNT[3:], ACCOUNT + '\n', "ak_" + "1"*90):
            with self.subTest(addr=addr), self.assertRaises(ValueError):
                module.main([addr])
        self.assertFalse(self.directory.exists())

    def test_bad_owners(self):
        for name in ("root", "damage", "daemon", "nobody", "nobodyhere", 'x"}','alice\n', '1101'):
            with self.subTest(name=name), self.assertRaises(ValueError):
                module.main([ACCOUNT, name])
        for uid in ("", "alice", "0", "980", "1111", "1123"):
            os.environ["SUDO_UID"] = uid
            with self.subTest(uid=uid), self.assertRaises(ValueError):
                module.main([ACCOUNT])
        self.defs.write_text("UID_MIN 2000\n")
        with self.assertRaises(ValueError):
            module.main([ACCOUNT, "alice"])
        self.assertFalse(self.owner.exists())

    def test_nonroot_cannot_bind(self):
        with patch.object(module.os, "geteuid", return_value=1102), self.assertRaises(PermissionError):
            module.main([ACCOUNT, "bob"])
        self.assertFalse(self.owner.exists())

    def test_rebinding_refused(self):
        module.main([ACCOUNT])
        before = self.owner.read_bytes()
        for args in ([ACCOUNT], [ZERO], [ACCOUNT, "bob"]):
            with self.assertRaisesRegex(ValueError, "Refusing to rebind"):
                module.main(args)
        self.assertEqual(self.owner.read_bytes(), before)
        self.assertEqual(list(self.directory.iterdir()), [self.owner])

    def test_no_overwrite_if_competing_writer_wins(self):
        original_link = os.link

        def competing_link(*args, **kwargs):
            self.owner.write_bytes(b"first")
            return original_link(*args, **kwargs)

        with patch.object(module.os, "link", competing_link), self.assertRaises(ValueError):
            module.main([ACCOUNT])
        self.assertEqual(self.owner.read_bytes(), b"first")

    def test_fail_closed_on_uid_change_or_reuse(self):
        module.main([ACCOUNT])
        for data in (PASSWD.replace("alice", "renamed"), PASSWD.replace("1101", "1200"),
                     PASSWD.replace("1102", "1101"), PASSWD.replace("bob", "alice")):
            self.passwd.write_text(data)
            with self.assertRaises(ValueError):
                module.main(["--check"])

    def test_tampered_or_unprotected_binding(self):
        module.main([ACCOUNT])
        self.owner.chmod(0o660)
        with self.assertRaises(ValueError):
            module.main(["--check"])
        self.owner.chmod(0o640)
        original = self.owner.read_text()
        for data in (original.replace(ACCOUNT, SHORT), original + "[].\n", original.replace("1101", "01101")):
            self.owner.write_text(data)
            with self.assertRaises(ValueError):
                module.main(["--check"])

    def test_missing_and_symlink_targets(self):
        with self.assertRaises(FileNotFoundError):
            module.main(["--check"])
        self.directory.mkdir()
        self.directory.chmod(0o750)
        with self.assertRaisesRegex(FileNotFoundError, r"owner.config.*sudo damage-phone-setup"):
            module.main(["--check"])
        self.assertFalse(self.owner.exists())
        self.owner.symlink_to("missing")
        with self.assertRaises(ValueError):
            module.main([ACCOUNT])
        with self.assertRaises(OSError):
            module.main(["--check"])
        self.assertFalse((self.directory / "missing").exists())

    def test_unsafe_config_directory(self):
        self.directory.mkdir()
        self.directory.chmod(0o777)
        with self.assertRaises(ValueError):
            module.main([ACCOUNT])
        self.directory.rmdir()
        self.directory.symlink_to(self.directory.parent, target_is_directory=True)
        with self.assertRaises(OSError):
            module.main([ACCOUNT])


if __name__ == "__main__":
    unittest.main()
