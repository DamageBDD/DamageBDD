"""Browser UI contract with mocked API; not an authorization/server test.

Run with installed Python Playwright and Chromium. No npm dependency is added.
"""
import json
import re
import shutil
import unittest
from pathlib import Path

STATIC = Path(__file__).resolve().parents[2] / 'priv' / 'static'
HOST = 'http://127.0.0.1:8765'


def snapshot():
    return {
        'version': 'v1', 'config_file': '/private/damage.config',
        'pending_apply': False, 'operator_probe_count': 0, 'devices': [],
        'config_preview': '{ntfy, [{enabled, false}]}.',
        'runtime': {'enabled': False, 'ready': False, 'messages': 0, 'subscribers': 0},
        'values': {'enabled': False, 'public_url': HOST + '/ntfy',
                   'system_topic': 'damage-system', 'llm_topic': 'damage-llm',
                   'cache_file': '/private/messages.dets', 'retention_seconds': 86400,
                   'max_messages': 2000, 'health_failure_threshold': 2,
                   'health_recovery_threshold': 2, 'event_cooldown_seconds': 300,
                   'supervisor_notifications': False, 'account_topics': [],
                   'account_publish': False}}


class NtfyBrowserTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        try:
            from playwright.sync_api import sync_playwright
        except ImportError:
            raise unittest.SkipTest('Python Playwright is not installed')
        chromium = shutil.which('chromium') or shutil.which('chromium-browser')
        if not chromium:
            raise unittest.SkipTest('Chromium is not installed')
        cls.pw = sync_playwright().start()
        cls.browser = cls.pw.chromium.launch(executable_path=chromium, headless=True,
                                            args=['--no-sandbox'])

    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, 'browser'):
            cls.browser.close()
            cls.pw.stop()

    def setUp(self):
        self.context = self.browser.new_context()
        self.addCleanup(self.context.close)
        self.page = self.context.new_page()
        self.errors = []
        self.page.on('pageerror', lambda err: self.errors.append(str(err)))

    def render(self, path, script, fixture, mobile_url=None):
        # Inline local files: no browser network access or live API is needed.
        html = (STATIC / path).read_text().replace('__APP__', 'damage')
        html = re.sub(r'<script[^>]*src="[^"]*"[^>]*></script>', '', html)
        html = re.sub(r'<link[^>]*rel="stylesheet"[^>]*>', '', html)
        self.page.set_content(html)
        self.page.add_style_tag(content=(STATIC / 'css/settings.css').read_text())
        self.page.add_style_tag(content=(STATIC / 'css/ntfy.css').read_text())
        self.page.evaluate('(data) => {window.fetch = async () => ({ok:true, status:200, json:async () => data});}', fixture)
        if script.startswith('ntfy-'):
            self.page.add_script_tag(content=(STATIC / 'js/qrcode.min.js').read_text())
            model = (STATIC / 'js/ntfy-model.js').read_text().replace('export ', '')
            source = (STATIC / ('js/' + script)).read_text()
            source = re.sub(r'^import[^\n]*\n', '', source)
            if mobile_url is not None:
                source = source.replace('window.location.href', json.dumps(mobile_url))
            self.page.add_script_tag(content=model + '\n' + source)
        else:
            self.page.add_script_tag(content=(STATIC / ('js/' + script)).read_text())

    def test_qr_render_and_small_screen_layout(self):
        self.render('ntfy/index.html', 'ntfy-dashboard.js', snapshot())
        self.page.locator('#qr-panel').wait_for(state='visible')
        self.assertEqual(HOST + '/ntfy/v1/connect#topic=damage-system',
                         self.page.locator('#setup-link').get_attribute('href'))
        self.assertGreater(self.page.locator('#connection-qr canvas, #connection-qr img').count(), 0)
        self.assertFalse(self.page.locator('#config-fields').is_disabled())
        for width in (1440, 390, 320):
            self.page.set_viewport_size({'width': width, 'height': 900})
            self.assertTrue(self.page.evaluate('document.documentElement.scrollWidth <= window.innerWidth'))
        self.assertEqual([], self.errors)

    def test_mobile_setup_preserves_server_prefix(self):
        self.render('ntfy/connect.html', 'ntfy-connect.js', {},
                    HOST + '/ntfy/v1/connect#topic=damage-system')
        self.page.locator('#mobile-setup').wait_for(state='visible')
        self.assertEqual(HOST + '/ntfy', self.page.locator('#mobile-server').input_value())
        self.assertEqual('damage-system', self.page.locator('#mobile-topic').input_value())
        self.assertEqual([], self.errors)

    def test_existing_settings_editor_handles_link_only_field(self):
        data = {'app': 'damage', 'version': 'v1', 'config_file': '/private/damage.config',
                'pending_restart': [], 'discovered': [], 'last_error': None,
                'groups': [{'id': 'integrations', 'label': 'Integrations', 'description': 'Messaging'}],
                'fields': [{'name': 'ntfy', 'group': 'integrations', 'type': 'ntfy_config',
                            'label': 'Notifications', 'apply': 'restart',
                            'source': 'default', 'overridden': False,
                            'value': 'Open Notifications to configure'}]}
        self.render('settings/index.html', 'damage-config-editor.js', data)
        row = self.page.locator('#settings-fields a[href="/dashboard/node/notifications"]')
        row.wait_for(state='visible')
        self.page.locator('#settings-search').fill('ntfy')
        self.assertTrue(row.is_visible())
        self.page.locator('#settings-search').fill('unrelated-search')
        self.assertFalse(row.is_visible())
        self.page.locator('#settings-discard').click()
        self.assertEqual([], self.errors)


if __name__ == '__main__':
    unittest.main()
