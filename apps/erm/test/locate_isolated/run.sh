#!/bin/sh
# Run the real ECAI client against a temporary index using the GTKGS test backend.
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM
export ECAI_LOCATE_HOME="$work/index" XDG_STATE_HOME="$work/state" XDG_CONFIG_HOME="$work/config"
unset ERM_USER_SERVICE ERM_USER_DESKTOP_HOME DISPLAY WAYLAND_DISPLAY MIR_SOCKET
export ERL_CRASH_DUMP="$work/erl_crash.dump"
erlc -Werror -o "$work" src/gtknode4_backend.erl
erlc -DERM_LOCATE_ISOLATED -Werror -pa "$work" -o "$work" src/erm_log.erl src/gtknode4.erl \
    src/gtknode4_fake.erl src/gtknode4_sup.erl src/gtkgs.erl src/gtkgs_motion.erl \
    test/erm_games_ui_fake.erl src/erm_locate.erl ../ecai/src/ecai_locate.erl \
    src/erm_locate_schedule.erl src/erm_locate_watch.erl src/erm_sup.erl \
    src/erm_optional_services.erl src/erm_share.erl src/erm_subsonic.erl src/erm_dev_reload.erl \
    test/locate_isolated/erm_locate_tests.erl test/locate_isolated/erm_locate_watch_tests.erl
erlc -DTEST -DERM_LOCATE_ISOLATED -Werror -o "$work" src/hlwm_events.erl
erl +S 2:2 -noshell -pa "$work" -eval '
    application:set_env(erm, log_to_file, false),
    application:set_env(ecai, locate_script, filename:absname("../ecai/priv/locate/elocate")),
    case eunit:test(erm_locate_tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
export ECAI_LOCATE_HOME="$work/watch-index" XDG_CONFIG_HOME="$work/watch-config"
erl +S 2:2 -noshell -pa "$work" -eval '
    application:set_env(ecai, locate_script, filename:absname("../ecai/priv/locate/elocate")),
    case eunit:test([hlwm_events, erm_locate_watch_tests], [verbose]) of
        ok -> halt(0); _ -> halt(1)
    end.'
