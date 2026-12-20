#!/bin/sh
# Isolated GTKGS, CLN and TLS fixtures. This suite must never load a real node.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$here/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
export XDG_CONFIG_HOME="$tmp/config"
export XDG_STATE_HOME="$tmp/state" XDG_RUNTIME_DIR="$tmp"
export XDG_CACHE_HOME="$tmp/cache"
export ERL_CRASH_DUMP="$tmp/erl_crash.dump"
cp "$here/damage_cln.erl.fixture" "$tmp/damage_cln.erl"
erlc -Werror -o "$tmp" src/gtknode4_backend.erl
erlc -DERM_SHOP_TEST_NODE -Werror -pa "$tmp" -o "$tmp" src/erm_log.erl src/gtknode4.erl src/gtknode4_fake.erl \
    src/gtknode4_sup.erl src/gtkgs.erl src/erm_theme.erl src/erm_appearance.erl src/gtkgs_motion.erl test/erm_games_ui_fake.erl src/erm_shop.erl \
    src/erm_gtk_session.erl src/erm_shop_demo.erl src/erm_shop_ui.erl src/erm_shop_model.erl src/erm_shop_store.erl \
    src/erm_shop_qr.erl src/erm_shop_cln.erl src/erm_shop_rest.erl \
    src/erm_shop_catalogue.erl src/erm_shop_catalogue_http.erl src/erm_shop_woocommerce.erl src/erm_shop_off.erl src/erm_shop_off_bulk.erl src/erm_shop_estimate.erl \
    "$tmp/damage_cln.erl" "$here"/*_tests.erl
erl +S 2:2 -noshell -pa "$tmp" -eval '
    application:set_env(erm, log_to_file, false),
    Tests = [erm_shop_model_tests, erm_shop_store_tests, erm_shop_cln_tests,
             erm_shop_qr_tests, erm_shop_rest_tests, erm_shop_ui_tests,
             erm_shop_catalogue_http_tests, erm_shop_woocommerce_tests, erm_shop_off_tests, erm_shop_off_bulk_tests, erm_shop_estimate_tests,
             erm_shop_catalogue_tests],
    case eunit:test(Tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
