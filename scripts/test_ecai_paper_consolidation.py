from pathlib import Path
import sys
r = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path.cwd()
p=lambda x:(r/x).read_text()
legacy=p('apps/damage/src/ecai_mm_http.erl')
console=p('apps/ecai/priv/templates/ui/dashboard/ecai_console.mustache')
view=p('apps/ecai/priv/templates/ui/dashboard/ecai_market_maker.mustache')
js=p('apps/ecai/priv/static/js/ecai-market-maker.js')
nav=p('apps/damage/priv/templates/ui/dashboard/sidebar.mustache')
checks={
 'canonical console route': 'data-view="market-maker"' in console,
 'legacy redirect': 'cowboy_req:reply(302' in legacy and 'https://ecai.damagebdd.com/#/market-maker' in legacy,
 'legacy APIs retained': all('/api/ecai/mm/'+k in legacy for k in ['status','quotes','price-cache','prices','history']),
 'legacy auth preserved': 'case authorized(Req, Opts)' in legacy and 'damage_settings_http:node_admin/1' in legacy,
 'main dashboard canonical nav': 'id="dashboard-link-ecai-paper"' in nav and 'https://ecai.damagebdd.com/#/market-maker' in nav and 'rel="noopener noreferrer"' in nav,
 'no duplicate iframe': 'iframe' not in nav,
 'paper label': 'PAPER ONLY · EXCHANGE TRADING DISABLED' in view,
 'explicit save': 'Save paper strategy' in view and "await request('/ecai/mm/config'" in js,
 'safe presets': all('data-mm-preset="'+k+'"' in view for k in ['conservative','balanced','liquid']) and 'applyPreset(name)' in js and 'state.config' in js,
 'no preset network activity': "function applyPreset(name) {" in js and "await request(" not in js.split('function applyPreset(name) {',1)[1].split('function accessChanged()',1)[0],
 'feed diagnostics': 'id="mmFeedHelp"' in view and 'mmFeedHelpText' in js,
 'history and evidence remain': all('id="'+k+'"' in view for k in ['mmPriceChart','mmPerformanceChart','mmVerify','mmEvents']),
 'live execution remains separate': 'No Coinstore private order API' in view,
 'no order or funding mutations': all(x not in js for x in ['/api/trade/order/place','/api/admin/mm/allocation','damage_mm:enable']),
}
for k,v in checks.items(): print(('PASS' if v else 'FAIL'),k)
assert all(checks.values())
