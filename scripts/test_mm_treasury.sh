#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/check_mm_treasury_math.py
command -v rebar3 >/dev/null || { echo "rebar3 is required; Erlang checks have NOT run" >&2; exit 1; }
rebar3 compile
rebar3 eunit --module=damage_mm_funding_tests,damage_mm_topup_tests,damage_mm_client_id_tests,damage_mm_order_lookup_tests,damage_mm_tests,damage_mm_auth_tests,damage_mm_small_tests
