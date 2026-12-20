#!/usr/bin/env bash
# Exercise the real GTKGS widget tree with a fake renderer and inert power actions.
set -euo pipefail
erm=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HOME=$tmp XDG_CONFIG_HOME=$tmp/config XDG_DATA_HOME=$tmp/data
cd "$tmp"
cat > erm_phone_power.erl <<'ERL'
-module(erm_phone_power).
-export([settings/0, save/1, action/1]).
settings() -> #{short_press => screen_off, long_press => menu, timeout => 15, hold_ms => 800}.
save(M) -> test_owner ! {saved, M}, application:get_env(erm, save_result, ok).
action(A) -> test_owner ! {action, A}, ok.
ERL
erlc -Werror -o . "$erm/src/gtknode4_backend.erl"
erlc -Werror -pa "$tmp" -o . erm_phone_power.erl "$erm/test/erm_games_ui_fake.erl" \
    "$erm/src/"{erm_log,erm_theme,gtknode4,gtknode4_fake,gtknode4_sup,gtkgs,gtkgs_motion,erm_phone_power_ui}.erl
erl +S 2:2 -boot no_dot_erlang -noshell -pa "$tmp" -eval '
    application:set_env(erm, log_to_file, false),
    {ok, Gtk} = gtknode4_sup:start_link(#{mode => fake, backend => erm_games_ui_fake}),
    ok = gtknode4:await_ready(1000),
    true = register(test_owner, self()),
    UI = erm_phone_power_ui,
    Sync = fun() -> sys:get_state(UI), ok end,
    Get = fun(Name) -> gen_server:call(gtkgs:server(), {read, whereis(UI), Name, id}) end,
    Text = fun(Name) -> gtkgs:read(Get(Name), text) end,
    Click = fun(Name) ->
        Button = case Name of
            {step, Key, _} ->
                Row = gtkgs:read(Get(Key), parent),
                [B] = [C || C <- gtkgs:read(Row, children), gtkgs:read(C, data) =:= Name],
                B;
            _ -> Get(Name)
        end,
        ok = gtkgs:inject(Button, clicked, #{}),
        Sync()
    end,
    Wait = fun Retry(_, 0) -> error(timeout);
               Retry(Test, N) ->
                    Sync(),
                    case Test() of true -> ok; false -> timer:sleep(10), Retry(Test, N-1) end
           end,
    Hidden = fun() -> Wait(fun() -> not gtkgs:read(Get(power_window), shown) end, 100) end,
    Armed = fun() -> Wait(fun() -> gtkgs:read(Get(power_accept), enabled) end, 100) end,
    Show = fun(Page, Role) -> ok = UI:show(Page, Role), Sync() end,
    Show(settings, session),
    Pid = whereis(UI),
    <<"Screen off">> = Text(short_press),
    <<"Power menu">> = Text(long_press),
    <<"15 seconds">> = Text(timeout),
    Click({step, short_press, -1}),
    Click({step, long_press, -1}),
    Click({step, hold_ms, 1}),
    Click({step, timeout, -1}),
    Show(settings, session),
    Pid = whereis(UI),
    <<"Do nothing">> = Text(short_press),
    <<"Screen off">> = Text(long_press),
    <<"1.2 seconds">> = Text(hold_ms),
    <<"Never">> = Text(timeout),
    Edited = #{short_press => ignore, long_press => screen_off, hold_ms => 1200, timeout => 0},
    ok = application:set_env(erm, save_result, {error, denied}),
    Click(power_save),
    receive {saved, Edited} -> ok after 1000 -> error(no_save) end,
    Wait(fun() -> binary:match(Text(power_note), <<"Could not save">>) =/= nomatch end, 100),
    ok = application:set_env(erm, save_result, ok),
    Click(power_save),
    receive {saved, Edited} -> ok after 1000 -> error(no_retry) end,
    Hidden(),
    Show(menu, session),
    Click(power_settings),
    <<"15 seconds">> = Text(timeout),
    Click(power_cancel),
    Hidden(),
    Show(menu, session),
    Click(power_logout),
    <<"Log out?">> = Text(power_title),
    Click(power_cancel),
    Hidden(),
    Show(menu, session),
    Click(power_shutdown),
    <<"Shut down?">> = Text(power_title),
    false = gtkgs:read(Get(power_accept), enabled),
    Click(power_accept),
    Show(menu, session),
    Click(power_accept),
    receive Unexpected -> error(Unexpected) after 50 -> ok end,
    Click(power_logout),
    Armed(),
    Click(power_accept),
    receive {action, logout} -> ok after 1000 -> error(no_logout) end,
    Hidden(),
    Click(power_shutdown),
    Hidden(),
    ok = gen_server:stop(UI),

    {error, forbidden} = UI:show(settings, greeter),
    Show({confirm, reboot}, greeter),
    <<"Restart?">> = Text(power_title),
    Click(power_cancel),
    Hidden(),
    Show(menu, greeter),
    {error, _} = Get(power_logout),
    {error, _} = Get(power_settings),
    {error, _} = Get(power_editor),
    UI ! {gtkgs, power_logout, click, logout, []},
    Sync(),
    <<"Power">> = Text(power_title),
    Click(power_blank),
    receive {action, screen_off} -> ok after 1000 -> error(no_screen_off) end,
    Hidden(),
    Show(menu, greeter),
    Click(power_shutdown),
    <<"Shut down?">> = Text(power_title),
    Armed(),
    Click(power_accept),
    receive {action, poweroff} -> ok after 1000 -> error(no_poweroff) end,
    Hidden(),
    Show(menu, greeter),
    ok = UI:close(),
    Hidden(),
    ok = gen_server:stop(UI),
    ok = gen_server:stop(Gtk),
    io:format("ERM Power controls, confirmations and greeter restrictions passed.~n"), halt().'
