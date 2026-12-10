#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../../.." && pwd)
OUT=$(mktemp -d "${TMPDIR:-/tmp}/ecai-provider-model-catalog.XXXXXXXX")
trap 'rm -rf -- "$OUT"' EXIT
export ERL_CRASH_DUMP="$OUT/erl_crash.dump"
JSX_EBIN=${JSX_EBIN:-"$ROOT/_build/default/lib/jsx/ebin"}
[[ -f "$JSX_EBIN/jsx.beam" ]] || { echo 'Set JSX_EBIN to compiled jsx ebin.' >&2; exit 1; }
mkdir -p "$OUT/src"
for fixture in "$ROOT/apps/ecai/test/provider_model_catalog/"*.erl.fixture; do
    cp -- "$fixture" "$OUT/src/$(basename -- "${fixture%.fixture}")"
done
erlc -Wall -Werror -o "$OUT" "$ROOT/apps/ecai/src/ecai_ollama_client.erl" "$OUT/src/"*.erl
erl +S 2:2 +A 1 -noshell -pa "$JSX_EBIN" "$OUT" -eval '
    case eunit:test(ecai_provider_model_catalog_tests,[verbose]) of
        ok -> halt(0); _ -> halt(1)
    end.'
