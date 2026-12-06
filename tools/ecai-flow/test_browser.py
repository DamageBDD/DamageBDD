"""End-to-end tests of the web companion against the loopback reference API.
Run: python tools/ecai-flow/test_browser.py
Optional: CHROMIUM_PATH=/path/to/chromium FLOW_SCREENSHOTS=/output/directory
Requires the Playwright Python package and a Chromium browser.
FLOW_LOCAL_DOM=1 loads local DOM sources with explicit test bridges for fetch,
SHA-256, and session storage. This mode does not validate browser networking,
WebCrypto availability, origin/CSP enforcement, or actual sessionStorage.
"""
import hashlib
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.request
import urllib.error
from playwright.sync_api import sync_playwright, expect

ROOT = Path(__file__).resolve().parents[2]

class FlowBrowserTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            port = sock.getsockname()[1]
        cls.url = f'http://127.0.0.1:{port}'
        cls.server = subprocess.Popen(['node', str(ROOT/'tools/ecai-flow/serve.mjs')],
            cwd=ROOT, env={**os.environ, 'PORT': str(port)}, stdout=subprocess.DEVNULL)
        for _ in range(100):
            try:
                with urllib.request.urlopen(cls.url+'/ecai/flow/v1/catalog', timeout=1):
                    break
            except OSError:
                time.sleep(.05)
        cls.pw = sync_playwright().start()
        executable = os.environ.get('CHROMIUM_PATH')
        if executable is None and Path('/usr/bin/chromium').exists():
            executable = '/usr/bin/chromium'
        cls.browser = cls.pw.chromium.launch(headless=True, executable_path=executable,
            args=['--no-sandbox'])

    @classmethod
    def tearDownClass(cls):
        cls.browser.close(); cls.pw.stop(); cls.server.terminate(); cls.server.wait(timeout=5)

    def setUp(self):
        self.context = self.browser.new_context(viewport={'width': 1440, 'height': 1100}, accept_downloads=True)
        self.page = self.context.new_page()
        self.errors = []
        self.page.on('pageerror', lambda e: self.errors.append(str(e)))
        self.local_dom = os.environ.get('FLOW_LOCAL_DOM') == '1'
        self.lose_replies = False
        self.lost_keys = []
        if self.local_dom:
            # No browser navigation or network policy changes. Test the actual UI
            # sources as a local DOM fixture, with an explicit loopback API bridge.
            self.page.expose_function('flowTestRequest', self._bridge_request)
            self.page.expose_function('flowTestDigest', lambda values: list(hashlib.sha256(bytes(values)).digest()))
            source = ROOT/'apps/ecai/priv/static/flow'
            html = (source/'index.html').read_text()
            import re
            html = re.sub(r'<link[^>]*>', '', html)
            html = re.sub(r'<script[^>]*>.*?</script>', '', html, flags=re.S)
            self.page.set_content(html)
            self.page.add_style_tag(content=(source/'flow.css').read_text())
            self.page.add_script_tag(content='''
              const testStorage = new Map();
              Object.defineProperty(window, 'sessionStorage', {value: {
                getItem: k => testStorage.get(k) ?? null,
                setItem: (k,v) => testStorage.set(k,String(v)),
                removeItem: k => testStorage.delete(k)
              }});
              Object.defineProperty(crypto, 'subtle', {value: {
                digest: async (_,bytes) => Uint8Array.from(await flowTestDigest(Array.from(new Uint8Array(bytes)))).buffer
              }});
              window.fetch = async (url, options = {}) => {
                const result = await flowTestRequest(String(url), {
                  method: options.method || 'GET', headers: options.headers || {}, body: options.body
                });
                if (result.transport_error) throw new TypeError('Simulated lost response');
                return new Response(result.body, {status: result.status, headers: result.headers});
              };
            ''')
            api = (source/'api.mjs').read_text().replace('export ', '')
            app = (source/'app.mjs').read_text().split('\n', 1)[1]
            self.page.add_script_tag(content=api+'\n'+app)
        else:
            self.page.goto(self.url+'/flow')
        expect(self.page.locator('.card')).to_have_count(4)

    def _bridge_request(self, path, options):
        if not path.startswith('/ecai/flow/v1/') or '..' in path:
            raise ValueError('Only this test server’s fixed API prefix is allowed')
        data = options.get('body')
        request = urllib.request.Request(self.url+path,
            data=data.encode() if data is not None else None,
            headers=options.get('headers', {}), method=options.get('method', 'GET'))
        try:
            response = urllib.request.urlopen(request, timeout=10)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            result = {'status': response.status, 'headers': dict(response.headers),
                      'body': response.read().decode()}
        if self.lose_replies and path.endswith('/contributions'):
            self.lost_keys.append(options['headers'].get('Idempotency-Key'))
            return {'transport_error': True}
        return result

    def tearDown(self):
        self.assertEqual(self.errors, [])
        self.context.close()

    def start(self, budget='3'):
        self.page.locator('#budget').select_option(budget)
        self.page.get_by_role('button', name='Start a sandbox session').click()
        expect(self.page.locator('.session-counter')).to_contain_text('0')

    def inspect_run(self):
        self.page.locator('[data-inspect="payment-retry"]').click()
        expect(self.page.locator('#review-button')).to_be_disabled()
        self.page.locator('[data-run="payment-retry"]').click()
        expect(self.page.locator('#review-button')).to_be_enabled()
        expect(self.page.locator('#run-area .check')).to_have_count(4)

    def test_01_desktop_missions_filters_and_navigation(self):
        expect(self.page.locator('h1')).to_contain_text('Make something better.')
        self.page.locator('[data-filter="EnergyFlex"]').click()
        expect(self.page.locator('.card')).to_have_count(1)
        self.page.locator('[data-filter="All"]').click()
        expect(self.page.locator('.card')).to_have_count(4)
        self.page.locator('#navigation [data-view="missions"]').click()
        expect(self.page.locator('.mission-tile')).to_have_count(4)
        self.page.locator('#navigation [data-view="inbox"]').click()
        expect(self.page.locator('.empty')).to_contain_text('No contributions recorded')
        self.page.locator('#navigation [data-view="flow"]').click()
        output = os.environ.get('FLOW_SCREENSHOTS')
        if output:
            Path(output).mkdir(parents=True, exist_ok=True)
            self.page.screenshot(path=str(Path(output)/'ecai-flow-desktop.png'), full_page=True)

    def test_02_review_requires_replay_and_explicit_acknowledgement(self):
        self.start('1'); self.inspect_run()
        self.page.locator('#review-button').click()
        submit = self.page.get_by_role('button', name='Record practice review', exact=True)
        submit.click()
        expect(self.page.locator('#contribution')).to_be_visible()
        self.page.locator('[name="note"]').fill('I inspected each example. Concurrency and durable storage remain outside scope.')
        submit.click()
        expect(self.page.locator('#contribution')).to_be_visible()
        self.page.locator('[name="ack"]').check(); submit.click()
        expect(self.page.get_by_role('heading', name='A good place to stop.')).to_be_visible()
        self.page.get_by_role('button', name='Open receipt').click()
        expect(self.page.locator('#receipt')).to_contain_text('Byte-integrity check passed')
        with self.page.expect_download() as info:
            self.page.get_by_role('button', name='Export receipt JSON').click()
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp)/'receipt.json'; info.value.save_as(dest)
            receipt = json.loads(dest.read_text())
            self.assertEqual(receipt['authority'], 'none')
            self.assertEqual(receipt['signature'], 'none')
            self.assertEqual(receipt['receipt_sha256'], hashlib.sha256(receipt['payload_json'].encode()).hexdigest())

    def test_03_scenario_draft_is_not_executed(self):
        self.start()
        self.page.locator('#mission-payment-retry [data-action="propose_scenario"]').click()
        for k,v in {'given':'two concurrent requests share an ID','when':'both attempt to commit','then':'only one durable debit exists','note':'Concurrency needs a separate durable-state contract.'}.items():
            self.page.locator(f'[name="{k}"]').fill(v)
        self.page.get_by_role('button',name='Save scenario draft',exact=True).click()
        expect(self.page.locator('.session-counter')).to_contain_text('1')
        expect(self.page.locator('#mission-payment-retry .evidence-line')).to_contain_text('not replayed')
        self.page.locator('#navigation [data-view="inbox"]').click()
        expect(self.page.locator('.receipt-row')).to_contain_text('Scenario draft')
        expect(self.page.locator('.receipt-row')).to_contain_text('No maintainer acceptance')

    def test_04_notes_are_rendered_as_text_not_html(self):
        self.start()
        self.page.locator('#mission-food-recall [data-action="challenge"]').click()
        note='<img src=x onerror="window.flowXss=true"> An unknown recall flag needs a test.'
        self.page.locator('[name="note"]').fill(note)
        self.page.get_by_role('button',name='Record challenge',exact=True).click()
        expect(self.page.locator('.session-counter')).to_contain_text('1')
        self.page.locator('#navigation [data-view="impact"]').click()
        self.page.get_by_role('button',name='Open receipt').click()
        expect(self.page.locator('#receipt')).to_contain_text(note)
        self.assertEqual(self.page.locator('#receipt img').count(),0)
        self.assertIsNone(self.page.evaluate('window.flowXss'))

    def test_05_mobile_layout_keyboard_and_reduced_motion(self):
        self.page.set_viewport_size({'width':390,'height':844})
        self.page.emulate_media(reduced_motion='reduce')
        self.assertTrue(self.page.evaluate('document.documentElement.scrollWidth <= innerWidth'))
        self.page.locator('[data-inspect="payment-retry"]').click()
        expect(self.page.locator('#inspector')).to_be_visible()
        self.page.keyboard.press('Escape')
        expect(self.page.locator('#inspector')).not_to_be_visible()
        self.page.evaluate('window.scrollTo(0,0)')
        output=os.environ.get('FLOW_SCREENSHOTS')
        if output:self.page.screenshot(path=str(Path(output)/'ecai-flow-mobile.png'),full_page=False)

    def test_06_lost_replies_retry_without_duplicate_contributions(self):
        self.start('1')
        self.page.locator('#mission-payment-retry [data-action="challenge"]').click()
        self.page.locator('[name="note"]').fill('Concurrent duplicate requests need a durable atomic operation.')
        keys=[]
        def lose_reply(route):
            keys.append(route.request.headers.get('idempotency-key'))
            route.fetch()  # Commit on server, then lose the response twice.
            route.abort('failed')
        pattern='**/ecai/flow/v1/missions/payment-retry/contributions'
        if self.local_dom: self.lose_replies = True
        else: self.page.route(pattern,lose_reply)
        self.page.get_by_role('button',name='Record challenge',exact=True).click()
        expect(self.page.locator('#form-error')).to_contain_text('Connection interrupted')
        if self.local_dom:
            self.lose_replies = False
            keys = self.lost_keys
        else: self.page.unroute(pattern,lose_reply)
        self.page.get_by_role('button',name='Record challenge',exact=True).click()
        expect(self.page.get_by_role('heading',name='A good place to stop.')).to_be_visible()
        expect(self.page.locator('.receipt-row')).to_have_count(1)
        self.assertEqual(len(keys),2);self.assertEqual(keys[0],keys[1])

    def test_07_new_server_replay_rejects_old_client_review(self):
        self.start();self.inspect_run()
        self.page.evaluate('''async () => {
          const token=sessionStorage.getItem('ecai-flow-demo-token');
          const b=(await (await fetch('/ecai/flow/v1/missions/payment-retry')).json()).data;
          await fetch('/ecai/flow/v1/missions/payment-retry/run',{method:'POST',headers:{
            'Content-Type':'application/json',Authorization:'Bearer '+token,'Idempotency-Key':'out-of-band-replay-0001'},
            body:JSON.stringify({bundle_sha256:b.bundle_sha256})});
        }''')
        self.page.locator('#review-button').click()
        self.page.locator('[name="note"]').fill('The original evidence was reviewed but it has since been replaced.')
        self.page.locator('[name="ack"]').check()
        self.page.get_by_role('button',name='Record practice review',exact=True).click()
        expect(self.page.locator('#form-error')).to_contain_text('Replay the current checks')
        expect(self.page.locator('#contribution')).to_be_visible()

if __name__ == '__main__':
    unittest.main(verbosity=2)
