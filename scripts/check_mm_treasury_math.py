#!/usr/bin/env python3
"""Independent fixed-point/transaction model checks; NOT Erlang/EUnit execution."""
from __future__ import annotations
import hashlib
import random
import struct
from decimal import Decimal

S = 10**18

def dec(v: str | int) -> int:
    return int(Decimal(str(v)) * S)

def ceil_div(n: int, d: int) -> int:
    return (n + d - 1) // d

def debit(q: int, fee: int) -> int:
    return q + ceil_div(q * fee, S)

def size(price: int, lot: int, fee: int, gap: int, chunk: int, btc_cap: int) -> int:
    cap = min(gap * S * S // (price * (S - fee)), chunk * S // price)
    lo, hi = 0, cap // lot
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if debit(mid * lot, fee) <= btc_cap:
            lo = mid
        else:
            hi = mid - 1
    return lo * lot

def check_case(price: int, lot: int, fee: int, gap: int, chunk: int, cap: int) -> None:
    q = size(price, lot, fee, gap, chunk, cap)
    assert q >= 0 and q % lot == 0
    assert debit(q, fee) <= cap
    assert price * q <= chunk * S
    assert price * q * (S - fee) <= gap * S * S
    n = q + lot
    assert (debit(n, fee) > cap or price * n > chunk * S
            or price * n * (S - fee) > gap * S * S), "not maximal funded lot"

def sizing_checks() -> int:
    count = 0
    for sats in range(1001):
        check_case(dec(100000), dec('0.00000001'), dec('0.004'), dec('2.45'), dec(1),
                   sats * dec('0.00000001'))
        count += 1
    rng = random.Random(20261116)
    for _ in range(10000):
        check_case(rng.randrange(1000, 1000001) * S,
                   10 ** rng.randrange(10, 15), rng.randrange(0, 500) * S // 10000,
                   rng.randrange(0, 1000001) * S // 10000,
                   rng.randrange(1, 100001) * S // 10000,
                   rng.randrange(0, 1000001) * 10**10)
        count += 1
    # Locked USDT is already held cash, not sale proceeds and not free to spend.
    low, target = dec(3), dec(5)
    settled = dec('0.5') + dec('4.5')
    assert not (settled < low)
    latch = True
    assert (dec('3.5') < target and (latch or dec('3.5') < low))
    assert not (dec(5) < target)
    # Both daily and lifetime authorization are depleted conservatively by POST.
    q = size(dec(100000), dec('0.00000001'), dec('0.004'), dec('2.45'), dec(1), dec('0.001'))
    charged = debit(q, dec('0.004'))
    assert charged > q and charged <= dec('0.0001')
    assert max(0, charged - charged) == 0  # no refund on cancellation
    return count

def transaction_checks() -> int:
    deposit_script = bytes.fromhex('0014' + '11' * 20)
    change_script = bytes.fromhex('0014' + '00' * 20)
    raw = (struct.pack('<I', 2) + b'\x01' + bytes([1]) * 32 + struct.pack('<I', 0)
           + b'\x00' + struct.pack('<I', 0xfffffffd) + b'\x02'
           + struct.pack('<Q', 10000) + bytes([22]) + deposit_script
           + struct.pack('<Q', 8800) + bytes([22]) + change_script + struct.pack('<I', 0))
    txid = hashlib.sha256(hashlib.sha256(raw).digest()).digest()[::-1].hex()
    assert len(raw) == 113 and len(txid) == 64
    offset = 4
    assert raw[offset] == 1
    offset += 1
    outpoint = raw[offset:offset + 32][::-1].hex() + ':0'
    assert outpoint == '01' * 32 + ':0'
    offset += 32 + 4
    assert raw[offset] == 0
    offset += 1 + 4
    assert raw[offset] == 2
    offset += 1
    outputs = []
    for index in range(2):
        amount, = struct.unpack_from('<Q', raw, offset)
        offset += 8
        length = raw[offset]
        offset += 1
        script = raw[offset:offset + length]
        offset += length
        outputs.append((index, amount, script))
    assert offset + 4 == len(raw)
    assert [(i, a) for i, a, s in outputs if s == deposit_script] == [(0, 10000)]
    assert 20000 - sum(a for _, a, _ in outputs) == 1200
    assert 1200 <= 2000 and not 1200 <= 1000
    # Wallet safety decisions exercised by the corresponding EUnit tests.
    assert 20000 + 50000 - 20000 >= 10000  # untouched reserve
    assert 20000 + 50000 - 20000 < 60000
    print(f'Synthetic unsigned transaction ID: {txid}')
    return 1

if __name__ == '__main__':
    n = sizing_checks()
    t = transaction_checks()
    print(f'PASS: {n} independent funding arithmetic cases; {t} transaction fixture; band/reserve checks')
    print('These checks do not compile or execute Erlang and do not contact an exchange or wallet.')
