#!/usr/bin/env python3
"""Independent integer-math / static contract checks, NOT an Erlang runtime test."""
from pathlib import Path
from decimal import Decimal
from random import Random
import re

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / 'apps/damage/src'
rng = Random(20261116)
assert Decimal('0.0025') * 100000000 == 250000
assert Decimal('0.00000001') * 100000000 == 1
for case in range(10000):
    rows = [dict(key=i, sats=rng.randrange(1, 1000000), conf=rng.randrange(0, 12),
                 reserved=bool(rng.randrange(4) == 0), native=bool(rng.randrange(5) != 0))
            for i in range(rng.randrange(0, 60))]
    minconf = rng.randrange(1, 7)
    reserve = rng.randrange(0, 10000000)
    fee_abs = rng.randrange(1, 10001)
    fee_bps = rng.randrange(1, 10001)
    percent_hundredths = rng.randrange(1, 10001)
    free = [r for r in rows if not r['reserved'] and r['conf'] >= minconf]
    total = sum(r['sats'] for r in free)
    native = sorted((r for r in free if r['native']), key=lambda r: (r['sats'], r['key']), reverse=True)
    limit = max(0, total-reserve)
    chosen, capacity = [], 0
    for r in native:
        if len(chosen) == 100:
            break
        if capacity + r['sats'] <= limit:
            chosen.append(r); capacity += r['sats']
    base = max(0, capacity-fee_abs)
    amount = base*percent_hundredths//10000
    fee = min(fee_abs, amount*fee_bps//10000)
    assert len({r['key'] for r in chosen}) == len(chosen)
    assert len(chosen) <= 100
    assert capacity <= limit
    if amount and fee:
        assert amount+fee <= capacity
        assert fee <= fee_abs and fee*10000 <= amount*fee_bps
        selected, funded = [], 0
        for r in chosen:
            if funded >= amount+fee:
                break
            selected.append(r); funded += r['sats']
        assert funded >= amount+fee
        assert total-funded >= reserve
        assert all(r['native'] and not r['reserved'] and r['conf'] >= minconf for r in selected)

http = (SRC / 'damage_mm_allocation_http.erl').read_text()
assert 'damage_settings_http:node_admin(Req)' in http
assert 'damage_settings_http:csrf_check(Req)' in http
assert 'decode_action(send' not in http and 'invoke(send' not in http
assert 'binary_to_atom(' not in http
assert 'frame-ancestors' in http and 'no-store' in http
monitor = (SRC / 'damage_mm_topup_monitor.erl').read_text()
mutations = ['allocate(', 'confirm(', 'prepare(', ':send(', ':withdraw(', ':pay_invoice(']
assert not any(call in monitor for call in mutations)
assert 'damage_mm_topup:refresh(TopupId)' in monitor
app = (SRC / 'damage_app.erl').read_text()
assert 'damage_mm_allocation_http,' in app
sup = (SRC / 'damage_mm_sup.erl').read_text()
assert 'id=>damage_mm_topup_monitor' in sup
js = (ROOT / 'apps/damage/priv/ui/treasury-allocation/app.js').read_text()
assert '.innerHTML' not in js and '.textContent' in js
assert 'X-Damage-Settings-Action' in js
assert 'state.topup.state === \'prepared\'' in js and 'approved: true' in js
assert 'setInterval' in js and "refreshStatus(false)" in js
print('PASS: 10,000 independent integer funding/reserve cases and static UI/auth/monitor contracts.')
print('These checks do not execute or compile Erlang and do not contact a wallet or exchange.')
