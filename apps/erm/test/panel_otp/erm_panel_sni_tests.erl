-module(erm_panel_sni_tests).
-include_lib("eunit/include/eunit.hrl").

-define(BUS, <<"org.freedesktop.DBus">>).
-define(ROOT, <<"/StatusNotifierWatcher">>).
-define(WATCH, <<"org.kde.StatusNotifierWatcher">>).
-define(PROPS, <<"org.freedesktop.DBus.Properties">>).
-define(ITEM, <<"org.kde.StatusNotifierItem">>).

endpoint_test() ->
    ?assertEqual({<<"org.example.Tray">>, <<"/StatusNotifierItem">>},
                 erm_panel_sni:endpoint(<<"org.example.Tray">>)),
    ?assertEqual({<<":1.2">>, <<"/Tray/First">>},
                 erm_panel_sni:endpoint(<<":1.2/Tray/First">>)),
    lists:foreach(fun(Bad) -> ?assertEqual(error, erm_panel_sni:endpoint(Bad)) end,
                  [<<"bad">>, <<"/First">>, <<"org.x//item">>, <<"org.x/b-ad">>, false]).

attention_pixmap_test() ->
    Argb = <<255,0,254,0>>,
    P = #{<<"IconName">> => {<<"s">>, <<"example">>},
          <<"IconPixmap">> => {<<"a(iiay)">>, [{2,2,<<"bad">>},{1,1,Argb},{-1,0,<<>>}]}},
    ?assertEqual({<<"example">>, {1,1,Argb}}, erm_panel_sni:icon(P, true)),
    ?assertEqual({<<"example">>, undefined}, erm_panel_sni:icon(
        P#{<<"IconPixmap">> => {<<"a(iiay)">>, <<"bad">>}}, false)),
    ?assertEqual({<<"warning">>, undefined}, erm_panel_sni:icon(
        P#{<<"AttentionIconName">> => {<<"s">>, <<"warning">>}}, true)).

nested_menu_test() ->
    Child = row(5, #{<<"label">> => {<<"s">>, <<"_View__Info">>}}, []),
    Root = row(3, #{<<"label">> => {<<"s">>, <<"More">>},
                    <<"enabled">> => {<<"b">>,false}}, [Child]),
    Hidden = row(1, #{<<"visible">> => {<<"b">>,false}}, [Child]),
    ?assertMatch([#{id := 3, enabled := false},
                  #{id := 5, enabled := false, label := <<"  View_Info">>}],
                 erm_panel_sni:menu_rows([Root, Hidden], 0, true)).

row(Id, Props, Children) -> {<<"(ia{sv}av)">>, {Id, Props, Children}}.

%% These tests own session-bus names. Only run them on a private daemon.
bus_test_() ->
    case {os:getenv("ERM_PANEL_TEST_SESSION"), os:getenv("DBUS_SESSION_BUS_ADDRESS")} of
        {"1", Address} when is_list(Address), Address =/= [] ->
            [{timeout, 20, fun() -> fixture(Scenario) end} ||
                Scenario <- [fun lifecycle/2, fun existing_watcher/2]];
        _ -> []
    end.

fixture(Scenario) ->
    {ok, Bus} = erm_panel_dbus:open_link(self()),
    unlink(Bus),
    try
        receive
            {dbus_ready, Bus, Name} -> Scenario(Bus, Name)
        after 4000 -> error(no_test_bus)
        end
    after
        case whereis(erm_panel_sni) of
            undefined -> ok;
            Host -> gen_server:stop(Host)
        end,
        exit(Bus, shutdown)
    end.

call(Bus, Dest, Path, Interface, Member, Signature, Args) ->
    Ref = make_ref(),
    erm_panel_dbus:call(Bus, Dest, Path, Interface, Member, Signature, Args, Ref),
    receive {dbus_reply, Ref, Result} -> Result after 4000 -> error({call_timeout, Member}) end.

daemon(Bus, Member, Signature, Args) ->
    call(Bus, ?BUS, <<"/org/freedesktop/DBus">>, ?BUS, Member, Signature, Args).

start_panel() ->
    {ok, _} = erm_panel_sni:start_link(),
    ok = erm_panel_sni:subscribe().

wait_owner(_, 0) -> error(no_watcher);
wait_owner(Bus, Left) ->
    case daemon(Bus, <<"NameHasOwner">>, <<"s">>, [?WATCH]) of
        {ok, [true]} -> ok;
        _ -> timer:sleep(30), wait_owner(Bus, Left-1)
    end.

items(Length) ->
    receive
        {panel_items, Views} when length(Views) =:= Length -> Views;
        {panel_items, _} -> items(Length)
    after 3000 -> error({missing_icons, Length}) end.

method(Bus, Expected) ->
    receive
        {dbus, Bus, #{type := call, member := Expected} = M} -> M
    after 3000 -> error({missing_method, Expected}) end.

respond(Bus, Status) ->
    Msg = method(Bus, <<"GetAll">>),
    ?assertMatch(#{args := [?ITEM]}, Msg),
    Props = #{<<"Status">> => {<<"s">>, Status}, <<"Title">> => {<<"s">>, <<"Example">>},
              <<"IconPixmap">> => {<<"a(iiay)">>, [{1,1,<<255,1,2,3>>}]},
              <<"Menu">> => {<<"o">>, <<"/Menu">>}},
    erm_panel_dbus:reply(Bus, Msg, <<"a{sv}">>, [Props]).

register_item(Bus, Name) ->
    call(Bus, ?WATCH, ?ROOT, ?WATCH, <<"RegisterStatusNotifierItem">>, <<"s">>, [Name]).

lifecycle(Bus, Unique) ->
    start_panel(),
    wait_owner(Bus, 100),
    ?assertMatch({error, _}, register_item(Bus, <<"invalid">>)),
    ?assertEqual({ok, []}, register_item(Bus, <<"/Example">>)),
    ?assertEqual({ok, []}, register_item(Bus, <<"/Example">>)),
    respond(Bus, <<"Active">>),
    Key = <<Unique/binary, "/Example">>,
    ?assertMatch([#{id := Key, attention := false, title := <<"Example">>,
                    pixmap := {1,1,<<255,1,2,3>>}}], items(1)),
    {ok, [Watcher]} = call(Bus, ?WATCH, ?ROOT, ?PROPS, <<"GetAll">>, <<"s">>, [?WATCH]),
    ?assertMatch(#{<<"RegisteredStatusNotifierItems">> := {<<"as">>, [Key]}}, Watcher),
    erm_panel_dbus:signal(Bus, <<"/Example">>, ?PROPS, <<"PropertiesChanged">>,
                          <<"sa{sv}as">>, [?ITEM, #{}, [<<"Status">>]]),
    respond(Bus, <<"NeedsAttention">>),
    ?assertMatch([#{attention := true}], items(1)),
    lists:foreach(fun({What, Method, Args}) ->
        erm_panel_sni:action(Key, What, 12, 37),
        Message = method(Bus, Method),
        ?assertEqual(Args, maps:get(args, Message)),
        erm_panel_dbus:reply(Bus, Message, <<>>, [])
    end, [{activate, <<"Activate">>, [12,37]}, {secondary, <<"SecondaryActivate">>, [12,37]},
          {down, <<"Scroll">>, [-120, <<"vertical">>]}]),
    erm_panel_sni:action(Key, menu, 12, 37),
    erm_panel_dbus:reply(Bus, method(Bus, <<"AboutToShow">>), <<"b">>, [false]),
    Menu = row(4, #{<<"label">> => {<<"s">>, <<"_Inspect">>}}, []),
    erm_panel_dbus:reply(Bus, method(Bus, <<"GetLayout">>),
                         <<"u(ia{sv}av)">>, [1,{0,#{},[Menu]}]),
    receive
        {panel_menu, Key, [#{id := 4, enabled := true, label := <<"Inspect">>}]} -> ok
    after 3000 -> error(no_menu)
    end,
    erm_panel_sni:click(Key, 4),
    Event = method(Bus, <<"Event">>),
    ?assertMatch(#{path := <<"/Menu">>, args := [4,<<"clicked">>,{<<"i">>,0},_]}, Event),
    erm_panel_dbus:reply(Bus, Event, <<>>, []),
    lists:foreach(fun(Status) ->
        erm_panel_dbus:signal(Bus, <<"/Example">>, ?ITEM, <<"NewStatus">>, <<"s">>, [Status]),
        respond(Bus, Status),
        case Status of
            <<"Passive">> -> items(0);
            _ -> ?assertMatch([#{attention := true}], items(1))
        end
    end, [<<"Passive">>, <<"NeedsAttention">>]),
    Service = <<"org.kde.StatusNotifierItem-1234-1">>,
    {ok, [1]} = daemon(Bus, <<"RequestName">>, <<"su">>, [Service, 4]),
    {ok, []} = register_item(Bus, Service),
    respond(Bus, <<"Active">>),
    items(2),
    {ok, [1]} = daemon(Bus, <<"ReleaseName">>, <<"s">>, [Service]),
    ?assertMatch([#{id := Key}], items(1)),
    exit(Bus, shutdown),
    items(0).

existing_watcher(Bus, Name) ->
    {ok, [1]} = daemon(Bus, <<"RequestName">>, <<"su">>, [?WATCH, 4]),
    start_panel(),
    Register = method(Bus, <<"RegisterStatusNotifierHost">>),
    ?assertMatch(#{args := [<<"org.kde.StatusNotifierHost-",_/binary>>]}, Register),
    erm_panel_dbus:reply(Bus, Register, <<>>, []),
    erm_panel_dbus:reply(Bus, method(Bus, <<"Get">>), <<"v">>, [{<<"as">>, [Name]}]),
    respond(Bus, <<"Active">>),
    DefaultKey = <<Name/binary, "/StatusNotifierItem">>,
    ?assertMatch([#{id := DefaultKey}], items(1)),
    erm_panel_dbus:signal(Bus, ?ROOT, ?WATCH, <<"StatusNotifierItemUnregistered">>, <<"s">>, [Name]),
    items(0),
    Key = <<Name/binary, "/Example">>,
    erm_panel_dbus:signal(Bus, ?ROOT, ?WATCH, <<"StatusNotifierItemRegistered">>, <<"s">>, [Key]),
    respond(Bus, <<"Active">>),
    ?assertMatch([#{id := Key}], items(1)),
    {ok, [Name]} = daemon(Bus, <<"GetNameOwner">>, <<"s">>, [?WATCH]),
    {ok, [1]} = daemon(Bus, <<"ReleaseName">>, <<"s">>, [?WATCH]),
    items(0),
    {ok, [Promoted]} = daemon(Bus, <<"GetNameOwner">>, <<"s">>, [?WATCH]),
    ?assertNotEqual(Name, Promoted),
    {ok, []} = register_item(Bus, <<"/Example">>),
    respond(Bus, <<"Active">>),
    ?assertMatch([#{id := Key}], items(1)).
