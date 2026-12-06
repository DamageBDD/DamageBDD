#!/usr/bin/env python3
"""Exercise guarded installation using a temporary umbrella-like repository."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

PACKAGE = Path(__file__).resolve().parents[2]
INSTALLER = PACKAGE / 'tools/ecai-flow/install.py'
EXISTING = (
    'apps/ecai/src/ecai_app.erl',
    'apps/ecai/src/ecai_sup.erl',
    'apps/ecai/priv/templates/ui/dashboard/ecai_console.mustache',
)


class InstallTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='flow-install-test-')
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name) / 'repo'
        self.repo.mkdir()
        for relative in EXISTING:
            text = (PACKAGE / relative).read_text()
            # Reconstruct pre-integration files without requiring a Git checkout.
            text = ''.join(line for line in text.splitlines(keepends=True)
                           if 'ecai_flow_http,' not in line
                           and 'ecai_flow_srv:child_specs() ++' not in line
                           and 'id="ecaiFlowNav"' not in line)
            dest = self.repo / relative
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(text)
        self.manifest = json.loads((PACKAGE / 'FLOW-INSTALL-MANIFEST.json').read_text())

    def command(self, *args):
        return subprocess.run([sys.executable, str(INSTALLER), '--repo', str(self.repo), *args],
                              text=True, capture_output=True, timeout=30)

    def snapshot(self):
        return {str(p.relative_to(self.repo)): p.read_bytes()
                for p in self.repo.rglob('*') if p.is_file()}

    def test_default_is_dry_run(self):
        before = self.snapshot()
        result = self.command()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Dry-run complete', result.stdout)
        self.assertEqual(self.snapshot(), before)

    def test_apply_integrates_all_files_and_is_idempotent(self):
        result = self.command('--apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        for entry in self.manifest['additions']:
            self.assertEqual(hashlib.sha256((self.repo / entry['path']).read_bytes()).hexdigest(), entry['sha256'])
        self.assertIn('ecai_flow_http,', (self.repo / EXISTING[0]).read_text())
        self.assertIn('ecai_flow_srv:child_specs()', (self.repo / EXISTING[1]).read_text())
        self.assertIn('id="ecaiFlowNav"', (self.repo / EXISTING[2]).read_text())
        before = self.snapshot()
        again = self.command('--apply')
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertIn('Already installed', again.stdout)
        self.assertEqual(self.snapshot(), before)

    def test_divergent_addition_stops_all_writes(self):
        dest = self.repo / 'apps/ecai/src/ecai_flow_fixture.erl'
        dest.write_text('existing local work\n')
        before = self.snapshot()
        result = self.command('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Existing file differs', result.stderr)
        self.assertEqual(self.snapshot(), before)

    def test_missing_anchor_stops_all_writes(self):
        dest = self.repo / EXISTING[1]
        dest.write_text(dest.read_text().replace('conversation_history_specs() ++', 'changed_supervision_specs() ++'))
        before = self.snapshot()
        result = self.command('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Expected one integration anchor', result.stderr)
        self.assertEqual(self.snapshot(), before)

    def test_symlink_destination_stops_all_writes(self):
        outside = Path(self.temp.name) / 'outside'
        outside.mkdir()
        (self.repo / 'clients').symlink_to(outside, target_is_directory=True)
        before = self.snapshot()
        result = self.command('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('symlink', result.stderr)
        self.assertEqual(list(outside.iterdir()), [])
        self.assertEqual(self.snapshot(), before)

    def test_unrelated_operator_changes_preserved(self):
        dest = self.repo / EXISTING[0]
        dest.write_text('%% Keep this operator change.\n' + dest.read_text())
        result = self.command('--apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(dest.read_text().startswith('%% Keep this operator change.\n'))

    def test_newer_applications_group_preferred(self):
        dest = self.repo / EXISTING[2]
        dest.write_text('<div id="navApplicationsLabel">Applications</div>\n' + dest.read_text())
        result = self.command('--apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = dest.read_text().splitlines()
        self.assertIn('id="ecaiFlowNav"', lines[1])


if __name__ == '__main__':
    unittest.main(verbosity=2)
