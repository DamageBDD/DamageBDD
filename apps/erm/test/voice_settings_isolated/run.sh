#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app=$(CDPATH= cd -- "$here/../.." && pwd)
VOICE_SETTINGS_TEST_DIR=$(mktemp -d)
export VOICE_SETTINGS_TEST_DIR
trap 'rm -rf "$VOICE_SETTINGS_TEST_DIR"' EXIT HUP INT TERM
cp "$here/erm_sup.erl.fixture" "$VOICE_SETTINGS_TEST_DIR/erm_sup.erl"
erlc -Werror -Derm_isolated -o "$VOICE_SETTINGS_TEST_DIR" "$app/src/erm_voice_settings.erl" \
    "$app/src/erm_model_pull.erl" "$app/src/erm_model_catalog.erl" \
    "$app/src/whisper_trigger_srv.erl" "$app/src/erm_voice.erl" \
    "$VOICE_SETTINGS_TEST_DIR/erm_sup.erl" "$here/erm_voice_settings_tests.erl"
erl -noshell -pa "$VOICE_SETTINGS_TEST_DIR" \
    -eval 'case eunit:test(erm_voice_settings_tests,[verbose]) of ok -> halt(0); _ -> halt(1) end.'
