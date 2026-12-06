#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
command -v rebar3 >/dev/null || {
    echo 'rebar3 is required; Erlang compilation and EUnit have NOT run.' >&2
    exit 1
}
rebar3 compile
rebar3 eunit --module=damage_mm_submission_tests,damage_mm_funding_tests,damage_mm_client_id_tests,damage_mm_order_lookup_tests,damage_mm_tests,damage_mm_auth_tests,damage_mm_small_tests
