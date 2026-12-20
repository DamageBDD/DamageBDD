#!/usr/bin/env bash
# Real OTP manager and port. No access to physical buttons, displays or logind.
set -euo pipefail
umask 077
erm=$(cd -- "$(dirname "$0")/../.." && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HOME="$tmp" XDG_CONFIG_HOME="$tmp/config" XDG_RUNTIME_DIR="$tmp/runtime"
export ERM_LAYOUT_PROFILE=pinephone ERM_MANAGED_SESSION=1 DISPLAY=:91
unset XAUTHORITY DBUS_SESSION_BUS_ADDRESS
cd "$tmp"
mkdir -p bin erm-1/{ebin,priv} "$XDG_RUNTIME_DIR"
cat > erm-1/priv/erm_phone_keys <<'SH'
#!/bin/sh
echo ready 2>/dev/null || exit 0
while IFS= read -r event; do printf '%s\n' "$event"; done
SH
chmod 700 erm-1/priv/erm_phone_keys

cat > erm_phone_power_ui.erl <<'ERL'
-module(erm_phone_power_ui).
-export([show/2,close/0]).
show(Page,Role) -> owner ! {action,{Page,Role}}, ok.
close() -> ok.
ERL
cat > erm_dm_auth.erl <<'ERL'
-module(erm_dm_auth).
-export([status/0]).
status() -> #{phase=>application:get_env(erm,phase,idle)}.
ERL
cat > erm_dm_ops.erl <<'ERL'
-module(erm_dm_ops).
-export([run/3]).
run(Executable,Args,_) -> owner ! {action,{Executable,Args}}, {ok,<<>>}.
ERL
cat > erm_dpms.erl <<'ERL'
-module(erm_dpms).
-export([start_link/1,sleep/0,wake/0,set_screensaver_timeout/1,set_dpms_timeouts/3]).
start_link(Options) -> owner ! {display,Options}, gen_event:start_link().
sleep() -> owner ! {action,blank}, ok.
wake() -> owner ! {action,wake}, ok.
set_screensaver_timeout(S) -> owner ! {timeout,S}, ok.
set_dpms_timeouts(0,0,0) -> ok.
ERL
cp "$erm/test/phone_power/manager.erl.fixture" manager.erl
erlc -Werror -o erm-1/ebin "$erm/src/erm_phone_power.erl" ./*.erl
erl +S 2:2 -boot no_dot_erlang -noshell -pa "$tmp/erm-1/ebin" -eval '
    true = os:putenv("PATH",filename:join(os:getenv("HOME"),"bin")),
    ok = manager:run(), halt().'
