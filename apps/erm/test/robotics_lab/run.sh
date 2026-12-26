#!/bin/sh
# ERM-only tests, using the bundled in-memory renderer and a private notebook.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/erm-robotics.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM
(
    cd "$work"
    export HOME="$PWD" TMPDIR="$PWD" XDG_CONFIG_HOME="$PWD/config" XDG_STATE_HOME="$PWD/state"
    export ERL_CRASH_DUMP="$PWD/erl_crash.dump"
    unset ERL_LIBS
    cp "$root/test/robotics_lab/erm_robotics_smoke.erl.fixture" erm_robotics_smoke.erl
    # This process sees only a temporary fixture, never an installed BLE port.
    mkdir -p erm/priv/bin erm/ebin
    cp "$root/test/robotics_lab/port.fixture" erm/priv/bin/erm_apitor
    chmod 700 erm/priv/bin/erm_apitor
    src="$root/src"
    erlc -Werror "$src/gtknode4_backend.erl"
    erlc -Werror -pa "$PWD" "$src"/gtknode4.erl "$src"/gtknode4_sup.erl "$src"/gtknode4_fake.erl "$src"/gtkgs.erl \
        "$src"/erm_log.erl "$src"/erm_theme.erl "$root/test/erm_games_ui_fake.erl"
    erlc -DTEST -Werror -pa "$PWD" "$src"/erm_robotics_*.erl "$src"/erm_cli_apps.erl erm_robotics_smoke.erl
    erl +S 2:2 -noshell -pa "$PWD" "$PWD/erm/ebin" -eval '
        true = filename:absname("erm/priv") =:= code:priv_dir(erm),
        application:set_env(erm, log_to_file, false),
        Modules = [erm_robotics_kit, erm_robotics_trial, erm_robotics_journal,
                   erm_robotics_app, erm_robotics_link, erm_robotics_live, erm_robotics_smoke],
        case eunit:test(Modules, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
)
