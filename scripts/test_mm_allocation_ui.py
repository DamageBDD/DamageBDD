#!/usr/bin/env python3
"""Offline Chromium tests with synthetic data. All API requests are intercepted.
No actual exchange, wallet, account session, journal or transaction is accessed.
Loads the unmodified module graph. Native browser crypto is not polyfilled.
"""
import copy
import json
import os
import re
import shutil
import time
from pathlib import Path
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parents[1]
UI = ROOT / 'apps/damage/priv/ui/treasury-allocation'
def run():
    calls, errors = [], []
    current = {'state': 'idle'}
    forbidden = False
    wallet_state = 'ready'
    zero_capacity = False
    fail_confirm = False
    fake_address = 'bc1qsyntheticfixtureonlynotarealaddress'
    now = int(time.time() * 1000)
    base_balance = {
        'state': 'ready', 'allocation_eligible': True, 'wallet': 'cln_onchain', 'network': 'bitcoin',
        'height': 925000, 'observed_ms': now, 'age_ms': 1000, 'max_age_ms': 60000,
        'reason': 'none', 'refreshing': False,
        'onchain': {'total_sats': '675000', 'confirmed_unreserved_sats': '600000',
                    'confirmed_reserved_sats': '25000', 'pending_sats': '50000',
                    'output_count': 4, 'eligible_output_count': 2},
        'lightning': {'state': 'reported', 'local_msat': '3401234567', 'local_sats': '3401234',
                      'channel_count': 4, 'connected_channels': 3, 'allocation_eligible': False},
        'capacity': {'input_capacity_sats': '500000', 'percentage_base_sats': '499000',
                     'reserve_sats': '100000', 'max_fee_sats': '1000', 'reason': 'none'}
    }
    preview = {'mode': 'preview_only', 'exchange_uid': '12345678', 'address': fake_address,
               'amount_sats': 250000, 'max_fee_sats': 1000, 'reserve_sats': 100000,
               'fee_sats': None, 'input_capacity_sats': 500000, 'percentage_base_sats': 499000}
    def request(action, body, method, headers):
        nonlocal current
        calls.append((action, body, method, headers))
        status = 200
        if forbidden:
            status, result = 403, {'ok': False, 'error': 'node_admin_required'}
        elif action == 'status':
            result = {'ok': True, 'data': {'topup': current,
                'btc_refill': {'state': 'blocked', 'enabled': False, 'cleanup': 'pending',
                    'reason': 'awaiting_terminal_order_confirmation', 'pending_orders': [{'submission': 'not_recorded'}]},
                'damage_maker': {'state': 'quoting', 'enabled': True, 'active_orders': 3, 'failures': 0},
                'monitor': {'running': True, 'busy': False, 'last_error': 'none', 'last_check_ms': now},
                'network_route': {'effective': 'direct', 'source': 'inherited'},
                'scope': 'node_treasury', 'observed_ms': now}}
        elif action == 'balance':
            b = copy.deepcopy(base_balance)
            b.update(state=wallet_state, allocation_eligible=wallet_state == 'ready')
            if wallet_state == 'unavailable':
                b = {'state': 'unavailable', 'allocation_eligible': False, 'reason': 'node_balance_read_failed'}
            else:
                b['capacity']['reserve_sats'] = body['reserve_sats']
                b['capacity']['max_fee_sats'] = body['max_fee_sats']
                if zero_capacity:
                    b['capacity'].update(input_capacity_sats='0', percentage_base_sats='0', reason='reserve_or_output_layout')
                else:
                    b['capacity']['percentage_base_sats'] = str(max(0, 500000 - int(body['max_fee_sats'])))
            result = {'ok': True, 'data': b}
        elif action == 'preview':
            result = {'ok': True, 'data': dict(preview, address=fake_address)}
        elif action == 'prepare':
            current = dict(preview, state='prepared', id='a' * 32, request_id=body['request_id'],
                approval_hash='b' * 64, address=fake_address, fee_sats=400,
                expires_ms=int(time.time() * 1000) + 600000, allocation=copy.deepcopy(preview))
            result = {'ok': True, 'data': current}
        elif action == 'confirm':
            assert body['approved'] is True
            current = dict(current, state='broadcast_unknown' if fail_confirm else 'awaiting_exchange_deposit', txid='c' * 64)
            if fail_confirm:
                status, result = 422, {'ok': False, 'error': 'timeout', 'topup': current}
            else:
                result = {'ok': True, 'data': current}
        elif action == 'refresh':
            current = dict(current, state='credited'); result = {'ok': True, 'data': current}
        elif action == 'discard':
            current = dict(current, state='discarded'); result = {'ok': True, 'data': current}
        else:
            raise AssertionError(f'Unexpected API action: {action}')
        return {'status': status, 'result': result}

    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True, executable_path=os.environ.get('CHROMIUM') or shutil.which('chromium'))
        page = browser.new_page(viewport={'width': 1440, 'height': 1100})
        page.expose_function('fixtureRequest', request)
        page.on('pageerror', lambda e: errors.append(str(e)))
        page.on('console', lambda m: errors.append(m.text) if m.type == 'error' and 'Content Security Policy' in m.text else None)
        def asset(route):
            name = route.request.url.rsplit('/', 1)[-1]
            assert name in ('bootstrap.js', 'app.js', 'model.js'), name
            route.fulfill(status=200, body=(UI / name).read_bytes(),
                          headers={'content-type': 'text/javascript',
                                   'access-control-allow-origin': '*'})
        # Only local fixture bytes are served. The opaque about:blank origin
        # needs CORS for module loading; production remains same-origin.
        page.route('http://treasury.test/dashboard/node/allocation/*', asset)
        def load():
            page.goto('about:blank')
            html = (UI / 'index.html').read_text()
            html = re.sub(r'<link[^>]*>', '', html)
            html = re.sub(r'<script.*?</script>', '', html, flags=re.S)
            page.set_content(html)
            page.add_style_tag(content=(UI / 'styles.css').read_text())
            page.add_script_tag(content="""
                window.fetch = async (url, opts = {}) => {
                    const headers = Object.fromEntries(Object.entries(opts.headers || {}).map(([k,v]) => [k.toLowerCase(),v]));
                    const r = await window.fixtureRequest(url.split('/').pop(), opts.body ? JSON.parse(opts.body) : null, opts.method || 'GET', headers);
                    return new Response(JSON.stringify(r.result), {status: r.status, headers: {'content-type':'application/json'}});
                };
            """)
            page.add_script_tag(url='http://treasury.test/dashboard/node/allocation/bootstrap.js')
            page.wait_for_function("document.querySelector('#notice').textContent !== 'Loading status. Opening this page never moves funds.'")
        def amount(value='250000'):
            page.locator('#amount').fill(value)
            page.wait_for_selector('#preview:enabled')
        def preview_click():
            page.locator('#preview').click(); page.wait_for_selector('#prepare:enabled')
        load()
        page.wait_for_function("document.querySelector('#node-btc').textContent === '0.00675000'")
        assert all(c[0] in ('balance', 'status') for c in calls), calls
        assert page.locator('#refill-state').inner_text() == 'Paused · blocked'
        assert page.locator('#risk-banner').is_visible()
        assert page.locator('#route-pill').inner_text() == 'Direct · inherited'
        assert page.locator('#allocatable-sats').inner_text() == '499,000 sats'
        assert page.locator('#lightning-sats').inner_text() == '3,401,234 sats*'
        assert page.locator('#prepare').is_disabled() and page.locator('#confirm').is_disabled()
        # Presets and slider are local only; Lightning must not enter sizing.
        page.locator('[data-percent="10"]').click()
        assert page.locator('#amount').input_value() == '10'
        assert page.locator('#draft-transfer').inner_text() == '49,900 sats'
        assert not any(c[0] in ('preview', 'prepare', 'confirm') for c in calls)
        page.locator('#allocation-range').fill('125')
        assert page.locator('#amount').input_value() == '12.5'
        assert page.locator('#draft-transfer').inner_text() == '62,375 sats'
        page.locator('[data-unit="btc"]').click()
        assert page.locator('#amount').input_value() == ''
        amount('0.0025'); preview_click()
        assert [c[1] for c in calls if c[0] == 'preview'][-1]['amount'] == '0.0025'
        # Editing limits invalidates a verified preview and awaits new capacity.
        page.locator('#reserve-sats').fill('150000')
        assert page.locator('#prepare').is_disabled()
        page.wait_for_selector('#preview:enabled')
        page.locator('#reserve-sats').fill('100000'); page.wait_for_selector('#preview:enabled')
        preview_click()
        page.locator('#prepare').click(); page.wait_for_selector('#approval-area:not([hidden])')
        assert page.locator('#confirm').is_disabled() and page.locator('#amount').is_disabled()
        assert '400 sats' in page.locator('#review-details').inner_text()
        first_id = current['request_id']
        # Reload is recovery, never replay/approval.
        load(); page.wait_for_selector('#approval-area:not([hidden])')
        assert not page.locator('#approved').is_checked()
        assert not any(c[0] == 'confirm' for c in calls)
        assert 'b'*64 not in page.locator('#diagnostics').inner_text()
        page.locator('#approved').check()
        page.evaluate("document.querySelector('#confirm').click(); document.querySelector('#confirm').click();")
        page.wait_for_function("document.querySelector('#deposit-state').textContent === 'awaiting exchange deposit'")
        assert sum(c[0] == 'confirm' for c in calls) == 1
        page.wait_for_selector('#check-credit:enabled'); page.locator('#check-credit').click()
        page.wait_for_function("document.querySelector('#deposit-state').textContent === 'credited'")
        page.wait_for_selector('#new-allocation:enabled'); page.locator('#new-allocation').click()
        page.locator('[data-unit="sats"]').click(); amount(); preview_click()
        assert [c[1] for c in calls if c[0] == 'preview'][-1]['request_id'] != first_id
        # Output is text, not HTML.
        fake_address = '<img src=x onerror="window.injected=true">'
        preview_click()
        assert page.locator('#destination-address img').count() == 0
        assert page.evaluate('window.injected === undefined')
        fake_address = 'bc1qsyntheticfixtureonlynotarealaddress'
        page.locator('#prepare').click(); page.wait_for_selector('#approval-area:not([hidden])')
        # Expired prepared operation cannot be approved.
        current['expires_ms'] = int(time.time()*1000) - 1000
        load(); page.wait_for_selector('#approval-area:not([hidden])')
        assert page.locator('#approved').is_disabled() and page.locator('#confirm').is_disabled()
        current['expires_ms'] = int(time.time()*1000) + 600000
        load(); page.wait_for_selector('#approved:enabled')
        fail_confirm = True
        page.locator('#approved').check(); page.locator('#confirm').click()
        page.wait_for_function("document.querySelector('#deposit-state').textContent === 'broadcast unknown'")
        before = sum(c[0] == 'confirm' for c in calls)
        load(); page.wait_for_function("document.querySelector('#deposit-state').textContent === 'broadcast unknown'")
        assert page.locator('#new-allocation').is_disabled()
        assert sum(c[0] == 'confirm' for c in calls) == before
        # Stale/failed funds never become fake zero or usable capacity.
        current = {'state': 'idle'}; wallet_state = 'stale'
        load(); page.wait_for_function("document.querySelector('#balance-health').dataset.tone === 'warning'")
        page.locator('#amount').fill('250000')
        assert page.locator('#preview').is_disabled()
        wallet_state = 'unavailable'
        load(); page.wait_for_function("document.querySelector('#node-sats').textContent.includes('unavailable')")
        assert page.locator('#node-btc').inner_text() == '—'
        assert page.locator('#preview').is_disabled()
        wallet_state = 'ready'; zero_capacity = True
        load(); page.wait_for_function("document.querySelector('#allocatable-sats').textContent === '0 sats'")
        page.locator('#amount').fill('250000')
        assert page.locator('#preview').is_disabled() and page.locator('#allocation-range').is_disabled()
        zero_capacity = False; forbidden = True
        load(); page.wait_for_function("document.querySelector('#notice').textContent.includes('node_admin_required')")
        assert page.locator('#preview').is_disabled() and page.locator('#confirm').is_disabled()
        forbidden = False
        load(); page.wait_for_function("document.querySelector('#node-btc').textContent === '0.00675000'")
        amount(); preview_click()
        for action, body, method, headers in calls:
            if action != 'status':
                assert method == 'POST'
                assert headers['x-damage-settings-action'] == '1'
            assert action not in ('enable', 'send', 'reset')
        # All screenshots explicitly marked as synthetic fixtures.
        page.evaluate("document.querySelector('footer').prepend('SYNTHETIC FIXTURE — NOT YOUR WALLET BALANCE · ')")
        page.screenshot(path=str(ROOT / 'dashboard-desktop-synthetic.png'), full_page=True)
        page.set_viewport_size({'width': 390, 'height': 844})
        page.wait_for_timeout(200)
        assert page.evaluate('document.documentElement.scrollWidth <= window.innerWidth')
        page.screenshot(path=str(ROOT / 'dashboard-mobile-synthetic.png'), full_page=True)
        assert not errors, errors
        browser.close()
        print('PASS: visual controls, exact units, fresh balance guards, blocked-order banner, inherited direct route,')
        print('      preview invalidation, explicit approval, expiry, duplicate prevention, reload recovery,')
        print('      unknown outcomes, XSS-safe text, authorization, CSRF headers and mobile layout.')
        print('      All API responses mocked. No exchange requests, reservations or transfers.')

if __name__ == '__main__':
    run()
