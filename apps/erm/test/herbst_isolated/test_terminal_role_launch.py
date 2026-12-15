#!/usr/bin/env python3
"""Exercise the role hotkeys through the shipped terminal launcher."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


CONFIG = Path(__file__).resolve().parents[2] / 'priv/herbstluftwm'


class TerminalRoleLaunchTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        for name in ('term.sh', 'focus-term.sh', 'focus-tag.sh'):
            shutil.copy2(CONFIG / 'bin' / name, self.bin / name)
        for name in ('bash', 'dirname', 'mkdir', 'chmod', 'flock', 'sha256sum', 'sleep'):
            (self.bin / name).symlink_to(shutil.which(name))
        self.env = {'PATH': str(self.bin), 'XDG_RUNTIME_DIR': str(self.root),
                    'HOME': str(self.root), 'DISPLAY': ':33'}
        self.program('herbstclient', '''
case $1 in
    foreach) if [[ -f $HOME/mapped ]]; then echo clients.0x42; fi ;;
    get_attr)
        [[ -f $HOME/mapped ]] || exit 1
        case $2 in
            *.class) echo st ;;
            *.instance) echo "$TEST_NAME" ;;
            *.tag) echo 'user tag' ;;
            *.winid) echo 0x42 ;;
        esac ;;
    jumpto) echo "jumpto $2" >> "$HOME/calls" ;;
    *) exit 1 ;;
esac
''')
        self.program('window-index', '''
printf '%s\t' "$@" >> "$HOME/calls"
printf '\n' >> "$HOME/calls"
[[ ${TEST_LOCKED:-0} == 0 ]] || exit 1
if [[ ${4:-} == 0x42 ]]; then : > "$HOME/focused"; fi
''')
        self.program('st', '''
printf 'open %s\n' "$*" >> "$HOME/calls"
: > "$HOME/mapped"
for ((i=0;i<60;i++)); do [[ -e $HOME/focused ]] && exit 0; sleep .05; done
exit 1
''')

    def program(self, name, source):
        path = self.bin / name
        path.write_text('#!/usr/bin/env bash\n' + source)
        path.chmod(0o755)

    def shortcut(self, key):
        script = '''
hc() {
    if [[ $1 == keybind && $2 == "$TEST_KEY" ]]; then
        shift 4  # keybind KEY spawn env
        export "$1"; shift
        "$@"
        exit $?
    fi
}
exists() { return 1; }
source "$1/conf.d/40-tags.sh"
source "$1/conf.d/50-keybindings.sh"
'''
        return subprocess.run(['bash', '-c', script, 'test-role', str(CONFIG)],
                              env={**self.env, 'HLWM_BIN': str(self.bin), 'TOUCH_MODE': '0',
                                   'TEST_KEY': key}, timeout=6, capture_output=True, text=True)

    def calls(self):
        return [line.rstrip('\t') for line in (self.root / 'calls').read_text().splitlines()]

    def test_f12_reuses_dev_terminal_on_its_live_tag(self):
        self.env['TEST_NAME'] = 'term1'
        (self.root / 'mapped').touch()
        result = self.shortcut('F12')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), ['focus-terminal-tag\tprimary\t1\t0x42'])

    def test_f11_prepares_secondary_then_focuses_new_system_terminal(self):
        self.env['TEST_NAME'] = 'term0'
        result = self.shortcut('F11')
        self.assertEqual(result.returncode, 0, result.stderr)
        prepare, launch, focus = self.calls()
        self.assertEqual(prepare, 'focus-terminal-tag\tsecondary\t4')
        self.assertIn('-c term0 -n term0', launch)
        self.assertTrue(launch.endswith('--attach term0'), launch)
        self.assertEqual(focus, prepare + '\t0x42')

    def test_locked_role_does_not_jump_to_existing_client_or_open_another(self):
        self.env.update(TEST_NAME='term1', TEST_LOCKED='1')
        (self.root / 'mapped').touch()
        self.assertNotEqual(self.shortcut('F12').returncode, 0)
        self.assertEqual(self.calls(), ['focus-terminal-tag\tprimary\t1\t0x42'])

    def test_background_runtime_reuses_client_quietly(self):
        self.env['TEST_NAME'] = 'term1'
        (self.root / 'mapped').touch()
        result = subprocess.run([str(self.bin / 'term.sh'), '--exec-terminal', 'term1', '--', 'st'],
                                env=self.env, timeout=5, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / 'calls').exists())


if __name__ == '__main__':
    unittest.main()
