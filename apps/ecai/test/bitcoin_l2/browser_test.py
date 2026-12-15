import json
from pathlib import Path
import re
import time
from playwright.sync_api import sync_playwright

APP=Path(__file__).resolve().parents[2]
markup=(APP/'priv/templates/ui/dashboard/ecai_console.mustache').read_text()
section=re.search(r'<section id="bitcoinL2".*?</section>',markup,re.S).group(0)
style=(APP/'priv/static/css/ecai-bitcoin-l2.css').read_text()
module=(APP/'priv/static/js/ecai-bitcoin-l2.js').read_text().replace('export function','function')
now=int(time.time())
record=dict(schema=1,protocol='ecai-btc-ethernet-v1',mac='02:00:00:00:00:01',node_id='ab'*32,public_key='cd'*32,realm='ef'*16,network='regtest')
snapshot=dict(fresh=True,updated_at=now,state='running',registration=record,link=dict(interface='eth0',carrier=True,admin_up=True,mtu=1500),bitcoin=dict(state='ready',height=5,headers=10,tip='aa'*32,checked_at=now,ibd=False,pruned=False),peers=[dict(node_id='bb'*32,mac='02:00:00:00:00:02',remote_height=10,state='transferring',last_seen=now,submitted=2)],metrics=dict(submitted_blocks=2,received_block_bytes=2000,served_replies=20))
with sync_playwright() as pw:
    browser=pw.chromium.launch(executable_path='/usr/bin/chromium',args=['--no-sandbox'])
    page=browser.new_page(viewport={'width':1280,'height':900}); errors=[];page.on('pageerror',lambda e:errors.append(str(e)))
    page.set_default_timeout(4000)
    page.set_content('<style>body{font-family:Arial;margin:16px}'+style+'</style>'+section.replace(' hidden>','>',1))
    page.evaluate('s=>{window.s=s;window.calls=0;window.admin=false;window.defer=false;}',snapshot)
    page.add_script_tag(content=module+'''\nwindow.ui=initBitcoinL2({canManage:()=>window.admin,request:async()=>{window.calls++;if(window.defer)return new Promise(r=>window.resolve=r);return window.s;}});''')
    page.evaluate('ui.setVisible(true)'); assert page.evaluate('calls')==0
    page.evaluate('admin=true;ui.accessChanged()');page.wait_for_function("document.querySelector('#btcL2Height').textContent==='5'")
    assert page.locator('#btcL2Progress').evaluate('el=>el.value')==.5
    assert page.locator('#btcL2Copy').is_enabled()
    assert page.locator('#btcL2PeerRows tr').count()==1
    page.evaluate('s={...s,fresh:false,updated_at:s.updated_at-100};ui.refresh()');page.wait_for_function("document.querySelector('#btcL2Height').textContent==='—'")
    assert page.locator('#btcL2Progress').is_hidden() and not page.locator('#btcL2Copy').is_enabled()
    page.evaluate('s={state:"service_not_reporting",fresh:false};ui.refresh()');page.wait_for_function("document.querySelector('#btcL2Notice').textContent.includes('Service not reporting')")
    page.evaluate('defer=true;void ui.refresh()');page.wait_for_function('typeof window.resolve==="function"')
    page.evaluate('admin=false;ui.accessChanged()');page.evaluate('s=>window.resolve(s)',snapshot);page.wait_for_timeout(50)
    assert page.locator('#btcL2Height').inner_text()=='—' and page.locator('#btcL2PeerRows tr').count()==0
    page.evaluate('defer=false;admin=true;ui.accessChanged()');page.evaluate('s=>{window.s=s;}',snapshot);page.evaluate('ui.refresh()');page.wait_for_function("document.querySelector('#btcL2Height').textContent==='5'")
    page.set_viewport_size({'width':390,'height':844}); assert page.evaluate('document.documentElement.scrollWidth<=innerWidth')
    page.evaluate('ui.setVisible(false)'); assert page.locator('#btcL2PeerRows tr').count()==0
    assert not errors,errors
    browser.close()
print('Bitcoin L2 dashboard isolated DOM checks passed (fixture API, no live Cowboy)')
