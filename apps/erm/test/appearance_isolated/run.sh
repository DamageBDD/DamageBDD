#!/bin/sh
# Disposable preferences, workout log and preview basket. No payment backend.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$here/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
unset ERM_GYM_PROGRAM ERM_GYM_STATE_DIR
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_CACHE_HOME="$tmp/cache" XDG_STATE_HOME="$tmp/state" XDG_RUNTIME_DIR="$tmp"
export ERL_CRASH_DUMP="$tmp/erl_crash.dump"
mkdir -p "$HOME"
erlc -Werror -o "$tmp" src/gtknode4_backend.erl
erlc -Werror -DERM_APPEARANCE_ISOLATED -pa "$tmp" -o "$tmp" \
    src/erm_log.erl src/gtknode4.erl src/gtknode4_sup.erl src/gtknode4_fake.erl \
    src/gtkgs.erl src/gtkgs_motion.erl src/erm_theme.erl src/erm_appearance.erl \
    src/erm_gym*.erl src/erm_shop.erl src/erm_shop_model.erl src/erm_shop_ui.erl \
    src/erm_shop_store.erl src/erm_shop_qr.erl "$here"/*.erl
erl +S 2:2 -noshell -pa "$tmp" -eval '
    application:set_env(erm, log_to_file, false),
    Tests = [erm_theme_tests, erm_appearance_ui_tests],
    case eunit:test(Tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
