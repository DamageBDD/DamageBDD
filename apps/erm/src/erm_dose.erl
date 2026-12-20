-module(erm_dose).
-author("Steven Joseph <steven@stevenjoseph.in>").
-copyright("Steven Joseph <steven@stevenjoseph.in>").
-license("Apache-2.0").
-behaviour(gen_server).

-export([start/0, start/1, start_link/0, start_link/1, show/0, close/0, update_font/2]).
-export([init/1, terminate/2, code_change/3, handle_info/2, handle_call/3, handle_cast/2]).

-define(INITIAL_MG, 50).
-define(STRAINS, [<<"Blue Dream">>, <<"Master Kush">>]).
-record(state, {window, gtk_monitor, amount = ?INITIAL_MG, dirty = false}).

start() -> start([]).
start_link() -> start_link([]).
start(Config) -> open(start, Config).
start_link(Config) -> open(start_link, Config).

open(How, Config) ->
    case erm_gtk_session:ensure_ready() of
        ok -> gen_server:How({local, ?MODULE}, ?MODULE, Config, []);
        Error -> Error
    end.

show() ->
    case whereis(?MODULE) of
        undefined ->
            case start() of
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

update_font(_Frame, TextCtrl) ->
    gtkgs:config(TextCtrl, {class, "title-1"}).

init(_Config) ->
    Server = gtkgs:server(),
    case gtkgs:create_tree(Server, tree()) of
        {ok, [Window]} ->
            ok = gtkgs:config(Window, {show, true}),
            ok = gtkgs:config(dose_scale, {setfocus, true}),
            {ok, #state{window = Window, gtk_monitor = monitor(process, Server)}};
        {error, Reason} -> {stop, Reason}
    end.

tree() ->
    [{window, dose_window, [{title, "Dose"}, {wm_class, "erm_dose"}, {width, 340},
                            {height, 420}, {show, false}, {chat_shortcuts, true}], [
        {frame, [{orient, vertical}, {spacing, 10}, {margin, 14}], [
            {label, [{label, "Amount (mg)"}, {align, start}]},
            {entry, dose_amount, [{text, integer_to_binary(?INITIAL_MG)}, {change_events, true},
                                 {accessible_label, "Amount in milligrams"}, {min_height, 44}]},
            {frame, [{orient, horizontal}, {spacing, 8}], [
                {button, dose_dec, [{label, "-"}, {min_width, 44}, {min_height, 44},
                                   {accessible_label, "Decrease by one milligram"}]},
                {scale, dose_scale, [{orient, horizontal}, {min, 0}, {max, 100}, {step, 1},
                                    {value, ?INITIAL_MG}, {draw_value, false}, {hexpand, true},
                                    {accessible_label, "Amount in milligrams"}]},
                {button, dose_inc, [{label, "+"}, {min_width, 44}, {min_height, 44},
                                   {accessible_label, "Increase by one milligram"}]}
            ]},
            {label, [{label, "Strain"}, {align, start}]},
            {listbox, dose_strain, [{items, ?STRAINS}, {selected_index, 0}, {min_height, 88},
                                   {vexpand, true}, {accessible_label, "Strain"}]},
            {label, dose_status, [{label, ""}, {wrap, true}]},
            {frame, [{orient, horizontal}, {spacing, 8}, {homogeneous, true}], [
                {button, dose_cancel, [{label, "Cancel"}, {min_height, 44}]},
                {button, dose_save, [{label, "Dose"}, {min_height, 44}, {class, "suggested-action"}]}
            ]}
        ]}
    ]}].

handle_call(get_value, _From, S) ->
    {reply, S#state.amount, S};
handle_call(show, _From, S) ->
    {reply, gtkgs:config(S#state.window, {show, true}), S};
handle_call(close, _From, S) ->
    {reply, gtkgs:config(S#state.window, {show, false}), S};
handle_call(_, _From, S) ->
    {reply, {error, unsupported}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, dose_amount, change, _, [#{text := Text}]}, S) ->
    case parse_amount(Text) of
        {ok, Amount} -> {noreply, set_amount(Amount, entry, S)};
        error -> invalid_amount(S)
    end;
handle_info({gtkgs, dose_scale, change, _, [#{value := N}]}, S) when is_number(N) ->
    {noreply, set_amount(round(N), scale, S)};
handle_info({gtkgs, dose_inc, click, _, _}, S) ->
    {noreply, set_amount(S#state.amount + 1, button, S)};
handle_info({gtkgs, dose_dec, click, _, _}, S) ->
    {noreply, set_amount(S#state.amount - 1, button, S)};
handle_info({gtkgs, dose_amount, keypress, _, ['Return' | _]}, S = #state{dirty = true}) ->
    save(S);
handle_info({gtkgs, dose_save, click, _, _}, S) ->
    save(S);
handle_info({gtkgs, dose_cancel, click, _, _}, S) ->
    {stop, normal, S};
handle_info({gtkgs, dose_window, keypress, _, [escape | _]}, S) ->
    ok = gtkgs:config(S#state.window, {show, false}),
    {noreply, S};
handle_info({gtkgs, dose_window, destroy, _, _}, S) ->
    {stop, normal, S};
handle_info({'DOWN', Ref, process, _, _}, S = #state{gtk_monitor = Ref}) ->
    {stop, normal, S};
handle_info(_, S) ->
    {noreply, S}.

set_amount(Value, Source, S) ->
    Amount = max(0, min(Value, 100)),
    %% Preserve the insertion point while the user is typing.
    case Source of
        entry -> ok;
        _ -> ok = gtkgs:config(dose_amount, {text, integer_to_binary(Amount)})
    end,
    ok = gtkgs:config(dose_scale, {value, Amount}),
    ok = gtkgs:config(dose_status, {label, ""}),
    ok = gtkgs:config(dose_save, {enable, true}),
    S#state{amount = Amount, dirty = true}.

invalid_amount(S) ->
    ok = gtkgs:config(dose_status, {label, "Enter a whole number from 0 to 100 mg."}),
    ok = gtkgs:config(dose_save, {enable, false}),
    {noreply, S}.

parse_amount(Text) when is_binary(Text) ->
    Trimmed = string:trim(Text),
    case re:run(Trimmed, <<"^[0-9]{1,3}$">>, [{capture, none}]) of
        match ->
            case binary_to_integer(Trimmed) of
                N when N =< 100 -> {ok, N};
                _ -> error
            end;
        nomatch -> error
    end;
parse_amount(_) -> error.

save(S) ->
    %% Read both controls again so a pending change event cannot save a stale value.
    case {parse_amount(gtkgs:read(dose_amount, text)), gtkgs:read(dose_strain, selected_index)} of
        {error, _} -> invalid_amount(S);
        {{ok, Amount}, I} when is_integer(I), I >= 0, I < length(?STRAINS) ->
            Strain = lists:nth(I + 1, ?STRAINS),
            case append_entry(entry(erlang:localtime(), Amount, Strain)) of
                ok -> {stop, normal, S};
                {error, _} ->
                    ok = gtkgs:config(dose_status, {label, "Could not write ~/Org/dose.org."}),
                    {noreply, S}
            end;
        _ ->
            ok = gtkgs:config(dose_status, {label, "Select a strain."}),
            {noreply, S}
    end.

entry({{Y, M, D} = Date, {H, Min, _}}, Amount, Strain) ->
    Day = element(calendar:day_of_the_week(Date), {"Mon","Tue","Wed","Thu","Fri","Sat","Sun"}),
    %% Each milligram represents one thousandth of a gram.
    io_lib:format("\n<~4..0B-~2..0B-~2..0B ~s ~2..0B:~2..0B> 0.~3..0Bg ~ts",
                  [Y, M, D, Day, H, Min, Amount, Strain]).

append_entry(Entry) ->
    case os:getenv("HOME") of
        false -> {error, no_home};
        Home ->
            Path = filename:join([Home, "Org", "dose.org"]),
            case filelib:ensure_dir(Path) of
                ok -> file:write_file(Path, Entry, [append]);
                Error -> Error
            end
    end.

code_change(_, _, S) -> {ok, S}.

terminate(_, #state{window = Window}) ->
    try gtkgs:destroy(Window) catch _:_ -> ok end,
    ok.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

amount_test() ->
    ?assertEqual({ok, 0}, parse_amount(<<"0">>)),
    ?assertEqual({ok, 100}, parse_amount(<<" 100 ">>)),
    lists:foreach(fun(T) -> ?assertEqual(error, parse_amount(T)) end,
                  [<<>>, <<"101">>, <<"-1">>, <<"2.5">>, <<"1g">>]).

org_milligrams_to_grams_test() ->
    %% The Org log stores grams. Preserve leading zeroes for 5 and 50 mg.
    Time = {{2026, 12, 20}, {9, 7, 0}},
    ?assertEqual(<<"\n<2026-12-20 Sun 09:07> 0.050g Blue Dream">>,
                 iolist_to_binary(entry(Time, 50, <<"Blue Dream">>))),
    ?assertEqual(<<"\n<2026-12-20 Sun 09:07> 0.005g Master Kush">>,
                 iolist_to_binary(entry(Time, 5, <<"Master Kush">>))),
    ?assertEqual(<<"\n<2026-12-20 Sun 09:07> 0.100g Blue Dream">>,
                 iolist_to_binary(entry(Time, 100, <<"Blue Dream">>))).
-endif.
