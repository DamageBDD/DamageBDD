#!/usr/bin/env python3
"""Exercise only synthetic replies. Never run sudo, start a GUI or change GPG."""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent
# Only this temporary test executable can name a synthetic Assuan peer.
HARNESS = r"""
#define main installed_main
#include "erm-pinentry.c"
#undef main
int main(int argc, char **argv) {
    if (argc >= 3 && strcmp(argv[1], "agent") == 0)
        return run_agent(argv[2], argv + 2);
    return argc == 2 ? askpass(argv[1]) : 1;
}
"""
PEER = r'''#!/usr/bin/python3 -I
import os, sys
if sys.argv[1:] != ['--timeout', '120'] or os.getenv('ASSUAN_FULL_LOGGING'):
    sys.exit(2)
print("OK hello", flush=True)
for command in ["SETTITLE ERM - sudo", "SETDESC Authenticate a local sudo request. Cancel unless you initiated it.",
                "SETPROMPT Sudo password:", "SETOK Authenticate", "SETCANCEL Cancel"]:
    if sys.stdin.readline().rstrip() != command:
        sys.exit(2)
    print("OK", flush=True)
if sys.stdin.readline().rstrip() != 'GETPIN':
    sys.exit(2)
reply = {
    "success": "D fixture%25\nD value\nOK",
    "cancel": "ERR 83886179 canceled",
    "partial": "D discarded\nERR 83886179 canceled",
    "empty": "OK",
    "multiline": "D x%0Ay\nOK",
    "control": "D x%0Dy\nOK",
    "nul": "D x%00y\nOK",
    "oversize": "D " + "x"*600 + "\nD " + "x"*600 + "\nOK",
    "missing": "D incomplete",
}[os.environ["REPLY"]]
print(reply, flush=True)
'''


class LocalPinentry(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        root = Path(cls.tmp.name)
        cls.helper = root / 'adapter'
        cls.peer = root / 'peer'
        cls.peer.write_text(PEER)
        cls.peer.chmod(0o700)
        cls.link = root / 'erm-askpass'
        cls.link.symlink_to(ROOT / 'erm-pinentry')
        flags = subprocess.check_output([os.getenv('PKG_CONFIG', 'pkg-config'),
            '--cflags', '--libs', 'libassuan'], text=True)
        subprocess.run(shlex.split(os.getenv('CC', 'cc')) +
            shlex.split(os.getenv('CPPFLAGS', '')) + ['-Wall', '-Wextra', '-Werror',
            '-I', str(ROOT), '-x', 'c', '-', '-o', str(cls.helper)] + shlex.split(flags),
            input=HARNESS, text=True, check=True)
        cls.env = {k: v for k, v in os.environ.items() if k not in
                   ('DISPLAY', 'WAYLAND_DISPLAY', 'ASSUAN_DEBUG', 'ASSUAN_FULL_LOGGING')}

    def exchange(self, reply):
        return subprocess.run([self.helper, self.peer], capture_output=True, timeout=5,
            env=dict(self.env, REPLY=reply, ASSUAN_FULL_LOGGING='1'))

    def test_escape_and_fragments(self):
        r = self.exchange('success')
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, b'fixture%value\n', b''))

    def test_refusals(self):
        for reply in ('cancel','partial','empty','multiline','control','nul','oversize','missing'):
            with self.subTest(reply=reply):
                r = self.exchange(reply)
                self.assertNotEqual(r.returncode, 0)
                self.assertEqual((r.stdout, r.stderr), (b'', b''))

    def test_askpass_without_display(self):
        r = subprocess.run([self.link, 'fixture'], env=self.env, capture_output=True, timeout=5)
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, b'')

    def test_no_output_file(self):
        with tempfile.TemporaryFile() as f:
            r = subprocess.run([self.helper, self.peer], stdout=f, timeout=5,
                               env=dict(self.env, REPLY='success'))
            self.assertNotEqual(r.returncode, 0)
            self.assertEqual(f.tell(), 0)

    def test_agent_version(self):
        installed = [p for p in (Path('/usr/bin/pinentry-curses'), Path('/usr/bin/pinentry-tty'))
                     if p.exists() and os.access(p, os.X_OK)]
        if not installed:
            self.skipTest("No terminal frontend available")
        # Probe the real protocol without requesting a PIN. Some isolated
        # build hosts map the system binaries to an unprivileged owner.
        opts = dict(capture_output=True, timeout=5, env=self.env)
        probe = b'GETINFO version\nBYE\n'
        if all(p.stat().st_uid != 0 for p in installed):
            r = subprocess.run([ROOT / 'erm-pinentry'], input=probe, **opts)
            self.assertNotEqual(r.returncode, 0)
            self.assertEqual(r.stdout, b'')
            cmd = [self.helper, 'agent', installed[0]]
        else:
            cmd = [ROOT / 'erm-pinentry']
        r = subprocess.run(cmd, input=probe, check=True, **opts)
        self.assertTrue(r.stdout.startswith(b'OK'))
        self.assertIn(b'\nD ', r.stdout)
        r = subprocess.run(cmd + ['--version'], check=True, **opts)
        self.assertIn(b'pinentry', r.stdout.lower())


if __name__ == '__main__':
    unittest.main(verbosity=2)
