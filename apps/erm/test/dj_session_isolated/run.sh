#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../../../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
cp "$here/erm_dj_session_fixture.erl.fixture" "$tmp/erm_dj_session_fixture.erl"
erlc -Werror -Derm_isolated -o "$tmp" "$root/apps/erm/src/erm_dj_session.erl" \
    "$here/erm_dj_session_tests.erl" "$tmp/erm_dj_session_fixture.erl"
erl -noshell ${JSX_EBIN:+-pa "$JSX_EBIN"} -pa "$tmp" -eval 'case eunit:test(erm_dj_session_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
