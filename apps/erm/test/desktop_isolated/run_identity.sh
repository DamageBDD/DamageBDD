#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
app=$(CDPATH= cd -- "$here/../.." && pwd -P)
if [ -z "${EI_INCLUDE:-}" ] || [ -z "${EI_LIBDIR:-}" ]; then
    if ! command -v erl >/dev/null 2>&1; then
        echo 'Set EI_INCLUDE and EI_LIBDIR to the installed libei include/lib directories.' >&2
        exit 77
    fi
    erl_root=$(erl +S 1:1 +A 1 -noshell -eval 'io:format("~s", [code:root_dir()]), halt().')
    EI_INCLUDE=${EI_INCLUDE:-$erl_root/usr/include}
    EI_LIBDIR=${EI_LIBDIR:-$erl_root/usr/lib}
fi
build=$(mktemp -d)
trap 'rm -rf -- "$build"' EXIT HUP INT TERM
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror \
    -I "$EI_INCLUDE" -I "$app/c_src/gtknode4" \
    "$here/identity_test.c" "$EI_LIBDIR/libei.a" -lpthread -o "$build/identity-test"
"$build/identity-test"
