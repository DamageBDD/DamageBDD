#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
node --check apps/damage/priv/ui/treasury-allocation/app.js
node --test scripts/test_mm_recovery_ui.mjs
rebar3 compile
rebar3 eunit --module=damage_mm_recovery_tests,damage_mm_submission_tests,damage_mm_tests,damage_mm_order_lookup_tests,damage_mm_client_id_tests,damage_mm_funding_tests,damage_mm_funding_enable_tests,damage_mm_small_tests,damage_mm_auth_tests
