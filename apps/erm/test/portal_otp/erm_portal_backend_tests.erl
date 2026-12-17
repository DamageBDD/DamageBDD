%% Real D-Bus transport on a disposable session. Only the dialog is a fixture.
-module(erm_portal_backend_tests).
-include_lib("eunit/include/eunit.hrl").

-define(BUS, <<"org.freedesktop.DBus">>).
-define(FRONT, <<"org.freedesktop.portal.Desktop">>).
-define(NAME, <<"org.freedesktop.impl.portal.desktop.erm">>).
-define(ROOT, <<"/org/freedesktop/portal/desktop">>).
-define(CHOOSER, <<"org.freedesktop.impl.portal.FileChooser">>).
-define(REQUEST, <<"org.freedesktop.impl.portal.Request">>).
-define(PROPS, <<"org.freedesktop.DBus.Properties">>).
-define(INTRO, <<"org.freedesktop.DBus.Introspectable">>).
-define(DENIED, {error, {<<"org.freedesktop.DBus.Error.AccessDenied">>, _}}).

bus_test_() ->
    case {os:getenv("ERM_PANEL_TEST_SESSION"), os:getenv("DBUS_SESSION_BUS_ADDRESS")} of
        {"1", Address} when is_list(Address), Address =/= [] ->
            {timeout, 25, fun lifecycle/0};
        _ -> []
    end.

connect() ->
    {ok, Bus} = erm_panel_dbus:open_link(self()),
    unlink(Bus),
    receive {dbus_ready, Bus, _} -> Bus
    after 4000 -> error(no_test_bus)
    end.

send(Bus, Dest, Path, Interface, Member, Sig, Args) ->
    Tag = make_ref(),
    erm_panel_dbus:call(Bus, Dest, Path, Interface, Member, Sig, Args, Tag),
    Tag.

await(Tag) ->
    receive {dbus_reply, Tag, Reply} -> Reply
    after 4000 -> error(missing_reply)
    end.

driver(Bus, Method, Sig, Args) ->
    await(send(Bus, ?BUS, <<"/org/freedesktop/DBus">>, ?BUS, Method, Sig, Args)).

call(Bus, Path, Interface, Method, Sig, Args) ->
    await(send(Bus, ?NAME, Path, Interface, Method, Sig, Args)).

request(Bus, Method, Path, Options) ->
    send(Bus, ?NAME, ?ROOT, ?CHOOSER, Method, <<"osssa{sv}">>,
         [Path, <<"org.example.Test">>, <<"x11:abc">>, <<"Choose">>, Options]).

path(N) -> <<"/org/freedesktop/portal/desktop/request/1_42/", (integer_to_binary(N))/binary>>.

created(Bus, Path) ->
    receive
        {dbus, Bus, #{type := signal, interface := ?REQUEST, member := <<"Created">>,
                      path := Path, args := []}} -> ok
    after 2000 -> error(missing_created)
    end.

dialog(Method, Options) ->
    receive
        {dialog, Pid, M, App, Parent, Title, Opts} ->
            ?assertEqual({Method, <<"org.example.Test">>, <<"x11:abc">>, <<"Choose">>, Options},
                         {M, App, Parent, Title, Opts}),
            Pid
    after 2000 -> error(missing_dialog)
    end.

stopped(Ref) ->
    receive {'DOWN', Ref, process, _, killed} -> ok
    after 2000 -> error(dialog_still_running)
    end.

start_backend(Bus) ->
    Test = self(),
    Dialog = fun(Method, App, Parent, Title, Options) ->
        Test ! {dialog, self(), Method, App, Parent, Title, Options},
        receive {result, Result} -> Result end
    end,
    {ok, Pid} = erm_portal_backend:start_link(Dialog),
    receive
        {dbus, Bus, #{sender := ?BUS, member := <<"NameOwnerChanged">>,
                      args := [?NAME, <<>>, <<$:, _/binary>>]}} -> Pid
    after 4000 -> error(backend_not_ready)
    end.

lifecycle() ->
    Bus = connect(),
    Other = connect(),
    try
        {ok, []} = driver(Bus, <<"AddMatch">>, <<"s">>,
                          [<<"type='signal',sender='org.freedesktop.DBus',member='NameOwnerChanged',"
                             "arg0='org.freedesktop.impl.portal.desktop.erm'">>]),
        {ok, []} = driver(Bus, <<"AddMatch">>, <<"s">>,
                          [<<"type='signal',interface='org.freedesktop.impl.portal.Request'">>]),
        {ok, [1]} = driver(Bus, <<"RequestName">>, <<"su">>, [?FRONT, 4]),
        Backend = start_backend(Bus),
        try
            round_trip(Bus, Other),
            cancellation(Bus, Other),
            overload(Bus, Other)
        after gen_server:stop(Backend)
        end,
        receive
            {dbus, Bus, #{sender := ?BUS, member := <<"NameOwnerChanged">>,
                          args := [?NAME, _, <<>>]}} -> ok
        after 3000 -> error(name_not_released)
        end,
        %% In this launch order the backend starts before the desktop portal.
        {ok, [1]} = driver(Other, <<"ReleaseName">>, <<"s">>, [?FRONT]),
        New = start_backend(Bus),
        ?assertMatch(?DENIED, await(request(Bus, <<"OpenFile">>, path(1), #{}))),
        {ok, [1]} = driver(Bus, <<"RequestName">>, <<"su">>, [?FRONT, 4]),
        request(Bus, <<"OpenFile">>, path(1), #{}),
        Worker = monitor(process, dialog(open, #{})),
        gen_server:stop(New),
        stopped(Worker)
    after
        exit(Bus, shutdown),
        exit(Other, shutdown)
    end.

round_trip(Bus, Other) ->
    ?assertMatch(?DENIED, await(request(Other, <<"OpenFile">>, path(1), #{}))),
    ?assertMatch({error, {<<"org.freedesktop.DBus.Error.InvalidArgs">>, _}},
                 call(Bus, ?ROOT, ?CHOOSER, <<"OpenFile">>, <<"s">>, [<<"bad">>])),
    {ok, [Xml]} = call(Bus, ?ROOT, ?INTRO, <<"Introspect">>, <<>>, []),
    [?assertNotEqual(nomatch, binary:match(Xml, M)) ||
        M <- [?CHOOSER, <<"OpenFile">>, <<"SaveFile">>, <<"SaveFiles">>]],
    ?assertEqual({ok, [#{<<"version">> => {<<"u">>, 4}}]},
                 call(Bus, ?ROOT, ?PROPS, <<"GetAll">>, <<"s">>, [?CHOOSER])),
    Filter = {<<"Images">>, [{0, <<"*.png">>}, {1, <<"image/jpeg">>}]},
    Opts = #{<<"filters">> => {<<"a(sa(us))">>, [Filter]}, <<"multiple">> => {<<"b">>, true}},
    Tag = request(Bus, <<"OpenFile">>, path(1), Opts),
    created(Bus, path(1)),
    Pid = dialog(open, Opts),
    ?assertEqual({ok, [{<<"u">>, 2}]},
                 call(Bus, path(1), ?PROPS, <<"Get">>, <<"ss">>, [?REQUEST, <<"version">>])),
    ?assertMatch(?DENIED, call(Other, path(1), ?REQUEST, <<"Close">>, <<>>, [])),
    ?assertMatch({error, {<<"org.freedesktop.DBus.Error.InvalidArgs">>, _}},
                 await(request(Bus, <<"SaveFile">>, path(1), #{}))),
    Result = #{<<"uris">> => {<<"as">>, [<<"file:///tmp/a%20b.png">>]},
               <<"current_filter">> => {<<"(sa(us))">>, Filter}},
    Pid ! {result, {0, Result}},
    ?assertEqual({ok, [0, Result]}, await(Tag)),
    ?assertMatch({error, {<<"org.freedesktop.DBus.Error.UnknownObject">>, _}},
                 call(Bus, path(1), ?REQUEST, <<"Close">>, <<>>, [])).

cancellation(Bus, Other) ->
    Save = #{<<"current_name">> => {<<"s">>, <<"file">>}},
    Files = #{<<"files">> => {<<"aay">>, [<<"a",0>>, <<"b",0>>]}},
    First = request(Bus, <<"SaveFile">>, path(2), Save),
    Pid = dialog(save, Save),
    Ref = monitor(process, Pid),
    Second = request(Bus, <<"OpenFile">>, path(3), #{}),
    Third = request(Bus, <<"SaveFiles">>, path(4), Files),
    created(Bus, path(4)),
    ?assertEqual({ok, []}, call(Bus, path(3), ?REQUEST, <<"Close">>, <<>>, [])),
    ?assertEqual({ok, [1, #{}]}, await(Second)),
    ?assert(is_process_alive(Pid)),
    ?assertEqual({ok, []}, call(Bus, path(2), ?REQUEST, <<"Close">>, <<>>, [])),
    ?assertEqual({ok, [1, #{}]}, await(First)),
    stopped(Ref),
    exit(dialog(save_files, Files), kill),
    ?assertEqual({ok, [2, #{}]}, await(Third)),
    ?assertMatch(?DENIED, await(request(Other, <<"SaveFiles">>, path(4), Files))).

overload(Bus, Other) ->
    First = request(Bus, <<"OpenFile">>, path(5), #{}),
    Ref = monitor(process, dialog(open, #{})),
    Waiting = [request(Bus, <<"SaveFile">>, path(I), #{}) || I <- lists:seq(6, 12)],
    created(Bus, path(12)),
    ?assertEqual({ok, [2, #{}]}, await(request(Bus, <<"OpenFile">>, path(13), #{}))),
    {ok, [1]} = driver(Bus, <<"ReleaseName">>, <<"s">>, [?FRONT]),
    stopped(Ref),
    [?assertEqual({ok, [1, #{}]}, await(Request)) || Request <- [First | Waiting]],
    {ok, [1]} = driver(Other, <<"RequestName">>, <<"su">>, [?FRONT, 4]),
    ?assertMatch(?DENIED, await(request(Bus, <<"OpenFile">>, path(5), #{}))),
    Tag = request(Other, <<"OpenFile">>, path(5), #{}),
    dialog(open, #{}) ! {result, {1, #{}}},
    ?assertEqual({ok, [1, #{}]}, await(Tag)).
