#!/usr/bin/env python3
"""Offline activation transactions; never contact the host system manager."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ERM = Path(__file__).resolve().parents[2]
HELPER = ERM / 'packaging/desktop/erm-login-manager'

SYSTEMCTL = r'''#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys
args = sys.argv[1:]
if len(args) < 2 or args[0] != '--root':
    raise SystemExit('fixture refuses every live systemctl invocation')
root = Path(args[1]); args = args[2:]
meta = root / 'systemctl.json'
state = json.loads(meta.read_text())
with (root / 'systemctl.calls').open('a') as out:
    out.write(json.dumps(args) + '\n')
if '--now' in args or any(x in args for x in ('start', 'stop', 'restart', 'reboot', 'daemon-reload')):
    raise SystemExit('forbidden live action')
args = [x for x in args if x not in ('--no-reload', '--force')]
op = args[0]
unit = args[1] if len(args) > 1 else None
fail = state.get('fail')
if fail and op == fail.get('operation') and unit == fail.get('unit'):
    state.pop('fail')
    meta.write_text(json.dumps(state))
    print('injected failure', file=sys.stderr)
    raise SystemExit(1)
system = root / 'etc/systemd/system'
system.mkdir(parents=True, exist_ok=True)
alias = system / 'display-manager.service'
def remove(path):
    if path.is_symlink() or path.exists(): path.unlink()
if op == 'get-default':
    print(state['default'])
elif op == 'is-enabled':
    value = state['enabled'].get(unit, 'not-found')
    print(value)
    raise SystemExit(0 if value in ('enabled', 'enabled-runtime', 'static', 'alias') else 1)
elif op == 'disable':
    for path in system.rglob('*'):
        if path.is_symlink() and Path(os.readlink(path)).name == unit:
            path.unlink()
    if state['enabled'].get(unit) != 'enabled-runtime':
        state['enabled'][unit] = 'disabled'
elif op == 'enable':
    state['enabled'][unit] = 'enabled'
    remove(alias)
    if unit != state.get('no_alias'):
        alias.symlink_to('/usr/lib/systemd/system/' + unit)
    wanted = system / 'graphical.target.wants'
    wanted.mkdir(exist_ok=True)
    remove(wanted / unit)
    (wanted / unit).symlink_to('/usr/lib/systemd/system/' + unit)
elif op == 'set-default':
    state['default'] = unit
    remove(system / 'default.target')
    (system / 'default.target').symlink_to('/usr/lib/systemd/system/' + unit)
else:
    raise SystemExit('unexpected systemctl operation ' + op)
meta.write_text(json.dumps(state))
'''


class LoginManagerTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='erm-login-manager-')
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.root = self.base / 'root'
        self.root.mkdir()
        self.bin = self.base / 'bin'
        self.bin.mkdir()
        self.write(self.bin / 'systemctl', SYSTEMCTL, 0o755)
        self.env = dict(os.environ, PATH=str(self.bin) + ':' + os.environ['PATH'])
        self.system = self.root / 'etc/systemd/system'
        self.system.mkdir(parents=True)
        self.alias = self.system / 'display-manager.service'
        self.alias.symlink_to('/usr/lib/systemd/system/sddm.service')
        self.dropin = self.system / 'greetd.service.d/erm.conf'
        self.original = self.root / 'var/lib/erm-desktop/login-manager/original'
        self.state = {'default': 'multi-user.target', 'enabled': {
            'sddm.service': 'enabled', 'greetd.service': 'disabled'}}
        self.save_state()
        desktop = self.root / 'opt/erm-user/bin/erm-desktop'
        desktop.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ERM / 'packaging/desktop/erm-desktop', desktop)
        # Match the staged release even for a private source checkout.
        desktop.chmod(0o755)
        self.write(self.root / 'opt/erm-user/releases/start_erl.data', '1.2.3 0.1.0\n')
        self.write(self.root / 'opt/erm-user/lib/erm-0.1.0/ebin/erm.app', 'fixture application\n')
        for name in ('desktop_clean.boot', 'start_clean.boot', 'start.boot'):
            self.write(self.root / 'opt/erm-user/releases/0.1.0' / name, 'fixture boot\n')
        for name in ('erlexec', 'beam.smp', 'run_erl', 'to_erl', 'erl'):
            self.write(self.root / 'opt/erm-user/erts-1.2.3/bin' / name,
                       '#!/bin/sh\necho "offline preflight must not run Erlang" >&2\nexit 99\n', 0o755)
        self.write(self.root / 'usr/bin/greetd', '#!/bin/sh\nexit 0\n', 0o755)
        self.write(self.root / 'usr/lib/systemd/system/sddm.service', '[Install]\nAlias=display-manager.service\n')
        self.write(self.root / 'usr/lib/systemd/system/greetd.service', '[Install]\nAlias=display-manager.service\n')
        self.source = self.root / 'opt/erm-user/share/erm-desktop/greetd-erm.conf'
        self.write(self.source, '[Service]\nExecStart=\nExecStart=/usr/bin/greetd --config /etc/greetd/erm.toml\n')
        for name in ('etc/greetd/erm.toml', 'etc/erm/greeter.config', 'etc/erm/session-host.config'):
            self.write(self.root / name, 'fixture configuration\n')

    @staticmethod
    def write(path, content, mode=0o644):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        path.chmod(mode)

    def save_state(self):
        (self.root / 'systemctl.json').write_text(json.dumps(self.state))

    def read_state(self):
        return json.loads((self.root / 'systemctl.json').read_text())

    def run_helper(self, *args, ok=True):
        result = subprocess.run([str(HELPER), '--root', str(self.root), *args],
                                env=self.env, input='', text=True, capture_output=True,
                                timeout=10)
        if ok:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def calls(self):
        p = self.root / 'systemctl.calls'
        return [json.loads(x) for x in p.read_text().splitlines()] if p.exists() else []

    def assert_original(self):
        state = self.read_state()
        self.assertEqual(state['default'], 'multi-user.target')
        self.assertEqual(state['enabled']['sddm.service'], 'enabled')
        self.assertEqual(state['enabled']['greetd.service'], 'disabled')
        self.assertEqual(os.readlink(self.alias), '/usr/lib/systemd/system/sddm.service')

    def test_noninteractive_defaults_to_keep(self):
        result = self.run_helper('enable')
        self.assertIn('Kept the current login manager', result.stdout)
        self.assertIn('enable --yes', result.stdout)
        self.assertFalse(self.dropin.exists())
        self.assertFalse(self.original.exists())
        self.assert_original()
        self.assertTrue(all(call[0] in ('get-default', 'is-enabled') for call in self.calls()))

    def test_preflight_is_read_only_and_checks_the_same_files(self):
        result = self.run_helper('check')
        self.assertIn('preflight passed', result.stdout)
        self.assertNotIn('Kept the current', result.stdout)
        (self.root / 'etc/erm/greeter.config.erm-new').touch()
        blocked = self.run_helper('check', ok=False)
        self.assertIn('pending configuration conflict', blocked.stderr)
        self.assertFalse(self.dropin.exists())
        self.assertFalse(self.original.parent.exists())
        self.assertTrue(all(call[0] in ('get-default', 'is-enabled') for call in self.calls()))
        self.assert_original()

    def test_cli_switch_and_recovery_with_missing_release_metadata(self):
        bindir = self.root / 'opt/erm-user/bin'
        self.write(bindir / HELPER.name, HELPER.read_text(), 0o755)
        (self.bin / 'erm-dm').symlink_to(bindir / HELPER.name)

        def cli(*args):
            return subprocess.run(['erm-dm', '--root', str(self.root), *args],
                                  env=self.env, input='', capture_output=True, text=True,
                                  timeout=10)

        for invalid in (('enable', '--now'), ('start',), ('enable', 'restore'), ('--yes',)):
            self.assertEqual(cli(*invalid).returncode, 64)
        self.assertEqual(self.calls(), [])
        self.assertEqual(cli('enable', '--yes').returncode, 0)
        (self.root / 'opt/erm-user/releases/start_erl.data').unlink()
        self.assertIn('ERM login selected for next boot: yes', cli('status').stdout)
        self.assertEqual(cli('restore', '--yes').returncode, 0)
        self.assertIn('ERM login selected for next boot: no', cli('status').stdout)
        self.assert_original()

    def test_successful_enable_without_manager_alias_rolls_back(self):
        self.state['no_alias'] = 'greetd.service'
        self.save_state()
        result = self.run_helper('enable', '--yes', ok=False)
        self.assertIn('did not claim display-manager.service', result.stderr)
        self.assertIn('Previous boot configuration restored', result.stderr)
        self.assert_original()
        self.assertFalse(self.dropin.exists())

    def test_enable_is_next_boot_only(self):
        result = self.run_helper('enable', '--yes')
        self.assertIn('next boot', result.stdout)
        state = self.read_state()
        self.assertEqual(state['default'], 'graphical.target')
        self.assertEqual(state['enabled']['sddm.service'], 'disabled')
        self.assertEqual(state['enabled']['greetd.service'], 'enabled')
        self.assertEqual(os.readlink(self.alias), '/usr/lib/systemd/system/greetd.service')
        self.assertEqual(self.dropin.read_bytes(), self.source.read_bytes())
        self.assertEqual((self.original / 'manager').read_text().strip(), 'sddm.service')
        self.assertEqual((self.original / 'default-target').read_text().strip(), 'multi-user.target')
        self.assertFalse(any(x in ('start', 'stop', 'restart', '--now', 'reboot', 'daemon-reload')
                             for call in self.calls() for x in call))

    def test_restore_preserves_existing_dropin(self):
        self.write(self.dropin, '[Service]\nEnvironment=OLD_GREETER=1\n', 0o640)
        old = self.dropin.read_bytes()
        self.run_helper('enable', '--yes')
        self.run_helper('restore', '--yes')
        self.assert_original()
        self.assertEqual(self.dropin.read_bytes(), old)
        self.assertEqual(self.dropin.stat().st_mode & 0o777, 0o640)
        again = self.run_helper('restore', '--yes')
        self.assertIn('No active', again.stdout)

    def test_restore_removes_previously_absent_dropin(self):
        self.run_helper('enable', '--yes')
        self.run_helper('restore', '--yes')
        self.assert_original()
        self.assertFalse(self.dropin.exists())

    def test_upgrade_keeps_original_snapshot(self):
        self.run_helper('enable', '--yes')
        before = {p.name: p.read_bytes() for p in self.original.iterdir() if not p.is_symlink()}
        self.run_helper('enable', '--yes')
        after = {p.name: p.read_bytes() for p in self.original.iterdir() if not p.is_symlink()}
        self.assertEqual(before, after)
        self.run_helper('restore', '--yes')
        self.assert_original()

    def test_failed_enable_rolls_back(self):
        self.write(self.dropin, 'original dropin\n')
        self.state['fail'] = {'operation': 'enable', 'unit': 'greetd.service'}
        self.save_state()
        result = self.run_helper('enable', '--yes', ok=False)
        self.assertIn('Previous boot configuration restored', result.stderr)
        self.assert_original()
        self.assertEqual(self.dropin.read_text(), 'original dropin\n')

    def test_failed_default_target_rolls_back(self):
        self.state['fail'] = {'operation': 'set-default', 'unit': 'graphical.target'}
        self.save_state()
        self.run_helper('enable', '--yes', ok=False)
        self.assert_original()
        self.assertFalse(self.dropin.exists())

    def test_canonical_alias_is_disabled(self):
        vendor = self.root / 'usr/lib/systemd/system'
        (vendor / 'gdm.service').symlink_to('gdm3.service')
        self.write(vendor / 'gdm3.service', '[Install]\nAlias=display-manager.service\n')
        self.alias.unlink()
        self.alias.symlink_to('/usr/lib/systemd/system/gdm.service')
        self.state['enabled']['gdm3.service'] = 'enabled'
        self.save_state()
        self.run_helper('enable', '--yes')
        disabled = [c[-1] for c in self.calls() if 'disable' in c]
        self.assertEqual(disabled, ['gdm3.service'])
        self.assertEqual((self.original / 'manager').read_text().strip(), 'gdm3.service')
        self.run_helper('restore', '--yes')
        self.assertEqual(os.readlink(self.alias), '/usr/lib/systemd/system/gdm.service')
        self.assertEqual(self.read_state()['enabled']['gdm3.service'], 'enabled')

    def test_no_previous_manager_restores_absence(self):
        self.alias.unlink()
        self.state['enabled']['sddm.service'] = 'disabled'
        self.save_state()
        self.run_helper('enable', '--yes')
        self.run_helper('restore', '--yes')
        self.assertFalse(self.alias.exists() or self.alias.is_symlink())
        self.assertEqual(self.read_state()['default'], 'multi-user.target')
        self.assertEqual(self.read_state()['enabled']['greetd.service'], 'disabled')

    def test_existing_greetd_retains_enabled_state(self):
        self.alias.unlink()
        self.alias.symlink_to('/usr/lib/systemd/system/greetd.service')
        self.state['enabled'] = {'greetd.service': 'enabled'}
        self.save_state()
        self.write(self.dropin, 'original greetd override\n')
        self.run_helper('enable', '--yes')
        self.run_helper('restore', '--yes')
        self.assertEqual(self.read_state()['enabled']['greetd.service'], 'enabled')
        self.assertEqual(self.read_state()['default'], 'multi-user.target')
        self.assertEqual(self.dropin.read_text(), 'original greetd override\n')

    def test_pending_config_conflict_prevents_changes(self):
        self.write(self.root / 'etc/greetd/erm.toml.erm-new', 'new config\n')
        result = self.run_helper('enable', '--yes', ok=False)
        self.assertIn('pending configuration conflict', result.stderr)
        self.assert_original()
        self.assertFalse(self.dropin.exists())
        self.assertFalse(self.original.exists())

    def test_missing_active_desktop_boot_prevents_activation(self):
        path = self.root / 'opt/erm-user/releases/0.1.0/desktop_clean.boot'
        path.unlink()
        result = self.run_helper('enable', '--yes', ok=False)
        self.assertIn(str(path), result.stderr)
        self.assert_original()
        self.assertFalse(self.dropin.exists())
        self.assertFalse(self.original.exists())
        self.assertTrue(all(call[0] in ('get-default', 'is-enabled') for call in self.calls()))

    def test_root_only_release_permissions_prevent_activation(self):
        for relative, mode in (('releases/0.1.0/desktop_clean.boot', 0o600),
                               ('releases/0.1.0', 0o700),
                               ('erts-1.2.3/bin/erlexec', 0o700)):
            with self.subTest(relative=relative):
                path = self.root / 'opt/erm-user' / relative
                original = path.stat().st_mode & 0o777
                path.chmod(mode)
                try:
                    result = self.run_helper('enable', '--yes', ok=False)
                    self.assertIn(str(path), result.stderr)
                    self.assertEqual(path.stat().st_mode & 0o777, mode)
                    self.assert_original()
                    self.assertFalse(self.dropin.exists())
                    self.assertFalse(self.original.exists())
                    self.assertTrue(all(call[0] in ('get-default', 'is-enabled') for call in self.calls()))
                finally:
                    path.chmod(original)

    def test_masked_greetd_prevents_changes(self):
        self.state['enabled']['greetd.service'] = 'masked'
        self.save_state()
        self.run_helper('enable', '--yes', ok=False)
        self.assertEqual(self.read_state()['enabled']['greetd.service'], 'masked')
        self.assertFalse(self.dropin.exists())
        self.assertFalse(self.original.exists())

    def test_dropin_symlink_restored_without_overwriting_its_target(self):
        target = self.root / 'custom-original.conf'
        self.write(target, 'do not overwrite\n')
        self.dropin.parent.mkdir(parents=True)
        self.dropin.symlink_to(target)
        self.run_helper('enable', '--yes')
        self.assertEqual(target.read_text(), 'do not overwrite\n')
        self.run_helper('restore', '--yes')
        self.assertTrue(self.dropin.is_symlink())
        self.assertEqual(os.readlink(self.dropin), str(target))
        self.assertEqual(target.read_text(), 'do not overwrite\n')

    def test_status_has_no_mutations(self):
        result = self.run_helper('status')
        self.assertIn('Display manager: sddm.service', result.stdout)
        self.assertIn('No ERM login-manager switch', result.stdout)
        self.assertTrue(all(call[0] in ('get-default', 'is-enabled') for call in self.calls()))
        self.assertFalse(self.original.exists())

    def test_debian_sbin_greetd_is_used_in_dropin(self):
        (self.root / 'usr/bin/greetd').unlink()
        self.write(self.root / 'usr/sbin/greetd', '#!/bin/sh\nexit 0\n', 0o755)
        self.run_helper('enable', '--yes')
        self.assertIn('ExecStart=/usr/sbin/greetd --config /etc/greetd/erm.toml', self.dropin.read_text())

    def test_failed_first_activation_does_not_pin_stale_restore_state(self):
        self.state['fail'] = {'operation': 'enable', 'unit': 'greetd.service'}
        self.save_state()
        self.run_helper('enable', '--yes', ok=False)
        state = self.read_state()
        state['default'] = 'rescue.target'
        (self.root / 'systemctl.json').write_text(json.dumps(state))
        self.run_helper('enable', '--yes')
        self.run_helper('restore', '--yes')
        self.assertEqual(self.read_state()['default'], 'rescue.target')


if __name__ == '__main__':
    unittest.main(verbosity=2)
