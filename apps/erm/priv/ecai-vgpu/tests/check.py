# SPDX-License-Identifier: Apache-2.0
"""Test a stock Driver API client, then exercise translated PTX and API errors."""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from local import run

if not __debug__:
    raise RuntimeError('Run tests without Python assertion suppression')

result = run(['./build/client', 'lighting.ptx'], capture=True, timeout=180)
print(result.stderr.decode(), end='')
print(result.stdout.decode(), end='')
result.check_returncode()
rows = [json.loads(x) for x in result.stdout.splitlines()]
assert [r['case'] for r in rows] == ['base', 'repeat', 'moved', 'tail']
assert all(r['mismatches'] == 0 for r in rows)
assert [r['fnv1a64_le'] for r in rows] == [
    '7136755c289b7396', '7136755c289b7396', '2399201cd6b006ca', '8940410bedd8875d']
assert sum(r['pixels'] for r in rows) == 2556803 and rows[-1]['guard_words'] == 3197
run([sys.executable, '-u', 'tests/api.py'], timeout=180).check_returncode()
