#!/usr/bin/env python3
"""Exercise the dashboard with production templates and JS and simulated accounts."""
import argparse
import re
from urllib.parse import urlsplit

from playwright.sync_api import sync_playwright
from bdd_composer_browser_test import APP, build_preview


FIXTURE = r"""
const address = 'ak_' + '1'.repeat(45);
const other = 'ak_' + '2'.repeat(45);
const account = (addr, mode = 'custodial') => ({
  authenticated:true, mode, address:addr, access_token:'ds1.'+'a'.repeat(64),
  expires_at:Math.floor(Date.now()/1000) + 3600,
  capabilities:{nwc:mode==='custodial',transfer:mode==='custodial'}
});
const snapshot = {
  address, status:'ok', damage_raw:'1', damage_decimals:8, ae_raw:'123456789012345678901',
  balance_msat_raw:'1001', sats:1, sats_available:true, session_count:1, updated_at_ms:Date.now(),
  sessions:[{client_pubkey:'clientA',balance_msat:'1001',events:[]}]
};
const reads = [], unexpected = [];
const nodeReads = [];
let nodeResponse = {ok:true, public_key:other, damage_raw:'1', ae_raw:null,
    btc_balance:{onchain_msat:0,channel_msat:1001,total_msat:1001}};
let next = snapshot;
let release;
window.fetch = async (url, options = {}) => {
  const path = new URL(url, location.href);
  if (path.pathname === '/accounts/session') return Response.json(account(address));
  if (path.pathname === '/samples/features/index.json') return Response.json([]);
  if (path.pathname === '/ecai/eval/settings') return Response.json({}, {status:503});
  if (path.pathname === '/api/version') return Response.json({ok:true,version:{}});
  if (path.pathname === '/api/node/balances') {
    nodeReads.push(path.search);
    if (path.searchParams.has('status_only')) return Response.json({ok:true,public_key:other});
    if (!nodeResponse) return Response.json({}, {status:503});
    return Response.json(nodeResponse);
  }
  if (path.pathname !== '/accounts/balance') {
    unexpected.push(path.pathname);
    throw Error('Unexpected fetch');
  }
  reads.push({query:path.search,cache:options.cache,credentials:options.credentials});
  if (next === 'hold') return new Promise(resolve => { release = value => resolve(Response.json(value)); });
  if (next === 'slow-body') return {ok:true,json:() => new Promise((resolve, reject) => {
    options.signal.addEventListener('abort', () => reject(options.signal.reason));
  })};
  if (typeof next === 'number') return Response.json({}, {status:next});
  return Response.json(next);
};
"""


def run(chromium):
    js = APP / 'priv/static/js'
    shell = re.sub(r'<script\b[^>]*>.*?</script>', '', build_preview(), flags=re.S)
    classic = ['qrcode.min', 'tabby.polyfills.min', 'micromodal.min', 'balances']
    modules = ['wallet-switcher', 'wallet-dashboard', 'dashboard-navigation', 'main', 'settings']
    tags = ''.join(f'<script type="{("text/javascript" if name in classic else "module")}" src="/static/js/{name}.js"></script>'
                   for name in classic + modules)
    shell = shell.replace('</body>', '<script>' + FIXTURE + '</script>' + tags + '</body>')

    def serve(route):
        path = urlsplit(route.request.url).path
        if path == '/':
            return route.fulfill(content_type='text/html', body=shell)
        if path.startswith('/static/js/') and (js / path.split('/')[-1]).is_file():
            return route.fulfill(content_type='text/javascript', path=js / path.split('/')[-1])
        route.abort()

    with sync_playwright() as playwright:
        browser = playwright.chromium.launch(executable_path=chromium, headless=True)
        page = browser.new_page(viewport={'width': 1440, 'height': 950}, reduced_motion='reduce')
        errors = []
        page.on('pageerror', lambda error: errors.append(str(error)))
        page.set_default_timeout(4000)
        page.route('**/*', serve)
        page.clock.install()
        page.goto('https://wallet.test/#wallet-tab')
        evaluate, wait = page.evaluate, page.wait_for_function
        text = lambda selector: page.locator(selector).text_content()
        wait("document.querySelector('#account-wallet-status').textContent === 'current'")
        assert evaluate('reads') == [dict(query='?include_sessions=true', cache='no-store', credentials='include')]
        for name, key, number, unit in [
            ('damage', 'balanceAmount', '0.00000001', 'DAMAGE'),
            ('ae', 'aeBalance', '123.456789012345678901', 'AE'),
            ('sats', 'satsBalance', '1.001', 'sat')
        ]:
            assert text('#' + key) == text('[data-wallet-balance="' + name + '"]') == number
            assert text('#account-balance-' + name) == number + ' ' + unit
        assert '1.001 sats' in text('#wallet-connections')
        print('PASS one initial read with exact DAMAGE, AE and msats in all views')

        for width in (1440, 980, 390, 320):
            page.set_viewport_size({'width': width, 'height': 900})
            assert page.locator('#balanceRefreshBtn').is_visible()
            assert evaluate("document.querySelector('#wallet-page-refresh').getBoundingClientRect().top >= "
                            "document.querySelector('.dashboard-topbar').getBoundingClientRect().bottom")
            assert evaluate("document.querySelector('#balanceAmount').scrollWidth <= "
                            "document.querySelector('#balanceAmount').clientWidth + 1")
            assert evaluate("""[...document.querySelectorAll('[data-wallet-balance]')].every(
              el => el.scrollWidth <= el.clientWidth + 1 && el.getBoundingClientRect().right <= innerWidth)""")
            assert evaluate("document.querySelector('#balanceRefreshBtn').getBoundingClientRect().right <= innerWidth")
        page.set_viewport_size({'width': 1440, 'height': 950})
        print('PASS readable cards and accessible refresh from 320 to 1440 pixels')

        evaluate("next='hold'")
        page.click('#balanceRefreshBtn')
        evaluate("void refreshDashboardBalances(); void updateWalletSummary()")
        assert evaluate("reads.length === 2 && reads[1].query.includes('refresh=true')")
        assert page.locator('#wallet-page-refresh').is_disabled()
        assert text('#balanceAmount') == '0.00000001'
        evaluate("""document.dispatchEvent(new Event('balance:refresh'));
          document.dispatchEvent(new Event('balance:refresh'));
          next={...snapshot,damage_raw:'200000000'};release({...snapshot,damage_raw:'999'});""")
        wait("document.querySelector('#balanceAmount').textContent === '2'")
        assert evaluate("reads.length === 3 && reads.at(-1).query.includes('refresh=true')")
        assert page.locator('#wallet-page-refresh').is_enabled()
        print('PASS simultaneous refreshes coalesce and settlement gets one follow-up')

        evaluate("next=503")
        page.click('#wallet-page-refresh')
        wait("document.querySelector('#balanceDiv').dataset.state === 'stale'")
        assert text('#balanceAmount') == '2' and 'last known' in text('#wallet-balance-status')
        result = evaluate("next='slow-body'; updateDashboardBalances({force:true,timeoutMs:30})")
        assert result['error']['type'] == 'timeout' and page.locator('#balanceRefreshBtn').is_enabled()
        evaluate("""next={...snapshot,damage_raw:'0',ae_raw:'1',sats_available:false,
            balance_msat_raw:null,sessions:undefined,session_count:undefined}; refreshDashboardBalances()""")
        assert text('#balanceAmount') == '0' and text('#aeBalance') == '0.000000000000000001'
        assert text('#satsBalance') == 'Unavailable' and 'unavailable' in text('#wallet-connections')
        assert text('#account-wallet-status') == 'partial'
        print('PASS timeout, stale retention, recovery and partial sources distinct from zero')

        evaluate("next={...snapshot,stale:true}; refreshDashboardBalances()")
        assert text('#account-wallet-status') == 'stale'
        evaluate("next=snapshot")
        wait("document.querySelector('#account-wallet-status').textContent === 'current'")
        assert evaluate("reads.at(-1).query.includes('refresh=true')")
        evaluate("next=401; refreshDashboardBalances()")
        assert text('#balanceAmount') == 'Unavailable' and 'clientA' not in text('#wallet-connections')
        print('PASS invalidated reads refresh once and authorization failures clear all amounts')

        evaluate("""next='hold'; void refreshDashboardBalances();
          next={...snapshot,address:other,damage_raw:'700000000',sats_available:false,
            balance_msat_raw:null,session_count:undefined,sessions:undefined};
          TokenManager.acceptSession(account(other,'wallet')); release(snapshot);""")
        wait("document.querySelector('#balanceAmount').textContent === '7'")
        assert 'include_sessions' not in evaluate('reads.at(-1).query')
        assert text('#satsBalance') == 'Unavailable' and 'clientA' not in text('#wallet-connections')
        assert text('#balanceAddress') != '—' and page.get_attribute('#balanceAddress', 'title') == 'ak_' + '2'*45
        evaluate("next=snapshot; refreshDashboardBalances()")
        assert text('#balanceAmount') == 'Unavailable'
        evaluate("next='hold'; void refreshDashboardBalances(); TokenManager.logout(); release(snapshot)")
        assert text('#balanceAmount') == text('#aeBalance') == text('#satsBalance') == '—'
        assert page.get_attribute('#balanceAddress', 'data-pubkey') is None
        assert page.locator('#qrcode-damage').inner_html() == ''
        print('PASS account switch, wrong-owner response, restricted session and logout')

        evaluate("""dashboardNavigation.navigate('settings-tab'); reads.length=0;
          next={...snapshot,sessions:undefined}; TokenManager.acceptSession(account(address));""")
        wait("document.querySelector('#account-wallet-status').textContent === 'current'")
        assert evaluate("reads.length === 1 && reads[0].query === ''")
        page.click('#account-settings-refresh')
        assert evaluate("reads.length === 2 && reads[1].query === '?refresh=true'")
        evaluate("next=snapshot; dashboardNavigation.navigate('wallet-tab')")
        wait("document.querySelector('#wallet-connections').textContent.includes('clientA')")
        assert evaluate("reads.length === 3 && reads[2].query === '?include_sessions=true'")
        print('PASS settings refresh bypasses the cache and history loads only on wallet entry')

        evaluate("reads.length=0; next={...snapshot,damage_raw:'300000000'}")
        page.clock.fast_forward(31000)
        wait("document.querySelector('#balanceAmount').textContent === '3'")
        assert evaluate("reads.length === 1")
        evaluate("Object.defineProperty(document,'hidden',{configurable:true,value:true})")
        page.clock.fast_forward(31000)
        assert evaluate("reads.length === 1")
        evaluate("""delete document.hidden; next={...snapshot,damage_raw:'400000000'};
          document.dispatchEvent(new Event('visibilitychange'));""")
        wait("document.querySelector('#balanceAmount').textContent === '4'")
        evaluate("dashboardNavigation.navigate('execution-tab')")
        page.clock.fast_forward(31000)
        assert evaluate("reads.length === 2")
        print('PASS periodic refresh runs only on the visible Wallet panel and resumes on return')

        assert evaluate("nodeReads.length > 0 && nodeReads.every(q => q === '?status_only=true')"), errors
        page.click('#open-node-wallet-btn')
        wait("document.querySelector('#node-wallet-modal').getAttribute('aria-hidden') === 'false'")
        assert text('#node-wallet-damage-balance') == '0.00000001'
        assert text('#node-wallet-ae-balance') == 'Unavailable'
        assert text('#node-wallet-btc-onchain') == '0 sats' and text('#node-wallet-btc-total') == '1.001 sats'
        evaluate('nodeResponse=null')
        page.click('#node-wallet-modal-refresh')
        wait("document.querySelector('#node-wallet-modal-status').textContent.includes('last known')")
        assert text('#node-wallet-btc-total') == '1.001 sats'
        assert evaluate("nodeReads.slice(-2)") == ['', '?refresh=true']
        assert evaluate('unexpected') == [] and not errors, (evaluate('unexpected'), errors)
        print('PASS node status skips asset reads until the dialog opens and refresh failures are labelled')
        browser.close()


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--chromium', default='/usr/bin/chromium')
    run(parser.parse_args().chromium)
