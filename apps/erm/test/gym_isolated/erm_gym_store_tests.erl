-module(erm_gym_store_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").
-define(STORE, erm_gym_store).

roundtrip_test() ->
    isolated(fun(Home) ->
        {ok, Store, Empty} = ?STORE:open(<<"a/../../b">>),
        ?assertEqual(#{selection => {1,1}, mode => solo, active => undefined, history => []}, Empty),
        Session = session(),
        Active = Empty#{active := Session#{finished := undefined}, mode := coach},
        ok = ?STORE:save(Store, Active),
        {ok, _, Active} = ?STORE:open(<<"a/../../b">>),
        Done = Active#{active := undefined, history := [Session]},
        ok = ?STORE:save(Store, Done),
        {ok, _, Done} = ?STORE:open(<<"a/../../b">>),
        {ok, _, Empty} = ?STORE:open(<<"b">>),
        Dir = filename:join([Home, ".local", "state", "erm", "gym"]),
        {ok, [Name]} = file:list_dir(Dir),
        ?assertEqual(8#700, perms(Dir)),
        ?assertEqual(8#600, perms(filename:join(Dir,Name)))
    end).

conflict_test() ->
    isolated(fun(Home) ->
        os:putenv("ERM_GYM_STATE_DIR", filename:join(Home, "override")),
        {ok, Store, Empty} = ?STORE:open(<<"plan">>),
        {ok, Stale, _} = ?STORE:open(<<"plan">>),
        ok = ?STORE:save(Store, Empty),
        ?assertEqual({error, gym_state_changed}, ?STORE:save(Stale, Empty#{mode := coach})),
        {ok, Another, Empty} = ?STORE:open(<<"plan">>),
        ok = ?STORE:save(Store, Empty#{history := [session()]}),
        ?assertEqual({error, gym_state_changed}, ?STORE:save(Another, Empty)),
        ?assertMatch({error, _}, ?STORE:save(Store, Empty#{history := [#{bad => self()}]})),
        ?assertMatch({ok, _, #{history := [_]}}, ?STORE:open(<<"plan">>)),
        ?assert(filelib:is_dir(filename:join(Home, "override")))
    end).

corrupt_and_unsafe_test() ->
    isolated(fun(Home) ->
        os:putenv("XDG_STATE_HOME", Home),
        {ok, Store, M} = ?STORE:open(<<"one">>),
        ok = ?STORE:save(Store, M),
        Dir = filename:join([Home, "erm", "gym"]),
        {ok, [Name]} = file:list_dir(Dir),
        File = filename:join(Dir, Name),
        {ok, <<_:32/binary, Data/binary>>} = file:read_file(File),
        Compressed = term_to_binary({erm_gym_v1,crypto:hash(sha256,<<"one">>),
                                    M#{notes => binary:copy(<<"z">>, 32768)}}, [compressed]),
        lists:foreach(fun(B) ->
            ok = file:write_file(File, B),
            ?assertMatch({error, _}, ?STORE:open(<<"one">>)),
            ?assertMatch({error, _}, ?STORE:save(Store, M)),
            ?assertEqual({ok,B}, file:read_file(File))
        end, [<<"broken">>, <<0:256, Data/binary>>, signed(<<Data/binary,0>>), signed(Compressed)]),
        ok = file:delete(File),
        ok = file:make_symlink(filename:join(Home,"missing"), File),
        ?assertMatch({error,_}, ?STORE:open(<<"one">>)),
        ?assertMatch({error,_}, ?STORE:save(Store,M)),
        ?assertEqual(false, filelib:is_file(filename:join(Home,"missing")))
    end).

signed(Data) -> <<(crypto:hash(sha256, Data))/binary, Data/binary>>.

export_test() ->
    isolated(fun(Home) ->
        Dir = filename:join([Home,"Org","workouts"]),
        Legacy = filename:join(Dir, "week1.csv"),
        ok = filelib:ensure_dir(Legacy),
        ok = file:write_file(Legacy, <<"legacy">>),
        Session = (session())#{title => <<"Pull day">>,day_note => <<"Stations A and B">>,
            plan_info => #{revision => 2,mode => coach,coach => <<"Mira">>}},
        ?assertEqual({error, unfinished_session}, ?STORE:export(Session#{finished := undefined})),
        ?assertEqual({ok,unicode:characters_to_binary(Dir)}, ?STORE:export(Session)),
        {ok, _} = ?STORE:export(Session),
        ?assertEqual({ok, <<"legacy">>}, file:read_file(Legacy)),
        [Csv,_] = filelib:wildcard(filename:join(Dir,"*_gym_*.csv")),
        [Org,_] = filelib:wildcard(filename:join(Dir,"*_gym_*.org")),
        ?assertEqual(8#600, perms(Csv)),
        ?assertEqual(8#600, perms(Org)),
        {ok,C} = file:read_file(Csv),
        ?assertEqual(5, length(binary:split(C, <<"\r\n">>, [global]))),
        [contains(C, T) || T <- [<<"\"' =2+2\"">>, <<"\"'@note\"">>, <<"\"'＋test\""/utf8>>,
                               <<"\"Squat, \"\"paused\"\"\"">>, <<"\"partial\"">>,
                               <<"\"B\"">>, <<"\"skipped\"">>, <<"\"8.5\"">>]],
        {ok,O} = file:read_file(Org),
        contains(O, <<"Test\\vert{}Row * new">>),
        contains(O, <<"Coach: Alex">>),
        [contains(B,V) || B <- [C,O], V <- [<<"Pull day">>,<<"Stations A and B">>,
                                          <<"Mira">>,<<"Slow tempo">>]]
    end).

contains(B, T) -> ?assertNotEqual(nomatch, binary:match(B, T)).
perms(P) -> {ok, #file_info{mode = Mode}} = file:read_file_info(P), Mode band 8#777.

session() ->
    Log = #{load => <<"5">>, reps => <<"2">>, rpe => <<"8.5">>, note => <<"@note">>},
    Row = #{cue => <<"Slow tempo">>,name => <<"Squat, \"paused\"">>, sets => <<"3">>, reps => <<"2">>, load => <<"5">>,
            rpe => <<"8">>, status => partial, logs => [Log, Log#{note := <<"＋test"/utf8>>}]},
    #{id => <<"session1">>, mode => coach, coach => <<"Alex">>, started => 1756245811,
      finished => 1756245871, elapsed => 60, week => 1, variant => <<"B">>, day => 2,
      cycle => <<"Test|Row\n* new">>, note => <<"\t=2+2">>,
      exercises => [Row, Row#{status := skipped, logs := []}]}.

isolated(Test) ->
    Home = filename:join("/tmp", "erm-gym-store-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    Vars = ["HOME", "XDG_STATE_HOME", "ERM_GYM_STATE_DIR"],
    Env = [{Name,os:getenv(Name)} || Name <- Vars],
    ok = file:make_dir(Home),
    try
        [os:unsetenv(Name) || Name <- Vars],
        true = os:putenv("HOME", Home),
        Test(Home)
    after
        [case Value of false -> os:unsetenv(Name); _ -> os:putenv(Name,Value) end || {Name,Value} <- Env],
        file:del_dir_r(Home)
    end.
