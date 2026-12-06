#!/usr/bin/env python3
"""Production templates/JS in Chromium, using isolated deterministic HTTP fixtures.
No live node requests or fund movements. Also produces a self-contained preview.
"""
from __future__ import annotations
import argparse
import copy
import json
import sys
from pathlib import Path
from playwright.sync_api import sync_playwright
sys.path.insert(0, str(Path(__file__).resolve().parent))
from bdd_composer_browser_test import APP, build_preview

PEER = '02' + 'ab' * 32
OTHER = '03' + 'cd' * 32
BASE = {
    'ok': True, 'wallet_state': 'ready', 'status_label': 'Ready',
    'observed_at': '2026-12-06T06:19:52Z',
    'node': {'id': '02'+'ef'*32, 'alias': 'asyncmind · fixture', 'network': 'bitcoin', 'blockheight':978980, 'num_active_channels':0},
    'warnings': [],
    'balances': {'onchain': {'source_available':True,'confirmed_spendable_sats':39969,'reserved_sats':0,'unconfirmed_sats':0,'immature_sats':0},
                 'lightning': {'source_available':True,'spendable_sats':0,'receivable_sats':0,'spendable_msat':0,'receivable_msat':0,'spendable_complete':True,'receivable_complete':True}},
    'capabilities': {'receive_onchain':True,'receive_lightning':True,'send_onchain':True,'send_lightning':False,'inspect':True},
    'sources': {'getinfo':{'ok':True,'data':{'alias':'asyncmind'}},
                'listfunds':{'ok':True,'data':{'outputs':[{'amount_msat':39969000,'status':'confirmed','reserved':False}],'channels':[]}},
                'listpeerchannels':{'ok':True,'data':{'channels':[]}},
                'feerates':{'ok':True,'data':{'perkw':{'opening':1000}}}}
}
MOCK = r"""
if(!window.location.hash) window.location.hash='node-wallet-admin-tab';
window.__channelCalls=[];
window.__mode='ok';
window.__failSummary=false;
const respond=(data,status=200)=>new Response(JSON.stringify(data),{status,headers:{'Content-Type':'application/json'}});
window.fetch=async (url,opts={})=>{
 const path=String(url).split('?')[0],body=opts.body?JSON.parse(opts.body):null;
 window.__channelCalls.push({path,body});
 if(path.endsWith('/wallet/summary')) {
   if(window.__failSummary) return respond({ok:false,message:'Source unreachable'},503);
   return respond(window.__summary);
 }
 if(path==='/api/node_admin/best_peers') {
   if(window.__mode==='discovery-error') return respond({ok:false,error:'peer_discovery_unavailable',message:'Peer discovery is unavailable. No funds moved.'},503);
   return respond({ok:true,best_peers:[{node_id:window.__peer,alias:'Small peer <img src=x onerror=alert(1)>',score:1.5,network_capacity_msat:'50000000000'}]});
 }
 if(path.endsWith('/channel/connect')) return respond({ok:true,message:'Peer connected. No channel funds have been committed.'});
 if(path.endsWith('/channel/preview')) {
   const max=window.__summary.balances.onchain.confirmed_spendable_sats-Number(body.holdback_sats)-Number(body.fee_allowance_sats);
   return respond({...body,ok:true,affordable_estimate:Number(body.amount_sats)<=max,blocking_reason:'Insufficient estimated budget',estimated_remaining_sats:39969-Number(body.amount_sats)-Number(body.fee_allowance_sats),warning:'Fee allowance is an estimate, not a fee cap. CLN enforces its own reserve and peer constraints.'});
 }
 if(path.endsWith('/channel/open')) {
   await new Promise(r=>setTimeout(r,180));
   if(window.__mode==='unknown') return respond({ok:false,state:'unknown',message:'Funding outcome unknown. Inspect channels and transactions before retrying.'},502);
   return respond({...body,ok:true,state:'pending',txid:'11'.repeat(32),node_id:window.__peer,message:'Funding transaction broadcast. Await confirmations; no automatic retry.'},202);
 }
 if(path.endsWith('/wallet/activity')) return respond({ok:true,onchain:[],outgoing_payments:[],incoming_invoices:[],sources:{}});
 return respond({ok:false,message:'Preview fixture: this operation is not enabled.'},404);
};
try { const banner=document.createElement('p'); banner.textContent='INTERACTIVE FIXTURE · No live node or funds. Example balances only.'; banner.style.cssText='font-size:11px;letter-spacing:.04em;color:#e9c879;margin:0 0 15px;'; document.querySelector('[data-node-wallet-root]')?.prepend(banner); } catch {}
"""

def fixture_html(admin=True):
    html = build_preview(node_admin=admin)
    js = (APP/'priv/static/js/node-wallet.js').read_text()
    channels = (APP/'priv/static/js/node-wallet-channels.js').read_text()
    script = f'window.__summary={json.dumps(BASE)};window.__peer={json.dumps(PEER)};'+MOCK
    safe = lambda s:s.replace('</script','<\\/script')
    return html.replace('</body>',f'<script>{safe(script)}</script><script type="module">{safe(js)}</script><script type="module">{safe(channels)}</script></body>')

def run(out:Path,chromium:str):
    out.mkdir(parents=True,exist_ok=True)
    html=fixture_html(); (out/'wallet-channels-preview.html').write_text(html)
    checks=[];errors=[]
    def passed(name): checks.append(name);print('PASS',name,flush=True)
    with sync_playwright() as p:
        browser=p.chromium.launch(executable_path=chromium,headless=True,args=['--no-sandbox'])
        context=browser.new_context(viewport={'width':1560,'height':1150},reduced_motion='reduce')
        def boot(markup, stored=None, target='node-wallet-admin-tab'):
            # This runner blocks all navigations, including localhost/file. Exercise the
            # production DOM via set_content; only session storage/UUID are fixture shims.
            result=context.new_page(); result.set_default_timeout(7000)
            result.on('pageerror',lambda error:errors.append(str(error)))
            shim = """<script>(function(){
              const store=SEED;
              Object.defineProperty(window,'sessionStorage',{value:{getItem:k=>store[k]??null,setItem:(k,v)=>{store[k]=String(v)},removeItem:k=>{delete store[k]}}});
              if(!crypto.randomUUID) Object.defineProperty(crypto,'randomUUID',{value:()=>Array.from(crypto.getRandomValues(new Uint8Array(16)),n=>n.toString(16).padStart(2,'0')).join('')});
              window.location.hash='TARGET';
            })()</script>""".replace('SEED',json.dumps(stored or {})).replace('TARGET',target)
            result.set_content(markup.replace('<head>','<head>'+shim),wait_until='load')
            return result
        page=boot(html)
        page.wait_for_function("document.getElementById('node-wallet-state-label').textContent==='Ready'")
        assert page.locator('#dashboard-link-node-channels').count()==0
        assert page.locator('#node-wallet-panel-overview').is_visible()
        assert '39,969' in page.locator('#wallet-allocation').inner_text()
        assert '0 sats' in page.locator('#wallet-liquidity').inner_text()
        passed('merged wallet overview shows owned funds separately from known-zero channel capacity')
        page.evaluate('document.activeElement?.blur();window.scrollTo(0,0)')
        page.screenshot(path=str(out/'wallet-overview.png'),full_page=True)
        page.locator('[data-node-wallet-tab="channels"]').click()
        assert 'No channels yet' in page.locator('#wallet-channel-list').inner_text()
        assert '13,969' in page.locator('#wallet-channel-budget').inner_text()
        page.locator('#wallet-channel-holdback').fill('50000')
        assert 'no channel budget' in page.locator('#wallet-channel-budget').inner_text()
        assert page.locator('#wallet-channel-preview').is_disabled()
        page.locator('#wallet-channel-holdback').fill('25000')
        page.locator('[data-channel-amount="10000"]').click()
        assert page.locator('[data-channel-amount="20000"]').is_disabled()
        passed('39,969-sat fixture blocks 50k reserve and sizes examples against explicit estimated budget')
        page.locator('#wallet-channel-discover').click()
        page.locator('.wallet-peer-choice').wait_for()
        assert page.locator('#wallet-peer-candidates img').count()==0
        assert '<img' in page.locator('.wallet-peer-choice').inner_text()
        page.locator('.wallet-peer-choice').click()
        page.locator('#wallet-channel-connect').click()
        page.wait_for_function("document.getElementById('wallet-channel-message').textContent.includes('Peer connected')")
        assert page.evaluate("window.__channelCalls.filter(c=>c.path.endsWith('/channel/open')).length")==0
        passed('peer discovery renders untrusted aliases as text and connecting never funds')
        page.locator('#wallet-channel-preview').click()
        page.locator('#wallet-channel-review').wait_for(state='visible')
        assert page.locator('#wallet-channel-open').is_disabled()
        page.locator('#wallet-channel-confirm').check()
        assert page.locator('#wallet-channel-open').is_enabled()
        page.locator('#wallet-channel-fee').fill('1200')
        assert page.locator('#wallet-channel-review').is_hidden()
        assert page.locator('#wallet-channel-open').is_disabled()
        page.locator('#wallet-channel-fee').fill('1000')
        passed('fresh preview requires confirmation and any changed input invalidates review')
        page.evaluate('document.activeElement?.blur();window.scrollTo(0,0)')
        page.screenshot(path=str(out/'wallet-channels-empty.png'),full_page=True)
        # Preserve exact local ownership / available liquidity semantics in populated fixtures.
        populated=copy.deepcopy(BASE)
        populated['sources']['listpeerchannels']['data']['channels']=[{'peer_id':PEER,'alias':'Example peer · fixture','state':'CHANNELD_NORMAL','peer_connected':True,'channel_id':'22'*32,'total_msat':100000000,'to_us_msat':60000000,'spendable_msat':55000000,'receivable_msat':35000000},
            {'peer_id':OTHER,'alias':'Offline peer · fixture','state':'CHANNELD_NORMAL','peer_connected':False,'total_msat':40000000,'to_us_msat':10000000,'spendable_msat':8000000,'receivable_msat':27000000}]
        populated['sources']['listfunds']['data']['channels']=[{'state':'CHANNELD_NORMAL','our_amount_msat':60000000,'amount_msat':100000000},{'state':'CHANNELD_NORMAL','our_amount_msat':10000000,'amount_msat':40000000}]
        populated['node']['num_active_channels']=1
        populated['balances']['lightning'].update(spendable_msat=55000000,receivable_msat=35000000,spendable_sats=55000,receivable_sats=35000)
        page.evaluate("s=>{window.__summary=s;document.dispatchEvent(new CustomEvent('damage:walletrefresh'))}",populated)
        page.wait_for_function("document.querySelectorAll('.wallet-channel-card').length===2")
        assert page.locator('.wallet-channel-card').count()==2
        assert page.locator('[role="meter"]').first.get_attribute('aria-valuenow')=='60'
        assert '55,000' in page.locator('.wallet-channel-card').first.inner_text()
        assert '0 sats' in page.locator('.wallet-channel-card').nth(1).inner_text()
        passed('channel visuals distinguish 60% ownership from 55k usable liquidity and mark offline capacity unusable')
        page.locator('#wallet-peer-candidates').evaluate('el=>el.replaceChildren()')
        page.evaluate('document.activeElement?.blur();window.scrollTo(0,0)')
        page.screenshot(path=str(out/'wallet-channels-populated.png'),full_page=True)
        page.set_viewport_size({'width':390,'height':844})
        page.wait_for_timeout(80)
        assert page.evaluate('document.documentElement.scrollWidth<=window.innerWidth+1')
        page.evaluate('document.activeElement?.blur();window.scrollTo(0,0)')
        page.screenshot(path=str(out/'wallet-channels-mobile.png'),full_page=True)
        passed('390px mobile layout has no page-level horizontal overflow')
        page.set_viewport_size({'width':1560,'height':1150})
        degraded=copy.deepcopy(BASE)
        degraded['sources']['listpeerchannels']={'ok':False,'error':'Permission denied: listpeerchannels'}
        degraded['balances']['lightning']={'source_available':False,'spendable_sats':None,'receivable_sats':None}
        page.evaluate("s=>document.dispatchEvent(new CustomEvent('damage:walletsummary',{detail:{summary:s}}))",degraded)
        assert 'Channel data unavailable' in page.locator('#wallet-channel-list').inner_text()
        assert 'Unknown' in page.locator('#wallet-liquidity').inner_text()
        assert page.locator('#wallet-channel-preview').is_disabled()
        passed('failed channel source stays unknown and disables funding instead of reporting an empty success')
        page.evaluate("s=>{window.__summary=s;document.dispatchEvent(new CustomEvent('damage:walletsummary',{detail:{summary:s}}))}",BASE)
        page.locator('#wallet-channel-preview').click();page.locator('#wallet-channel-review').wait_for(state='visible')
        page.locator('#wallet-channel-confirm').check()
        page.locator('#wallet-channel-open').evaluate('(el)=>{el.click();el.click();}')
        page.wait_for_function("document.getElementById('wallet-channel-receipt').textContent.includes('awaiting confirmations')")
        assert page.evaluate("window.__channelCalls.filter(c=>c.path.endsWith('/channel/open')).length")==1
        submitted=page.evaluate("window.__channelCalls.find(c=>c.path.endsWith('/channel/open')).body")
        assert submitted['amount_sats']=='10000' and submitted['confirmed'] is True and submitted['announce'] is False
        assert page.locator('#wallet-channel-preview').is_disabled()
        assert page.evaluate("JSON.parse(sessionStorage.getItem('damage.wallet.channel.pending.v1')).state")=='pending'
        passed('double click submits exactly once; transaction response is pending, not an active channel')
        # Reload cannot clear an uncertain/pending operation silently.
        stored = page.evaluate("sessionStorage.getItem('damage.wallet.channel.pending.v1')")
        page.close()
        page=boot(html,{'damage.wallet.channel.pending.v1':stored})
        page.wait_for_function("document.querySelector('[data-node-wallet-root]').dataset.channelsInitialized==='true'")
        page.locator('[data-node-wallet-tab="channels"]').click()
        assert page.locator('#wallet-channel-receipt').is_visible()
        assert page.locator('#wallet-channel-preview').is_disabled()
        passed('stored pending intent is restored on page initialization and locks new funding until inspection acknowledgement')
        page.once('dialog',lambda d:d.accept());page.locator('#wallet-channel-unlock').click()
        page.wait_for_function("document.getElementById('node-wallet-state-label').textContent==='Ready'")
        page.locator('#wallet-channel-peer').fill(PEER);page.locator('#wallet-channel-amount').fill('10000')
        page.evaluate("window.__mode='unknown'")
        page.locator('#wallet-channel-preview').click();page.locator('#wallet-channel-review').wait_for(state='visible');page.locator('#wallet-channel-confirm').check()
        page.locator('#wallet-channel-open').click()
        page.wait_for_function("JSON.parse(sessionStorage.getItem('damage.wallet.channel.pending.v1'))?.message.includes('Funding outcome unknown')")
        assert page.locator('#wallet-channel-preview').is_disabled()
        assert page.evaluate("window.__channelCalls.filter(c=>c.path.endsWith('/channel/open')).length")==1
        passed('502 after funding is treated as unknown and never automatically retried')
        page.evaluate("window.__failSummary=true")
        page.locator('#node-wallet-refresh').click()
        page.wait_for_function("document.getElementById('node-wallet-state-label').textContent==='Refresh failed'")
        assert page.locator('#node-wallet-onchain-spendable').inner_text()=='Unknown'
        assert page.locator('#wallet-channel-preview').is_disabled()
        passed('refresh failure invalidates displayed balances and capabilities')
        page.evaluate("window.location.hash='node-channels-tab'")
        page.wait_for_function("window.location.hash==='#node-wallet-admin-tab'")
        assert page.locator('#node-wallet-panel-channels').is_visible()
        passed('legacy CLN channels bookmark redirects to the wallet Channels subtab')
        assert not errors,errors
        passed('new channel workflows raise no browser JavaScript exceptions')
        # Unauthorized navigation cannot reveal the server-omitted wallet panel.
        regular=boot(fixture_html(False),target='node-channels-tab')
        regular.wait_for_function("window.dashboardNavigation?.activePanel==='execution-tab'")
        assert regular.locator('[data-node-wallet-root]').count()==0
        passed('non-admin fixture cannot reveal wallet via legacy bookmark')
        browser.close()
    (out/'channel-browser-results.json').write_text(json.dumps({'checks':checks,'count':len(checks),'errors':errors},indent=2)+'\n')
    print(f'{len(checks)} channel browser checks passed',flush=True)

if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--out',type=Path,default=Path('/tmp/damage-wallet-channels'));parser.add_argument('--chromium',default='/usr/bin/chromium');args=parser.parse_args();run(args.out,args.chromium)
