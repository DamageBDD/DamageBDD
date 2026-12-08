#!/bin/sh
# Compile real modules into a private VM; fixtures never enter a release build.
set -eu
export PYTHONDONTWRITEBYTECODE=1
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../../../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
export TMUX_ISOLATED_TMP="$tmp"
export TMUX_ISOLATED_EBIN="$tmp/ebin"
mkdir "$TMUX_ISOLATED_EBIN"
export TMUX_CONTROL_FIXTURE_SCRIPT="$tmp/fake_control.py"
export TMUX_WORKSPACE_FIXTURE_SCRIPT="$tmp/fake_workspace_tmux.py"
export TMUX_TERMINAL_FIXTURE_SCRIPT="$tmp/terminal_recorder.py"
export TMUX_HC_FIXTURE_SCRIPT="$tmp/herbstclient.py"
export TMUX_OWNER_FIXTURE_SCRIPT="$tmp/systemd-run.py"
cp "$here/fake_control.py.fixture" "$TMUX_CONTROL_FIXTURE_SCRIPT"
cp "$here/fake_workspace_tmux.py.fixture" "$TMUX_WORKSPACE_FIXTURE_SCRIPT"
cp "$here/terminal_recorder.py.fixture" "$TMUX_TERMINAL_FIXTURE_SCRIPT"
cp "$here/herbstclient.py.fixture" "$TMUX_HC_FIXTURE_SCRIPT"
cp "$here/systemd_run.py.fixture" "$TMUX_OWNER_FIXTURE_SCRIPT"
chmod +x "$TMUX_CONTROL_FIXTURE_SCRIPT" "$TMUX_WORKSPACE_FIXTURE_SCRIPT"
chmod +x "$TMUX_TERMINAL_FIXTURE_SCRIPT" "$TMUX_HC_FIXTURE_SCRIPT" "$TMUX_OWNER_FIXTURE_SCRIPT"
cp "$here/control_tests.erl.fixture" "$tmp/control_tests.erl"
cp "$here/erm_tmux_log_tests.erl.fixture" "$tmp/erm_tmux_log_tests.erl"
cp "$here/socket_probe.erl.fixture" "$tmp/socket_probe.erl"
if [ -z "${ERM_TEST_YAMERL_EBIN:-}" ]; then
    for candidate in "$root"/_build/*/lib/yamerl/ebin; do
        if [ -f "$candidate/yamerl_constr.beam" ]; then
            ERM_TEST_YAMERL_EBIN=$candidate
            break
        fi
    done
fi
if [ ! -f "${ERM_TEST_YAMERL_EBIN:-}/yamerl_constr.beam" ]; then
    echo 'Set ERM_TEST_YAMERL_EBIN to the compiled yamerl ebin directory.' >&2
    exit 1
fi
export ERM_TEST_YAMERL_EBIN
erlc -Werror -I "$root/apps/erm/include" -I "$root/apps/erm/src" -o "$TMUX_ISOLATED_EBIN" \
    "$root/apps/erm/src/tmux_control.erl" \
    "$root/apps/erm/src/erm_tmux.erl" \
    "$root/apps/erm/src/hlwm_events.erl" \
    "$root/apps/erm/src/erm_otp_compat.erl" \
    "$tmp/control_tests.erl" \
    "$tmp/erm_tmux_log_tests.erl" \
    "$tmp/socket_probe.erl"
# Only this isolated copy accepts a test transport; release builds always
# probe the actual AF_UNIX listener before adopting/replacing an endpoint.
erlc -Werror -DTEST -I "$root/apps/erm/include" -I "$root/apps/erm/src" \
    -o "$TMUX_ISOLATED_EBIN" "$root/apps/erm/src/tmux_py.erl"
erl -noshell -pa "$TMUX_ISOLATED_EBIN" -eval '
case eunit:test([control_tests, erm_tmux_log_tests], [verbose]) of
    ok -> halt(0);
    _ -> halt(1)
end.'
python3 "$here/workspace_tests.py" -v "$@"
python3 "$here/server_owner_tests.py" -v
python3 "$here/real_tmux.py"
