#!/usr/bin/env bash
# Exercise the authenticated phone launcher against GTKGS's fake backend.
set -euo pipefail
kit=$(cd -- "$(dirname -- "$0")" && pwd -P)
erm=$kit/../../apps/erm
profile=$erm/packaging/desktop/pinephone
grep -Fxq 'Environment=ERM_PINEPHONE_DESKTOP=1' "$profile/erm-pinephone.service"
grep -Eq '^Wants=.*erm-pinephone-panel\.service' "$profile/erm-pinephone.service"
grep -Fxq 'ExecStart=/opt/erm-user/erm-phone open home' "$profile/erm-pinephone-home.service"
grep -Fxq 'ExecStart=/opt/erm-user/bin/erm-desktop panel' "$profile/erm-pinephone-panel.service"
for component in home panel; do
    unit=$profile/erm-pinephone-$component.service
    grep -Fxq 'PartOf=erm-pinephone.service' "$unit"
    grep -Fxq 'ConditionEnvironment=ERM_MANAGED_SESSION=1' "$unit"
    grep -Fxq 'ConditionEnvironment=DISPLAY' "$unit"
done
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HOME=$tmp XDG_DATA_HOME=$tmp/data XDG_DATA_DIRS=$tmp/system XDG_CONFIG_HOME=$tmp/config
export ERM_LAYOUT_PROFILE=pinephone
unset DISPLAY ERM_PINEPHONE_DESKTOP ERM_MANAGED_SESSION
lib=$tmp/erm-1
ebin=$lib/ebin
mkdir -p "$ebin" "$lib/priv/layouts" "$XDG_DATA_HOME/applications"
cp "$kit/ui/pinephone.layout.config" "$lib/priv/layouts/"
cat > "$XDG_DATA_HOME/applications/test.desktop" <<'ENTRY'
[Desktop Entry]
Type=Application
Name=Test application
Icon=utilities-terminal
Exec=/bin/true
ENTRY
cat > "$tmp/erm_phone_bridge.erl" <<'ERL'
-module(erm_phone_bridge).
-export([role/0]).
role() -> application:get_env(erm, test_role, session).
ERL
cat > "$tmp/erm_cli_apps.erl" <<'ERL'
-module(erm_cli_apps).
-export([open/1, list/0]).
list() -> [{N, N} || N <- ["home","chat","dashboard","node-unlock","workbench","games","maps"]].
open(Name) -> phone_test_owner ! {opened, Name}, ok.
ERL
cat > "$tmp/erm_phone_power.erl" <<'ERL'
-module(erm_phone_power).
-export([ensure_started/1]).
ensure_started(session) -> phone_test_owner ! controls, ok.
ERL
cat > "$tmp/erm_phone_power_ui.erl" <<'ERL'
-module(erm_phone_power_ui).
-export([show/2]).
show(Page, session) -> phone_test_owner ! {power, Page}, ok.
ERL
cat > "$tmp/phone_test_sup.erl" <<'ERL'
-module(phone_test_sup).
-export([init/1]).
init([]) -> {ok, {#{}, []}}.
ERL
erlc -Werror -o "$ebin" "$erm/src/gtknode4_backend.erl"
erlc -Werror -pa "$ebin" -o "$ebin" "$tmp/"*.erl "$erm/test/erm_games_ui_fake.erl" "$kit/ui/erm_pinephone.erl" \
    "$erm/src/"{erm_log,erm_theme,gtknode4,gtknode4_fake,gtknode4_sup,gtkgs,gtkgs_motion,erm_launcher*,erm_appmenu}.erl
erl +S 2:2 -boot no_dot_erlang -noshell -pa "$ebin" -eval '
    application:set_env(erm, log_to_file, false),
    {ok, Gtk} = gtknode4_sup:start_link(#{mode => fake, backend => erm_games_ui_fake}),
    ok = gtknode4:await_ready(1000),
    {ok, Sup} = supervisor:start_link({local,erm_sup},phone_test_sup,[]),
    ok = erm_pinephone:show(),
    true = is_pid(whereis(erm_pinephone)),
    undefined = whereis(erm_launcher),
    ok = gen_server:stop(erm_pinephone),
    true = os:putenv("ERM_PINEPHONE_DESKTOP","1"),
    {error, not_a_user_session} = erm_pinephone:show(),
    true = os:putenv("ERM_MANAGED_SESSION","1"),
    {error, not_a_user_session} = erm_pinephone:show(),
    true = os:putenv("DISPLAY",":1"),
    true = register(phone_test_owner,self()),
    Get = fun(Name) -> gen_server:call(gtkgs:server(),{read,whereis(erm_launcher),Name,id}) end,
    lists:foreach(fun(Role) ->
        ok = application:set_env(erm,test_role,Role),
        ok = erm_pinephone:show(),
        Pid = whereis(erm_launcher),
        true = is_pid(Pid),
        ok = erm_pinephone:show(),
        Pid = whereis(erm_launcher),
        undefined = whereis(erm_pinephone),
        Buttons = gtkgs:read(Get(launcher_list),children),
        Apps = [gtkgs:read(B,label) || B <- Buttons],
        [Chat] = [B || B <- Buttons, gtkgs:read(B,label) =:= <<"ECAI Chat">>],
        [Work] = [B || B <- Buttons, gtkgs:read(B,label) =:= <<"ERM Workbench">>],
        false = lists:member(<<"ERM Home">>,Apps),
        [Terminal] = [B || B <- Buttons, gtkgs:read(B,label) =:= <<"Test application">>],
        <<"utilities-terminal">> = gtkgs:read(Terminal,icon_name),
        Settings = filename:join(filename:basedir(user_config,"erm"),"launcher.json"),
        Click = fun(Key) ->
            ok = gtkgs:inject(Get(Key),clicked,#{}),
            _ = sys:get_state(Pid)
        end,
        Check = fun(Place, Columns, Icon, Height) ->
            [Bar] = gtkgs:read(Get(Place),children),
            Bar = Get(launcher_bar),
            #{max_children := Columns} = gtkgs:read(Get(launcher_list),options),
            #{icon_position := Icon,min_height := Height} = gtkgs:read(Work,options),
            Scroll = Get(launcher_scroll),
            Scroll = gtkgs:read(Get(launcher_list),parent)
        end,
        case Role of
            session ->
                Check(launcher_bottom,6,top,108),
                ok = gtkgs:inject(Get(launcher_search),changed,#{text => <<"wORk">>}),
                Click(launcher_view),
                Click(launcher_position),
                Check(launcher_top,1,start,64),
                <<"wORk">> = gtkgs:read(Get(launcher_search),text),
                false = gtkgs:read(Chat,shown),
                true = gtkgs:read(Work,shown),
                ok = gtkgs:inject(Work,clicked,#{}),
                receive {opened,"workbench"} -> ok after 1000 -> error(workbench_failed) end,
                {ok, Saved} = file:read_file(Settings),
                #{<<"view">> := <<"list">>,<<"search">> := <<"top">>} = json:decode(Saved),
                ok = erm_pinephone:show();
            owner ->
                %% A fresh launcher uses saved preferences without retaining a search.
                Check(launcher_top,1,start,64),
                <<>> = gtkgs:read(Get(launcher_search),text),
                Click(launcher_position),
                Click(launcher_view),
                Check(launcher_bottom,6,top,108),
                {ok, Saved} = file:read_file(Settings),
                #{<<"view">> := <<"icons">>,<<"search">> := <<"bottom">>} = json:decode(Saved)
        end,
        receive controls -> ok after 1000 -> error(no_phone_controls) end,
        lists:foreach(fun({Label, Page}) ->
            [Button] = [B || B <- Buttons,gtkgs:read(B,label) =:= Label],
            ok = gtkgs:inject(Button,clicked,#{}),
            receive {power,Page} -> ok after 1000 -> error({page_not_launched, Page}) end
        end, [{<<"Power & screen">>,settings}, {<<"Power menu">>,menu}]),
        [Dashboard] = [B || B <- Buttons,gtkgs:read(B,label) =:= <<"DamageBDD dashboard">>],
        ok = gtkgs:inject(Dashboard,clicked,#{}),
        receive {opened,"dashboard"} -> ok after 1000 -> error(dashboard_not_launched) end,
        true = lists:member(<<"Test application">>,Apps),
        true = (Role =:= owner) =:= lists:member(<<"Unlock node">>,Apps),
        ok = gtkgs:inject(Get(launcher_window),hidden,#{}),
        ok = gen_server:call(Pid,show),
        Pid = whereis(erm_launcher),
        ok = supervisor:terminate_child(Sup,erm_launcher)
    end,[session,owner]),
    Pref = filename:join(filename:basedir(user_config,"erm"),"launcher.json"),
    ok = file:write_file(Pref, <<"{invalid}">>),
    #{view := icons, search := bottom} = erm_launcher_settings:load(desktop),
    ok = file:delete(Pref),
    ok = file:make_symlink(Pref ++ ".other", Pref),
    {error, unsafe_path} = erm_launcher_settings:save(#{view => list, search => top}),
    false = filelib:is_file(Pref ++ ".other"),
    ok = gen_server:stop(Sup),
    ok = gen_server:stop(Gtk),
    io:format("ERM PinePhone desktop and panel launch checks passed.~n"), halt().'
