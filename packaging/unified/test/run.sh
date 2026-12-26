#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
t=packaging/unified/test
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export ERM_BUILD_REBAR3=${ERM_BUILD_REBAR3:-${REBAR3:-rebar3}}
export ERM_BUILD_ERL_FLAGS='+S 2:2 +SDcpu 1 +SDio 1'
export ERL_FLAGS="$ERM_BUILD_ERL_FLAGS"
python3 -IB "$t/arch_migration.py"
bash "$t/robotics.sh"
for check in device image session status bundle config relx; do "$t/$check.sh"; done
if command -v dpkg-deb >/dev/null || command -v makepkg >/dev/null; then "$t/pack.sh"; fi
mkdir -p "$tmp/erm/ebin"
erlc -Werror -DTEST -o "$tmp/erm/ebin" apps/erm/src/{erm_sup,erm_tmux,erm_tray,tmux_py}.erl \
    apps/erm/test/erm_unified_tmux_tests.erl
erl -boot no_dot_erlang -noshell -pa "$tmp/erm/ebin" -eval '
    case eunit:test(erm_unified_tmux_tests, [verbose]) of
        ok -> halt(0); _ -> halt(1)
    end.'
