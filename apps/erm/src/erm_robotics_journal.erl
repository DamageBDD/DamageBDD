%% Append-only, local UTF-8 notebook. A saved experiment never runs commands.
-module(erm_robotics_journal).
-include_lib("kernel/include/file.hrl").
-export([save/1, recent/1]).

-define(MAX_BYTES, 32768).
-define(MAX_RECENT, 32).

-spec save(map()) -> {ok, string()} | {error, atom()}.
save(Record) -> save_at(os:getenv("HOME"), Record).

save_at(Home, Record) ->
    try
        Time = erlang:system_time(microsecond),
        Body = entry(Time, Record),
        {Dir, _} = directory(Home, write),
        Name = integer_to_list(Time) ++ "-" ++
            integer_to_list(erlang:unique_integer([positive, monotonic])) ++ ".txt",
        publish(filename:join(Dir, Name), Body),
        {ok, Name}
    catch
        throw:{error, _} = Error -> Error;
        error:_ -> {error, invalid_note}
    end.

-spec recent(non_neg_integer()) -> {ok, [{string(), binary()}]} | {error, atom()}.
recent(Limit) -> recent_at(os:getenv("HOME"), Limit).

recent_at(_, 0) -> {ok, []};
recent_at(Home, Limit) when is_integer(Limit), Limit > 0 ->
    try
        {Dir, Uid} = directory(Home, read),
        Names = checked(file:list_dir(Dir)),
        %% The previous ECAI notebook also used microseconds-serial.txt.
        %% Sort numbers, so serial 10 follows serial 9 within one microsecond.
        {ok, Pattern} = re:compile("^([0-9]{1,20})-([0-9]{1,20})\\.txt\\z", [unicode]),
        Keys = [{list_to_integer(T), list_to_integer(S), Name} ||
            Name <- Names,
            {match, [T, S]} <- [re:run(Name, Pattern, [{capture, [1, 2], list}])]],
        %% Cap disk reads even when many recent entries are malformed.
        Newest = lists:sublist(lists:reverse(lists:sort(Keys)), 4 * ?MAX_RECENT),
        {ok, read_notes(Newest, Dir, Uid, min(Limit, ?MAX_RECENT), [])}
    catch
        throw:{error, enoent} -> {ok, []};
        throw:{error, _} = Error -> Error;
        error:_ -> {error, notebook_unavailable}
    end;
recent_at(_, _) -> {error, invalid_limit}.

entry(Time, #{id := Id, title := Title, kind := Kind, prediction := Prediction,
              observation := Observation, plan := Plan, gherkin := Gherkin,
              result := #{duration_ms := Ms, led := Led, motors := stopped} = Result} = Note)
  when is_atom(Id), is_binary(Prediction), byte_size(Prediction) =< 4096,
       is_binary(Observation), byte_size(Observation) =< 4096,
       is_binary(Gherkin), byte_size(Gherkin) =< 8192,
       is_list(Plan), length(Plan) > 0, length(Plan) =< 16,
       is_integer(Ms), Ms >= 0, is_atom(Led) ->
    Label = case Kind of
        simulation -> "Simulation only. No physical robot was measured.";
        manual -> "Manual observation of a physical model after simulation (learner report, not independently verified)."
    end,
    Date = calendar:system_time_to_rfc3339(Time, [{unit, microsecond}, {offset, "Z"}]),
    Body = unicode:characters_to_binary([
        "Lesson: ", Title, " (", atom_to_list(Id), ")\nSaved: ", Date,
        "\nEvidence: ", Label, "\n\nPrediction\n", Prediction,
        "\n\nBlocks\n", [block(B) || B <- Plan],
        "\nSimulated result\nDuration: ", integer_to_list(Ms), " ms\nLED: ",
        atom_to_list(Led), "\nMotors: stopped\n", wheel_units(Result),
        transport(maps:get(transport,Note,undefined)),
        case {Kind,maps:get(measurement,Note,none)} of
            {manual,V} when is_binary(V),byte_size(V)=<256 -> ["\nManual comparison\n",V,"\n"];
            _ -> []
        end,
        "\nLearner observation\n", Observation,
        "\n\nSimulation scenario\n", Gherkin, "\n"
    ]),
    true = is_binary(Body) andalso byte_size(Body) =< ?MAX_BYTES,
    nomatch = binary:match(Body, <<0>>),
    Body.

transport(undefined) -> [];
transport(#{outcome:=Outcome,step:=N}) when is_integer(N),N>=0,N=<16 ->
    Detail=case Outcome of
        accepted -> "BlueZ accepted the plan and final stop writes.";
        interrupted -> "Run interrupted. Check the physical power switch.";
        uncertain -> "Connection or command failure. Final state unknown."
    end,
    ["\nRobot J / Bluetooth transport only\n",Detail,
     "\nLast requested block: ",integer_to_list(N),
     "\nPhysical movement and stopping were not verified.\n"].

block({led, Colour}) -> ["  LED ", atom_to_list(Colour), "\n"];
block({wait, Ms}) -> ["  Wait ", integer_to_list(Ms), " ms\n"];
block({motor, Port, Direction, Speed, Ms}) ->
    io_lib:format("  Motor ~B, direction ~B, speed ~B for ~B ms~n", [Port, Direction, Speed, Ms]);
block(stop) -> "  Stop motors\n".

wheel_units(#{wheel_units := #{1 := A, 2 := B}}) ->
    io_lib:format("Model units (speed x time): motor 1 = ~B, motor 2 = ~B~n", [A, B]);
wheel_units(_) -> [].

%% Check components before creating descendants. Never initialise a missing
%% HOME or follow a redirected .local, share, ecai or notebook directory.
directory([$/ | _] = Home, Action) ->
    ["/" | Parts] = filename:split(Home),
    false = lists:member("..", Parts),
    #file_info{uid = Uid} = checked(file:read_file_info("/proc/self")),
    lists:foldl(fun(Part, Parent) -> subdir(Parent, Part, read) end, "/", Parts),
    Dir = lists:foldl(fun(Part, Parent) -> subdir(Parent, Part, Action) end,
                      Home, [".local", "share", "ecai", "robotics-notebook"]),
    case checked(file:read_link_info(Dir)) of
        #file_info{type = directory, uid = Uid, mode = Mode} ->
            case Mode band 8#7777 of
                8#700 -> ok;
                _ when Action =:= write -> checked(file:change_mode(Dir, 8#700));
                _ -> throw({error, unsafe_directory})
            end;
        _ -> throw({error, unsafe_directory})
    end,
    {Dir, Uid};
directory(_, _) -> throw({error, invalid_home}).

subdir(Parent, Part, Action) ->
    Path = filename:join(Parent, Part),
    case file:read_link_info(Path) of
        {ok, #file_info{type = directory}} -> Path;
        {ok, _} -> throw({error, unsafe_directory});
        {error, enoent} when Action =:= write ->
            case file:make_dir(Path) of
                ok -> ok;
                {error, eexist} -> ok;
                Error -> throw(Error)
            end,
            subdir(Parent, Part, read);
        Error -> throw(Error)
    end.

checked(ok) -> ok;
checked({ok, Value}) -> Value;
checked({error, _} = Error) -> throw(Error).

%% Publish a fully written note without ever replacing an earlier entry.
publish(Path, Body) ->
    Temp = Path ++ ".pending",
    Fd = checked(file:open(Temp, [raw, write, binary, exclusive])),
    try
        try
            checked(file:change_mode(Temp, 8#600)),
            checked(file:write(Fd, Body)),
            checked(file:sync(Fd))
        after checked(file:close(Fd)) end,
        checked(file:make_link(Temp, Path))
    after file:delete(Temp) end.

read_notes([], _, _, _, Acc) -> lists:reverse(Acc);
read_notes(_, _, _, 0, Acc) -> lists:reverse(Acc);
read_notes([{_, _, Name} | Rest], Dir, Uid, Limit, Acc) ->
    case read_note(filename:join(Dir, Name), Uid) of
        skip -> read_notes(Rest, Dir, Uid, Limit, Acc);
        {ok, Body} -> read_notes(Rest, Dir, Uid, Limit - 1, [{Name, Body} | Acc])
    end.

read_note(Path, Uid) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular, links = 1, size = N, uid = Uid,
                        inode = Inode, major_device = Device}} when N > 0, N =< ?MAX_BYTES ->
            case file:open(Path, [raw, read, binary]) of
                {ok, Fd} ->
                    try
                        case checked(file:read_file_info(Fd)) of
                            #file_info{type = regular, links = 1, size = N, uid = Uid,
                                       inode = Inode, major_device = Device} -> read_body(Fd, N);
                            _ -> skip
                        end
                    after file:close(Fd) end;
                {error, enoent} -> skip;
                Error -> throw(Error)
            end;
        {ok, _} -> skip;
        {error, enoent} -> skip;
        Error -> throw(Error)
    end.

read_body(Fd, N) ->
    case file:read(Fd, N + 1) of
        {ok, Body} when byte_size(Body) =:= N ->
            case binary:match(Body, <<0>>) =:= nomatch andalso
                 is_binary(unicode:characters_to_binary(Body)) of
                true -> {ok, Body};
                false -> skip
            end;
        {error, _} = Error -> throw(Error);
        _ -> skip
    end.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

sample() ->
    #{id => reverse, title => "Reverse", prediction => <<"A turn">>,
      observation => <<"Left ↶"/utf8>>, kind => manual,
      plan => [{led, blue}, {motor, 2, 2, 1, 500}, {wait, 500}, stop],
      result => #{duration_ms => 1000, led => blue, motors => stopped,
                  wheel_units => #{1 => 0, 2 => -500}},
      gherkin => <<"Scenario: Simulate my blocks">>}.

with_home(Test) ->
    Root = filename:join(os:getenv("TMPDIR", "/tmp"), "erm-journal-" ++
        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(10)))),
    ok = file:make_dir(Root),
    try Test(Root) after file:del_dir_r(Root) end.

save_and_read_test() ->
    with_home(fun(Home) ->
        ?assertEqual({ok, []}, recent_at(Home, 5)),
        {ok, A} = save_at(Home, sample()),
        {ok, B} = save_at(Home, (sample())#{kind => simulation}),
        {Dir, _} = directory(Home, read),
        ?assertEqual(8#700, (checked(file:read_link_info(Dir)))#file_info.mode band 8#777),
        ?assertEqual(8#600, (checked(file:read_link_info(filename:join(Dir,A))))#file_info.mode band 8#777),
        {ok, [{B, Sim}, {A, Manual}]} = recent_at(Home, 2),
        ?assertEqual({ok, [{B, Sim}]}, recent_at(Home, 1)),
        ?assertNotEqual(nomatch, binary:match(Sim, <<"Simulation only">>)),
        [?assertNotEqual(nomatch, binary:match(Manual, Text)) || Text <-
            [<<"not independently verified">>, <<"1000 ms">>, <<"LED: blue">>,
             <<"motor 2 = -500">>, <<"Left ↶"/utf8>>, <<"Scenario: Simulate my blocks">>]]
    end).

legacy_and_unsafe_files_test() ->
    with_home(fun(Home) ->
        {Dir, _} = directory(Home, write),
        Old = <<"Lesson: traffic\nPrediction: green\nObservation: green\n">>,
        Path = filename:join(Dir, "100-9.txt"),
        ok = file:write_file(Path, Old),
        ok = file:write_file(filename:join(Dir, "100-10.txt"), Old),
        ?assertThrow({error, eexist}, publish(Path, <<"must not replace">>)),
        ok = file:make_symlink(Path, filename:join(Dir, "104-1.txt")),
        ok = file:write_file(filename:join(Dir, "103-1.txt"), <<255>>),
        ok = file:write_file(filename:join(Dir, "102-1.txt"), binary:copy(<<"x">>, ?MAX_BYTES + 1)),
        ?assertEqual({ok, [{"100-10.txt", Old}, {"100-9.txt", Old}]}, recent_at(Home, 2))
    end).

bounded_history_test() ->
    with_home(fun(Home) ->
        {Dir, _} = directory(Home, write),
        [ok = file:write_file(filename:join(Dir, integer_to_list(N) ++ "-1.txt"), <<"Note">>)
         || N <- lists:seq(1, ?MAX_RECENT + 1)],
        Other = case file:native_name_encoding() of utf8 -> "メモ.txt"; _ -> "other.txt" end,
        ok = file:write_file(filename:join(Dir, Other), <<"Other">>),
        {ok, Entries} = recent_at(Home, 1000),
        ?assertEqual(?MAX_RECENT, length(Entries)),
        ?assertEqual({"2-1.txt", <<"Note">>}, lists:last(Entries))
    end).

invalid_input_test() ->
    with_home(fun(Home) ->
        ?assertEqual({error, invalid_note}, save_at(Home, (sample())#{observation => <<255>>})),
        ?assertEqual({error, invalid_note}, save_at(Home, (sample())#{prediction => binary:copy(<<"x">>,4097)})),
        ?assertEqual({error, invalid_limit}, recent_at(Home,-1)),
        ok = file:make_symlink(Home, filename:join(Home, ".local")),
        ?assertEqual({error, unsafe_directory}, save_at(Home, sample())),
        ?assertEqual({error, unsafe_directory}, recent_at(Home, 3)),
        ?assertNot(filelib:is_dir(filename:join(Home,"share")))
    end).
-endif.
