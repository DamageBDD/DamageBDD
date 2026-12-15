import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE=Path(__file__).resolve().parents[1]
class TestPackage(unittest.TestCase):
    def test_arch_staging_and_hooks(self):
        with tempfile.TemporaryDirectory() as tmp:
            out=Path(tmp)/'arch'
            subprocess.run([sys.executable,str(HERE/'build_package.py'),'arch',str(out)],check=True,capture_output=True)
            recipe=(out/'PKGBUILD').read_text(); self.assertNotIn('@HASHES@',recipe)
            for p in out.iterdir():
                if p.name not in ('PKGBUILD','ecai-bitcoin-l2.install'):
                    self.assertIn(hashlib.sha256(p.read_bytes()).hexdigest(),recipe)
            self.assertFalse((out/'local.seed').exists());self.assertFalse((out/'config.json').exists())
            for file in ('PKGBUILD','ecai-bitcoin-l2.install','ecai-bitcoin-l2'):
                subprocess.run(['bash','-n',str(out/file)],check=True)
    @unittest.skipUnless(shutil.which('dpkg-deb'),'dpkg-deb unavailable')
    def test_deb_build_contents_and_hooks(self):
        with tempfile.TemporaryDirectory() as tmp:
            out=Path(tmp)/'test.deb'; root=Path(tmp)/'unpack';control=Path(tmp)/'control'
            subprocess.run([sys.executable,str(HERE/'build_package.py'),'deb',str(out)],check=True,capture_output=True)
            deps=subprocess.check_output(['dpkg-deb','-f',str(out),'Depends'],text=True)
            self.assertIn('python3-cryptography',deps);self.assertIn('iproute2',deps)
            subprocess.run(['dpkg-deb','-x',str(out),str(root)],check=True)
            subprocess.run(['dpkg-deb','-e',str(out),str(control)],check=True)
            self.assertTrue((root/'usr/bin/ecai-bitcoin-l2').stat().st_mode&0o111)
            self.assertTrue((root/'usr/lib/systemd/system/ecai-bitcoin-l2.service').exists())
            self.assertFalse((root/'etc').exists());self.assertFalse((root/'var').exists())
            for file in ('postinst','prerm','postrm'):subprocess.run(['sh','-n',str(control/file)],check=True)
