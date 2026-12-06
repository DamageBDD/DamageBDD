#!/usr/bin/env python3
"""Independent Python reference/replay for the synthetic flight fixture.

This does NOT implement the ECAI NIF. It uses a separately written exhaustive
bounded-path oracle and the portable receipt format to check the native output.
All timings, capacities, runways and fuel numbers are invented demo inputs.
"""
from __future__ import annotations
import copy
import hashlib
import json
from functools import lru_cache
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
FIXTURE_PATH = ROOT / 'apps/ecai/priv/static/js/ecai-flight-fixture.json'

def fixture() -> dict:
    return json.loads(FIXTURE_PATH.read_text(encoding='utf-8'))

def canonical(value: Any) -> bytes:
    if value is None: return b'n'
    if value is True: return b't'
    if value is False: return b'f'
    if isinstance(value, int): return b'i' + str(value).encode() + b';'
    if isinstance(value, str):
        b = value.encode('utf-8')
        return b's' + str(len(b)).encode() + b':' + b
    if isinstance(value, list): return b'[' + b''.join(map(canonical, value)) + b']'
    if isinstance(value, dict) and all(isinstance(k, str) for k in value):
        return b'{' + b''.join(canonical(k)+canonical(value[k]) for k in sorted(value, key=lambda x:x.encode('utf-8'))) + b'}'
    raise ValueError('Only canonical integer/string JSON values are supported')

def digest(value: Any) -> str:
    return hashlib.sha256(b'ECAI-FLIGHT-CANONICAL-V1\0' + canonical(value)).hexdigest().upper()

def normalize(data: dict, f: dict) -> dict:
    allowed={'scenario','objective','tick','closed_edges','closed_airports','congestion','stale_tracking','tight_fuel'}
    if not isinstance(data,dict) or set(data)-allowed: raise ValueError('invalid_flight_options')
    scenario=data.get('scenario','normal')
    if scenario not in [s['id'] for s in f['scenarios']]: raise ValueError('invalid_flight_options')
    objective=data.get('objective','time')
    tick=data.get('tick',0)
    if objective not in ('time','fuel') or type(tick) is not int or not 0<=tick<=3: raise ValueError('invalid_flight_options')
    options={'closed_edges':[],'closed_airports':[],'congestion':False,'stale_tracking':False,'tight_fuel':False}
    if scenario=='storm': options['closed_edges']=['CTR-CST','CST-SYD']
    elif scenario=='airport': options['closed_airports']=['SYD']
    elif scenario=='congestion': options['congestion']=True
    elif scenario=='stale': options['stale_tracking']=True
    elif scenario=='fuel': options['tight_fuel']=True
    elif scenario=='isolated': options['closed_airports']=[n['id'] for n in f['nodes'] if n['kind']=='airport']
    options.update(data)
    options.update(scenario=scenario,objective=objective,tick=tick)
    for field,ids in [('closed_edges',{e['id'] for e in f['edges']}),('closed_airports',{n['id'] for n in f['nodes'] if n['kind']=='airport'})]:
        val=options[field]
        if not isinstance(val,list) or len(val)>32 or any(not isinstance(v,str) or v not in ids for v in val): raise ValueError('invalid_flight_options')
        options[field]=sorted(set(val))
    for k in ('congestion','stale_tracking','tight_fuel'):
        if type(options[k]) is not bool: raise ValueError('invalid_flight_options')
    return options

def edge_ids(nodes: list[str]) -> list[str]:
    return [a+'-'+b for a,b in zip(nodes,nodes[1:])]

def totals(ids: list[str], edges: dict) -> tuple[int,int]:
    return sum(edges[i]['minutes'] for i in ids),sum(edges[i]['fuel_kg'] for i in ids)

def snapshot(f: dict, options: dict) -> dict:
    edges=copy.deepcopy(f['edges'])
    if options['congestion']:
        for e in edges:
            if e['id'] in ('CTR-CST','CST-SYD','CBR-SYD'): e['capacity']=1
    emap={e['id']:e for e in edges}
    flights=copy.deepcopy(f['flights'])
    for flight in flights:
        i=min(options['tick'],len(flight['planned'])-1)
        spent_min,spent_fuel=totals(edge_ids(flight['planned'][:i+1]),emap)
        flight['remaining_plan']=flight['planned'][i:]
        flight['current']=flight['remaining_plan'][0]
        flight['max_minutes']-=spent_min
        flight['fuel_kg']-=spent_fuel
        if options['tight_fuel'] and flight['id']=='ECA101': flight['fuel_kg']=1800
        if options['stale_tracking'] and flight['id']=='ECA303': flight['age_s']=181
    return {'revision':f['revision'],'nodes':copy.deepcopy(f['nodes']),'edges':edges,'flights':flights,'policy':copy.deepcopy(f['policy']),'options':options}

def enumerate_paths(start: str, target: str, edges: list[dict], max_legs: int, budget: int) -> tuple[list[list[str]],bool]:
    adjacency={}
    for e in sorted(edges,key=lambda e:e['id']): adjacency.setdefault(e['source'],[]).append(e)
    paths=[]; remaining=budget; complete=True
    def visit(current: str, seen: frozenset, route: list[str]):
        nonlocal remaining,complete
        if remaining==0:
            complete=False
            return
        remaining-=1
        if current==target:
            paths.append(route)
            return
        if len(route)==max_legs: return
        for e in adjacency.get(current,[]):
            if e['target'] not in seen: visit(e['target'],seen|{e['target']},route+[e['id']])
    visit(start,frozenset({start}),[])
    return sorted(paths),complete

def assess(path: list[str], landing: str, flight: dict, s: dict, slots: dict) -> dict:
    emap={e['id']:e for e in s['edges']}; nmap={n['id']:n for n in s['nodes']}; o=s['options']
    minutes,fuel=totals(path,emap)
    conditions={
        'telemetry_expired':flight['age_s']>s['policy']['telemetry_ttl_s'],
        'corridor_closed':bool(set(path)&set(o['closed_edges'])),
        'landing_airport_closed':landing in o['closed_airports'],
        'fuel_reserve':fuel+flight['reserve_kg']>flight['fuel_kg'],
        'remaining_time_budget':minutes>flight['max_minutes'],
        'runway_requirement':nmap[landing]['runway_m']<flight['runway_required_m'],
        'corridor_capacity':any(slots.get(('edge',e),0)>=emap[e]['capacity'] for e in path),
        'arrival_capacity':slots.get(('airport',landing),0)>=nmap[landing]['capacity']}
    reasons=sorted(k for k,v in conditions.items() if v)
    return {'edges':path,'nodes':[flight['current']]+[emap[e]['target'] for e in path],'landing':landing,'minutes':minutes,'fuel_kg':fuel,
            'landing_fuel_kg':flight['fuel_kg']-fuel,'feasible':not reasons,'reasons':reasons}

def reserve(candidate: dict, slots: dict) -> None:
    for key in [('airport',candidate['landing'])]+[('edge',e) for e in candidate['edges']]: slots[key]=slots.get(key,0)+1

def rank(candidate: dict, destination: str, objective: str) -> tuple:
    a,b=(candidate['fuel_kg'],candidate['minutes']) if objective=='fuel' else (candidate['minutes'],candidate['fuel_kg'])
    return candidate['landing']!=destination,a,b,candidate['edges']

def evaluate(data: dict, f: dict | None=None) -> dict:
    f=fixture() if f is None else f
    o=normalize(data,f); s=snapshot(f,o)
    slots={}; base_slots={}; rows=[]
    for flight in sorted(s['flights'],key=lambda x:(x['priority'],x['id'])):
        dest=flight['destination']; baseline=assess(edge_ids(flight['remaining_plan']),dest,flight,s,base_slots)
        fresh=flight['age_s']<=s['policy']['telemetry_ttl_s']; arrived=flight['current']==dest
        if baseline['feasible'] and fresh and not arrived: reserve(baseline,base_slots)
        row={k:flight[k] for k in ('id','current','destination','passengers','age_s','reserve_kg')}
        row.update(baseline=baseline,fuel_available_kg=flight['fuel_kg'])
        if not fresh:
            row.update(status='stale_tracking',selected=None,alternatives=[],rejections=['telemetry_expired'],catalogue_complete=True,candidate_count=0)
        elif arrived:
            row.update(status='arrived',selected=None,alternatives=[],rejections=[],catalogue_complete=True,candidate_count=0)
        else:
            candidates=[]; complete=True
            for target in [dest]+flight['alternates']:
                paths,done=enumerate_paths(flight['current'],target,f['edges'],f['policy']['max_legs'],f['policy']['max_expansions'])
                complete=complete and done
                candidates.extend(assess(p,target,flight,s,slots) for p in paths)
            good=sorted((c for c in candidates if c['feasible']),key=lambda c:rank(c,dest,o['objective']))
            row.update(candidate_count=len(candidates),catalogue_complete=complete,rejections=sorted({r for c in candidates for r in c['reasons']}))
            if not complete: row.update(status='search_limit',selected=None,alternatives=[])
            elif not good: row.update(status='no_feasible_route',selected=None,alternatives=[])
            else:
                best=good[0]
                state='diverted' if best['landing']!=dest else 'on_plan' if best['edges']==edge_ids(flight['remaining_plan']) else 'rerouted'
                row.update(status=state,selected=best,alternatives=good[1:3]);reserve(best,slots)
        rows.append(row)
    active=[r for r in rows if r['status']!='arrived']; selected=[r for r in rows if r['selected']]
    count=lambda state:sum(r['status']==state for r in rows)
    summary={'flights':len(rows),'active':len(active),'proposals':len(selected),'rerouted':count('rerouted'),'diverted':count('diverted'),
             'arrived':count('arrived'),'blocked':len(active)-len(selected),'baseline_feasible':sum(r['baseline']['feasible'] for r in active),
             'passengers_on_proposed_routes':sum(r['passengers'] for r in selected)}
    result={'flights':rows,'summary':summary}
    receipt={'schema':'ecai-flight-receipt/v1','network_revision':f['revision'],'request':o,'snapshot_sha256':digest(s),'result':result,'result_sha256':digest(result)}
    return {'receipt':receipt,'snapshot':s,'index_identity':{'mode':'python_reference','key':digest(s),'sha256':digest(s)},
            'catalogue_pairs':len(f['nodes'])*sum(n['kind']=='airport' for n in f['nodes']),
            'notice':'Local Python reference demonstration; no native ECAI execution, live data or flight dispatch.'}

def verify(artifact: dict, f: dict | None=None) -> bool:
    receipt=artifact.get('receipt',artifact)
    if not isinstance(receipt,dict) or set(receipt)!={'schema','network_revision','request','snapshot_sha256','result','result_sha256'}: return False
    try:
        expected=evaluate(receipt['request'],f)['receipt']
        return canonical(receipt)==canonical(expected)
    except (ValueError,KeyError,TypeError,OverflowError): return False
