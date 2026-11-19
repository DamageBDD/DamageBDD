#!/usr/bin/env python3
"""Offline startup/failure tests. Synthetic status only; no live endpoints.

Opaque about:blank deliberately has no native crypto.randomUUID in Chromium.
External JS files are served unchanged by Playwright interception (CORS is
fixture-only). The production module graph is loaded, not pasted/polyfilled.
The application's fetch is intercepted with a synthetic, abort-aware fixture.
This is not a test of production sessions, Cowboy routing or CSP enforcement.
"""
import json
import os
import re
import shutil
import time
from pathlib import Path
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parents[1]
UI = ROOT / 'apps/damage/priv/ui/treasury-allocation'
ORIGIN = 'http://treasury.test/dashboard/node/allocation/'
STATUS = {'topup': {'state': 'idle'},
          'damage_maker': {'state': 'quoting', 'enabled': True, 'active_orders': 3, 'failures': 0},
          'btc_refill': {'state': 'blocked', 'enabled': False, 'cleanup': 'pending',
                         'reason': 'awaiting_terminal_order_confirmation',
                         'pending_orders': [{'submission': 'not_recorded'}]},
          'monitor': {'running': True, 'busy': False, 'last_error': 'none'},
          'network_route': {'effective': 'direct', 'source': 'inherited'},
          'scope': 'node_treasury'}
BALANCE = {'state': 'unavailable', 'allocation_eligible': False,
           'reason': 'node_balance_read_failed'}

def run():
    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True,
            executable_path=os.environ.get('CHROMIUM') or shutil.which('chromium'))
        scenarios = ['normal_no_uuid', 'no_rng', 'bad_saved_id', 'existing_request_id',
                     '403', '401', 'csrf_denied', 'html_response', 'invalid_json', 'invalid_envelope',
                     'read_timeout', 'missing_model', 'wrong_module_mime', 'module_syntax_error',
                     'module_start_timeout']
        for scenario in scenarios:
            context = browser.new_context()
            page = context.new_page()
            page.set_default_timeout(5000)
            errors, assets = [], []
            page.on('pageerror', lambda e: errors.append(str(e)))
            def asset(route):
                name = route.request.url.rsplit('/', 1)[-1]
                assert name in ('bootstrap.js', 'app.js', 'model.js'), name
                assets.append(name)
                headers = {'content-type': 'text/javascript', 'access-control-allow-origin': '*'}
                if scenario == 'missing_model' and name == 'model.js':
                    route.fulfill(status=404, body='Not found', headers=headers)
                elif scenario == 'wrong_module_mime' and name == 'model.js':
                    route.fulfill(status=200, body='<html>Login</html>',
                                  headers={**headers, 'content-type': 'text/html'})
                elif scenario == 'module_syntax_error' and name == 'app.js':
                    route.fulfill(status=200, body='const = ;', headers=headers)
                else:
                    if scenario == 'module_start_timeout' and name == 'app.js':
                        time.sleep(0.25)
                    route.fulfill(status=200, body=(UI / name).read_bytes(), headers=headers)
            page.route(ORIGIN + '*', asset)
            page.goto('about:blank')
            html = re.sub(r'<script.*?</script>', '', (UI / 'index.html').read_text(), flags=re.S)
            html = re.sub(r'<link[^>]*>', '', html)
            page.set_content(html)
            if scenario == 'no_rng':
                page.evaluate("Object.defineProperty(window, 'crypto', {value: {}, configurable: true})")
            if scenario in ('existing_request_id', 'bad_saved_id'):
                saved = 'invalid value with spaces' if scenario == 'bad_saved_id' else 'reviewed-existing-request-001'
                page.evaluate("value => {window.fixtureSaved = value; Object.defineProperty(window, 'sessionStorage', {configurable:true,value:{getItem:()=>fixtureSaved,setItem:(k,v)=>{fixtureSaved=v;}}});}", saved)
            if scenario in ('read_timeout', 'module_start_timeout'):
                page.evaluate("""scenario => {
                    const nativeTimeout = window.setTimeout.bind(window);
                    // A request-timeout test must not also shorten module startup.
                    // Otherwise slow fixture module loading races the 100ms guard.
                    window.setTimeout = (f, ms, ...args) => nativeTimeout(f,
                        (scenario === 'read_timeout' && ms === 15000) ||
                        (scenario === 'module_start_timeout' && ms === 20000) ? 100 : ms,
                        ...args);
                }""", scenario)
            page.evaluate("""fixture => {
              window.fixtureCalls = [];
              window.fetch = async (url, opts = {}) => {
                const action = url.split('/').pop();
                fixtureCalls.push({action,method:opts.method,body:opts.body ? JSON.parse(opts.body) : null});
                if (!['status','balance'].includes(action)) throw new Error('Unexpected mutation in read-only fixture');
                if (fixture.scenario === 'read_timeout') return new Promise((resolve, reject) => {
                  const abort = () => reject(new DOMException('Aborted', 'AbortError'));
                  opts.signal.addEventListener('abort', abort, {once:true});
                  if (opts.signal.aborted) abort();
                });
                if (action === 'status') {
                  if (fixture.scenario === '403' || fixture.scenario === '401') return new Response('Forbidden', {status:Number(fixture.scenario),headers:{'content-type':'text/plain'}});
                  if (fixture.scenario === 'csrf_denied') return new Response(JSON.stringify({ok:false,error:'cross_origin_request'}), {status:403,headers:{'content-type':'application/json'}});
                  if (fixture.scenario === 'html_response') return new Response('<html>Gateway error</html>', {status:502,headers:{'content-type':'text/html'}});
                  if (fixture.scenario === 'invalid_json') return new Response('{broken', {headers:{'content-type':'application/json'}});
                  if (fixture.scenario === 'invalid_envelope') return new Response('{}', {headers:{'content-type':'application/json'}});
                }
                return new Response(JSON.stringify({ok:true,data:action==='status'?fixture.status:fixture.balance}), {headers:{'content-type':'application/json'}});
              };
            }""", {'scenario': scenario, 'status': STATUS, 'balance': BALANCE})
            page.add_script_tag(url=ORIGIN + 'bootstrap.js')
            page.wait_for_function("document.querySelector('#notice').textContent !== 'Loading status. Opening this page never moves funds.'")
            notice = page.locator('#notice').inner_text()
            if scenario.startswith('module_') or scenario in ('missing_model', 'wrong_module_mime'):
                assert page.evaluate('document.documentElement.dataset.treasuryBoot') == 'failed'
                assert 'failed to start' in notice, (scenario, notice)
                page.wait_for_timeout(350)
                assert page.evaluate('fixtureCalls.length') == 0, scenario
                assert page.locator('#prepare').is_disabled()
                assert page.locator('#maker-state').inner_text() == 'UI unavailable'
            else:
                assert page.evaluate('document.documentElement.dataset.treasuryBoot') == 'ready'
                assert set(page.evaluate('fixtureCalls.map(x=>x.action)')) == {'status', 'balance'}
                assert 'model.js' in assets
                if scenario in ('normal_no_uuid', 'existing_request_id', 'bad_saved_id', 'no_rng'):
                    assert page.locator('#maker-state').inner_text() == 'Quoting'
                    assert page.locator('#refill-state').inner_text() == 'Paused · blocked'
                    assert page.locator('#route-pill').inner_text() == 'Direct · inherited'
                if scenario == 'normal_no_uuid':
                    assert page.evaluate('typeof crypto.randomUUID') == 'undefined'
                    assert page.evaluate('typeof crypto.getRandomValues') == 'function'
                elif scenario == 'no_rng':
                    assert 'Secure randomness is unavailable' in notice
                    assert page.locator('#new-allocation').is_disabled()
                elif scenario == 'bad_saved_id':
                    assert 'saved allocation request ID is invalid' in notice
                    assert page.locator('#new-allocation').is_disabled()
                    assert page.evaluate('fixtureSaved') == 'invalid value with spaces'
                elif scenario == 'existing_request_id':
                    assert page.evaluate('fixtureSaved') == 'reviewed-existing-request-001'
                else:
                    assert page.locator('#maker-state').inner_text() == 'Status unavailable'
                    expected = {'403':'HTTP 403', '401':'HTTP 401', 'csrf_denied':'cross_origin_request', 'html_response':'HTTP 502',
                                'invalid_json':'invalid JSON', 'invalid_envelope':'invalid treasury response',
                                'read_timeout':'timed out'}[scenario]
                    assert expected in notice, (scenario, notice)
                assert page.locator('#confirm').is_disabled()
                assert all(c['action'] in ('status','balance') for c in page.evaluate('fixtureCalls'))
            assert not errors, (scenario, errors)
            print('PASS:', scenario)
            context.close()
        browser.close()
    print('15 offline startup/failure scenarios passed; no live wallet, session, exchange or funds actions.')

if __name__ == '__main__':
    run()
