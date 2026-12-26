#!/usr/bin/env bash
# No running desktop, user applications or ERM node needed.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export ERL_CRASH_DUMP="$work/crash"
erlc -DTEST -Werror -o "$work" src/{erm_launcher,erm_launcher_settings}.erl
erlc -Werror -DTEST -o "$work" src/{erm_modem,erm_dialer}.erl
erlc -Werror -o "$work" src/{erm_cli_apps,erm_appmenu,erm_launcher_catalog}.erl \
    test/launcher_catalog/erm_launcher_catalog_tests.erl
erl -boot no_dot_erlang -noshell -pa "$work" -eval '
    case eunit:test([erm_launcher_catalog_tests, erm_modem, erm_dialer], [verbose]) of ok -> halt(); _ -> halt(1) end.'
if [[ ${1:-} == --with-gtk ]]; then
    otp=$(erl -boot no_dot_erlang -noshell -eval 'io:format("~ts",[code:root_dir()]), halt().')
    cc -Wall -Wextra -Werror -Wno-deprecated-declarations -ffunction-sections -fdata-sections \
        -Wl,--gc-sections -Ic_src/gtknode4 -I"$otp/usr/include" test/launcher_catalog/button.c \
        -o "$work/button" $(pkg-config --cflags --libs gtk4 x11) -lm
    GTK_A11Y=none GDK_BACKEND=x11 GSK_RENDERER=cairo GSETTINGS_BACKEND=memory \
        xvfb-run -a -s '-screen 0 720x1440x24 -nolisten tcp' "$work/button"
fi
