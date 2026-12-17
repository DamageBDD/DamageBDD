from pathlib import Path
import runpy
import unittest


INDEX = Path(__file__).resolve().parents[2] / 'priv/herbstluftwm/bin/window-index'
entries_for = runpy.run_path(str(INDEX))['entries_for']


class TerminalRoleLabelTests(unittest.TestCase):
    def test_picker_labels_preserve_session_names_window_ids_and_titles(self):
        state = {'windows': [
            {'id': '0x1', 'tag': 'main', 'class': 'term1', 'title': 'editor'},
            {'id': '0x2', 'tag': 'code', 'class': 'term0', 'title': 'logs'},
            {'id': '0x3', 'tag': 'term', 'class': 'term2', 'title': 'prod'},
            {'id': '0x4', 'tag': 'web', 'class': 'Firefox', 'title': 'term1'},
            {'id': '0x5', 'tag': 'main', 'class': 'UXTerm', 'instance': 'term1', 'title': 'shell'},
            {'id': '0x6', 'tag': 'code', 'class': 'st', 'instance': 'term0', 'title': 'sys'},
            {'id': '0x7', 'tag': 'misc', 'class': 'XTerm', 'title': 'term0'},
            {'id': '0x8', 'tag': 'misc', 'class': 'Firefox', 'instance': 'term1', 'title': 'site'},
        ]}
        labels = {entry['id']: (entry['label'], entry['detail']) for entry in entries_for(state, [])}
        self.assertEqual(labels, {
            '0x1': ('editor', 'Primary · Dev (term1)  [main]'),
            '0x2': ('logs', 'Secondary · System (term0)  [code]'),
            '0x3': ('prod', 'term2  [term]'),
            '0x4': ('term1', 'Firefox  [web]'),
            '0x5': ('shell', 'Primary · Dev (term1)  [main]'),
            '0x6': ('sys', 'Secondary · System (term0)  [code]'),
            '0x7': ('term0', 'XTerm  [misc]'),
            '0x8': ('site', 'Firefox  [misc]'),
        })


if __name__ == '__main__':
    unittest.main()
