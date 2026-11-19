#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/check_mm_allocation.py
node --check apps/damage/priv/ui/treasury-allocation/app.js
rebar3 compile
rebar3 eunit --module=damage_mm_allocation_tests,damage_mm_allocation_http_tests,damage_mm_topup_tests,damage_mm_funding_tests,damage_mm_funding_enable_tests
# Optional browser fixtures (requires Playwright + Chromium):
# python3 scripts/test_mm_allocation_ui.py
