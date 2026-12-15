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
        labels = {entry['id']: entry['label'] for entry in entries_for(state, [])}
        self.assertEqual(labels, {
            '0x1': '[main] Primary · Dev (term1) — editor',
            '0x2': '[code] Secondary · System (term0) — logs',
            '0x3': '[term] term2 — prod',
            '0x4': '[web] Firefox — term1',
            '0x5': '[main] Primary · Dev (term1) — shell',
            '0x6': '[code] Secondary · System (term0) — sys',
            '0x7': '[misc] XTerm — term0',
            '0x8': '[misc] Firefox — site',
        })


if __name__ == '__main__':
    unittest.main()
