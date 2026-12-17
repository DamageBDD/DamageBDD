#!/usr/bin/env python3
"""Exercise NFT staging on small Arch package archives without installing them."""
import gzip
import hashlib
import io
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest

STAGE = Path(__file__).resolve().parents[2] / "packaging/userspace/stage-arch-nft.sh"
COMMIT = "ed" * 20
RELEASE = "2.1-rc1"
MEMBERS = {
    ".PKGINFO": "pkgname = erm-user\narch = x86_64\npkgver = 2.1_rc1-1.2\n",
    "opt/erm-user/releases/start_erl.data": "16.1 2.1-rc1\n",
    "opt/erm-user/erts-16.1/bin/beam.smp": "beam",
    "opt/erm-user/bin/erm-user": "launch",
    "opt/erm-user/bin/erm-desktop": "desktop",
    "opt/erm-user/bin/erm-setup": "setup",
    "opt/erm-user/share/erm-user/systemd/user/erm-user.service": "service",
    "opt/erm-user/share/erm-user/systemd/user/erm-panel.service": "service",
    "opt/erm-user/share/erm-desktop/erm_greeter": "greeter",
    "opt/erm-user/lib/erm-2.1/priv/erm_greetd_auth": "auth",
}


class ArchReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.package_dir = Path(self.temp.name) / "arch"
        self.package_dir.mkdir()
        self.out = self.package_dir.parent / "nft"

    def package(self, members, prefix="", compression="gz"):
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w") as archive:
            for path, data in members.items():
                entry = tarfile.TarInfo(prefix + path)
                entry.size = len(data.encode())
                archive.addfile(entry, io.BytesIO(data.encode()))
        raw = buf.getvalue()
        data = gzip.compress(raw) if compression == "gz" else subprocess.run(
            ["zstd", "-q", "-c"], input=raw, capture_output=True, check=True).stdout
        (self.package_dir / ("erm-user.pkg.tar." + compression)).write_bytes(data)
        return raw

    def stage(self):
        return subprocess.run([STAGE, self.package_dir, self.out, COMMIT],
                              capture_output=True, text=True)

    def assert_staged(self, raw):
        result = self.stage()
        self.assertEqual(0, result.returncode, result.stderr)
        data = json.loads((self.out / "installation.json").read_text())
        package = self.out / "erm-user.pkg.tar.zst"
        self.assertEqual(raw, subprocess.check_output(["zstd", "-dc", package]))
        self.assertEqual(data, {"schema_version": 1, "platform": "erm-user-archlinux-x86_64",
                                "architecture": "x86_64", "release": RELEASE, "git_sha": COMMIT,
                                "asset_path": package.name, "package_format": "pkg.tar.zst",
                                "sha256": hashlib.sha256(package.read_bytes()).hexdigest()})

    def test_transcodes_gzip_without_changing_tar_payload(self):
        self.assert_staged(self.package(MEMBERS, prefix="./"))

    def test_stages_original_zstd_package(self):
        self.assert_staged(self.package(MEMBERS, compression="zst"))

    def test_rejects_wrong_payload_before_exposing_manifest(self):
        for key, value in [("pkgname", "damage"), ("arch", "any"), ("pkgver", "1.0-1")]:
            with self.subTest(key=key):
                members = dict(MEMBERS)
                members[".PKGINFO"] = "\n".join(
                    f"{key} = {value}" if line.startswith(key + " = ") else line
                    for line in MEMBERS[".PKGINFO"].splitlines())
                self.package(members)
                self.assertNotEqual(0, self.stage().returncode)
                self.assertFalse(self.out.exists())
        for path in MEMBERS:
            with self.subTest(missing=path):
                self.package({p: v for p, v in MEMBERS.items() if p != path})
                self.assertNotEqual(0, self.stage().returncode)
                self.assertFalse(self.out.exists())

    def test_rejects_ambiguous_packages(self):
        self.package(MEMBERS)
        self.package(MEMBERS, compression="zst")
        self.assertNotEqual(0, self.stage().returncode)
        self.assertFalse(self.out.exists())


if __name__ == "__main__":
    unittest.main()
