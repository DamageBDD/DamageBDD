#!/bin/sh
# From any checkout. Keep the working index and any running ECAI node untouched.
set -eu
cd "$(dirname "$0")/../../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM
export ERL_CRASH_DUMP="$work/erl_crash.dump"
export ECAI_LOCATE_HOME="$work/index"
export PYTHONDONTWRITEBYTECODE=1
python3 -m unittest discover -v -s apps/ecai/test -p 'test_elocate*.py'
lib="$work/ecai-0.1"
mkdir -p "$lib/ebin" "$lib/priv"
ln -s "$PWD/apps/ecai/priv/locate" "$lib/priv/locate"
erlc -Werror -o "$lib/ebin" apps/ecai/src/ecai_locate*.erl \
    apps/ecai/src/ecai_learning_store.erl apps/ecai/src/ecai_code_paths.erl \
    apps/ecai/src/ecai_relation.erl apps/ecai/test/ecai_locate*tests.erl
if [ "${LOCATE_TEST_NIF:-0}" = 1 ]; then
    include=$(erl -noshell -eval 'io:format("~s/usr/include", [code:root_dir()]),halt().')
    "${CC:-cc}" -O2 -fPIC -shared -I"$include" -o "$lib/priv/ecai.so" \
        apps/ecai/c_src/ecai_nif.c -lcrypto -lgmp
    erlc -I apps/ecai/include -o "$lib/ebin" apps/ecai/src/ecai.erl
fi
erl -noshell -pa "$lib/ebin" -eval '
    case eunit:test([ecai_locate_tests, ecai_locate_identity_tests], [verbose]) of
        ok -> halt(0);
        _ -> halt(1)
    end.'
sh apps/erm/test/locate_isolated/run.sh
