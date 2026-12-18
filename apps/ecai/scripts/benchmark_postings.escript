#!/usr/bin/env escript
%%! +S 2:2 +A 2
%% SPDX-License-Identifier: Apache-2.0
%% OTP 27+. Private fixture and databases, no shell, no system index updates.
-mode(compile).

main(Args) ->
    try
        case Args of
            ["--help"] -> usage();
            ["--self-test"] -> self_test();
            _ -> run(parse(Args, #{files => 20000, runs => 11, build_runs => 3,
                                  corpus => controlled, work_dir => os:getenv("TMPDIR", "/tmp"),
                                  mlocate => "mlocate", plocate => "plocate",
                                  updatedb_mlocate => "updatedb.mlocate",
                                  updatedb_plocate => "updatedb.plocate"}))
        end
    catch
        throw:{failed, Reason} -> io:format(standard_error, "~ts~n", [Reason]), halt(1);
        error:Reason:Stack ->
            io:format(standard_error, "Benchmark failed ~P in ~P~n", [Reason, 5, hd(Stack), 5]), halt(1)
    end.

usage() ->
    io:put_chars("benchmark_postings.escript --native PATH [--full]\n"
                 "  [--files 20000] [--runs 11] [--build-runs 3] [--corpus controlled|varied]\n"
                 "  [--work-dir DIR] [--json-out FILE]\n"
                 "  [--mlocate PATH] [--updatedb-mlocate PATH] [--plocate PATH] [--updatedb-plocate PATH]\n"
                 "The live and --snapshot queries share one paths-only index per build round.\n"
                 "Add --full to measure a separate SQLite catalogue with postings using the same executable.\n"
                 "Use --self-test for the fixture and validator checks.\n").

fail(Fmt, Args) -> throw({failed, io_lib:format(Fmt, Args)}).
check(true, _) -> ok;
check(false, Text) -> fail("~ts", [Text]).

parse([], Opt) ->
    check(maps:is_key(live, Opt), "Supply --native PATH"),
    Opt;
parse(["--full" | Rest], Opt) -> parse(Rest, Opt#{full => true});
parse([Flag, Value | Rest], Opt) ->
    {Key, V} = case Flag of
        "--native" -> {live, Value};
        "--mlocate" -> {mlocate, Value};
        "--plocate" -> {plocate, Value};
        "--updatedb-mlocate" -> {updatedb_mlocate, Value};
        "--updatedb-plocate" -> {updatedb_plocate, Value};
        "--work-dir" -> {work_dir, Value};
        "--json-out" -> {json_out, Value};
        "--files" -> {files, number(Value, 200, 990000)};
        "--build-runs" -> {build_runs, number(Value, 1, 1000)};
        "--runs" -> {runs, number(Value, 1, 100000)};
        "--corpus" when Value =:= "controlled" -> {corpus, controlled};
        "--corpus" when Value =:= "varied" -> {corpus, varied};
        _ -> fail("Unknown option or invalid value ~ts ~ts", [Flag, Value])
    end,
    parse(Rest, Opt#{Key => V});
parse(_, _) -> fail("Invalid argument or missing option value. Run --help.", []).

number(Text, Min, Max) ->
    case string:to_integer(Text) of
        {N, ""} when N >= Min, N =< Max -> N;
        _ -> fail("Expected integer from ~B to ~B, got ~ts", [Min, Max, Text])
    end.

private_dir(WorkDir, Fun) ->
    %% Use canonical absolute paths even when the scratch parent uses '..'.
    {ok, Orig} = file:get_cwd(),
    ok = file:set_cwd(WorkDir),
    {ok, Parent} = file:get_cwd(),
    ok = file:set_cwd(Orig),
    Id = binary:encode_hex(crypto:strong_rand_bytes(4), lowercase),
    Base = filename:join(Parent, "locate-bench-" ++ binary_to_list(Id)),
    ok = file:make_dir(Base),
    try
        ok = file:change_mode(Base, 8#700),
        Fun(Base)
    after
        ok = file:del_dir_r(Base)
    end.

run(Opts) ->
    Data = private_dir(maps:get(work_dir, Opts), fun(Base) -> benchmark(Opts, Base) end),
    case maps:find(json_out, Opts) of
        {ok, File} -> ok = file:write_file(File, [json:encode(Data), $\n]);
        error -> ok
    end,
    report(Data).

exe(Name) ->
    Program = case lists:member($/, Name) of
        true -> filename:absname(Name);
        false -> Name
    end,
    case os:find_executable(Program) of
        false -> fail("Missing executable ~ts. Supply its path with the matching option.", [Name]);
        Path -> filename:absname(Path)
    end.

environment(Base, State) ->
    [{"HOME", Base}, {"XDG_STATE_HOME", Base}, {"ECAI_LOCATE_HOME", State},
     {"LC_ALL", "C"}, {"LOCATE_PATH", false}, {"ECAI_LOCATE_TIMEOUT_MS", false},
     {"ECAI_LOCATE_REQUIRE_NATIVE", false}, {"ECAI_LOCATE_REQUIRE_POSTINGS", false},
     {"ECAI_LOCATE_REQUIRE_DELTA", false}].

%% Count process start, execution and pipe capture. Do not time validation.
command(Exe, Args, Env, MissOK) ->
    Start = erlang:monotonic_time(nanosecond),
    Port = open_port({spawn_executable, Exe},
                     [binary, exit_status, use_stdio, stderr_to_stdout, hide,
                      {args, Args}, {env, Env}]),
    {Code, Out} = collect(Port, []),
    Ms = (erlang:monotonic_time(nanosecond) - Start) / 1000000,
    case Code of
        0 -> {Ms, Out};
        1 when MissOK, Out =:= <<>> -> {Ms, Out};
        _ -> fail("~ts exited ~B with ~p", [Exe, Code, binary:part(Out, 0, min(300, byte_size(Out)))])
    end.

collect(Port, Acc) ->
    receive
        {Port, {data, Bytes}} -> collect(Port, [Bytes | Acc]);
        {Port, {exit_status, Code}} -> {Code, iolist_to_binary(lists:reverse(Acc))}
    after 300000 ->
        erlang:port_close(Port), fail("No benchmark process progress for five minutes.", [])
    end.

probe(Exe, Flag, Env) ->
    {_, Out} = command(Exe, [Flag], Env, false),
    Out.

version(live, Exe, Env) ->
    Info = json:decode(probe(Exe, "--native-info", Env)),
    check(maps:get(<<"implementation">>, Info, null) =:= <<"elocate-native">>, "Expected native elocate"),
    check(maps:get(<<"postings">>, Info, 0) =:= 1, "Supply a postings build for --native"),
    Info;
version(Name, Exe, Env) ->
    [First | _] = binary:split(probe(Exe, "--version", Env), <<"\n">>),
    Expected = case Name of
        updatedb_mlocate -> <<"updatedb (mlocate)">>;
        updatedb_plocate -> <<"updatedb (plocate)">>;
        _ -> atom_to_binary(Name)
    end,
    check(binary:match(First, Expected) =:= {0, byte_size(Expected)}, "Mismatched locate executable"),
    First.

tools(Opts, Base) ->
    Env = environment(Base, filename:join(Base, "probe")),
    Keys = [live, mlocate, plocate, updatedb_mlocate, updatedb_plocate],
    Programs = maps:from_list([{Key, exe(maps:get(Key, Opts))} || Key <- Keys]),
    Versions = maps:map(fun(Name, Exe) ->
        {ok, Bytes} = file:read_file(Exe),
        #{version => version(Name, Exe, Env),
          executable => unicode:characters_to_binary(filename:basename(Exe)),
          sha256 => binary:encode_hex(crypto:hash(sha256, Bytes), lowercase)}
    end, Programs),
    V = fun(K) -> lists:last(binary:split(maps:get(version, maps:get(K, Versions)), <<" ">>, [global])) end,
    check(V(mlocate) =:= V(updatedb_mlocate) andalso V(plocate) =:= V(updatedb_plocate),
          "Mismatched locate and updatedb versions"),
    Shared = Versions#{snapshot => maps:get(live, Versions)},
    case maps:get(full, Opts, false) of
        true -> {Programs#{full => maps:get(live, Programs)}, Shared#{full => maps:get(live, Versions)}};
        false -> {Programs, Shared}
    end.

%% Exactly the previous controlled names and mutation schedule. The second
%% corpus varies nesting, extension, stem length and entropy deterministically.
digest(Prefix, I) ->
    binary:encode_hex(crypto:hash(sha256, [Prefix, integer_to_binary(I)]), lowercase).

cases(controlled) ->
    [{rare, <<"module_00000011">>}, {miss, <<"absent_00000000">>},
     {medium, <<"group_042">>}, {short, <<"QZ">>}, {broad, <<".erl">>}];
cases(varied) ->
    [{rare, binary:part(digest("file-", 11), 0, 12)}, {miss, <<"absent_00000000">>},
     {medium, <<"receipt-">>}, {short, <<"QZ">>}, {broad, <<".erl">>}].

padded(N, Len) ->
    B = integer_to_binary(N),
    <<(binary:copy(<<"0">>, Len-byte_size(B)))/binary, B/binary>>.

folder(Tree, I, controlled) -> <<Tree/binary, "/app_", (padded(I div 100, 5))/binary>>;
folder(Tree, I, varied) ->
    <<A, B, C, Stem:12/binary, _/binary>> = digest("dir-", I),
    Parent = <<Tree/binary, "/project-", A>>,
    Mid = case B rem 2 of
        0 -> <<>>;
        1 -> element(1+C rem 4, {<<"/src">>, <<"/test">>, <<"/examples">>, <<"/scripts">>})
    end,
    <<Parent/binary, Mid/binary, "/", Stem/binary>>.

filename(I, controlled) ->
    Tag = case I rem 1000 of 20 -> <<"QZ">>; _ -> <<"aa">> end,
    <<"module_", (padded(I, 8))/binary, "_group_", (padded(I rem 100, 3))/binary, "_", Tag/binary, ".erl">>;
filename(I, varied) ->
    D = digest("file-", I),
    Stem = binary:part(D, 0, 12 + binary:at(D, 30) rem 16),
    Tag = case I rem 1000 of 20 -> <<"QZ">>; _ -> <<>> end,
    Prefix = case I rem 100 of
        42 -> <<"receipt">>;
        _ -> element(1 + binary:at(D,31) rem 4, {<<"parser">>, <<"db">>, <<"flow">>, <<"index">>})
    end,
    Ext = element(1 + binary:at(D,32) rem 4, {<<"erl">>, <<"md">>, <<"feature">>, <<"txt">>}),
    <<Prefix/binary, "-", Stem/binary, Tag/binary, ".", Ext/binary>>.

fixture(Tree, Files, Corpus) ->
    ok = file:make_dir(Tree),
    {All, Changes} = lists:foldl(fun(First, {Paths, Diff}) ->
        Folder = folder(Tree, First, Corpus),
        ok = filelib:ensure_path(Folder),
        lists:foldl(fun(I, {Ps, Ds}) ->
            P = <<Folder/binary, "/", (filename(I, Corpus))/binary>>,
            ok = file:write_file(P, <<>>, [raw]),
            Next = case I rem 1000 < 10 andalso map_size(Ds) < Files div 100 of
                true -> Ds#{P => map_size(Ds)};
                false -> Ds
            end,
            {[P | Ps], Next}
        end, {dirs(Folder, Tree, Paths), Diff}, lists:seq(First, min(First+99,Files-1)))
    end, {[], #{}}, lists:seq(0, Files-1, 100)),
    {lists:usort(All), Changes}.

dirs(Tree, Tree, Acc) -> Acc;
dirs(Dir, Tree, Acc) -> dirs(filename:dirname(Dir), Tree, [Dir | Acc]).

mutate(Paths, Changes) ->
    lists:sort([case maps:find(Path, Changes) of
        error -> Path;
        {ok, I} ->
            New = filename:join(filename:dirname(Path), <<"updated_", (filename:basename(Path))/binary>>),
            case I rem 2 of
                0 -> ok = file:rename(Path, New);
                1 -> ok = file:delete(Path), ok = file:write_file(New, <<>>, [raw])
            end,
            New
    end || Path <- Paths]).

updatedb_flags() ->
    ["--prunepaths=", "--prunefs=", "--prunenames=", "--prune-bind-mounts=no", "-l", "0"].

engine(Name, Programs, Base, Round) ->
    State = filename:join(Base, atom_to_list(Name) ++ "-" ++ integer_to_list(Round)),
    ok = file:make_dir(State),
    ok = file:change_mode(State, 8#700),
    Env = environment(Base, State),
    Builder = case Name of
        mlocate -> maps:get(updatedb_mlocate, Programs);
        plocate -> maps:get(updatedb_plocate, Programs);
        _ -> undefined
    end,
    QueryEnv = case Builder of
        undefined -> [{"ECAI_LOCATE_REQUIRE_NATIVE", "1"}, {"ECAI_LOCATE_REQUIRE_POSTINGS", "1"} |
                      lists:keydelete("ECAI_LOCATE_REQUIRE_POSTINGS", 1,
                                      lists:keydelete("ECAI_LOCATE_REQUIRE_NATIVE", 1, Env))];
        _ -> Env
    end,
    #{name => Name, exe => maps:get(Name, Programs), builder => Builder,
      state => State, db => filename:join(State, "names.db"), env => Env, query_env => QueryEnv}.

index(#{name := Name, exe := Exe, builder := undefined, env := Env}, Phase, Tree, Count) ->
    Args = case {Phase,Name} of
        {build,live} -> ["--index", Tree, "--no-hash", "--paths-only"];
        {build,full} -> ["--index", Tree, "--no-hash"];
        _ -> ["--update"]
    end,
    {Ms, Out} = command(Exe, ["--json" | Args], Env, false),
    case json:decode(Out) of
        #{<<"count">> := Count, <<"hashed">> := 0, <<"skipped">> := 0} = Result ->
            check(maps:get(<<"unavailable">>, Result, []) =:= [], "Unavailable root"), Ms;
        _ -> fail("~p ~p reported unexpected path count, hashing or skipped paths", [Name, Phase])
    end;
index(#{builder := Builder, env := Env, db := DB}, _, Tree, _) ->
    {Ms, Out} = command(Builder, ["-U", Tree, "-o", DB | updatedb_flags()], Env, false),
    check(Out =:= <<>>, "Unexpected updatedb output"), Ms.

validate(Out, Expected, Label) ->
    Got = case Out of
        <<>> -> [];
        _ ->
            check(binary:last(Out) =:= 0, "Missing NUL terminator"),
            lists:sort(binary:split(binary:part(Out, 0, byte_size(Out)-1), <<0>>, [global]))
    end,
    case Got =:= Expected of
        true -> ok;
        false -> fail("~p path mismatch (~B returned, ~B expected)", [Label, length(Got), length(Expected)])
    end.

query(#{name := Name, exe := Exe, builder := Builder, query_env := Env, db := DB}, Token, Expected) ->
    S = binary_to_list(Token),
    Args = case Name of
        snapshot -> ["--snapshot", "-0", "--limit=1000000", "--", S];
        live -> ["-0", "--limit=1000000", "--", S];
        full -> ["-0", "--limit=1000000", "--", S];
        _ -> ["-0", "-d", DB, "--", S]
    end,
    {Ms, Raw} = command(Exe, Args, Env, Builder =/= undefined andalso Expected =:= []),
    validate(Raw, Expected, {Name,Token}), Ms.

rotate(List, Offset) ->
    {Before, After} = lists:split(Offset rem length(List), List),
    After ++ Before.

add(Key, Value, Acc) -> maps:update_with(Key, fun(V) -> [Value | V] end, [Value], Acc).
stats(Reversed) ->
    Samples = lists:reverse(Reversed),
    Sorted = lists:sort(Samples),
    N = length(Sorted),
    A = lists:nth((N+1) div 2,Sorted), B = lists:nth(N div 2 + 1,Sorted),
    #{median_ms => (A+B)/2, p95_ms => lists:nth((95*N+99) div 100,Sorted), samples_ms => Samples}.

sizes(#{name := Name, state := State}, Acc) ->
    {ok, Entries} = file:list_dir(State),
    Bytes = lists:sum([filelib:file_size(filename:join(State,P)) || P <- Entries]),
    check(Bytes > 0, "Empty index after verification"),
    A = add({Name,database_bytes}, Bytes, Acc),
    case Name of
        _ when Name =:= live; Name =:= full ->
            Data = filelib:file_size(filename:join(State,"paths.elp")),
            check(Data > 0, "No paths.elp after indexing"),
            SQLite = filelib:file_size(filename:join(State,"index.sqlite3")),
            check((SQLite > 0) =:= (Name =:= full), "Unexpected catalogue format"),
            add({Name,postings_bytes}, Data, A);
        _ -> A
    end.

readers(Engines) ->
    [E] = [L || #{name := live} = L <- Engines],
    Engines ++ [E#{name := snapshot}].

phases([], _, _, _, Expected, _, Acc) -> {Expected, Acc};
phases([Phase | Rest], J, Rounds, Tree, Before, Changes, Acc) ->
    Expected = case Phase of changed -> mutate(Before, Changes); _ -> Before end,
    Total = length(Expected),
    io:format(standard_error, "~p on ~B indexes per tool~n", [Phase,length(Rounds)]),
    A = lists:foldl(fun({R, Engines}, A0) ->
        lists:foldl(fun(#{name := Name} = E, A1) ->
            add({Name,Phase},index(E, Phase, Tree, Total), A1)
        end, A0, rotate(Engines, R+J))
    end, Acc, Rounds),
    %% Verify every directory and filename after every build or update.
    A2 = lists:foldl(fun({_, Engines}, A0) ->
        [query(E, <<"ecai_fixture/">>, Expected) || E <- readers(Engines)],
        case Phase of
            changed -> lists:foldl(fun sizes/2, A0, Engines);
            _ -> A0
        end
    end, A, Rounds),
    phases(Rest, J+1, Rounds, Tree, Expected, Changes, A2).

searches(Runs, Cases, Matches, Engines, Init) ->
    lists:foldl(fun(R, Acc) ->
        lists:foldl(fun({J, {Key, Token}}, A) ->
            lists:foldl(fun(#{name := Name} = E, A0) ->
                Ms = query(E, Token, maps:get(Key, Matches)),
                case R of 0 -> A0; _ -> add({Name,Key}, Ms, A0) end
            end, A, rotate(Engines, R+J))
        end, Acc, rotate(lists:enumerate(0,Cases), R))
    end, Init, lists:seq(0,Runs)).

summary(Name, Cases, All) ->
    Built = case Name of snapshot -> live; _ -> Name end,
    S = #{database_bytes => lists:reverse(maps:get({Built,database_bytes}, All))},
    S1 = case Built of
        _ when Built =:= live; Built =:= full ->
            S#{postings_bytes => lists:reverse(maps:get({Built,postings_bytes}, All))};
        _ -> S
    end,
    Q = [{Key, stats(maps:get({Name,Key}, All))} || {Key,_} <- Cases],
    Build = [{Key, stats(maps:get({Built,Key}, All))} || Key <- [build,unchanged,changed]],
    maps:merge(S1, maps:from_list(Q ++ Build)).

filesystem(Base) ->
    Env = environment(Base,Base),
    {Bin,Args} = case os:find_executable("findmnt") of
        false -> {exe("stat"), ["-f", "-c", "%T", Base]};
        Find -> {Find, ["-n", "-o", "FSTYPE", "-T", Base]}
    end,
    {_,Out} = command(Bin, Args, Env, false),
    string:trim(Out).

method(Builders, Readers) ->
    Scope = <<"Live and snapshot share a paths-only index and the same build and size measurements. "
              "No file hashing. Live rechecks paths. Snapshot, mlocate and plocate search recorded names.">>,
    Base = #{timing => <<"Subprocess launch through exit and pipe capture, excluding validation">>,
             validation => <<"Sorted NUL-delimited path multiset, all phases and queries">>,
             cache => <<"Warm filesystem, no cache flush">>, warmup_per_query => 1,
             p95 => <<"nearest rank">>, order => <<"rotating tool and case order">>,
             updatedb_flags => [list_to_binary(F) || F <- updatedb_flags()],
             builders => Builders, readers => Readers,
             live_build_flags => [<<"--no-hash">>,<<"--paths-only">>], scope => Scope},
    case lists:member(full,Builders) of
        true -> Base#{full_build_flags => [<<"--no-hash">>],
                      scope := <<Scope/binary, " Full uses the same executable with an independent "
                                 "SQLite catalogue, history and compressed postings. It rechecks paths. "
                                 "Its total size includes postings.">>};
        false -> Base
    end.

benchmark(#{files := Files, corpus := Corpus, build_runs := Builds, runs := Runs} = Opts, Base) ->
    Builders = case maps:get(full, Opts, false) of
        true -> [live,full,mlocate,plocate];
        false -> [live,mlocate,plocate]
    end,
    {Programs,Versions} = tools(Opts,Base),
    Tree = filename:join(Base, "ecai_fixture"),
    TreeBin = unicode:characters_to_binary(Tree),
    Cases = cases(Corpus),
    check(binary:match(TreeBin, [T || {_,T} <- Cases]) =:= nomatch andalso
          binary:match(unicode:characters_to_binary(Base), <<"ecai_fixture/">>) =:= nomatch,
          "Work directory collides with a search token"),
    {Initial,Changes} = fixture(TreeBin, Files, Corpus),
    %% Age directories before updatedb sees them, as on the original fixture.
    timer:sleep(3100),
    Rounds = [{R,[engine(N, Programs, Base, R) || N <- Builders]} || R <- lists:seq(0,Builds-1)],
    {Expected, Indexed} = phases([build,unchanged,changed],0,Rounds,Tree,Initial,Changes,#{}),
    Matches = maps:from_list([{K,[P || P <- Expected, binary:match(P,T) =/= nomatch]} || {K,T} <- Cases]),
    {_,Last} = lists:last(Rounds),
    Engines = readers(Last),
    io:format(standard_error, "Verifying ~B timed queries plus warmups~n", [Runs*length(Cases)*length(Engines)]),
    All = searches(Runs,Cases,Matches,Engines,Indexed),
    N = map_size(Changes),
    Names = [maps:get(name,E) || E <- Engines],
    #{system => #{filesystem => filesystem(Base), clock => <<"monotonic_time(nanosecond)">>,
                  platform => iolist_to_binary(io_lib:format("~p ~p", [os:type(), os:version()])),
                  otp => list_to_binary(erlang:system_info(otp_release)),
                  machine => list_to_binary(erlang:system_info(system_architecture)),
                  cpu_count => erlang:system_info(logical_processors_available)},
      workload => #{files => Files, directories => length(Expected)-Files, corpus => Corpus,
                    renamed => (N+1) div 2, removed => N div 2, added => N div 2,
                    runs => Runs, build_runs => Builds, files_per_leaf => 100,
                    fixture_path_bytes => byte_size(TreeBin),
                    queries => maps:from_list([{K,#{pattern => T,matches => length(maps:get(K,Matches))}}
                                               || {K,T} <- Cases])},
      method => method(Builders, Names),
      tools => Versions, results => maps:from_list([{Name,summary(Name,Cases,All)} || Name <- Names])}.

report(#{results := Results, method := #{readers := Names}, workload := Work}) ->
    io:format("~B files, ~B build rounds, ~B warm runs per query. All paths verified.~n",
              [maps:get(files,Work), maps:get(build_runs,Work), maps:get(runs,Work)]),
    io:format("Median ms / query p95 ms. Live and snapshot share their index.~n"),
    row("case", "hits", [atom_to_list(N) || N <- Names]),
    Queries = maps:get(queries,Work),
    [begin
         Hits = case maps:find(K, Queries) of {ok, Info} -> integer_to_list(maps:get(matches,Info)); _ -> "" end,
         row(atom_to_list(K), Hits, [cell(maps:get(K, maps:get(N,Results)), Hits) || N <- Names])
     end || K <- [build,unchanged,changed,rare,miss,medium,short,broad]],
    row("bytes", "", [integer_to_list(lists:max(maps:get(database_bytes,maps:get(N,Results)))) || N <- Names]).

row(Key, Hits, Values) ->
    io:format("~-10s~8s", [Key,Hits]),
    [io:format(" ~21s", [lists:flatten(V)]) || V <- Values],
    io:nl().

cell(#{median_ms := M}, "") -> io_lib:format("~.3f",[M]);
cell(#{median_ms := M, p95_ms := P}, _) -> io_lib:format("~.3f / ~.3f",[M,P]).

self_test() ->
    #{live := "elocate", full := true} = parse(["--native","elocate","--full"], #{}),
    #{median_ms := 10.5,p95_ms := 19} = stats(lists:seq(20,1,-1)),
    [b,c,a] = rotate([a,b,c],4),
    ok = validate(<<"b",0,"a",0>>, [<<"a">>,<<"b">>], test),
    ok = validate(<<>>, [], test),
    [try validate(Bad, [<<"a">>], test) of
         _ -> error(missed_invalid_output)
     catch throw:{failed,_} -> ok end || Bad <- [<<"a">>, <<"a",0,"a",0>>, <<"b",0>>]],
    <<"module_00000011_group_011_aa.erl">> = filename(11,controlled),
    [{rare,Token}|_] = cases(varied),
    {_,12} = binary:match(filename(11, varied), Token),
    private_dir(os:getenv("TMPDIR", "/tmp"), fun(Base) ->
        [begin
             Tree = unicode:characters_to_binary(filename:join(Base, atom_to_list(Corpus))),
             {Paths, Changes} = fixture(Tree, 205, Corpus),
             2 = map_size(Changes),
             205 = length([P || P <- Paths, filelib:is_regular(P)]),
             Updated = mutate(Paths, Changes),
             true = lists:all(fun filelib:is_file/1, Updated),
             2 = length(Updated -- Paths),
             true = lists:all(fun(P) -> not filelib:is_file(P) end, maps:keys(Changes))
         end || Corpus <- [controlled, varied]]
    end),
    io:put_chars("Benchmark self-test passed.\n").
