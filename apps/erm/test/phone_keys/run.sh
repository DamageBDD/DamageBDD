#!/usr/bin/env bash
# Test only on a private Xvfb server. Never synthesize power keys on the host.
set -euo pipefail
here=$(cd -- "$(dirname "$0")" && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
command -v xvfb-run >/dev/null || { echo 'Install xvfb-run and libxtst for this test.' >&2; exit 77; }
cd "$tmp"
${CC:-cc} -O2 -Wall -Wextra -Werror "$here/../../c_src/erm_phone_keys.c" \
    $(pkg-config --cflags --libs x11) -o keys
${CC:-cc} -Wall -Wextra -Werror "$here/buttons.c" \
    $(pkg-config --cflags --libs x11) -l:libXtst.so.6 -o buttons
xvfb-run -a timeout 10 bash -eu -c '
    coproc KEYS { exec ./keys; }
    pid=$KEYS_PID input=${KEYS[1]} output=${KEYS[0]}
    read -t 2 -u "$output" line
    [[ $line == ready ]]
    if ./keys </dev/null > second; then echo "Duplicate grab accepted" >&2; exit 1; fi
    [[ ! -s second ]]
    ./buttons
    for expected in down up volume-up volume-down down up; do
        read -t 2 -u "$output" line
        [[ $line == "$expected" ]]
    done
    exec {input}>&-
    wait "$pid"
    [[ $(./keys </dev/null) == ready ]]
'
echo 'Phone power, repeat suppression, volume buttons and port cleanup passed.'

[[ ${1:-} == --with-dpms ]] || exit 0
# Use the same NIF as the ARM build. Xvfb supports the X saver even where
# there is no DPMS hardware. Stub the menu, never log out or shut down.
export HOME=$tmp XDG_CONFIG_HOME=$tmp/config
mkdir -p erm-1/{ebin,priv}
cp keys erm-1/priv/erm_phone_keys
otp=$(erl +S 2:2 -boot no_dot_erlang -noshell -eval 'io:format("~s", [code:root_dir()]), halt().')
${CC:-cc} -O2 -fPIC -shared -I"$otp/usr/include" "$here/../../c_src/erm_dpms_nif.c" \
    -o erm-1/priv/erm_dpms_nif.so $(pkg-config --cflags --libs xcb xcb-dpms xcb-screensaver)
cat > erm_phone_power_ui.erl <<'ERL'
-module(erm_phone_power_ui).
-export([show/2, close/0]).
show(menu, session) -> observer ! menu, ok.
close() -> observer ! blank, ok.
ERL
erlc -o erm-1/ebin "$here/../../src/"{erm_dpms,erm_phone_power}.erl erm_phone_power_ui.erl
xvfb-run -a timeout 40 erl +S 2:2 -boot no_dot_erlang -pa erm-1/ebin -noshell -eval '
    true = register(observer, self()),
    {ok, Pid} = erm_phone_power:start_link(session),
    Config = erm_phone_power:settings(),
    State = fun(Expected) ->
        timer:sleep(400),
        #{screensaver := #{state := Expected}, transition_state := Expected} = erm_dpms:status()
    end,
    State(off),
    #{screensaver_config := #{timeout := 15}} = erm_dpms:status(),
    receive blank -> ok after 20000 -> error(idle_timeout) end,
    State(on),
    [] = os:cmd("./buttons tap"), State(off),
    [] = os:cmd("./buttons tap"),
    receive blank -> ok after 2000 -> error(no_short_press) end,
    State(on),
    [] = os:cmd("./buttons hold"), State(off),
    receive Any -> error({wake_event, Any}) after 150 -> ok end,
    [] = os:cmd("./buttons hold"), State(off),
    receive menu -> ok after 1000 -> error(no_menu) end,
    lists:foreach(fun(Sec) ->
        ok = erm_phone_power:save(Config#{timeout := Sec}),
        #{screensaver_config := #{timeout := Sec}} = erm_dpms:status()
    end, [0,30]),
    ok = gen_server:stop(Pid), halt().'
echo 'Native X11 idle timeout, power key, wake and live screen settings passed.'
