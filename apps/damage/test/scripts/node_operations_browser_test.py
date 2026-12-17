"""Offline Chromium checks. Run with Python Playwright and Chromium on PATH."""
from copy import deepcopy
from pathlib import Path
import argparse
import json
import re
import shutil
from playwright.sync_api import sync_playwright
from bdd_composer_browser_test import APP, render_template

ROOT = 'https://node.invalid'
ENDPOINT = ROOT + '/api/node_admin/operations'
NOW = 1797481704000


def shell(admin):
    folder = APP / 'priv/templates/ui/dashboard'
    context = dict(authenticated=True, node_admin=admin, brand_name='DamageBDD', brand_tagline='Test fixture')
    for name in ['topbar', 'sidebar']:
        context[name] = render_template((folder / (name + '.mustache')).read_text(), context)
    html = render_template((folder / 'page_shell.mustache').read_text(), context)
    # Keep only the real navigation and operations modules. Block all external resources.
    return re.sub(r'<script\b[^>]*>.*?</script>', lambda m: m[0] if any(
        k in m[0] for k in ['dashboard-navigation.js', 'node-operations.js']) else '', html, flags=re.S)


def fixture():
    data = dict(schema=1, observed_at_ms=NOW, instance='b' * 32,
                release=dict(version='1.7.10', git_sha='76b1efa20c' * 4, build_env='fixture', runtime_modified=False),
                history_limit=288, history_interval_ms=300000,
                listener=dict(health='degraded', subscribed=1, required=2, configured=3, relays=[
                    dict(url='wss://one.example', state='subscribed', subscribed_at_ms=NOW-550000,
                         replies=dict(queued=12, accepted=9, rejected=1, pending=2, unconfirmed=0, send_failed=1)),
                    dict(url='wss://two.example', state='cooldown', attempts=5, retry_after_ms=90000, replies=None),
                    dict(url='wss://three.example', state='pending')]),
                wallet=dict(gate='staged', spending_enabled=False, delivery='unverified', methods=['get_info']),
                price=dict(status='fresh', interval_ms=600000, max_age_ms=1200000, price_updated_ms=NOW-620000,
                           price_age_ms=620000, last_attempt_ms=NOW-20000, last_failure_ms=NOW-19800,
                           last_success_ms=NOW-620000, refreshing=False,
                           history=[dict(outcome='failure', started_ms=NOW-20000, finished_ms=NOW-19800),
                                    dict(outcome='success', started_ms=NOW-621000, finished_ms=NOW-620000)]),
                references=dict(registration_tx='th_'+'b'*50), history=[],
                metrics=dict(available=True, challenges=13, payments=4, received_msat=848000, redemptions=4,
                             routes={}, runs=dict(ok=5, notok=1, error=0), steps=dict(success=67, fail=1, error=0, notfound=0)))
    for key, challenges, responses in [('execute_feature', 8, 6), ('other', 5, 18), ('nwc_mint', 0, 0), ('metrics', 0, 31)]:
        data['metrics']['routes'][key] = dict(challenges=challenges, http_402=challenges, http_200=responses,
                                               http_400=0, http_503=1 if key == 'nwc_mint' else 0)
    earlier = deepcopy(data['metrics'])
    earlier['routes']['other']['challenges'] = earlier['routes']['other']['http_402'] = 0
    earlier['routes']['execute_feature']['http_200'] = 5
    earlier['challenges'] = 8
    data['history'].append(dict(observed_at_ms=NOW-300000, health='healthy', subscribed=2, required=2,
                                relays=['wss://one.example','wss://two.example'], metrics=earlier, price_updated_ms=NOW-620000))
    return data


def run(chromium, out):
    assert 'node-operations' not in shell(False)
    data, calls, errors = fixture(), [], []
    status = 200

    def mock(route):
        url = route.request.url.split('?')[0]
        if url == ROOT + '/':
            return route.fulfill(content_type='text/html', body=shell(True))
        if url == ENDPOINT:
            calls.append(route.request.method)
            return route.fulfill(status=status, json=data)
        if url.startswith(ROOT+'/static/') and url.endswith(('.css', '.js')):
            path = APP / 'priv' / url.removeprefix(ROOT+'/')
            if path.is_file():
                return route.fulfill(path=path)
        return route.abort()

    with sync_playwright() as p:
        browser = p.chromium.launch(executable_path=chromium)
        page = browser.new_page(viewport={'width': 1440, 'height': 1040}, reduced_motion='reduce')
        page.on('pageerror', lambda error: errors.append(str(error)))
        page.route('**/*', mock)
        page.set_default_timeout(4000)
        page.goto(ROOT)
        assert calls == []
        page.locator('#dashboard-link-node-operations').click()
        result = page.locator('#ops-observations')
        result.locator('table').wait_for()
        assert calls == ['GET']
        assert all(label in result.inner_text() for label in ['Degraded','1 subscribed','2 required','Staged',
                                                             '848,000','10m 20s', 'Client delivery is unverified',
                                                             'latest refresh failed', 'Fresh'])
        download = page.locator('#ops-download')
        with page.expect_download() as file:
            download.click()
        exported = json.loads(file.value.path().read_text())
        assert exported == data
        assert exported['listener']['relays'][0]['replies'] == data['listener']['relays'][0]['replies']
        result.get_by_text('NIP-47 reply acknowledgements').click()
        assert result.locator('.ops-acks dd').all_inner_texts() == ['12', '9', '1', '2', '0', '1']
        assert 'Relay acceptance cannot prove' in result.inner_text()
        result.get_by_text('Refresh history (2)').click()
        if out:
            page.locator('.ops-heading .workspace-eyebrow').evaluate(
                "(e) => {e.textContent = 'DEMO DATA  ·  OPERATOR SNAPSHOT'; e.style.color = 'var(--ws-accent)'}")
        for width in [1440, 980, 390, 320]:
            page.set_viewport_size(dict(width=width, height=1660 if width == 1440 else 900))
            assert page.locator('#node-operations-tab').evaluate('(e) => e.scrollWidth <= e.clientWidth')
            assert page.locator('.ops-scroll').evaluate('(e) => e.scrollWidth <= e.clientWidth')
            cards = result.locator('.ops-grid section')
            assert (cards.nth(0).bounding_box()['y'] == cards.nth(1).bounding_box()['y']) == (width == 1440)
            if out:
                out.mkdir(exist_ok=True, parents=True)
                page.screenshot(path=str(out / f'operations-{width}.png'), full_page=True)
        result.locator('select').select_option('0')
        assert result.locator('.ops-totals dd').all_inner_texts() == ['5', '0', '0', '0']
        assert result.locator('tbody tr').first.locator('td').all_inner_texts()[:3] == ['0', '0', '1']
        assert calls == ['GET']

        data['metrics'].update(available=False, payments=None, redemptions=1)
        data['listener']['relays'][0]['url'] = '<img src=x onerror=alert(1)>'
        data['listener']['relays'][0]['replies'] = None
        data['listener']['wallet_secret'] = 'fixture'
        page.locator('#ops-refresh').click()
        result.get_by_text('Some counters are unavailable.').wait_for()
        assert result.locator('img').count() == 0
        result.get_by_text('NIP-47 reply acknowledgements').click()
        assert 'No active subscription has reply counts.' in result.inner_text()
        result.locator('select').select_option('0')
        assert result.locator('.ops-totals dd').all_inner_texts() == ['5', '—', '0', 'Reset']
        with page.expect_download() as file:
            download.click()
        assert 'wallet_secret' not in file.value.path().read_text()
        page.evaluate("document.dispatchEvent(new CustomEvent('auth:changed', {detail:{authenticated:false}}))")
        assert not result.inner_text() and download.is_disabled()

        for status in [403, 503, 200]:
            data['schema'] = 42
            page.locator('#ops-refresh').click()
            page.locator('#ops-status[data-tone=error]').wait_for()
            assert not result.inner_text() and download.is_disabled()
        assert page.evaluate("window.dashboardNavigation.navigate('execution-tab')")
        assert calls == ['GET'] * 5 and not errors, (calls, errors)
        browser.close()
        print('PASS admin markup, lazy GET, mixed relay health, comparison, sanitized download, mobile layout and error handling')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--chromium', default=shutil.which('chromium'))
    parser.add_argument('--out', type=Path)
    options = parser.parse_args()
    run(options.chromium, options.out)
