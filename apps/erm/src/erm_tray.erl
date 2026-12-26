%% A StatusNotifierItem for the ERM panel or any session bus watcher.
%% The menu runs in GTKGS. Only live, locally created buttons run actions.
-module(erm_tray).
-behaviour(gen_server).

-export([start_link/0, start_link/1, show/0, set_tooltip/1, set_icon/1,
         update_menu/1, notify/2, open/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-ifdef(TEST).
-export([default_menu/0, dispatch/2]).
-endif.

-define(BUS, <<"org.freedesktop.DBus">>).
-define(PROPS, <<"org.freedesktop.DBus.Properties">>).
-define(WATCH, <<"org.kde.StatusNotifierWatcher">>).
-define(ITEM, <<"org.kde.StatusNotifierItem">>).
-define(PATH, <<"/StatusNotifierItem">>).

-record(state, {conn, tooltip, icon, menu, on_menu, window, monitor, buttons = #{}}).

start_link() -> start_link([]).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

%% Also usable as a launcher on a desktop without a notification area.
show() -> gen_server:call(?MODULE, show).
set_tooltip(Text) -> gen_server:cast(?MODULE, {set_tooltip, Text}).
set_icon(Path) -> gen_server:cast(?MODULE, {set_icon, Path}).
update_menu(Menu) -> gen_server:cast(?MODULE, {update_menu, Menu}).
notify(Title, Message) -> gen_server:cast(?MODULE, {notify, Title, Message}).
open(Target) -> gen_server:cast(?MODULE, {open, Target}).

init(Opts) ->
    process_flag(trap_exit, true),
    self() ! connect,
    Icon = case icon(proplists:get_value(icon, Opts)) of
        error -> default_icon();
        Value -> Value
    end,
    {ok, #state{tooltip = text(proplists:get_value(tooltip, Opts, "ECAI Desktop")),
                icon = Icon, menu = proplists:get_value(menu, Opts, default_menu()),
                on_menu = proplists:get_value(on_menu, Opts)}}.

handle_call(show, _, S) ->
    {Result, New} = present(S),
    {reply, Result, New};
handle_call(_, _, S) -> {reply, {error, unsupported}, S}.

handle_cast({set_tooltip, Title}, S) ->
    New = S#state{tooltip = text(Title)},
    announce(New, <<"NewTitle">>),
    announce(New, <<"NewToolTip">>),
    case S#state.window of
        undefined -> ok;
        Window -> try gtkgs:config(Window, {title, New#state.tooltip}) catch _:_ -> ok end
    end,
    {noreply, New};
handle_cast({set_icon, Path}, S) ->
    case icon(Path) of
        error -> {noreply, S};
        Value ->
            announce(S, <<"NewIcon">>),
            {noreply, S#state{icon = Value}}
    end;
handle_cast({update_menu, Menu}, S) when is_list(Menu) ->
    New = S#state{menu = Menu},
    case S#state.window of
        undefined -> {noreply, New};
        _ ->
            {_, Refreshed} = present(dismiss(New)),
            {noreply, Refreshed}
    end;
handle_cast({notify, Title, Message}, S) ->
    spawn(fun() ->
        erm_menu_exec:status("notify-send", ["--", chars(Title), chars(Message)], 3000)
    end),
    {noreply, S};
handle_cast({open, Target}, S) ->
    case chars(Target) of
        [] -> ok;
        [$- | _] -> ok;
        Arg -> spawn(fun() -> erm_menu_exec:status("xdg-open", [Arg], 3000) end)
    end,
    {noreply, S};
handle_cast(_, S) -> {noreply, S}.

handle_info(connect, S = #state{conn = undefined}) ->
    case erm_panel_dbus:open_link(self()) of
        {ok, C} -> {noreply, S#state{conn = C}};
        _ -> retry(S)
    end;
handle_info({'EXIT', C, _}, #state{conn = C} = S) -> retry(S);
handle_info({dbus_ready, C, _}, #state{conn = C} = S) ->
    Match = <<"type='signal',sender='org.freedesktop.DBus',member='NameOwnerChanged',"
              "arg0='org.kde.StatusNotifierWatcher'">>,
    erm_panel_dbus:call(C, ?BUS, <<"/org/freedesktop/DBus">>, ?BUS, <<"AddMatch">>,
                        <<"s">>, [Match], ignore),
    register_item(C),
    {noreply, S};
handle_info({dbus, C, #{type := signal, sender := ?BUS, interface := ?BUS,
                         member := <<"NameOwnerChanged">>, args := [?WATCH, _, <<$:, _/binary>>]}},
            #state{conn = C} = S) ->
    register_item(C),
    {noreply, S};
handle_info({dbus, C, #{type := call} = Msg}, #state{conn = C} = S) ->
    serve(Msg, S),
    {noreply, S};
handle_info(show, S) ->
    {_, New} = present(S),
    {noreply, New};
handle_info({'DOWN', Ref, process, _, _}, S = #state{monitor = Ref}) ->
    {noreply, forget_window(S)};
handle_info({gtkgs, W, destroy, _, _}, S = #state{window = W}) ->
    {noreply, forget_window(S)};
handle_info({gtkgs, W, hidden, _, _}, S = #state{window = W}) ->
    {noreply, dismiss(S)};
handle_info({gtkgs, Button, click, _, _}, S = #state{buttons = Buttons, on_menu = Handler}) ->
    case maps:find(Button, Buttons) of
        {ok, Action} ->
            Next = dismiss(S),
            spawn(fun() -> dispatch(Action, Handler) end),
            {noreply, Next};
        error -> {noreply, S}
    end;
handle_info(_, S) -> {noreply, S}.

terminate(_, #state{conn = C} = S) ->
    dismiss(S),
    case is_pid(C) of true -> exit(C, shutdown); false -> ok end.

retry(S) ->
    erlang:send_after(5000, self(), connect),
    {noreply, S#state{conn = undefined}}.

%% Register by path. The watcher binds it to our unique connection owner.
register_item(C) ->
    erm_panel_dbus:call(C, ?WATCH, <<"/StatusNotifierWatcher">>, ?WATCH,
                        <<"RegisterStatusNotifierItem">>, <<"s">>, [?PATH], ignore).

announce(#state{conn = undefined}, _) -> ok;
announce(#state{conn = C}, Member) ->
    erm_panel_dbus:signal(C, ?PATH, ?ITEM, Member, <<>>, []).

serve(#{path := ?PATH, interface := ?PROPS, member := <<"GetAll">>, args := [?ITEM]} = M, S) ->
    erm_panel_dbus:reply(S#state.conn, M, <<"a{sv}">>, [properties(S)]);
serve(#{path := ?PATH, interface := ?PROPS, member := <<"Get">>, args := [?ITEM, Name]} = M, S) ->
    case maps:find(Name, properties(S)) of
        {ok, Value} -> erm_panel_dbus:reply(S#state.conn, M, <<"v">>, [Value]);
        error -> reject(M, S, <<"UnknownProperty">>)
    end;
serve(#{path := ?PATH, interface := ?ITEM, member := Method, signature := <<"ii">>,
        args := [X, Y]} = M, S) when is_integer(X), is_integer(Y),
        (Method =:= <<"Activate">> orelse Method =:= <<"ContextMenu">> orelse
         Method =:= <<"SecondaryActivate">>) ->
    erm_panel_dbus:reply(S#state.conn, M, <<>>, []),
    self() ! show;
serve(M, S) -> reject(M, S, <<"UnknownMethod">>).

reject(M, S, Error) ->
    erm_panel_dbus:error_reply(S#state.conn, M, <<"org.freedesktop.DBus.Error.", Error/binary>>, Error).

properties(#state{tooltip = Title, icon = {Name, Pixmaps}}) ->
    #{<<"Title">> => {<<"s">>, Title}, <<"Id">> => {<<"s">>, <<"erm">>},
      <<"Category">> => {<<"s">>, <<"ApplicationStatus">>},
      <<"Status">> => {<<"s">>, <<"Active">>},
      <<"IconName">> => {<<"s">>, Name}, <<"IconPixmap">> => {<<"a(iiay)">>, Pixmaps},
      <<"ToolTip">> => {<<"(sa(iiay)ss)">>, {Name, [], Title, <<>>}},
      <<"ItemIsMenu">> => {<<"b">>, true}, <<"Menu">> => {<<"o">>, <<"/NO_DBUSMENU">>}}.

%% The host accepts theme names or bounded ARGB pixel buffers, never paths.
default_icon() ->
    Priv = case code:priv_dir(erm) of {error, _} -> "priv"; Dir -> Dir end,
    case bitmap(filename:join([Priv, "icons", "logo_22x22.bmp"])) of
        error -> {<<"applications-system">>, []};
        Value -> Value
    end.

icon(undefined) -> error;
icon(Value) ->
    Name = text(Value),
    case filelib:is_regular(Name) of
        true -> bitmap(Name);
        false ->
            case re:run(Name, <<"\\A[a-zA-Z0-9_][a-zA-Z0-9_.+-]{0,254}\\z">>, [{capture, none}]) of
                match -> {Name, []};
                nomatch -> error
            end
    end.

%% ERM ships bottom-up, uncompressed 24-bit BMP icons with padded rows.
bitmap(Path) ->
    case file:open(Path, [read, raw, binary]) of
        {ok, File} ->
            try
                {ok, <<"BM", _:8/binary, Offset:32/little, 40:32/little,
                       W:32/little, H:32/little, 1:16/little, 24:16/little, 0:32/little>>}
                    = file:read(File, 34),
                true = W > 0 andalso H > 0 andalso W =< 512 andalso H =< 512,
                Stride = ((W * 3 + 3) div 4) * 4,
                {ok, Pixels} = file:pread(File, Offset, Stride * H),
                true = byte_size(Pixels) =:= Stride * H,
                Rows = [<< <<255,R,G,B>> || <<B,G,R>> <= binary:part(Row, 0, W * 3) >>
                        || <<Row:Stride/binary>> <= Pixels],
                {<<>>, [{W, H, iolist_to_binary(lists:reverse(Rows))}]}
            catch error:_ -> error
            after file:close(File) end;
        _ -> error
    end.

present(#state{window = Window} = S) when Window =/= undefined ->
    {gtkgs:config(Window, {show, true}), S};
present(S) ->
    case erm_gtk_session:ensure_ready() of
        ok -> build_window(S);
        {error, _} = Error -> {Error, S}
    end.

build_window(S) ->
    Server = gtkgs:server(),
    {W, H} = case os:getenv("ERM_LAYOUT_PROFILE") of
        "pinephone" -> {360, 640};
        _ -> {330, 480}
    end,
    case gtkgs:create(window, Server, [{title, S#state.tooltip}, {wm_class, "erm_tray"},
                                       {width, W}, {height, H}, {show, false}]) of
        {gtkgs_ref, _, _} = Window ->
            try
                {gtkgs_ref, _, _} = Body = gtkgs:create(scrolled, Window,
                    [{orient, vertical}, {spacing, 6}, {margin, 8},
                     {hscroll, never}, {vscroll, automatic}, {expand, true}]),
                Buttons = menu(Body, S#state.menu, #{}),
                ok = gtkgs:config(Window, {show, true}),
                {ok, S#state{window = Window, buttons = Buttons, monitor = monitor(process, Server)}}
            catch error:Why ->
                try gtkgs:destroy(Window) catch _:_ -> ok end,
                {{error, Why}, S}
            end;
        Error -> {Error, S}
    end.

menu(_, [], Buttons) -> Buttons;
menu(Body, [sep | Rest], Buttons) ->
    gtkgs:create(frame, Body, [{height, 8}]),
    menu(Body, Rest, Buttons);
menu(Body, [{submenu, {_, Label}, Children} | Rest], Buttons) when is_list(Children) ->
    gtkgs:create(label, Body, [{text, text(Label)}, {wrap, true}]),
    menu(Body, Rest, menu(Body, Children, Buttons));
menu(Body, [{Action, Label} | Rest], Buttons) ->
    {gtkgs_ref, _, _} = Ref = gtkgs:create(button, Body, [{label, text(Label)},
                                                        {hexpand, true}, {min_height, 48}]),
    menu(Body, Rest, Buttons#{Ref => Action});
menu(Body, [_ | Rest], Buttons) -> menu(Body, Rest, Buttons).

dismiss(S = #state{window = undefined}) -> S;
dismiss(S = #state{window = W}) ->
    try gtkgs:destroy(W) catch _:_ -> ok end,
    forget_window(S).

forget_window(S = #state{monitor = Ref}) ->
    erlang:demonitor(Ref, [flush]),
    S#state{window = undefined, monitor = undefined, buttons = #{}}.

client_menu() ->
    os:getenv("ERM_UNIFIED_SESSION") =:= "1" orelse
        os:getenv("ERM_LAYOUT_PROFILE") =:= "pinephone".

default_menu() ->
    {Apps, Logs} = case client_menu() of
        true -> {[{open_dashboard, "DamageBDD dashboard"}], [{{logs, erm}, "ECAI Desktop logs"}]};
        false -> {[{{app_start, erm}, "Start ERM"}, {{app_stop, erm}, "Stop ERM"},
               {{app_start, damage}, "Start Damage"}, {{app_stop, damage}, "Stop Damage"}],
              [{{logs, erm}, "ECAI Desktop logs"}, {{logs, damage}, "Damage Logs"}]}
    end,
    [{submenu, {apps, "Apps"}, [{open_robotics, "ECAI Robotics Lab"}, {open_ecai_chat, "ECAI Chat"},
        {new_ecai_chat_window, "New ECAI Chat window"}, {volume, "Volume"} | Apps]},
     {submenu, {logs, "Logs"}, Logs}, sep, {quit, "Quit ECAI Desktop"}].

dispatch(open_robotics, _) -> erm_cli_apps:open("robotics");
dispatch(open_ecai_chat, _) -> erm_chat:show();
dispatch(new_ecai_chat_window, _) -> erm_chat:new_window();
dispatch(volume, _) -> erm_volume:show();
dispatch({Action, App}, _) when is_atom(App), (Action =:= app_start orelse Action =:= app_stop) ->
    %% A saved custom menu may still contain the old embedded-node actions.
    case client_menu() andalso (App =:= damage orelse App =:= ecai) of
        true -> {error, system_service};
        false when Action =:= app_start -> application:ensure_all_started(App);
        false -> application:stop(App)
    end;
dispatch({logs, App}, _) when is_atom(App) ->
    Logs = application:get_env(erm, tray_logs, #{}),
    Default = filename:absname(filename:join("log", atom_to_list(App) ++ ".log")),
    erm_logview:open(maps:get(App, Logs, Default));
dispatch(open_dashboard, _) ->
    Default = case client_menu() of
        true -> "http://127.0.0.1:4888/";
        false -> "http://localhost:8080"
    end,
    open(application:get_env(erm, dashboard_url, Default));
dispatch(quit, _) -> init:stop();
dispatch(Action, Fun) when is_function(Fun, 1) -> Fun({menu, Action});
dispatch(Action, {M,F,A}) -> apply(M, F, [{menu, Action} | A]);
dispatch(restart, _) -> application:stop(erm), application:start(erm);
dispatch(_, _) -> ok.

chars(Text) -> unicode:characters_to_list(text(Text)).
text(Text) ->
    try unicode:characters_to_binary(Text) of
        Bin when is_binary(Bin) -> binary:replace(Bin, <<0>>, <<>>, [global]);
        _ -> <<>>
    catch error:_ -> <<>> end.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

status_item_test() ->
    ?assertEqual(error, icon(<<"bad\nname">>)),
    ?assertEqual(error, icon(<<"../missing.png">>)),
    S = #state{tooltip = <<"ERM">>, icon = icon(<<"audio-speakers">>)},
    Properties = properties(S),
    ?assertEqual({<<"s">>, <<"audio-speakers">>}, maps:get(<<"IconName">>, Properties)),
    Frame = erm_panel_dbus_wire:encode(#{type => return, serial => 1, signature => <<"a{sv}">>,
                                         args => [Properties]}),
    ?assertMatch({ok, #{args := [Properties]}, <<>>}, erm_panel_dbus_wire:next(Frame)).
-endif.
