#!/usr/bin/env python3
"""Independent integer-arithmetic checks, NOT execution of the Erlang code."""
from decimal import Decimal
import random

S = 10**18

def dec(text):
    return int(Decimal(str(text)) * S)

def mul(a, b):
    return (a * b + S - 1) // S

def funded_qty(price, lot, free, gap, gross, fee, daily, lifetime):
    qty_cap = min(gap * S * S // (price * (S-fee)), gross * S // price)
    debit_cap = min(free, daily, lifetime)
    lo, hi = 0, qty_cap // lot
    while lo < hi:
        mid = (lo+hi+1)//2
        qty = mid*lot
        if qty+mul(qty, fee) <= debit_cap:
            lo = mid
        else:
            hi = mid-1
    return lo*lot

def main():
    fee, lot = dec('.004'), dec('.000001')
    old_price, final_price = dec('100000'), dec('100000.01')
    args = (lot, dec('.01'), dec('2.45'), dec(1), fee, dec('.0001'), dec('.001'))
    old = funded_qty(old_price, *args)
    fresh = funded_qty(final_price, *args)
    assert old_price != final_price  # Old exact-price guard rejects this.
    assert old == dec('.000010') and fresh == dec('.000009')
    assert min(old, fresh) == fresh
    rng = random.Random(73219)
    accepted = 0
    for _ in range(5000):
        price = rng.randrange(100_000, 15_000_000) * dec('.01')
        delta = rng.randrange(-50, 51) * dec('.01')
        final = price + delta
        assert final > 0 and abs(delta)*10000 <= price*20
        reserve = dec('.0001')
        hold = rng.choice([0, dec('.00002')])
        available = reserve + hold + rng.randrange(0, 1500)*dec('.00000001')
        free = max(0, available - reserve - hold)
        fee = rng.randrange(0, 100)*S//10000
        gap = rng.randrange(0, 5001)*dec('.001')
        gross = min(dec(1), rng.randrange(0, 1001)*dec('.001'))
        daily = rng.randrange(0, 10001)*dec('.00000001')
        lifetime = rng.randrange(0, 100001)*dec('.00000001')
        lot = rng.choice([dec('.00000001'), dec('.000001'), dec('.000003')])
        old = funded_qty(price, lot, free, gap, gross, fee, daily, lifetime)
        # Current balance can drop but cannot authorize a larger BTC amount.
        final_free = max(0, free-rng.randrange(0, 50)*dec('.00000001'))
        fresh = funded_qty(final, lot, final_free, gap, gross, fee, daily, lifetime)
        qty = min(old, fresh)//lot*lot
        assert qty <= old and qty % lot == 0
        assert qty+mul(qty, fee) <= min(final_free, daily, lifetime)
        assert qty+mul(qty, fee)+reserve+hold <= available
        assert final*qty <= gross*S
        assert final*qty*(S-fee)//(S*S) <= gap
        if qty:
            accepted += 1
    print(f'PASS: one-tick regression and 5000 independent integer cases ({accepted} nonzero).')
    print('These are mathematical model checks; Erlang/EUnit must be run separately.')

if __name__ == '__main__':
    main()
