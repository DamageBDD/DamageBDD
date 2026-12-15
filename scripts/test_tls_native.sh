#!/bin/sh
# Standalone OTP-only suite. Run from a DamageBDD checkout or extracted archive.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
command -v erlc >/dev/null 2>&1 || { echo 'Erlang erlc is required (OTP 27+ baseline; PQ needs capable OTP/libcrypto).' >&2; exit 127; }
command -v erl >/dev/null 2>&1 || { echo 'Erlang erl is required.' >&2; exit 127; }
BUILD=$(mktemp -d "${TMPDIR:-/tmp}/damage-tls-native.XXXXXXXX")
trap 'rm -rf "$BUILD"' EXIT HUP INT TERM
cd "$ROOT"
export TLS_NATIVE_FIXTURE_DIR="$ROOT/apps/damage/test/fixtures/tls_native"
erlc -Werror -o "$BUILD" apps/damage/src/damage_tls_*.erl apps/damage/src/steps_tls_posture.erl
erlc -Werror -o "$BUILD" apps/damage/test/damage_tls_posture_tests.erl \
    apps/damage/test/damage_tls_native_tests.erl apps/damage/test/damage_tls_budget_tests.erl
erl -noshell -pa "$BUILD" -eval '
    {ok, _} = application:ensure_all_started(ssl),
    io:format("OTP: ~s~nCapabilities: ~p~n", [erlang:system_info(otp_release), damage_tls_posture:capabilities()]),
    case eunit:test([damage_tls_posture_tests, damage_tls_native_tests, damage_tls_budget_tests], [verbose]) of
        ok -> halt(0);
        _ -> halt(1)
    end.'
