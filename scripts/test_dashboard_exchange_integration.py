from pathlib import Path
import sys
root=Path(sys.argv[1] if len(sys.argv)>1 else '.').resolve()
d=root/'apps/damage'
shell=(d/'priv/templates/ui/dashboard/page_shell.mustache').read_text()
sidebar=(d/'priv/templates/ui/dashboard/sidebar.mustache').read_text()
bridge=(d/'priv/static/js/dashboard-exchange-panels.js').read_text()
account=(d/'priv/ui/account-exchange/index.html').read_text()
node=(d/'priv/ui/treasury-allocation/index.html').read_text()
checks={
 'Account panel uses real dashboard navigation': 'data-dashboard-panel="my-exchange-tab"' in sidebar and 'id="my-exchange-tab"' in shell,
 'Treasury panel uses real dashboard navigation': 'data-dashboard-panel="node-treasury-tab"' in sidebar and 'id="node-treasury-tab"' in shell,
 'Treasury panel server-admin gated': '{{#node_admin}}\n          <section id="node-treasury-tab"' in shell and '{{#node_admin}}' in sidebar,
 'Frames are lazy and fixed origin': 'data-embedded-src=' in shell and 'target.origin !== window.location.origin' in bridge,
 'No credential bridge': not any(x in bridge for x in ['api_key','api_secret','postMessage','fetch(', 'localStorage']),
 'Same session REST APIs retained': '/dashboard/account/exchanges/app.js' in account and '/dashboard/node/allocation/bootstrap.js' in node,
 'Both child layouts support embedding': 'dashboard-embedded-child.js' in account and 'dashboard-embedded-child.js' in node,
 'Dashboard still includes primary nav': '/static/js/dashboard-navigation.js' in shell,
 'Existing standalone URLs retained': '/dashboard/account/exchanges' in shell and '/dashboard/node/allocation' in shell,
}
for name,ok in checks.items(): print(('PASS' if ok else 'FAIL')+' '+name)
if not all(checks.values()):sys.exit(1)
