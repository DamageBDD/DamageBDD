#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
node --input-type=module --check < apps/damage/priv/ui/treasury-allocation/app.js
node --test scripts/test_mm_api_restriction_ui.mjs scripts/test_mm_recovery_ui.mjs
command -v rebar3 >/dev/null || { echo 'rebar3 is required for compilation and EUnit.' >&2; exit 1; }
rebar3 compile
modules='damage_mm_restriction_tests,damage_mm_submission_tests,damage_mm_recovery_tests,damage_mm_order_lookup_tests,damage_mm_client_id_tests,damage_mm_tests,damage_mm_auth_tests,damage_mm_small_tests,damage_mm_funding_tests,damage_mm_funding_enable_tests'
if [[ -f apps/damage/test/damage_mm_funding_revalidation_tests.erl ]]; then
  modules+=',damage_mm_funding_revalidation_tests'
fi
rebar3 eunit --module="$modules"
