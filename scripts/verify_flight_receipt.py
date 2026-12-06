#!/usr/bin/env python3
"""Usage: python3 scripts/verify_flight_receipt.py downloaded-receipt.json"""
import argparse
import json
from pathlib import Path
from flight_reference import verify

def main() -> int:
    parser=argparse.ArgumentParser(description='Independently replay a synthetic ECAI flight-routing receipt.')
    parser.add_argument('receipt',type=Path)
    args=parser.parse_args()
    try:
        if args.receipt.stat().st_size>131072: raise ValueError('receipt exceeds 128 KiB')
        raw=json.loads(args.receipt.read_text(encoding='utf-8'))
        ok=isinstance(raw,dict) and verify(raw)
    except (OSError,ValueError,RecursionError) as exc:
        print(f'REJECTED: {exc}')
        return 1
    print('PASS: exact independent replay against the packaged synthetic fixture.' if ok else 'FAIL: receipt does not match the packaged fixture and declared options.')
    print('No sensor authentication, ECAI point proof, regulatory compliance or aviation safety certification is implied.')
    return 0 if ok else 1
if __name__=='__main__': raise SystemExit(main())
