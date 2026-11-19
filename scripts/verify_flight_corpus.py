#!/usr/bin/env python3
"""Verify the Erlang export without running its routing implementation."""
import argparse
import json
from pathlib import Path
from flight_reference import verify

def main():
    p=argparse.ArgumentParser();p.add_argument('corpus',type=Path);args=p.parse_args()
    try:
        if args.corpus.stat().st_size>8*1024*1024:raise ValueError('corpus exceeds 8 MiB')
        data=json.loads(args.corpus.read_text())
        if not isinstance(data,list) or len(data)!=56:raise ValueError('expected exactly 56 cases')
        expected={(s,o,t) for s in ['normal','storm','airport','congestion','stale','fuel','isolated'] for o in ['time','fuel'] for t in range(4)}
        seen=set()
        for i,artifact in enumerate(data):
            if not isinstance(artifact,dict) or not verify(artifact):raise ValueError(f'case {i} does not replay')
            r=artifact['receipt']['request'];seen.add((r['scenario'],r['objective'],r['tick']))
        if seen!=expected:raise ValueError('missing, duplicated or unexpected cases')
        print('PASS: all 56 native-router cases match the independent Python reference.')
        return 0
    except (OSError,ValueError,TypeError,KeyError,RecursionError) as exc:
        print(f'FAIL: {exc}');return 1
if __name__=='__main__':raise SystemExit(main())
