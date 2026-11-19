#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
UI=apps/damage/priv/ui/treasury-allocation
node --check "$UI/bootstrap.js"
node --check "$UI/app.js"
node --check "$UI/model.js"
node --test scripts/test_mm_dashboard_startup.mjs scripts/test_mm_allocation_model.mjs
rebar3 compile
rebar3 eunit --module=damage_mm_allocation_http_tests,damage_mm_allocation_balance_tests
# Optional offline browser checks; require Playwright + Chromium:
# python3 scripts/test_mm_dashboard_startup.py
# python3 scripts/test_mm_allocation_ui.py
