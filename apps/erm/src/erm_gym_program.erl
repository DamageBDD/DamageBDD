%% Local, read-only program data. Workbook results are references, never live logs.
-module(erm_gym_program).

-export([load/0, load/1, path/0, demo/0]).

-define(MAX_BYTES, (4 * 1024 * 1024)).

-spec path() -> file:filename().
path() ->
    case os:getenv("ERM_GYM_PROGRAM") of
        [_ | _] = File -> File;
        _ -> filename:join([filename:basedir(user_data, "erm"), "gym", "program.json"])
    end.

%% A missing default program is normal on first launch. Do not silently switch
%% to Demo if the user selected a missing file or if a program is malformed.
-spec load() -> {ok, map()} | {error, term()}.
load() ->
    case {load(path()), os:getenv("ERM_GYM_PROGRAM")} of
        {{error, enoent}, Opt} when Opt =:= false; Opt =:= "" -> {ok, demo()};
        {Result, _} -> Result
    end.

-spec load(file:filename_all()) -> {ok, map()} | {error, term()}.
load(Path) ->
    case file:open(Path, [read, raw, binary]) of
        {ok, File} ->
            try file:read(File, ?MAX_BYTES + 1) of
                {ok, Bytes} when byte_size(Bytes) > ?MAX_BYTES -> {error, program_too_large};
                {ok, Bytes} -> decode(Bytes);
                eof -> {error, invalid_program};
                {error, _} = Error -> Error
            after
                file:close(File)
            end;
        {error, _} = Error -> Error
    end.

decode(Bytes) ->
    try
        #{<<"version">> := 1, <<"label">> := Label, <<"cycles">> := Cycles,
          <<"strength">> := Strength, <<"aerobic">> := Aerobic} = json:decode(Bytes),
        %% Re-importing a renamed copy or pretty-printing its JSON preserves
        %% session history. Never intern keys or values from a file as atoms.
        Plan = #{cycles => rows(fun cycle/1, Cycles, 256),
                 strength => guide(Strength), aerobic => guide(Aerobic)},
        Hash = crypto:hash(sha256, term_to_binary(Plan, [deterministic])),
        {ok, Plan#{id => binary:encode_hex(Hash, lowercase), label => required(Label)}}
    catch
        error:_ -> {error, invalid_program}
    end.

rows(Fun, [_ | _] = List, Max) when length(List) =< Max ->
    lists:map(Fun, List).

cycle(#{<<"label">> := Label, <<"workouts">> := Workouts}) ->
    #{label => required(Label), workouts => rows(fun workout/1, Workouts, 512)}.

workout(#{<<"week">> := W, <<"day">> := D, <<"exercises">> := Exercises} = Row)
        when is_integer(W), W > 0, W =< 999, is_integer(D), D > 0, D =< 99 ->
    #{week => W, day => D, variant => text(maps:get(<<"variant">>, Row, <<>>)),
      exercises => rows(fun movement/1, Exercises, 128)}.

movement(#{<<"name">> := Name, <<"sets">> := Sets, <<"reps">> := Reps,
           <<"load">> := Load, <<"result">> := Result, <<"rpe">> := RPE} = Row) ->
    #{name => required(Name), sets => text(Sets), reps => text(Reps),
      load => text(Load), result => text(Result), rpe => text(RPE),
      source => text(maps:get(<<"source">>, Row, <<>>)),
      warning => text(maps:get(<<"warning">>, Row, <<>>))}.

guide(Pairs) when length(Pairs) =< 50 ->
    lists:map(fun([Level, Meaning]) -> {required(Level), required(Meaning)} end, Pairs).

required(<<_, _/binary>> = Bin) ->
    text(Bin).

text(Bin) when is_binary(Bin), byte_size(Bin) =< 256 ->
    nomatch = binary:match(Bin, <<0>>),
    Bin.

%% A usable first launch with generic examples and no private training records.
-spec demo() -> map().
demo() ->
    Days = [
        {1, [<<"Bodyweight squat">>, <<"Step-up">>, <<"Calf raise">>]},
        {2, [<<"Wall push-up">>, <<"Band row">>, <<"Band curl">>]},
        {3, [<<"Glute bridge">>, <<"Bird dog">>, <<"Dead bug">>]}
    ],
    Workouts = [#{week => 1, day => Day, variant => <<>>,
                  exercises => [demo_movement(Name) || Name <- Names]}
                || {Day, Names} <- Days],
    #{id => <<"demo-v1">>, label => <<"Demo">>,
      cycles => [#{label => <<"Starter week">>, workouts => Workouts}],
      strength => [{<<"10">>, <<"Maximum effort">>}, {<<"9">>, <<"Very hard">>},
                   {<<"8">>, <<"Hard">>}, {<<"7">>, <<"Challenging">>},
                   {<<"6">>, <<"Moderate">>}, {<<"5">>, <<"Easy">>}],
      aerobic => [{<<"10">>, <<"Cannot speak">>}, {<<"8">>, <<"A few words">>},
                  {<<"7">>, <<"Short sentences">>}, {<<"6">>, <<"Full sentences">>}]}.

demo_movement(Name) ->
    #{name => Name, sets => <<"2">>, reps => <<"8">>, load => <<>>, rpe => <<"6">>,
      source => <<>>, result => <<>>, warning => <<>>}.
