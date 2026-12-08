#!/bin/sh
# Exercise the actual userspace modules without starting the graphical desktop.
set -eu
export PYTHONDONTWRITEBYTECODE=1
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../../../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
export ERM_BOOTSTRAP_EBIN="$tmp/ebin"
mkdir "$ERM_BOOTSTRAP_EBIN"
export ERM_BOOTSTRAP_ROOT="$root"
if [ -z "${ERM_TEST_JSX_EBIN:-}" ]; then
    for candidate in "$root"/_build/*/lib/jsx/ebin; do
        if [ -f "$candidate/jsx.beam" ]; then
            ERM_TEST_JSX_EBIN=$candidate
            break
        fi
    done
fi
if [ ! -f "${ERM_TEST_JSX_EBIN:-}/jsx.beam" ]; then
    echo 'Set ERM_TEST_JSX_EBIN to the real compiled jsx ebin directory.' >&2
    exit 1
fi
export ERM_TEST_JSX_EBIN
erlc -Werror -DTEST -o "$ERM_BOOTSTRAP_EBIN" \
    "$root"/apps/erm_user/src/*.erl "$root/apps/erm_user/test/erm_user_bridge_tests.erl"
cp "$root/apps/erm/src/erm.app.src" "$ERM_BOOTSTRAP_EBIN/erm.app"
cp "$root/apps/erm_user/src/erm_user.app.src" "$ERM_BOOTSTRAP_EBIN/erm_user.app"
erl -noshell -pa "$ERM_BOOTSTRAP_EBIN" -pa "$ERM_TEST_JSX_EBIN" -eval '
application:ensure_all_started(crypto),
case eunit:test(erm_user_bridge_tests, [verbose]) of
    ok -> halt(0);
    _ -> halt(1)
end.'
python3 "$here/bootstrap_tests.py" -v "$@"
