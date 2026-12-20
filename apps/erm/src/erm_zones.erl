%% Filterable world clock, sharing ERM's zoneinfo reader with the panel.
-module(erm_zones).
-author("Steven Joseph <steven@stevenjoseph.in>").
-behaviour(gen_server).

-export([start/1, show/0, close/0]).
-export([init/1, terminate/2, code_change/3, handle_info/2, handle_call/3, handle_cast/2]).

-record(state, {window, gtk_monitor, db, zones, timer_ref}).

zones_default() ->
    [
        <<"Australia/Sydney">>,
        <<"America/Los_Angeles">>,
        <<"UTC">>,
        <<"America/New_York">>,
        <<"Europe/Amsterdam">>,
        <<"Asia/Kolkata">>,
        <<"Asia/Riyadh">>,
        <<"Asia/Kuala_Lumpur">>,
        <<"Asia/Singapore">>,
        <<"Europe/Rome">>,
        <<"Asia/Ho_Chi_Minh">>,
        <<"Africa/Lagos">>
    ].

%% Minimal tzdata packages may omit backward links. Keep the original
%% display names, but read the canonical zone files.
display_name(<<"America/New_York">>) -> <<"US/Eastern">>;
display_name(<<"Asia/Kolkata">>) -> <<"Asia/Calcutta">>;
display_name(Id) -> Id.

start(Config) ->
    case erm_gtk_session:ensure_ready() of
        ok -> gen_server:start_link({local, ?MODULE}, ?MODULE, Config, []);
        Error -> Error
    end.

show() ->
    case whereis(?MODULE) of
        undefined ->
            case start([]) of
                {error, {already_started, Pid}} -> gen_server:call(Pid, show);
                Result -> Result
            end;
        Pid -> gen_server:call(Pid, show)
    end.

close() ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:call(Pid, close)
    end.

init(_Config) ->
    Server = gtkgs:server(),
    case gtkgs:create_tree(Server, tree()) of
        {ok, [Window]} ->
            S = #state{window = Window, gtk_monitor = monitor(process, Server),
                       db = erm_panel_clock:load(), zones = zones_default()},
            {ok, present(S)};
        {error, Reason} -> {stop, Reason}
    end.

tree() ->
    [{window, zones_window, [{title, "World clock"}, {wm_class, "erm_zones"}, {width, 340},
                             {height, 460}, {show, false}, {chat_shortcuts, true}], [
        {frame, [{orient, vertical}, {spacing, 12}, {margin, 12}], [
            {entry, zones_filter, [{placeholder, "Filter zones"}, {accessible_label, "Filter zones"},
                                  {min_height, 44}, {change_events, true}]},
            {scrolled, [{orient, vertical}, {expand, true}, {hscroll, never}, {vscroll, automatic}], [
                {label, zones_clock, [{align, start}, {wrap, true}, {selectable, true},
                                     {class, "monospace"}]}
            ]}
        ]}
    ]}].

handle_call(show, _From, S) ->
    {reply, ok, present(S)};
handle_call(close, _From, S) ->
    {reply, ok, hide(S)};
handle_call(_, _From, S) ->
    {reply, {error, unsupported}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({timeout, Ref, tick}, S = #state{timer_ref = Ref}) when is_reference(Ref) ->
    {noreply, refresh(S#state{timer_ref = undefined})};
handle_info({gtkgs, zones_filter, change, _, [#{text := Text}]}, S) ->
    Updated = S#state{zones = filter(Text)},
    render(Updated),
    {noreply, Updated};
handle_info({gtkgs, zones_window, keypress, _, [escape | _]}, S) ->
    {noreply, hide(S)};
handle_info({gtkgs, zones_window, hidden, _, _}, S) ->
    {noreply, pause(S)};
handle_info({gtkgs, zones_window, destroy, _, _}, S) ->
    {stop, normal, S};
handle_info({'DOWN', Ref, process, _, _}, S = #state{gtk_monitor = Ref}) ->
    {stop, normal, S};
handle_info(_, S) ->
    {noreply, S}.

present(S) ->
    Updated = refresh(pause(S)),
    ok = gtkgs:config(S#state.window, {show, true}),
    Updated.

hide(S) ->
    ok = gtkgs:config(S#state.window, {show, false}),
    pause(S).

%% A hidden clock must not keep waking the phone once a second.
pause(S = #state{timer_ref = undefined}) -> S;
pause(S = #state{timer_ref = Ref}) ->
    erlang:cancel_timer(Ref),
    S#state{timer_ref = undefined}.

refresh(S) ->
    render(S),
    S#state{timer_ref = erlang:start_timer(1000, self(), tick)}.

filter(Text) ->
    Needle = binary:replace(string:lowercase(string:trim(Text)), <<" ">>, <<"_">>, [global]),
    [Id || Id <- zones_default(),
           Needle =:= <<>> orelse binary:match(string:lowercase(Id), Needle) =/= nomatch orelse
           binary:match(string:lowercase(display_name(Id)), Needle) =/= nomatch].

render(#state{db = Db, zones = Zones}) ->
    Epoch = erlang:system_time(second),
    Rows = erm_panel_clock:pins(Db, Epoch, Zones),
    Text = case Rows of
        [] -> <<"No matching zones">>;
        _ -> iolist_to_binary(lists:join("\n\n", [zone_line(Row, Epoch) || Row <- Rows]))
    end,
    ok = gtkgs:config(zones_clock, {label, Text}).

zone_line(#{zone := Zone, offset := <<"UTC", Shift/binary>>, abbr := Abbr}, Epoch) ->
    %% Use the offset valid at this instant, including daylight saving changes.
    Timestamp = calendar:system_time_to_rfc3339(Epoch,
        [{offset, binary_to_list(Shift)}, {time_designator, $\s}]),
    [display_name(Zone), "  ", Abbr, "\n", lists:sublist(Timestamp, 19), "  UTC", Shift].

code_change(_, _, S) -> {ok, S}.

terminate(_, S) ->
    pause(S),
    try gtkgs:destroy(S#state.window) catch _:_ -> ok end,
    ok.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

filter_test() ->
    ?assertEqual(zones_default(), filter(<<"">>)),
    ?assertEqual([<<"America/Los_Angeles">>], filter(<<"LOS ANGELES">>)),
    ?assertEqual([<<"America/New_York">>], filter(<<"US/Eastern">>)),
    ?assertEqual([], filter(<<"nowhere">>)).

zone_line_test() ->
    Row = #{zone => <<"America/New_York">>, offset => <<"UTC-05:00">>, abbr => <<"EST">>},
    ?assertEqual(<<"US/Eastern  EST\n1969-12-31 19:00:00  UTC-05:00">>,
                 iolist_to_binary(zone_line(Row, 0))).

pause_test() ->
    Ref = erlang:start_timer(60000, self(), tick),
    S = pause(#state{timer_ref = Ref}),
    ?assertEqual(false, erlang:read_timer(Ref)),
    ?assertEqual({noreply, S}, handle_info({timeout, Ref, tick}, S)).
-endif.
