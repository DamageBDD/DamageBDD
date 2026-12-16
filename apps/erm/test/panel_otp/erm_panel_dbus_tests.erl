-module(erm_panel_dbus_tests).
-include_lib("eunit/include/eunit.hrl").

-define(BUS, <<"org.freedesktop.DBus">>).
-define(PATH, <<"/org/freedesktop/DBus">>).
-define(TRANSPORT, erm_panel_dbus).
-define(WIRE, erm_panel_dbus_wire).

frame(Sig, Args) ->
    ?WIRE:encode(#{type => signal, serial => 17, path => <<"/Tray">>, interface => <<"erm.Test">>,
                   member => <<"Event">>, signature => Sig, args => Args}).

roundtrip(Sig, Args) ->
    Bin = frame(Sig, Args),
    ?assertMatch({ok, #{args := Args, signature := Sig}, <<>>}, ?WIRE:next(Bin)).

nested_menu_and_properties_test() ->
    Child = {<<"(ia{sv}av)">>, {9, #{<<"label">> => {<<"s">>, <<"Preferences">>}}, []}},
    roundtrip(<<"u(ia{sv}av)">>, [18, {0, #{}, [Child, Child]}]),
    Pixels = binary:copy(<<255, 43, 55, 76>>, 16384),
    Images = [{128, 128, Pixels}],
    Props = #{<<"Title">> => {<<"s">>, <<"Status">>},
              <<"IconPixmap">> => {<<"a(iiay)">>, Images},
              <<"ToolTip">> => {<<"(sa(iiay)ss)">>, {<<>>, Images, <<"Example">>, <<"body">>}},
              <<"ItemIsMenu">> => {<<"b">>, true}},
    roundtrip(<<"a{sv}">>, [Props]),
    roundtrip(<<"sa{sv}as">>, [<<"erm.Test">>, Props, []]).

alignment_test() ->
    roundtrip(<<"yynqiutxdsog">>, [1, 2, -42, 65535, -12345678, 3214567890,
                 16#100000001, -16#8000000000000000, 42.25, <<"User"/utf8>>, <<"/Clock">>, <<"iu">>]),
    roundtrip(<<"ya(ut)va{sv}vas">>, [8, [], {<<"ay">>, <<>>}, #{}, {<<"b">>, false}, []]),
    roundtrip(<<"isvu">>, [7, <<"clicked">>, {<<"i">>, 0}, 16#fffffff0]).

big_endian_test() ->
    %% Independent fixture for a big-endian return with one signed integer.
    Frame = <<$B, 2, 1, 1, 4:32, 42:32, 15:32,
              5, 1, $u, 0, 18:32, 8, 1, $g, 0, 1, $i, 0, 0,
              -1234:32/signed>>,
    ?assertMatch({ok, #{type := return, reply_serial := 18, args := [-1234]}, <<>>},
                 ?WIRE:next(Frame)).

stream_and_malformed_test() ->
    Frame = frame("s", [<<"Name">>]),
    lists:foreach(fun(N) -> ?assertEqual(more, ?WIRE:next(binary:part(Frame,0,N))) end,
                  lists:seq(0, byte_size(Frame) - 1)),
    ?assertMatch({ok, #{serial := 17}, Frame}, ?WIRE:next(<<Frame/binary, Frame/binary>>)),
    ?assertEqual(invalid, ?WIRE:next(<<$l,1,0,1,16#ffffffff:32/little,1:32/little,0:32>>)),
    %% Malformed bool is limited to its own frame, even with another ready.
    Boolean = frame("b", [true]),
    First = binary:part(Boolean, 0, byte_size(Boolean) - 4),
    ?assertEqual({skip, Frame}, ?WIRE:next(<<First/binary, 7:32/little, Frame/binary>>)).

session_bus_test_() ->
    case os:getenv("ERM_PANEL_TEST_SESSION") of
        "1" -> {timeout, 12, fun session/0};
        _ -> []
    end.

session() ->
    {ok, A} = ?TRANSPORT:open_link(self()),
    {ok, B} = ?TRANSPORT:open_link(self()),
    try
        NameA = ready(A),
        NameB = ready(B),
        ?TRANSPORT:call(A, ?BUS, ?PATH, ?BUS, "ListNames", "", [], names),
        {ok, [Names]} = result(names),
        ?assert(lists:member(NameA, Names) andalso lists:member(NameB, Names)),
        ?TRANSPORT:call(A, NameB, "/Item", "erm.Test", "Echo", "ii", [5,-2], echo),
        Msg = incoming(B, <<"Echo">>),
        ?assertMatch(#{type := call, sender := NameA, args := [5, -2]}, Msg),
        ?TRANSPORT:reply(B, Msg, "v", [{<<"s">>, <<"Ready">>}]),
        ?assertEqual({ok, [{<<"s">>, <<"Ready">>}]}, result(echo)),
        ?TRANSPORT:call(A, NameB, "/Item", "erm.Test", "Missing", "", [], missing),
        ?TRANSPORT:error_reply(B, incoming(B, <<"Missing">>), "erm.Test.NoItem", "Gone"),
        ?assertEqual({error, {<<"erm.Test.NoItem">>, [<<"Gone">>]}}, result(missing)),
        ?TRANSPORT:call(A, ?BUS, ?PATH, ?BUS, "AddMatch", "s",
                        [<<"type='signal',interface='erm.Test'">>], subscribe),
        ?assertEqual({ok, []}, result(subscribe)),
        ?TRANSPORT:signal(B, "/Item", "erm.Test", "Changed", "a{sv}", [#{<<"Active">> => {<<"b">>, true}}]),
        ?assertMatch(#{sender := NameB, type := signal, args := [#{<<"Active">> := {<<"b">>, true}}]},
                     incoming(A, <<"Changed">>)),
        ?TRANSPORT:call(A, NameB, "/Item", "erm.Test", "NoReply", "", [], expire),
        ?assertEqual({error, timeout}, result(expire))
    after
        gen_server:stop(A),
        gen_server:stop(B)
    end.

ready(Pid) ->
    receive {dbus_ready, Pid, Unique} -> Unique after 4000 -> error(no_hello) end.

incoming(Pid, Member) ->
    receive {dbus, Pid, #{member := Member} = Msg} -> Msg after 4000 -> error(no_message) end.

result(Tag) ->
    receive {dbus_reply, Tag, Reply} -> Reply after 4000 -> error({no_reply, Tag}) end.
