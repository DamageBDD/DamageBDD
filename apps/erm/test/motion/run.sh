#!/bin/sh
set -eu
motion_root=$(CDPATH= cd -- "$(dirname -- "$0")/../../../.." && pwd)
MOTION_TEST_TMP=$(mktemp -d)
export MOTION_TEST_TMP
trap 'rm -rf "$MOTION_TEST_TMP"' EXIT HUP INT TERM
cd "$motion_root"
make -C apps/erm/c_src/gtknode4
erlc -Werror -o "$MOTION_TEST_TMP" apps/erm/src/gtknode4_backend.erl
erlc -Werror -Derm_isolated -pa "$MOTION_TEST_TMP" -o "$MOTION_TEST_TMP" \
    apps/erm/src/gtkgs.erl apps/erm/src/gtkgs_motion.erl apps/erm/src/gtknode4.erl \
    apps/erm/src/gtknode4_port.erl apps/erm/src/gtknode4_sup.erl \
    apps/erm/src/erm_display.erl apps/erm/src/erm_log.erl apps/erm/src/erm_otp_compat.erl \
    apps/erm/src/erm_voice_events.erl apps/erm/src/erm_voice_widget.erl \
    apps/erm/src/erm_voice_training.erl apps/erm/src/erm_voice_calibration.erl apps/erm/src/erm_voice_profiles.erl apps/erm/src/erm_phrase_codec.erl \
    apps/ecai/src/ecai_voice_ui.erl apps/erm/test/gtkgs_motion_tests.erl
${CC:-cc} -Wall -Wextra -Werror -Iapps/erm/c_src/gtknode4 \
    $(pkg-config --cflags gtk4) apps/erm/test/motion/orbit_scenes_test.c \
    $(pkg-config --libs gtk4) -lm -o "$MOTION_TEST_TMP/orbit_scenes_test"
set -- sh apps/erm/test/run_x11.sh "$MOTION_TEST_TMP" 1280x1024x24
"$@" "$MOTION_TEST_TMP/orbit_scenes_test"
export ERL_EPMD_ADDRESS=127.0.0.1
"$@" erl +S 2 -name "motion_test_$$@127.0.0.1" -setcookie motion_test -noshell -pa "$MOTION_TEST_TMP" \
    -kernel inet_dist_use_interface '{127,0,0,1}' net_ticktime 4 \
    -eval 'case eunit:test(gtkgs_motion_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
