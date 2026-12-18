%% Local, per-user elocate client for ECAI and the standalone ERM release.
%% No listener, service startup, automatic scanning, shell or remote publishing.
-module(ecai_locate).
-export([
    index/1, index/2, update/0, status/0, forget/1,
    search/1, search/2, history/1, history/2,
    identity/1, same_as/1, same_as/2, sha256/1, sha256/2, duplicates/0, duplicates/1,
    by_run/1, by_run/2, by_module/2, by_module/3, callers/2, callers/3,
    open_watch/2
]).

-define(MAX_OUTPUT, 8388608).
-define(INVALID, {error, <<"Invalid ECAI Locate argument or option.">>}).
-define(TIMEOUT, {error, <<"ECAI Locate timed out. Check index status before retrying.">>}).
-define(NO_STORE, {error, <<"ECAI Code Learning is unavailable.">>}).

-type reply() :: {ok, map()} | {error, binary()}.
-type text() :: unicode:chardata().

-spec index(text()) -> reply().
index(Dir) -> index(Dir, #{}).
-spec index(text(), map()) -> reply().
index(Dir, Opts) -> run(index, Dir, Opts).
-spec update() -> reply().
update() -> run(update, undefined, #{}).
-spec status() -> reply().
status() -> run(status, undefined, #{}).
-spec forget(text()) -> reply().
forget(Dir) -> run(forget, Dir, #{}).

-spec search(text()) -> reply().
search(Query) -> search(Query, #{}).
-spec search(text(), map()) -> reply().
search(Query, Opts) -> run(search, Query, Opts).
-spec history(text()) -> reply().
history(Query) -> history(Query, #{}).
-spec history(text(), map()) -> reply().
history(Query, Opts) -> run(history, Query, Opts).
-spec identity(text()) -> reply().
identity(Path) -> run(identity, Path, #{}).
-spec same_as(text()) -> reply().
same_as(Path) -> same_as(Path, #{}).
-spec same_as(text(), map()) -> reply().
same_as(Path, Opts) -> run(same_as, Path, Opts).
-spec sha256(text()) -> reply().
sha256(Hex) -> sha256(Hex, #{}).
-spec sha256(text(), map()) -> reply().
sha256(Hex, Opts) -> run(sha256, Hex, Opts).
-spec duplicates() -> reply().
duplicates() -> duplicates(#{}).
-spec duplicates(map()) -> reply().
duplicates(Opts) -> run(duplicates, undefined, Opts).

%% Resolve a uniquely hashed local RunId.feature snapshot, including renames.
-spec by_run(text()) -> reply().
by_run(Id) -> by_run(Id, #{}).
-spec by_run(text(), map()) -> reply().
by_run(Id, Opts) -> run(by_run, Id, Opts).

%% Reuse the learner's source digest, never its recorded path or source bytes.
%% This stays useful after moving a checkout. A different version will not match.
-spec by_module(atom(), atom()) -> reply().
by_module(App, Module) -> by_module(App, Module, #{}).
-spec by_module(atom(), atom(), map()) -> reply().
by_module(App, Module, Opts) when is_atom(App), is_atom(Module), is_map(Opts) ->
    try ecai_learning_store:get_analysis(App, Module) of
        {ok, #{source_sha256 := Hex}} -> sha256(Hex, Opts);
        {ok, _} -> {error, <<"No source hash in the learned analysis.">>};
        not_found -> {error, <<"This module has no learned analysis.">>};
        _ -> ?NO_STORE
    catch
        exit:_ -> ?NO_STORE;
        error:undef -> ?NO_STORE
    end;
by_module(_, _, _) -> ?INVALID.

%% Direct, static, learned calls only. These are historical facts, not assertions
%% about the files currently on disk. Resolve a returned digest via sha256/1.
-spec callers(atom(), atom()) -> reply().
callers(Scope, Module) -> callers(Scope, Module, #{}).
-spec callers(atom(), atom(), map()) -> reply().
callers(Scope, Module, Opts) when is_atom(Scope), is_atom(Module), is_map(Opts) ->
    try
        Limit = limit(Opts),
        true = maps:without([limit], Opts) =:= #{},
        case ecai_learning_store:get_relations(Scope) of
            {ok, Facts} when is_list(Facts) ->
                Callers = direct_callers(Facts, Module, Scope),
                {ok, #{<<"results">> => lists:sublist(Callers, Limit),
                       <<"truncated">> => length(Callers) > Limit}};
            not_found -> {error, <<"No learned relations for this scope.">>};
            _ -> ?NO_STORE
        end
    catch
        exit:_ -> ?NO_STORE;
        error:undef -> ?NO_STORE;
        error:_ -> ?INVALID
    end;
callers(_, _, _) -> ?INVALID.

direct_callers(Facts, Target, Scope) ->
    %% Prefer MFA facts, which carry the analysis hash. Reduced graphs may
    %% contain only a module-level edge without a known digest.
    Modules = #{From => #{} ||
        #{subject := From, predicate := calls_module, object := To} <- Facts,
        To =:= Target, is_atom(From)},
    Calls = #{From => maps:get(meta, Fact, #{}) ||
        #{subject := From, predicate := calls, object := {mfa, To, _, _}} = Fact <- Facts,
        To =:= Target, is_atom(From)},
    DefaultApp = case Scope of all -> null; _ -> Scope end,
    [#{<<"module">> => atom_to_binary(From),
       <<"application">> => app_name(maps:get(application, Meta, DefaultApp)),
       <<"sha256">> => maps:get(source_sha256, Meta, null)}
     || {From, Meta} <- lists:sort(maps:to_list(maps:merge(Modules, Calls)))].

app_name(null) -> null;
app_name(App) when is_atom(App) -> atom_to_binary(App).

run(Action, Value, Opts) when is_map(Opts) ->
    try arguments(Action, Value, Opts) of
        Args -> execute(Args, timeout(Action))
    catch
        error:_ -> ?INVALID
    end;
run(_, _, _) -> ?INVALID.

arguments(status, _, _) -> ["--status"];
arguments(update, _, _) -> ["--update"];
arguments(identity, Path, _) -> ["--identity=" ++ arg(Path)];
arguments(forget, Dir, _) -> ["--forget=" ++ arg(Dir)];
arguments(index, Dir, Opts) ->
    only([hash], Opts),
    Hash = case maps:find(hash, Opts) of
        error -> [];
        {ok, true} -> ["--hash"];
        {ok, false} -> ["--no-hash"]
    end,
    ["--index=" ++ arg(Dir) | Hash];
arguments(search, Query, Opts) ->
    only([limit, ignore_case, include_offline], Opts),
    [limit_arg(Opts)] ++ flag(ignore_case, "-i", Opts) ++
        flag(include_offline, "--include-offline", Opts) ++ ["--", arg(Query)];
arguments(history, Query, Opts) ->
    only([limit, ignore_case], Opts),
    [limit_arg(Opts)] ++ flag(ignore_case, "-i", Opts) ++ ["--history=" ++ arg(Query)];
arguments(duplicates, _, Opts) ->
    only([limit, min_size], Opts),
    true = limit(Opts) >= 2,
    Min = maps:get(min_size, Opts, 1),
    true = is_integer(Min) andalso Min >= 0 andalso Min < (1 bsl 63),
    ["--duplicates", limit_arg(Opts), "--min-size=" ++ integer_to_list(Min)];
arguments(same_as, Path, Opts) ->
    only([limit], Opts),
    [limit_arg(Opts), "--same-as=" ++ arg(Path)];
arguments(by_run, Id, Opts) ->
    only([limit], Opts),
    [limit_arg(Opts), "--run=" ++ arg(Id)];
arguments(sha256, Hex, Opts) ->
    only([limit], Opts),
    Sha = list_to_binary(arg(Hex)),
    64 = byte_size(Sha),
    _ = binary:decode_hex(Sha),
    [limit_arg(Opts), "--sha256=" ++ binary_to_list(Sha)].

only(Keys, Opts) -> true = maps:without(Keys, Opts) =:= #{}.

flag(Key, Flag, Opts) ->
    case maps:get(Key, Opts, false) of true -> [Flag]; false -> [] end.

limit_arg(Opts) -> "--limit=" ++ integer_to_list(limit(Opts)).
limit(Opts) ->
    N = maps:get(limit, Opts, 100),
    true = is_integer(N) andalso N > 0 andalso N =< 10000,
    N.

arg(Value) ->
    [_|_] = Str = unicode:characters_to_list(Value),
    false = lists:member(0, Str),
    Str.

timeout(Action) ->
    {Key, Default} = case Action of
        A when A =:= search; A =:= history; A =:= status ->
            {locate_query_timeout_ms, 120000};
        _ -> {locate_scan_timeout_ms, 86400000}
    end,
    case application:get_env(ecai, Key, Default) of
        N when is_integer(N), N > 0, N =< 4294967295 -> N;
        _ -> Default
    end.

%% A dedicated port owner keeps EXIT and late port data out of GUI mailboxes.
%% The helper also sets its own timer. Closing a port alone cannot stop a
%% Python process that is busy hashing a large tree with no pending output.
execute(Args, Timeout) ->
    Caller = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        process_flag(trap_exit, true),
        Owner = monitor(process, Caller),
        Reply = try open(Args, Timeout, Owner)
                catch _:_ -> {error, <<"Cannot start ECAI Locate.">>} end,
        exit({locate, Reply})
    end),
    receive
        {'DOWN', Ref, process, Pid, {locate, Reply}} -> Reply;
        {'DOWN', Ref, process, Pid, _} -> {error, <<"ECAI Locate worker stopped.">>}
    end.

open(Args, Timeout, Owner) ->
    case {os:find_executable("python3"), script()} of
        {false, _} -> {error, <<"Python 3 is required for ECAI Locate.">>};
        {_, false} -> {error, <<"The elocate helper is missing from this installation.">>};
        {Python, Script} ->
            Options = [binary, exit_status, use_stdio, stderr_to_stdout, hide,
                {args, ["-I", "-B", Script, "--json" | Args]}, {env, environment(Timeout)}],
            Port = open_port({spawn_executable, Python}, Options),
            Deadline = erlang:monotonic_time(millisecond) + Timeout,
            collect(Port, Owner, Deadline, ?MAX_OUTPUT, [])
    end.

script() ->
    Paths = case application:get_env(ecai, locate_script) of
        {ok, Override} -> [filename:absname(arg(Override))];
        undefined ->
            [filename:join([Dir, "locate", "elocate"])
             || App <- [ecai, erm], Dir <- [code:priv_dir(App)], is_list(Dir)]
    end,
    case lists:dropwhile(fun(P) -> not filelib:is_regular(P) end, Paths) of
        [Found | _] -> Found;
        [] -> false
    end.

%% Owned by the supervised ERM desktop worker. Unlike a request this port
%% has no wall-clock deadline. Closing stdin tells the helper to exit.
-spec open_watch(integer(), binary()) -> {ok, port()} | {error, atom()}.
open_watch(Interval, Daily) ->
    try
        Extra = case Daily of
            <<>> -> [];
            _ -> ["--rescan-at", binary_to_list(Daily)]
        end,
        case {os:find_executable("python3"), script()} of
            {false, _} -> {error, python_missing};
            {_, false} -> {error, helper_missing};
            {Python, Script} ->
                Args = ["-I", "-B", Script, "--watch", "--managed",
                        "--interval", integer_to_list(Interval)] ++ Extra,
                {ok, open_port({spawn_executable, Python},
                    [binary, use_stdio, stderr_to_stdout, exit_status, hide, {line, 2048},
                     {args, Args}, {env, environment(watch)}])}
        end
    catch error:_ -> {error, port_start_failed} end.

environment(Timeout) ->
    Keep = ["HOME", "XDG_STATE_HOME", "ECAI_LOCATE_HOME", "TZ"],
    Clear = [{K, false} || {K, _} <- os:env(),
             not lists:member(K, Keep ++ ["LANG", "ECAI_LOCATE_TIMEOUT_MS"])],
    %% erm-user starts ERTS under an ephemeral cookie home. Keep the index
    %% in the desktop user's persistent state even during bootstrap.
    Home = case {os:getenv("ERM_USER_SERVICE"), os:getenv("ERM_USER_DESKTOP_HOME")} of
        {"1", [$/ | _] = Desktop} -> [{"HOME", Desktop}];
        _ -> []
    end,
    Limit = case Timeout of watch -> false; _ -> integer_to_list(Timeout) end,
    [{"LANG", "C.UTF-8"}, {"ECAI_LOCATE_TIMEOUT_MS", Limit} | Home ++ Clear].

collect(Port, Owner, Deadline, Left, Acc) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Bytes}} when byte_size(Bytes) =< Left ->
            collect(Port, Owner, Deadline, Left - byte_size(Bytes), [Bytes | Acc]);
        {Port, {data, _}} ->
            {error, <<"ECAI Locate response too large. Reduce the result limit.">>};
        {Port, {exit_status, 142}} -> ?TIMEOUT;
        {Port, {exit_status, Code}} -> decode(Code, iolist_to_binary(lists:reverse(Acc)));
        {'DOWN', Owner, process, _, _} -> {error, <<"Caller stopped.">>};
        {'EXIT', Port, _} -> {error, <<"ECAI Locate helper stopped.">>}
    after Remaining -> ?TIMEOUT
    end.

decode(Code, Response) ->
    try json:decode(Response) of
        #{<<"error">> := Reason} when is_binary(Reason) -> {error, Reason};
        Result when Code =:= 0, is_map(Result) -> {ok, Result};
        _ -> {error, <<"Unexpected ECAI Locate response.">>}
    catch
        error:_ -> {error, <<"Cannot read ECAI Locate response. Check the Python installation.">>}
    end.
