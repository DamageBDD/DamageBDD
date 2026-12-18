#!/bin/sh
# Use a temporary home for plans, drafts, session history and both export formats.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$here/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
unset ERM_GYM_PROGRAM ERM_GYM_STATE_DIR
export HOME="$tmp/home" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_RUNTIME_DIR="$tmp" XDG_CACHE_HOME="$tmp/cache" ERL_CRASH_DUMP="$tmp/erl_crash.dump"
mkdir -p "$HOME"
python3 -B "$here/test_erm_gym_import.py"
erlc -Werror -o "$tmp" src/gtknode4_backend.erl
erlc -Werror -DERM_GYM_ISOLATED -pa "$tmp" -o "$tmp" \
    src/erm_log.erl src/gtknode4.erl src/gtknode4_sup.erl src/gtknode4_fake.erl \
    src/gtkgs.erl src/erm_theme.erl src/erm_appearance.erl test/erm_games_ui_fake.erl src/gymapp_gtkgs.erl src/erm_gym.erl \
    src/erm_gym_editor.erl src/erm_gym_planner.erl \
    src/erm_gym_program.erl src/erm_gym_session.erl src/erm_gym_store.erl src/erm_gym_ui.erl \
    "$here"/*_tests.erl
erl +S 2:2 -noshell -pa "$tmp" -eval '
    application:set_env(erm, log_to_file, false),
    Tests = [erm_gym_program_tests, erm_gym_planner_tests, erm_gym_session_tests, erm_gym_store_tests, erm_gym_ui_tests],
    case eunit:test(Tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
