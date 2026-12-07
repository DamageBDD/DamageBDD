#!/usr/bin/env python3
"""Mocked Chromium regressions for CLN fee permissions and read-only discovery.
No live CLN connection, secret access, or fund movement. Storage is a fixture shim.
"""
import argparse
import copy
import json
from pathlib import Path
from playwright.sync_api import sync_playwright
from node_wallet_channels_browser_test import fixture_html, BASE, PEER


def run(out, chromium):
    out.mkdir(parents=True, exist_ok=True)
    checks, errors = [], []
    def passed(name):
        checks.append(name)
        print('PASS', name, flush=True)
    summary = copy.deepcopy(BASE)
    summary.update(wallet_state='degraded', status_label='Degraded')
    summary['node']['num_peers'] = 0
    summary['fee_estimates'] = None
    summary['sources']['feerates'] = {'ok':False,'kind':'rpc','error':{
        'message':'Not permitted: method does not start with list AND method does not start with get AND method is not equal to summary',
        'response':{'code':1502,'data':None,'message':'Not permitted'}}}
    summary['capabilities']['reason'] = 'Some CLN read sources are unavailable. Review source health before sending.'
    with sync_playwright() as p:
        browser = p.chromium.launch(executable_path=chromium, headless=True, args=['--no-sandbox'])
        page = browser.new_page(viewport={'width':1440,'height':1050})
        page.set_default_timeout(7000)
        page.on('pageerror', lambda error: errors.append(str(error)))
        shim = """<script>(function(){const store={};
        Object.defineProperty(window,'sessionStorage',{value:{getItem:k=>store[k]??null,setItem:(k,v)=>{store[k]=String(v)},removeItem:k=>{delete store[k]}}});
        if(!crypto.randomUUID) Object.defineProperty(crypto,'randomUUID',{value:()=>Array.from(crypto.getRandomValues(new Uint8Array(16)),n=>n.toString(16).padStart(2,'0')).join('')});
        window.location.hash='node-wallet-admin-tab';})();</script>"""
        page.set_content(fixture_html().replace('<head>', '<head>'+shim), wait_until='load')
        page.wait_for_function("document.getElementById('node-wallet-state-label').textContent==='Ready'")
        page.evaluate("s=>{window.__summary=s;document.dispatchEvent(new CustomEvent('damage:walletrefresh'))}", summary)
        page.wait_for_function("document.getElementById('node-wallet-notice').textContent.includes('feerates (1502)')")
        assert '39,969' in page.locator('#node-wallet-onchain-spendable').inner_text()
        assert page.locator('#node-wallet-lightning-spendable').inner_text() == '0 sats'
        assert page.locator('#node-wallet-state-label').inner_text() == 'Degraded'
        passed('feerates denial is explicit without hiding degradation or invalidating observed balances')
        page.locator('[data-node-wallet-tab="inspect"]').click()
        card = page.locator('#node-wallet-source-health article').filter(has_text='feerates')
        assert 'Not permitted' in card.inner_text()
        assert '[object Object]' not in card.inner_text()
        card.locator('summary').click()
        assert 'cannot broaden' in card.inner_text()
        assert 'cln_readonly_rune' in card.inner_text()
        passed('Inspect renders nested RPC messages and an actionable rune remedy')
        page.locator('[data-node-wallet-tab="channels"]').click()
        assert page.locator('#wallet-channel-amount').input_value() == ''
        assert page.locator('#wallet-channel-peer').input_value() == ''
        assert page.locator('#wallet-channel-discover').is_enabled()
        assert page.locator('#wallet-channel-preview').is_disabled()
        passed('discovery requires neither a peer nor a funding amount; funding remains gated')
        page.evaluate("""() => {
          const old = window.fetch;
          window.__readMode='empty';window.__readUrls=[];
          window.fetch=async(url,opts={})=>{
            if(!String(url).startsWith('/api/node_admin/best_peers')) return old(url,opts);
            window.__readUrls.push(String(url));
            let data={ok:true,discovery_state:'gossip_empty',best_peers:[],message:'CLN returned zero channel announcements. Connect to a known nodeid@host:port, allow gossip to arrive, then retry. No channel funding was attempted.',diagnostics:{connected_peers:0,gossip_channel_directions:0,known_nodes:1,candidate_count:0}};
            let status=200;
            if(window.__readMode==='denied') {status=503;data={ok:false,discovery_state:'unavailable',best_peers:[],message:'CLN denied listchannels (1502)',issues:[{source:'listchannels',message:'Permission denied (1502)',impact:'Cannot inspect the local gossip graph.',action:'Replace cln_readonly_rune with a newly issued restricted read rune.'}]};}
            if(window.__readMode==='ready') data={ok:true,discovery_state:'ready',message:'Discovery complete. Acceptance of small channels is unknown.',best_peers:[{node_id:window.__peer,alias:'Example <img src=x onerror=alert(1)>',network_capacity_msat:'12000000'}],diagnostics:{connected_peers:0,gossip_channel_directions:2,known_nodes:3,candidate_count:2}};
            return new Response(JSON.stringify(data),{status,headers:{'Content-Type':'application/json'}});
          };
        }""")
        page.locator('#wallet-channel-discover').click()
        page.wait_for_function("document.getElementById('wallet-channel-message').textContent.includes('zero channel announcements')")
        assert page.locator('#wallet-channel-message').get_attribute('data-tone') == 'warn'
        assert page.evaluate('window.__readUrls[0]') == '/api/node_admin/best_peers'
        assert 'Connected peers: 0' in page.locator('#wallet-peer-candidates').inner_text()
        passed('empty gossip gives bootstrap guidance and counts rather than a false green success')
        page.evaluate("window.__readMode='denied'")
        page.locator('#wallet-channel-discover').click()
        page.wait_for_function("document.getElementById('wallet-channel-message').textContent.includes('listchannels (1502)')")
        assert page.locator('#wallet-channel-message').get_attribute('data-tone') == 'bad'
        assert 'cln_readonly_rune' in page.locator('#wallet-peer-candidates').inner_text()
        passed('discovery RPC denial retains source name, code and remedy')
        page.evaluate("window.__readMode='ready'")
        page.locator('#wallet-channel-discover').click()
        page.locator('.wallet-peer-choice').wait_for()
        assert page.locator('#wallet-peer-candidates img').count() == 0
        assert 'Small-channel acceptance: unknown' in page.locator('.wallet-peer-choice').inner_text()
        assert page.evaluate("window.__channelCalls.filter(c=>c.path.endsWith('/channel/connect')||c.path.endsWith('/channel/open')).length") == 0
        passed('zero current connections do not hide persisted gossip candidates; discovery never connects or spends')
        page.locator('#wallet-channel-amount').fill('1e4')
        assert page.locator('#wallet-channel-discover').is_disabled()
        page.locator('#wallet-channel-amount').fill('')
        assert page.locator('#wallet-channel-discover').is_enabled()
        passed('optional amount still rejects malformed input rather than silently changing it')
        page.set_viewport_size({'width':390,'height':844})
        page.locator('[data-node-wallet-tab="inspect"]').click()
        assert page.evaluate('document.documentElement.scrollWidth<=window.innerWidth+1')
        passed('full permission diagnostics fit a mobile viewport')
        assert not errors, errors
        passed('no browser JavaScript exceptions')
        browser.close()
    (out/'results.json').write_text(json.dumps({'checks':checks,'count':len(checks),'errors':errors,'live_cln':False},indent=2)+'\n')

if __name__ == '__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('--out',type=Path,required=True)
    parser.add_argument('--chromium',default='/usr/bin/chromium')
    args=parser.parse_args()
    run(args.out,args.chromium)
