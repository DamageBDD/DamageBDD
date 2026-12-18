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

%% The client intentionally clears PATH, so the probe uses an absolute shebang.
probe(Script, Body) ->
    ok = file:write_file(Script, ["#!", os:find_executable("escript"),
        "\n%%! +S 1:1 +A 1\nmain(Args) -> _ = Args, ", Body, ".\n"]),
    ok = file:change_mode(Script, 8#700).

client(Base) ->
    Script = filename:join(Base, "helper argv.escript"),
    ok = application:set_env(ecai, locate_script, Script),
    ?assertEqual({error, helper_missing}, ecai_locate:open_watch(300, <<>>)),
    ?assertMatch({error, _}, ecai_locate:status()),
    probe(Script, "io:put_chars(json:encode(#{args => [unicode:characters_to_binary(A) || A <- Args], "
        "path => string:find(os:getenv(\"PATH\", \"\"), \"/elocate-path-probe\") =/= nomatch, "
        "timeout => list_to_binary(os:getenv(\"ECAI_LOCATE_TIMEOUT_MS\"))}))"),
    ok = application:set_env(ecai, locate_query_timeout_ms, 5000),
    Q = <<"--forget=/tmp/nope $(exit 1) ' ; Ω\n"/utf8>>,
    %% ERTS sets PATH to its own bin directories even when started without it.
    Path = os:getenv("PATH"),
    try
        true = os:putenv("PATH", Path ++ ":/elocate-path-probe"),
        ?assertMatch({ok, #{<<"args">> := [<<"--json">>, <<"--limit=3">>, <<"-i">>, <<"--">>, Q],
                           <<"path">> := false, <<"timeout">> := <<"5000">>}},
            ecai_locate:search(Q, #{limit => 3, ignore_case => true}))
    after
        os:putenv("PATH", Path)
    end,
    ?assertMatch({ok, #{<<"args">> := [<<"--json">>, <<"--index=/x">>, <<"--no-hash">>]}},
        ecai_locate:index("/x", #{hash => false})),
    ?assertMatch({ok, #{<<"args">> := [<<"--json">>, <<"--index=/x">>]}},
        ecai_locate:index("/x")),
    probe(Script, "io:put_chars(json:encode(#{error => <<\"read failed\">>})), halt(1)"),
    ?assertEqual({error, <<"read failed">>}, ecai_locate:status()),
    probe(Script, "io:put_chars(\"bad output containing private details\")"),
    {error, Reason} = ecai_locate:status(),
    ?assertEqual(nomatch, binary:match(Reason, <<"private details">>)),
    probe(Script, "io:put_chars(binary:copy(<<$x>>, 9000000))"),
    {error, Size} = ecai_locate:status(),
    ?assertNotEqual(nomatch, binary:match(Size, <<"too large">>)),
    probe(Script, "timer:sleep(500)"),
    ok = application:set_env(ecai, locate_query_timeout_ms, 30),
    {error, Timeout} = ecai_locate:status(),
    ?assertNotEqual(nomatch, binary:match(Timeout, <<"timed out">>)).

cli_roundtrip_test_() -> {timeout, 45, fun() -> isolated(fun cli_roundtrip/1) end}.

helper() ->
    Priv = case code:priv_dir(ecai) of
        {error, _} -> filename:join([filename:dirname(?FILE), "..", "priv"]);
        Dir -> Dir
    end,
    filename:absname(filename:join([Priv, "locate", "elocate"])).

cli_roundtrip(Base) ->
    Script = helper(),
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

postings_test_() ->
    [{atom_to_list(Mode), {timeout, 60, fun() ->
        isolated(fun(Base) -> postings(Base, Mode) end)
    end}} || Mode <- [catalogue, paths_only]].

postings(Base, Mode) ->
    Root = filename:join(Base, "a tree"),
    Sub = filename:join(Root, "nested"),
    ok = filelib:ensure_path(Sub),
    %% More than 16 blocks exercises sparse and dense posting lists, common
    %% prefixes and block boundaries. Some grams occur only across names.
    Series = [lists:flatten(io_lib:format("z~4..0B.erl", [I])) || I <- lists:seq(0, 2199)],
    Long = lists:duplicate(250, $q) ++ "x.end",
    Names = [Long, "xxabcd", "xxbcde", "xxcdef", "repeat-aaaaaa", "--literal*.txt",
             "bracket[ab]?%_", "quote'\"\t\n" ++ [1,127], "Upper-Ω.log", "nested/stale"
             | Series],
    Paths = lists:sort([unicode:characters_to_binary(filename:join(Root, N)) || N <- Names]),
    lists:foreach(fun(P) -> ok = file:write_file(P, <<"data">>) end, Paths),
    case Mode of
        catalogue ->
            ?assertMatch({ok, #{<<"engine">> := <<"postings">>}}, ecai_locate:index(Root)),
            ?assertMatch({error, _}, ecai_locate:index(Sub)),
            ?assertMatch({error, _}, ecai_locate:index(Base)),
            ?assertMatch({2, _}, native(["--index", Root, "--paths-only", "--no-hash"], false));
        paths_only ->
            ?assertMatch({0, _}, native(["--index", Root, "--paths-only", "--no-hash"], false))
    end,
    Cache = filename:join(os:getenv("ECAI_LOCATE_HOME"), "paths.elp"),
    ?assert(filelib:is_regular(Cache)),
    Queries = ["z", "z0", "z01", "z0127", "128.erl", "z2199", "tree/z", "aaaa", "abcdef",
               "--literal*", "[ab]?%_", "'\"\t\n" ++ [1,127], "Ω.", Long, "nested/stale"],
    lists:foreach(fun(Q) ->
        Term = unicode:characters_to_binary(Q),
        Expected = [P || P <- Paths, binary:match(P, Term) =/= nomatch],
        ?assertEqual(Expected, matches([], Q)),
        ?assertEqual(Expected, matches(["--snapshot"], Q))
    end, Queries),
    ?assertEqual(matches([], "Upper-Ω"), matches(["-i"], "UPPER-ω")),
    ?assertEqual(matches([], "Upper-Ω"), matches(["-i"], "uPpEr-")),
    ?assertEqual(lists:sublist(matches([], "z0"), 3), matches([], "z0", 3)),
    [Stale] = matches([], "nested/stale"),
    ok = file:delete(Stale),
    ?assertEqual([], matches([], "nested/stale")),
    ?assertEqual([Stale], matches(["--snapshot"], "nested/stale")),
    ok = file:make_symlink("../z2199.erl", Stale),
    ?assertEqual([], matches([], "nested/stale")),
    ok = file:delete(Stale),
    ?assertMatch({0, _}, native(["--update"], false)),
    ?assertEqual([], matches(["--snapshot"], "nested/stale")),
    [Last] = matches([], "z2199"),
    %% Sorting roots by directory alone would put this sibling after Root,
    %% although the '.' in its name sorts before the '/' in Root's paths.
    Sibling = Root ++ ".other",
    Extra = unicode:characters_to_binary(filename:join(Sibling, "z2199.erl")),
    ok = file:make_dir(Sibling),
    ok = file:write_file(Extra, <<"another root">>),
    case Mode of
        catalogue ->
            ?assertMatch({ok, _}, ecai_locate:index(Sibling)),
            ?assertEqual([Extra, Last], matches([], "z2199")),
            ?assertMatch({ok, _}, ecai_locate:forget(Sibling));
        paths_only ->
            ?assertMatch({2, _}, native(["--index", Sibling, "--paths-only"], false))
    end,
    %% Damage the payload without changing the length. A mandatory posting
    %% lookup must fail before emitting any plausible but incomplete results.
    {ok, Data} = file:read_file(Cache),
    N = byte_size(Data) - 1,
    <<Prefix:N/binary, Byte>> = Data,
    ok = file:write_file(Cache, <<Prefix/binary, (Byte bxor 1)>>),
    Query = ["-0", "--", "z2199"],
    ?assertMatch({2, _}, native(Query, true)),
    case Mode of
        paths_only -> ?assertMatch({2, _}, native(Query, false));
        catalogue ->
            ?assertEqual({0, <<Last/binary, 0>>}, native(Query, false)),
            ok = file:delete(Cache),
            ?assertEqual({0, <<Last/binary, 0>>}, native(Query, false))
    end.

parallel_postings_test_() ->
    {timeout, 180, fun() -> isolated(fun parallel_postings/1) end}.

parallel_postings(Base) ->
    %% 258 blocks of 128 names. Both suffixes occur in every block, so even
    %% a filtered query must merge results from all worker ranges in order.
    Root = filename:join(Base, "wide"),
    ok = file:make_dir(Root),
    Paths = [begin
        Ext = case I rem 2 of 0 -> ".hit"; 1 -> ".alt" end,
        P = list_to_binary(filename:join(Root, "row-" ++ integer_to_list(I) ++ Ext)),
        ok = file:write_file(P, <<>>, [raw]),
        P
    end || I <- lists:seq(10000, 42999)],
    ?assertMatch({0, _}, native(["--index", Root, "--paths-only", "--no-hash"], false)),
    First = iolist_to_binary([[P, 0] || P <- lists:sublist(Paths, 1000)]),
    ?assertEqual({0, First}, native(["-0", "--", "row-"], true)),
    ?assertEqual(Paths, matches([], "row-", 50000)),
    Lines = iolist_to_binary([[P, $\n] || P <- Paths]),
    ?assertEqual({0, Lines}, native(["--limit=50000", "--", "row-"], true)),
    %% Delete names on both sides of block boundaries and near the limit.
    Deleted = [lists:nth(N, Paths) || N <- [1,128,129,10613,16500,24576,32769,33000]],
    lists:foreach(fun(P) -> ok = file:delete(P) end, Deleted),
    Live = Paths -- Deleted,
    lists:foreach(fun(Term) ->
        Needle = list_to_binary(Term),
        Current = [P || P <- Live, binary:match(P, Needle) =/= nomatch],
        Stored = [P || P <- Paths, binary:match(P, Needle) =/= nomatch],
        lists:foreach(fun(Limit) ->
            ?assertEqual(lists:sublist(Current, Limit), matches([], Term, Limit)),
            ?assertEqual(lists:sublist(Stored, Limit), matches(["--snapshot"], Term, Limit))
        end, [10613, 50000])
    end, ["row-", ".hit", ".alt"]).

matches(Flags, Query) -> matches(Flags, Query, 10000).

matches(Flags, Query, Limit) ->
    {0, Bytes} = native(Flags ++ ["-0", "--limit=" ++ integer_to_list(Limit), "--", Query], true),
    Parts = binary:split(Bytes, <<0>>, [global]),
    ?assertEqual(<<>>, lists:last(Parts)),
    lists:droplast(Parts).

native(Args, RequirePostings) ->
    Require = case RequirePostings of true -> "1"; false -> false end,
    Port = open_port({spawn_executable, helper()},
                     [binary, exit_status, stderr_to_stdout, {args, Args},
                      {env, [{"ECAI_LOCATE_REQUIRE_POSTINGS", Require}]}]),
    native_result(Port, []).

native_result(Port, Acc) ->
    receive
        {Port, {data, Chunk}} -> native_result(Port, [Chunk | Acc]);
        {Port, {exit_status, Code}} -> {Code, iolist_to_binary(lists:reverse(Acc))}
    after 10000 ->
        port_close(Port),
        error(native_timeout)
    end.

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
