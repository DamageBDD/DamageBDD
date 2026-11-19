#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
node --check apps/damage/priv/ui/treasury-allocation/app.js
node --check apps/damage/priv/ui/treasury-allocation/model.js
node --test scripts/test_mm_allocation_model.mjs
python3 scripts/check_mm_allocation.py
rebar3 compile
rebar3 eunit --module=damage_mm_allocation_balance_tests,damage_mm_allocation_tests,damage_mm_allocation_http_tests,damage_mm_topup_tests
# Optional, all API responses mocked; requires Python Playwright and Chromium:
# python3 scripts/test_mm_allocation_ui.py
