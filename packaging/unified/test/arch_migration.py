"""Exercise the Arch transition without requiring root, a live DB or an Arch host."""
import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

KIT = Path(__file__).resolve().parents[1]
POLICY = KIT.parents[1] / "apps/erm/packaging/desktop/org.damagebdd.erm.apitor.policy"
spec = importlib.util.spec_from_file_location("migration", KIT / "damagebdd-arch-migrate.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class ArchTransition(unittest.TestCase):
    def setUp(self):
        self.sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(self.sandbox.cleanup)
        self.root = Path(self.sandbox.name)
        self.identity = os.getuid(), os.getgid()
        self.owners = {src: {m.OLD} for src in m.SOURCES}
        self.archive = self.root / "local build.pkg.tar.zst"
        self.archive.touch()
        self.incoming = {rel: {m.NEW} for rel in m.TARGETS | m.MARKERS}
        for rel, src in m.LINKS.items():
            path, src = self.root / rel, self.root / src
            path.parent.mkdir(parents=True, exist_ok=True)
            src.parent.mkdir(parents=True, exist_ok=True)
            if src.name == "erm-shell":
                src.symlink_to("erm")
            else:
                src.write_text("fixture")
            path.symlink_to("/" + str(src.relative_to(self.root)) if rel.startswith("usr/bin/")
                            else os.path.relpath(src, path.parent))
        for rel, (src, mode) in m.COPIES.items():
            for dest in [src, rel]:
                path = self.root / dest
                path.parent.mkdir(parents=True, exist_ok=True)
                if rel == m.APITOR:
                    path.write_bytes(POLICY.read_bytes())
                else:
                    path.write_text(src)
                path.chmod(mode)
        self.unit = self.root / "usr/lib/systemd/user/erm-user.service"
        self.alias = self.root / "usr/bin/elocate"

    def plan(self):
        return m.plan(self.root, self.incoming, self.owners, self.identity)

    def test_all_22_and_no_wildcard_or_config_exception(self):
        paths = self.plan()
        self.assertEqual((12, 10, 22), (len(m.LINKS), len(m.COPIES), len(paths)))
        self.assertIn("usr/share/applications/erm-robotics.desktop", paths)
        self.assertIn("usr/share/polkit-1/actions/org.damagebdd.erm.apitor.policy", paths)
        cmd = m.command(self.archive, paths)
        self.assertEqual(cmd[:2], [m.PACMAN, "-U"])
        self.assertEqual(cmd[-2:], ["--", str(self.archive)])
        self.assertEqual(cmd[2:-2:2], ["--overwrite"] * 22)
        self.assertEqual(cmd[3:-2:2], paths)
        self.assertTrue(all(p.startswith("usr/") and not set("*?[],").intersection(p) for p in paths))
        with self.assertRaises(ValueError):
            m.command(self.archive, ["usr/*"])

    def test_only_incoming_existing_unowned(self):
        self.alias.unlink()
        del self.incoming["usr/bin/erm"]
        self.owners["usr/bin/erm-dm"] = {m.OLD}
        self.assertEqual(len(self.plan()), 19)
        self.owners.update(self.incoming)
        self.assertEqual(self.plan(), [])

    def test_prior_releases_need_only_their_existing_exceptions(self):
        (self.root / m.ROBOTICS).unlink()
        del self.owners[m.LINKS[m.ROBOTICS]]
        self.assertEqual(set(self.plan()), m.TARGETS - {m.ROBOTICS})
        (self.root / m.APITOR).unlink()
        del self.owners[m.COPIES[m.APITOR][0]]
        self.assertEqual(set(self.plan()), m.TARGETS - {m.ROBOTICS, m.APITOR})

    def test_robotics_link_requires_exact_relative_target_and_regular_source(self):
        entry = self.root / m.ROBOTICS
        target = entry.readlink()
        entry.unlink()
        entry.symlink_to("/" + m.LINKS[m.ROBOTICS])
        with self.assertRaisesRegex(ValueError, "expected an ERM symlink"):
            self.plan()
        entry.unlink()
        entry.symlink_to(target)
        source = self.root / m.LINKS[m.ROBOTICS]
        source.unlink()
        source.symlink_to("erm-desk.desktop")
        with self.assertRaisesRegex(ValueError, "regular ECAI Robotics"):
            self.plan()

    def test_adopt_only_the_exact_shipped_policy(self):
        action = self.root / m.APITOR
        template = self.root / m.COPIES[m.APITOR][0]
        changed = POLICY.read_bytes().replace(b"auth_admin", b"yes")
        action.write_bytes(changed)
        with self.assertRaisesRegex(ValueError, "local changes"):
            self.plan()
        template.write_bytes(changed)
        with self.assertRaisesRegex(ValueError, "unrecognised Apitor policy"):
            self.plan()
        self.assertEqual(action.read_bytes(), changed)

    def test_refuse_linked_or_writable_policy(self):
        action = self.root / m.APITOR
        action.chmod(0o664)
        with self.assertRaisesRegex(ValueError, "permissions"):
            self.plan()
        action.unlink()
        action.symlink_to(self.root / m.COPIES[m.APITOR][0])
        with self.assertRaisesRegex(ValueError, "file type"):
            self.plan()

    def test_foreign_package(self):
        self.owners["usr/bin/elocate"] = {"other"}
        with self.assertRaisesRegex(ValueError, "owned by other"):
            self.plan()

    def test_changed_or_unsafe_files(self):
        self.alias.unlink()
        self.alias.symlink_to("/some/other/elocate")
        self.unit.write_text("local admin changes")
        with self.assertRaises(ValueError) as exc:
            self.plan()
        self.assertIn("elocate", str(exc.exception))
        self.assertIn("local changes", str(exc.exception))
        self.assertEqual(self.unit.read_text(), "local admin changes")
        self.assertEqual(os.readlink(self.alias), "/some/other/elocate")

    def test_missing_provenance(self):
        self.owners.clear()
        with self.assertRaisesRegex(ValueError, "no unique erm-user"):
            self.plan()

    def test_unsafe_parent_and_hard_links(self):
        (self.root / "usr/bin").chmod(0o777)
        os.link(self.unit, self.root / "duplicate")
        with self.assertRaises(ValueError) as exc:
            self.plan()
        self.assertIn("unsafe parent", str(exc.exception))
        self.assertIn("hard links", str(exc.exception))

    def test_mismatched_uid(self):
        self.identity = os.getuid() + 1, os.getgid()
        with self.assertRaises(ValueError):
            self.plan()

    def test_inventory_and_pacman_failure(self):
        fake = self.root / "pacman"
        fake.write_text("#!/bin/sh\nset -eu\ncase $3 in\n-Qlp) test -f \"$5\"\n" +
                        "".join(f"echo 'damagebdd-unified /{p}'\n" for p in self.incoming) +
                        ";;\n-Ql)\n" + "".join(f"echo 'erm-user /{p}'\n" for p in self.owners) +
                        "echo 'outside /unrelated'\n;;\n*) exit 2 ;;\nesac\n")
        fake.chmod(0o755)
        with patch.object(m, "PACMAN", str(fake)):
            self.assertEqual(m.inventory(self.archive), self.incoming)
            self.assertEqual(m.inventory(), self.owners)
            fake.write_text("#!/bin/sh\necho 'fake /usr/bin/erm'\nexit 0\n")
            with self.assertRaisesRegex(ValueError, "expected"):
                m.inventory(self.archive)
            fake.write_text("#!/bin/sh\nexit 1\n")
            with self.assertRaisesRegex(ValueError, "inventory"):
                m.inventory()

    def test_no_writes_before_pacman_and_propagate_cancellation(self):
        adopt = self.plan()
        with patch.object(m, "inventory", return_value={}), patch.object(m, "plan", return_value=adopt), \
             patch.object(m.os, "geteuid", return_value=0), patch("builtins.print"), \
             patch.object(m.subprocess, "call", return_value=1) as call:
            with patch("sys.argv", ["helper", "--check", str(self.archive)]):
                self.assertEqual(m.main(), 0)
                call.assert_not_called()
            with patch("sys.argv", ["helper", "--install", str(self.archive)]):
                self.assertEqual(m.main(), 1)
                call.assert_called_once_with(m.command(self.archive, adopt))
        self.assertEqual(self.plan(), adopt)


if __name__ == "__main__":
    unittest.main()
