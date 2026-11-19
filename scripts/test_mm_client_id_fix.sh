#!/usr/bin/env bash
set -euo pipefail
command -v rebar3 >/dev/null || { echo 'rebar3 is required; no tests ran.' >&2; exit 127; }
rebar3 compile
rebar3 eunit --module=damage_mm_client_id_tests,damage_mm_order_lookup_tests,damage_mm_tests,damage_mm_auth_tests,damage_mm_small_tests
