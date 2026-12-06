#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
command -v rebar3 >/dev/null || { echo 'rebar3 is required; Erlang checks have NOT run' >&2; exit 1; }
rebar3 compile
rebar3 eunit --module=damage_mm_funding_enable_tests,damage_mm_funding_tests
