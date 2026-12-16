-module(erm_panel_clock_tests).
-include_lib("eunit/include/eunit.hrl").

utc(T) -> calendar:rfc3339_to_system_time(T, [{unit,second}]).

world_test_() ->
    {setup, fun erm_panel_clock:load/0, fun(Db) -> [
        ?_test(rollover(Db)), ?_test(search(Db)), ?_test(transition(Db))
    ] end}.

rollover(Db) ->
    T = utc("2026-12-16T00:05:00Z"),
    Zone = <<"Australia/Sydney">>,
    [Sydney, NY, Nepal] = erm_panel_clock:pins(Db, T,
        [Zone, <<"../etc/passwd">>, <<"America/New_York">>, Zone, <<"Asia/Kathmandu">>]),
    ?assertMatch(#{zone := Zone, weekday := <<"Wed">>, day := true,
                   offset := <<"UTC+11:00">>, time := <<"11:05">>}, Sydney),
    ?assertMatch(#{city := <<"New York">>, weekday := <<"Tue">>, day := false,
                   offset := <<"UTC-05:00">>, time := <<"19:05">>}, NY),
    ?assertMatch(#{time := <<"05:50">>, offset := <<"UTC+05:45">>}, Nepal).

search(Db) ->
    T = utc("2026-06-16T00:05:00Z"),
    [#{time := <<"10:05">>, zone := <<"Australia/Sydney">>}] =
        erm_panel_clock:rows(Db, T, <<"  sYdNeY ">>),
    [#{city := <<"New York">>}] = erm_panel_clock:rows(Db, T, <<"new york">>),
    [NY] = erm_panel_clock:rows(Db, T, <<"New_York">>),
    Negative = erm_panel_clock:rows(Db, T, <<"UTC",16#2212/utf8,"04:00">>),
    ?assert(lists:member(NY, Negative)),
    ?assertEqual(Negative, erm_panel_clock:rows(Db, T, <<"UTC-04:00">>)),
    lists:foreach(fun(Query) ->
        Names = [Z || #{zone := Z} <- erm_panel_clock:rows(Db, T, Query)],
        ?assert(lists:member(<<"Asia/Kolkata">>, Names))
    end, [<<"ist">>, <<"UTC+05:30">>]),
    All = [Z || #{zone := Z} <- erm_panel_clock:rows(Db, T, <<>>)],
    ?assertEqual(lists:usort(All), All),
    ?assert(length(All) > 300).

transition(Db) ->
    T = utc("2026-04-04T16:00:00Z"),
    Zone = [<<"Australia/Sydney">>],
    [#{time := <<"02:59">>, abbr := <<"AEDT">>}] = erm_panel_clock:pins(Db, T - 1, Zone),
    [#{time := <<"02:00">>, abbr := <<"AEST">>}] = erm_panel_clock:pins(Db, T, Zone).

local_test() ->
    TZ = os:getenv("TZ"),
    #{date := Date, time := Time} = erm_panel_clock:local(utc("2026-12-16T00:05:00Z")),
    ?assertMatch(<<_:3/binary,", ",_:2/binary," ",_:3/binary>>, Date),
    ?assertMatch(<<_:2/binary,":",_:2/binary>>, Time),
    ?assertEqual(TZ, os:getenv("TZ")).

%% Synthetic slim TZif files use only the POSIX recurrence for all dates.
block(Version, Name) ->
    <<"TZif", Version, 0:120, 0:128, 1:32, 4:32, 0:32, 0, 0, Name:3/binary, 0>>.
slim(Zone) ->
    B = block($3, <<"STD">>),
    <<B/binary, B/binary, "\n", Zone/binary, "\n">>.

slim_and_malformed_test() ->
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"),
                        "erm-clock-" ++ os:getpid() ++ "-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Dir),
    try
        lists:foreach(fun({Name, Bin}) ->
            ok = file:write_file(filename:join(Dir, Name), Bin)
        end, [{"Broken", <<"TZif2">>}, {"InvalidLabel", block(0, <<255,255,255>>)},
              {"InvalidRule", slim(<<"ABC1XYZ,M13.1.0,M1.2.0">>)},
              {"East", slim(<<"EST5EDT,M3.2.0,M11.1.0">>)},
              {"South", slim(<<"<+1030>-10:30<+11>-11,M10.1.0,M4.1.0">>)},
              {"V1", block(0, <<"GMT">>)}]),
        Db = erm_panel_clock:load(Dir),
        Winter = utc("2040-01-01T00:00:00Z"),
        Summer = utc("2040-07-01T00:00:00Z"),
        ?assertEqual([<<"East">>, <<"South">>, <<"UTC">>, <<"V1">>],
                     [Z || #{zone := Z} <- erm_panel_clock:rows(Db, Winter, <<>>)]),
        Ids = [<<"South">>, <<"East">>],
        ?assertMatch([#{offset := <<"UTC+11:00">>}, #{offset := <<"UTC-05:00">>}],
                     erm_panel_clock:pins(Db, Winter, Ids)),
        ?assertMatch([#{offset := <<"UTC+10:30">>}, #{offset := <<"UTC-04:00">>}],
                     erm_panel_clock:pins(Db, Summer, Ids))
    after
        file:del_dir_r(Dir)
    end.
