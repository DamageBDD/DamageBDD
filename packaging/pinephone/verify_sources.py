"""Host checks. verify.escript consults the OTP files inside the native build."""
from pathlib import Path
import json
import re
import subprocess
import textwrap

kit = Path(__file__).resolve().parent
profile = (kit / 'config/sys.config').read_text()
session = (kit / 'session/sys.config.template').read_text()
layout = (kit / 'ui/pinephone.layout.config').read_text()
unit = (kit / 'node/damage-pinephone-node.service').read_text()
user_unit = (kit / 'session/erm-phone.service').read_text()

assert "User=damage\nGroup=damage" in unit and "damage-phone-setup --check" in unit
assert 'ConditionPathExists=/etc/damage-pinephone/owner.config' in unit.split('[Service]')[0]
assert 'Conflicts=damage.service' not in unit
assert "conflicts=('damage')" in (kit / 'node/PKGBUILD').read_text()
assert 'WantedBy=graphical-session.target' in user_unit
assert 'damage' not in user_unit and 'ecai' not in user_unit
assert 'node_admins' not in profile and 'phone_owner' not in profile
assert profile.count('{ip, {127,0,0,1}}') == 2
assert '/run/damage-erm/bridge.sock' in profile and 'RuntimeDirectory=damage-erm' in unit
assert 'StateDirectory=damage-pinephone' in unit
assert not re.search(r'/var/lib/damage(?!-pinephone)', profile)
for name in ['phone_distribution', 'smtp_server_enabled', 'cln_enabled', 'setup_lightpanda',
             'code_security_enabled', 'aws_setup_enabled', 'index_jobs_enabled', 'eval_enabled',
             'phone_background_workers', 'market_maker_enabled', 'phone_auto_contracts']:
    assert '{%s, false}' % name in profile, name
for name in ['phone_chat_pool', 'conversation_history_enabled', 'ecai_chat_enabled']:
    assert '{%s, true}' % name in profile, name
assert '{erm, [\n        {enabled, false}' in profile
assert '{erm, [\n        {enabled, true}' in session and '{http_enabled, false}' in session
assert '{damage,' not in session and '{ecai,' not in session
assert '{width, 360}' in layout and '{height, 640}' in layout
assert layout.count('{min_height, 56}') == 3 and 'vscroll, automatic' in layout
assert re.findall(r'{button, (\w+),', layout) == ['phone_chat', 'phone_unlock', 'phone_damage']
assert 'Open in browser' not in layout
for path in ['session/erm-phone', 'ui/erm_pinephone.erl', 'ui/erm_phone_dashboard.erl']:
    assert 'xdg-open' not in (kit / path).read_text()
assert 'open("dashboard")' in (kit / 'ui/erm_pinephone.erl').read_text()
assert 'erm_phone_bridge:role()' in (kit / 'ui/erm_pinephone.erl').read_text()

feature = (kit.parents[1] / 'features/devops/docker_build_manjaro_arm_aarch64.feature').read_text()
_, shell, _, metadata, tail = feature.split('"""')
shell = textwrap.dedent(shell)
for interpreter in ('sh', 'bash'):
    subprocess.run([interpreter, '-n'], input=shell, text=True, check=True)
meta = json.loads(metadata)
assert meta['package_path'] == 'damage.pkg.tar.zst'
for field in ['pinephone_node', 'pinephone_session', 'pinephone_manifest']:
    assert 'test -s ' + meta[field] in shell
assert shell.index('packaging/pinephone/build.sh build') < shell.index('sha256sum --check SHA256SUMS.pinephone')
assert 'sha256sum damage.pkg.tar.zst > SHA256SUMS' in shell
assert 'manifest path "installation.json"' in tail and 'latest installable build release' in tail
