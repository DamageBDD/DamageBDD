#!/usr/bin/env bash
# Preflight for a builder with no graphical session, external services or Rebar deps.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
unset DISPLAY WAYLAND_DISPLAY MIR_SOCKET
export XDG_CONFIG_HOME="$tmp/config" XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
export ERL_CRASH_DUMP="$tmp/erl_crash.dump" ERM_LAYOUT_PROFILE=pinephone
export LC_ALL=C
# Catch source headers and application metadata even if the local OTP includes wx.
pattern='(^|[^[:alnum:]_])(wx([A-Z_][[:alnum:]_]*|gs[[:alnum:]_]*)?|hellowx)([^[:alnum:]_]|$)'
if grep -rEn --include='*.erl' --include='*.hrl' --include='*.app.src' --include='*.rel' \
        "$pattern" apps/*/src apps/*/include || [[ $? != 1 ]]; then
    echo 'Check the source paths and remove any wx dependencies above.' >&2
    exit 1
fi
erlc -Werror -o "$tmp" apps/erm/src/gtknode4_backend.erl
erlc -Werror -DTEST -DERM_GTK_ONLY_TEST -pa "$tmp" -I apps/erm/include -I apps/zx/include -o "$tmp" \
    apps/erm/src/{erm,erm_app,erm_sup,erm_otp_compat,erm_gtk_session,erm_log}.erl \
    apps/erm/src/{gtkgs,gtkgs_motion,gtknode4,gtknode4_sup,gtknode4_fake}.erl \
    apps/erm/src/{erm_askpass,erm_fonts,erm_theme,erm_ui,erm_config,erm_launcher*,erm_logview}.erl \
    apps/erm/src/{erm_cli_apps,erm_appmenu}.erl \
    apps/erm/src/{erm_nostr_client,erm_shop,erm_shop_demo,erm_workout,erm_tray,erm_volume}.erl \
    apps/erm/src/{erm_panel_dbus_wire,erm_panel_clock,erm_posture,erm_dose,erm_zones}.erl \
    apps/nosternity/src/nosternity_gui.erl apps/zx/src/{zx,zx_local}.erl \
    apps/erm/test/{erm_games_ui_fake,erm_ui_tests,erm_gtk_utility_tests}.erl \
    apps/erm/test/{askpass_isolated/erm_askpass_tests,gtk_only/erm_gtk_only_tests}.erl
erl +S 2:2 -boot no_dot_erlang -noshell -noinput -pa "$tmp" -eval '
    application:set_env(erm, log_to_file, false),
    Tests = [erm_gtk_only_tests, erm_askpass_tests, erm_ui_tests, erm_gtk_utility_tests,
             erm_tray, erm_volume, erm_dose, erm_zones, erm_posture],
    case eunit:test(Tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
