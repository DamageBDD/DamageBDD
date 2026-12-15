#!/usr/bin/env python3
"""Check emitted media-placement rules without an X server or user services."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


APP = Path(__file__).resolve().parents[2]
RULES = APP / 'priv/herbstluftwm/conf.d/60-rules.sh'


class MediaVisibilityTests(unittest.TestCase):
    def rules_for(self, touch):
        with tempfile.TemporaryDirectory(prefix='erm-media-rules-') as tmp:
            root = Path(tmp)
            log = root / 'rules.jsonl'
            recorder = root / 'herbstclient'
            recorder.write_text(
                '#!' + sys.executable + '\n'
                'import json, os, sys\n'
                'with open(os.environ["ERM_TEST_LOG"], "a") as log:\n'
                '    log.write(json.dumps(sys.argv[1:]) + "\\n")\n'
            )
            recorder.chmod(0o755)
            result = subprocess.run(
                [shutil.which('bash'), '-c',
                 'hc() { "$ERM_TEST_RECORDER" "$@"; }\n'
                 'tag_names=(1 2 3 4 5 6 7 8 9)\n'
                 '[[ $TOUCH_MODE == 1 ]] && tag_names=(main web term code media chat files float)\n'
                 'F11_TAG=${tag_names[3]} F12_TAG=${tag_names[0]} TERM2_TAG=${tag_names[2]}\n'
                 'source "$1"', 'erm-media-rules', str(RULES)],
                env={**os.environ, 'TOUCH_MODE': str(touch),
                     'ERM_TEST_LOG': str(log), 'ERM_TEST_RECORDER': str(recorder)},
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            return [json.loads(line) for line in log.read_text().splitlines()]

    def assert_visible_media(self, touch):
        rows = self.rules_for(touch)
        media = [row for row in rows if 'class=erm_mpv' in row]
        self.assertEqual(len(media), 1)
        self.assertEqual(media[0][0], 'rule')
        self.assertIn('label=erm-media', media[0])
        self.assertIn('focus=on', media[0])
        self.assertIn('switchtag=on', media[0])
        self.assertFalse(any(arg.startswith(('tag=', 'monitor='))
                             for arg in media[0]), media[0])

    def test_desktop_media_does_not_start_on_hidden_tag_five(self):
        self.assert_visible_media(touch=0)

    def test_touch_media_uses_same_visible_default(self):
        self.assert_visible_media(touch=1)


if __name__ == '__main__':
    unittest.main()
