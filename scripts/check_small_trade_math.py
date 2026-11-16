#!/usr/bin/env python3
"""Independent integer-arithmetic checks. NOT an Erlang execution substitute."""
from decimal import Decimal
from itertools import product
from random import Random
import json
S = 10**18

def dec(x):
    v = Decimal(str(x)) * S
    assert v == v.to_integral_value()
    return int(v)

def ceil_div(n, d):
    assert n >= 0 and d > 0
    return (n + d - 1) // d

def mul(a, b): return ceil_div(a*b, S)

def spend(side, p, q, fee):
    if side == 'BUY':
        n = mul(p, q)
        return n + mul(n, fee)
    return q + mul(q, fee)

def funded(side, p, lot, budget, cap, max_n, fee):
    if not p: return 0
    lo, hi = 0, min(cap, max_n*S//p)//lot
    while lo < hi:
        mid = (lo+hi+1)//2
        if spend(side, p, mid*lot, fee) <= budget:
            lo = mid
        else:
            hi = mid-1
    return lo*lot

def plan(u, d, *, reference='0.032695', levels=2, reserve='0.25',
         buy_budget='2', sell_budget='20', max_order='1', min_qty='1',
         min_notional='0', fee='0.002', lot='0.01', tick='0.00001'):
    ref, f, l, t = map(dec, [reference, fee, lot, tick])
    max_n = dec(max_order)
    result=[]
    for side in ['BUY', 'SELL']:
        budget = min(max(0,dec(u)-dec(reserve)), dec(buy_budget)) if side=='BUY' else dec(d)
        cap = max(0, dec('1000000')-dec(d)) if side=='BUY' else min(dec(d),dec(sell_budget))
        for level in range(levels):
            offset=max(50, ceil_div(f*10000,S)+1)+25*level
            p = ref*(10000-offset)//10000 if side=='BUY' else ceil_div(ref*(10000+offset),10000)
            p = p//t*t if side=='BUY' else ceil_div(p,t)*t
            q = funded(side,p,l,budget,cap,max_n,f)
            if q < ceil_div(max(l,dec(min_qty)),l)*l or p*q < dec(min_notional)*S:
                continue
            debit=spend(side,p,q,f)
            assert debit <= budget and q <= cap and p*q <= max_n*S
            result.append(dict(side=side,price=p,quantity=q,debit=debit))
            budget-=debit
            cap-=q
    return result

def main():
    rng=Random(251115)
    checks=0
    # Differential reference: brute-force all lot counts for 10,000 bounded cases.
    for _ in range(10000):
        side=rng.choice(['BUY','SELL'])
        p=rng.randrange(1,4*S)
        lot=rng.choice([1,10**8,10**14,S//100,S])
        cap=lot*rng.randrange(0,101)
        budget=rng.choice([rng.randrange(0,101),rng.randrange(0,100*S)])
        max_n=rng.randrange(1,20*S)
        fee=rng.choice([0,1,dec('0.001'),dec('0.002'),dec('0.025')])
        q=funded(side,p,lot,budget,cap,max_n,fee)
        valid=[n*lot for n in range(cap//lot+1)
               if p*n*lot<=max_n*S and spend(side,p,n*lot,fee)<=budget]
        assert q==max(valid)
        checks+=1
    for u,d,fee in product(['0','0.001','0.01','0.1','0.5','1','2.55448927','25'],
                           ['0','0.01','1','20','100','661139.78'],
                           ['0','0.001','0.003','0.025']):
        qs=plan(u,d,fee=fee)
        buys=[q for q in qs if q['side']=='BUY']
        sells=[q for q in qs if q['side']=='SELL']
        assert sum(q['debit'] for q in buys) <= min(max(0,dec(u)-dec('.25')),dec(2))
        assert sum(q['debit'] for q in sells) <= dec(d)
        assert sum(q['quantity'] for q in sells) <= dec(20)
        assert all(q['price']*q['quantity']<=S*S for q in qs)
        checks+=1
    sample=plan('2.55448927','100')
    assert any(q['side']=='BUY' for q in sample)
    assert any(q['side']=='SELL' for q in sample)
    assert not any(q['side']=='BUY' for q in plan('2.55448927','100',reserve='5'))
    assert any(q['side']=='SELL' for q in plan('0','100'))
    assert not plan('0','0')
    assert not plan('2.55448927','20',min_qty='100')
    assert not plan('2.55448927','20',min_notional='5')
    print(f'PASS: {checks:,} independent sizing/funding cases plus seven targeted assertions.')
    print('No Erlang module or exchange API was executed by this Python check.')
    print('Synthetic sample (not a live quote):')
    print(json.dumps([{k:(str(Decimal(v)/S) if isinstance(v,int) else v)
                       for k,v in q.items()} for q in sample],indent=2))

if __name__=='__main__': main()
