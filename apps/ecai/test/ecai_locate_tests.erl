-module(ecai_locate_tests).
-include_lib("eunit/include/eunit.hrl").

invalid_argument_test() ->
    [?assertMatch({error, _}, Response) || Response <- [
        ecai_locate:search(<<>>),
        ecai_locate:search(<<"bad", 0, "path">>),
        ecai_locate:index(<<"/">>, #{hash => <<"false">>}),
        ecai_locate:sha256(binary:copy(<<"z">>, 64)),
        ecai_locate:duplicates(#{min_size => -1}),
        ecai_locate:duplicates(#{limit => 1}),
        ecai_locate:same_as("path", #{limit => 0}),
        ecai_locate:history("xx", #{limit => 1.5}),
        ecai_locate:search("xx", #{unknown_flag => true})
    ]].

client_test_() -> {timeout, 15, fun() -> isolated(fun client/1) end}.

client(Base) ->
    Script = filename:join(Base, "helper argv.py"),
    ok = application:set_env(ecai, locate_script, Script),
    ok = file:write_file(Script, <<
        "import json, os, sys\n"
        "print(json.dumps({'args': sys.argv[1:], 'path': 'PATH' in os.environ, "
        "'timeout': os.environ.get('ECAI_LOCATE_TIMEOUT_MS')}))\n"
    >>),
    ok = application:set_env(ecai, locate_query_timeout_ms, 5000),
    Q = <<"--forget=/tmp/nope $(exit 1) ' ; Ω\n"/utf8>>,
    ?assertMatch({ok, #{<<"args">> := [<<"--json">>, <<"--limit=3">>, <<"-i">>, <<"--">>, Q],
                       <<"path">> := false, <<"timeout">> := <<"5000">>}},
        ecai_locate:search(Q, #{limit => 3, ignore_case => true})),
    ?assertMatch({ok, #{<<"args">> := [<<"--json">>, <<"--index=/x">>, <<"--no-hash">>]}},
        ecai_locate:index("/x", #{hash => false})),
    ?assertMatch({ok, #{<<"args">> := [<<"--json">>, <<"--index=/x">>]}},
        ecai_locate:index("/x")),
    ok = file:write_file(Script, <<"print('{\"error\": \"read failed\"}')\nraise SystemExit(1)\n">>),
    ?assertEqual({error, <<"read failed">>}, ecai_locate:status()),
    ok = file:write_file(Script, <<"print('bad output containing private details')\n">>),
    {error, Reason} = ecai_locate:status(),
    ?assertEqual(nomatch, binary:match(Reason, <<"private details">>)),
    ok = file:write_file(Script, <<"print('x' * 9000000)\n">>),
    {error, Size} = ecai_locate:status(),
    ?assertNotEqual(nomatch, binary:match(Size, <<"too large">>)),
    ok = file:write_file(Script, <<"import time\ntime.sleep(0.5)\nprint('{}')\n">>),
    ok = application:set_env(ecai, locate_query_timeout_ms, 30),
    {error, Timeout} = ecai_locate:status(),
    ?assertNotEqual(nomatch, binary:match(Timeout, <<"timed out">>)).

cli_roundtrip_test_() -> {timeout, 45, fun() -> isolated(fun cli_roundtrip/1) end}.

cli_roundtrip(Base) ->
    Priv = case code:priv_dir(ecai) of
        {error, _} -> filename:join([filename:dirname(?FILE), "..", "priv"]);
        Dir -> Dir
    end,
    Script = filename:absname(filename:join([Priv, "locate", "elocate"])),
    ?assert(filelib:is_regular(Script)),
    ok = application:set_env(ecai, locate_script, Script),
    Folder = filename:join(Base, "sample tree"),
    ok = file:make_dir(Folder),
    Source = filename:join(Folder, "Original Ω.erl"),
    Other = filename:join(Folder, "--renamed.erl"),
    SourceBin = unicode:characters_to_binary(Source),
    OtherBin = unicode:characters_to_binary(Other),
    Bytes = <<"-module(fixture).\n">>,
    Hash = binary:encode_hex(crypto:hash(sha256, Bytes), lowercase),
    ok = file:write_file(Source, Bytes),
    ok = file:write_file(Other, Bytes),
    ?assertMatch({ok, #{<<"sha256">> := Hash, <<"x_le">> := <<_:64/binary>>,
                       <<"y_le">> := <<_:64/binary>>, <<"counter">> := _}},
        ecai_locate:identity(Source)),
    ?assertMatch({ok, #{<<"roots">> := []}}, ecai_locate:status()),
    ?assertMatch({ok, #{<<"hashed">> := 2}}, ecai_locate:index(Folder, #{hash => true})),
    ?assertMatch({ok, #{<<"results">> := [#{<<"path">> := SourceBin, <<"sha256">> := Hash}]}},
        ecai_locate:search(<<"original Ω"/utf8>>, #{ignore_case => true})),
    ?assertMatch({ok, #{<<"results">> := [#{<<"path">> := OtherBin}]}},
        ecai_locate:search("--renamed")),
    ?assertMatch({ok, #{<<"results">> := [_], <<"truncated">> := true}},
        ecai_locate:search(".erl", #{limit => 1})),
    ?assertMatch({ok, #{<<"results">> := [_, _]}}, ecai_locate:duplicates()),
    ?assertMatch({ok, #{<<"results">> := []}}, ecai_locate:duplicates(#{min_size => 1000})),
    {ok, #{<<"results">> := Same}} = ecai_locate:same_as(Source),
    ?assert(lists:any(fun(Row) -> maps:get(<<"path">>, Row) =:= OtherBin end, Same)),
    ok = file:write_file(Source, <<"changed">>),
    ?assertMatch({ok, #{<<"results">> := [#{<<"path">> := OtherBin}]}},
        ecai_locate:sha256(Hash)),
    ?assertMatch({ok, _}, ecai_locate:update()),
    ?assertMatch({ok, #{<<"results">> := []}}, ecai_locate:duplicates()),
    ?assertMatch({ok, #{<<"results">> := [_, _]}}, ecai_locate:history("Original")),
    learning_lookup(Base, Hash, OtherBin),
    RunFile = filename:join(Folder, "run42.feature"),
    ok = file:write_file(RunFile, Bytes),
    ?assertMatch({ok, _}, ecai_locate:update()),
    ok = file:delete(RunFile),
    ?assertMatch({ok, _}, ecai_locate:update()),
    ?assertMatch({ok, #{<<"source">> := <<"local_feature_snapshot">>,
                       <<"results">> := [#{<<"path">> := OtherBin, <<"verified">> := true}]}},
                 ecai_locate:by_run(<<"run42">>)),
    Offline = Folder ++ ".offline",
    ok = file:rename(Folder, Offline),
    ?assertMatch({ok, #{<<"results">> := []}}, ecai_locate:search("Original")),
    ?assertMatch({ok, #{<<"results">> := [#{<<"offline">> := true, <<"verified">> := false}]}},
        ecai_locate:search("Original", #{include_offline => true})),
    ok = file:rename(Offline, Folder),
    ?assertMatch({ok, #{<<"hashed">> := 2}}, ecai_locate:index(Folder)),
    ?assertMatch({ok, #{<<"hashed">> := 0}}, ecai_locate:index(Folder, #{hash => false})),
    ?assertMatch({ok, _}, ecai_locate:forget(Folder)),
    ?assertMatch({ok, #{<<"roots">> := []}}, ecai_locate:status()),
    ?assertMatch({error, _}, ecai_locate:forget(Folder)).

learning_lookup(Base, Hash, Expected) ->
    %% Only ever write to an isolated test store, never a running node.
    case whereis(ecai_learning_store) of
        undefined ->
            {ok, Store} = ecai_learning_store:start_link(#{state_root => Base}),
            try
                Analysis = #{module => fixture, source_sha256 => Hash,
                             remote_calls => [{target, first, 0}, {target, second, 1}]},
                ok = ecai_learning_store:put_analysis(ecai, fixture, Analysis),
                Facts = ecai_relation:from_analysis(ecai, Analysis),
                {ok, Edge} = ecai_relation:new(fixture, calls_module, target),
                ok = ecai_learning_store:put_relations(all, [Edge | Facts]),
                ?assertMatch({ok, #{<<"results">> := [#{<<"path">> := Expected}]}},
                    ecai_locate:by_module(ecai, fixture)),
                ?assertMatch({ok, #{<<"results">> := [#{<<"module">> := <<"fixture">>,
                    <<"application">> := <<"ecai">>, <<"sha256">> := Hash}]}},
                    ecai_locate:callers(all, target)),
                ?assertMatch({ok, #{<<"results">> := []}}, ecai_locate:callers(all, absent)),
                ?assertMatch({error, _}, ecai_locate:by_module(ecai, absent))
            after
                gen_server:stop(Store)
            end;
        _ -> ok
    end.

isolated(Fun) ->
    Base = filename:join("/tmp", "elocate-eunit-" ++
        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok = file:make_dir(Base),
    ok = file:change_mode(Base, 8#700),
    State = "ECAI_LOCATE_HOME",
    Previous = os:getenv(State),
    Settings = [{K, application:get_env(ecai, K)} || K <- [locate_script, locate_query_timeout_ms]],
    try
        true = os:putenv(State, filename:join(Base, "state")),
        Fun(Base)
    after
        case Previous of false -> os:unsetenv(State); _ -> os:putenv(State, Previous) end,
        lists:foreach(fun
            ({K, undefined}) -> application:unset_env(ecai, K);
            ({K, {ok, Value}}) -> application:set_env(ecai, K, Value)
        end, Settings),
        file:del_dir_r(Base)
    end.
