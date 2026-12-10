#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../../.." && pwd)
OUT=$(mktemp -d "${TMPDIR:-/tmp}/ecai-account-compute-probe-http.XXXXXXXX")
trap 'rm -rf -- "$OUT"' EXIT
export ERL_CRASH_DUMP="$OUT/erl_crash.dump"
JSX_EBIN=${JSX_EBIN:-"$ROOT/_build/default/lib/jsx/ebin"}
[[ -f "$JSX_EBIN/jsx.beam" ]] || { echo 'Set JSX_EBIN to compiled jsx ebin.' >&2; exit 1; }
mkdir -p "$OUT/src"
for fixture in "$ROOT/apps/ecai/test/account_compute_probe_http/"*.erl.fixture; do
    cp -- "$fixture" "$OUT/src/$(basename -- "${fixture%.fixture}")"
done
erlc -Werror -o "$OUT" "$ROOT/apps/ecai/src/ecai_compute_settings_http.erl" "$OUT/src/"*.erl
erl +S 2:2 +A 1 -noshell -pa "$JSX_EBIN" "$OUT" -eval '
    case eunit:test(ecai_account_compute_probe_http_tests,[verbose]) of
        ok -> halt(0); _ -> halt(1)
    end.'
