#!/usr/bin/env bash
# Offline only: compile MM modules and run fixtures, never bootstrap DamageBDD.
set -euo pipefail
ROOT="$(cd "${1:-$(dirname "$0")/..}" && pwd)"
command -v erlc >/dev/null || { echo 'Erlang/OTP compiler is unavailable; tests were NOT run.' >&2; exit 77; }
command -v erl >/dev/null || { echo 'Erlang/OTP runtime is unavailable; tests were NOT run.' >&2; exit 77; }
SRC="$ROOT/apps/damage/src"
TEST="$ROOT/apps/damage/test"
JSX="${JSX_EBIN:-}"
if [[ -z "$JSX" ]]; then
  for p in "$ROOT/_build/test/lib/jsx/ebin" "$ROOT/_build/default/lib/jsx/ebin"; do
    if [[ -f "$p/jsx.beam" ]]; then JSX="$p"; break; fi
  done
fi
[[ -f "$JSX/jsx.beam" ]] || { echo 'Compile project dependencies first, or set JSX_EBIN to jsx/ebin.' >&2; exit 77; }
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT
MODULES=(damage_mm_math damage_mm_disk damage_mm_config damage_mm_coinstore
         damage_mm_plan damage_mm_cycle damage_mm damage_mm_control damage_mm_sup)
FILES=()
for m in "${MODULES[@]}"; do FILES+=("$SRC/$m.erl"); done
for m in damage_mm_fake_exchange damage_mm_tests damage_mm_auth_tests damage_mm_small_tests; do
  FILES+=("$TEST/$m.erl")
done
erlc -Werror -DTEST +debug_info -o "$BUILD" "${FILES[@]}"
erl -noshell -pa "$BUILD" "$JSX" -eval \
  'case eunit:test([damage_mm_tests, damage_mm_auth_tests, damage_mm_small_tests], [verbose]) of
     ok -> halt(0); _ -> halt(1)
   end.'
