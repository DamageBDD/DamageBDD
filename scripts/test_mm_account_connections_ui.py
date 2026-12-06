#!/usr/bin/env python3
"""Offline Chromium UI checks. Synthetic account/credentials only; all HTTP is intercepted.
Not a test of live authentication, Cowboy routing, encryption or exchange access.
"""
import copy, json, os, shutil, base64, re
from pathlib import Path
from urllib.parse import urlsplit
from playwright.sync_api import sync_playwright
ROOT = Path(__file__).resolve().parents[1]
UI = ROOT / 'apps/damage/priv/ui/account-exchange'
LOGO = ROOT / 'apps/damage/priv/static/img/logo.png'
BASE = 'https://localhost'
DOM_FIXTURE = os.environ.get('DOM_FIXTURE') == '1'
OWNER = 'ak_11111111111111111111111111111111111111111111111111'
S = {'scope':'account_connection','owner':OWNER,'connected':False,'exchange_uid':None,
     'paused':False,'policy_mode':'observe','revision':0,'unresolved_actions':0,
     'permissions_verified':False,'node_treasury_access':False,'node_credentials_changed':False}

def run():
    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True, executable_path=os.environ.get('CHROMIUM') or shutil.which('chromium'))
        def setup(data=None, failure=None, scheme='https', viewport=None):
            ctx=browser.new_context(viewport=viewport or {'width':1280,'height':1000})
            page=ctx.new_page(); page.set_default_timeout(5000)
            calls=[]; errors=[]; current=copy.deepcopy(data or S); bad={'value':failure}
            page.on('pageerror',lambda e:errors.append(str(e)))
            def handler(route):
                path=urlsplit(route.request.url).path
                if path == '/static/img/logo.png':
                    route.fulfill(content_type='image/png',body=LOGO.read_bytes());return
                if path == '/dashboard/node/allocation':
                    route.fulfill(status=403,content_type='text/html',body=(UI/'node-access.html').read_text());return
                if path.startswith('/api/'):
                    assert path.startswith('/api/account/exchanges/coinstore/'), path
                    action=path.rsplit('/',1)[1]
                    req=route.request; body=req.post_data_json if req.method=='POST' else None
                    calls.append((action,req.method,body,dict(req.headers)))
                    if bad['value']:
                        code=bad['value']; status=401 if code=='account_sign_in_required' else 503
                        route.fulfill(status=status,content_type='application/json',body=json.dumps({'ok':False,'error':code}));return
                    if action=='connect':
                        assert body=={'api_key':'SYNTHETIC_KEY','api_secret':'SYNTHETIC_SECRET','permissions_acknowledged':True},body
                        assert req.headers['x-damage-account-owner']==OWNER
                        assert req.headers['x-damage-settings-action']=='1'
                        current.update(connected=True,paused=True,exchange_uid='42',revision=current['revision']+1)
                    if action=='disconnect':
                        assert body=={}
                        current.update(connected=False,paused=True)
                    route.fulfill(content_type='application/json',body=json.dumps({'ok':True,'data':current}));return
                name=path.rsplit('/',1)[-1] if path != '/dashboard/account/exchanges' else 'index.html'
                assert name in ('index.html','app.js','styles.css'),path
                mime={'index.html':'text/html','app.js':'text/javascript','styles.css':'text/css'}[name]
                route.fulfill(content_type=mime,body=(UI/name).read_bytes())
            if DOM_FIXTURE:
                # Restricted runners may block all navigation. This mode tests
                # real DOM/event logic with injected transport and fetch fixtures.
                # It does NOT validate browser TLS, CSP, HTTP routing or sessions.
                page.goto('about:blank')
                html = re.sub(r'<script.*?</script>', '', (UI/'index.html').read_text(), flags=re.S)
                html = re.sub(r'<link[^>]*>', '', html)
                html = html.replace('/static/img/logo.png', 'data:image/png;base64,' + base64.b64encode(LOGO.read_bytes()).decode())
                page.set_content(html)
                page.add_style_tag(content=(UI/'styles.css').read_text())
                def stub(action, method, body, headers):
                    calls.append((action, method, body, headers))
                    if bad['value']:
                        return {'status':401 if bad['value']=='account_sign_in_required' else 503,
                                'body':{'ok':False,'error':bad['value']}}
                    if action=='connect':
                        assert body=={'api_key':'SYNTHETIC_KEY','api_secret':'SYNTHETIC_SECRET','permissions_acknowledged':True}
                        assert headers['X-Damage-Account-Owner']==OWNER
                        assert headers['X-Damage-Settings-Action']=='1'
                        current.update(connected=True,paused=True,exchange_uid='42',revision=current['revision']+1)
                    if action=='disconnect':
                        assert body=={};current.update(connected=False,paused=True)
                    return {'status':200,'body':{'ok':True,'data':current}}
                page.expose_function('account_fixture', stub)
                page.evaluate('''() => {
                    window.fetch = async (url, options) => {
                        if (!url.startsWith('/api/account/exchanges/coinstore/')) throw Error('unexpected_api');
                        const r = await account_fixture(url.split('/').pop(),options.method,
                            options.body ? JSON.parse(options.body) : null,options.headers);
                        return new Response(JSON.stringify(r.body),{status:r.status,headers:{'Content-Type':'application/json'}});
                    };
                    // Synthetic stores only, to detect accidental credential persistence.
                    for (const name of ['localStorage','sessionStorage']) Object.defineProperty(window,name,{value:{length:0,setItem(){throw Error('unexpected_storage')}},configurable:true});
                }''')
                page.evaluate('''([src,scheme]) => {
                    const w={isSecureContext:scheme==='https',addEventListener:window.addEventListener.bind(window)};
                    new Function('window','location',src)(w,{protocol:scheme+':'});
                }''', [(UI/'app.js').read_text(),scheme])
            else:
                page.route('**/*',handler)
                page.goto(scheme+'://localhost/dashboard/account/exchanges')
            page.wait_for_function("document.querySelector('#connection-state').textContent !== 'Checking…'")
            return ctx,page,calls,errors,bad
        # New account: setup appears automatically and page load is status-only.
        ctx,page,calls,errors,bad=setup()
        assert page.locator('#connect-form').is_visible()
        assert not page.locator('#api-key').is_disabled()
        assert [c[0] for c in calls]==['status']
        assert page.locator('.brand img').evaluate('(e)=>e.naturalWidth')>0
        assert page.evaluate('document.documentElement.scrollWidth <= innerWidth')
        if os.environ.get('SCREENSHOT_DIR'):
            out=Path(os.environ['SCREENSHOT_DIR']);out.mkdir(parents=True,exist_ok=True)
            page.screenshot(path=str(out/'account-connection-desktop-synthetic.png'),full_page=True)
        # Submit only on explicit click, no browser persistence, credentials cleared.
        page.fill('#api-key','SYNTHETIC_KEY');page.fill('#api-secret','SYNTHETIC_SECRET');page.check('#permissions')
        page.click('#connect');page.wait_for_function("document.querySelector('#connection-state').textContent==='Connected'")
        assert [c[0] for c in calls]==['status','connect']
        assert page.input_value('#api-secret')=='' and page.input_value('#api-key')==''
        assert page.evaluate('localStorage.length + sessionStorage.length')==0
        assert page.locator('#connect-form').is_hidden()
        assert page.locator('#automation').inner_text()=='Paused'
        assert not errors,errors
        # Rotation is explicit and can be cancelled without submitting.
        page.click('#rotate');page.fill('#api-secret','SYNTHETIC_SECRET');page.click('#cancel-rotation')
        assert page.input_value('#api-secret')=='';assert len(calls)==2
        # Disconnect is explicit; retains the pinned UID and stays paused.
        page.on('dialog',lambda d:d.accept());page.click('#disconnect')
        page.wait_for_function("document.querySelector('#connection-state').textContent==='Not connected'")
        assert calls[-1][0]=='disconnect';assert page.locator('#exchange-uid').inner_text()=='42'
        ctx.close();print('PASS: setup, logo, explicit save, no storage, paused result, rotation, disconnect')
        # Sign-in required, unavailable store, and session change never present empty storage as fact.
        for code in ['account_sign_in_required','disabled_or_not_writer','inventory_unavailable']:
            ctx,page,calls,errors,bad=setup(failure=code)
            assert page.locator('#connect-form').is_hidden();assert page.locator('#api-key').is_disabled()
            assert page.locator('#connection-state').inner_text()=='Unavailable'
            assert not errors,errors;ctx.close();print('PASS:',code)
        ctx,page,calls,errors,bad=setup()
        page.fill('#api-key','SYNTHETIC_KEY');page.fill('#api-secret','SYNTHETIC_SECRET');page.check('#permissions')
        bad['value']='account_session_changed_or_origin_denied';page.click('#connect')
        page.wait_for_function("document.querySelector('#connection-state').textContent==='Unavailable'")
        assert page.input_value('#api-secret')=='';assert len([c for c in calls if c[0]=='connect'])==1
        ctx.close();print('PASS: session change fails closed, clears keys, no automatic retry')
        # Plain HTTP refuses credential entry; status can still explain the issue.
        ctx,page,calls,errors,bad=setup(scheme='http')
        assert page.locator('#api-key').is_disabled()
        assert 'HTTPS' in page.locator('#notice').inner_text();ctx.close();print('PASS: HTTPS required by credential UI')
        # Mobile and branded access-denied page do not call node APIs from account UI.
        ctx,page,calls,errors,bad=setup(viewport={'width':390,'height':844})
        assert page.evaluate('document.documentElement.scrollWidth <= innerWidth')
        if os.environ.get('SCREENSHOT_DIR'):
            page.screenshot(path=str(Path(os.environ['SCREENSHOT_DIR'])/'account-connection-mobile-synthetic.png'),full_page=True)
        before=len(calls)
        if DOM_FIXTURE:
            html=re.sub(r'<link[^>]*>', '', (UI/'node-access.html').read_text())
            html=html.replace('/static/img/logo.png','data:image/png;base64,'+base64.b64encode(LOGO.read_bytes()).decode())
            page.set_content(html);page.add_style_tag(content=(UI/'styles.css').read_text())
        else:
            page.goto(BASE+'/dashboard/node/allocation')
        assert page.locator('h1').inner_text()=='This wallet belongs to the node.'
        assert len(calls)==before
        if os.environ.get('SCREENSHOT_DIR'):
            page.screenshot(path=str(Path(os.environ['SCREENSHOT_DIR'])/'node-access-synthetic.png'),full_page=True)
        assert not errors,errors;ctx.close();print('PASS: mobile, default logo, node-access boundary')
        browser.close()
        print('DOM fixture mode:', DOM_FIXTURE)
if __name__=='__main__':run()
