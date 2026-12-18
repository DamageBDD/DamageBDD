%% A local, deliberately one-way view of the existing ECAI queues. No socket,
%% deserialised commands, source text, prompts or repair content cross this boundary.
-module(erm_work_ecai).
-behaviour(gen_server).
-include_lib("kernel/include/file.hrl").

-export([write/0, write/1, start/2, stop/0, refresh/1]).
-export([init/1, handle_info/2, handle_call/3, handle_cast/2]).
-ifdef(TEST).
-export([learner/1, graph/2, repair/1, integration/1, findings/2, publish/2, check_main/2]).
-endif.

-define(APPS, [damage, ecai, erm]).

write() ->
    Home = os:getenv("XDG_STATE_HOME", filename:join(os:getenv("HOME", "/"), ".local/state")),
    write(os:getenv("ERM_WORK_ECAI", filename:join(Home, "erm/workbench/ecai.json"))).

%% Owner creates a private destination directory in advance. Never chmod an
%% existing directory and never write through an existing destination symlink.
write(Path) when is_binary(Path) -> write(unicode:characters_to_list(Path));
write(Path) when is_list(Path) ->
    case private(Path) of
        true -> collect(Path);
        false -> {error, private_destination_required}
    end;
write(_) -> {error, invalid_destination}.

%% The store has some infinity-timeout calls. Bound a whole observation and
%% discard the worker's large raw graph and repair terms after every snapshot.
collect(Path) ->
    {Pid, Mon} = spawn_monitor(fun() ->
        process_flag(sensitive, true),
        Result = try {ok, snapshot()} catch _:_ -> {error, main_snapshot_unavailable} end,
        exit(Result)
    end),
    receive
        {'DOWN', Mon, process, Pid, {ok, View}} -> publish(Path, View);
        {'DOWN', Mon, process, Pid, _} -> {error, main_snapshot_unavailable}
    after 30000 ->
        exit(Pid, kill),
        erlang:demonitor(Mon, [flush]),
        {error, snapshot_timeout}
    end.

snapshot() ->
    #{working_root := Root} = ecai_code_runtime_config:repository_config(),
    {ok, <<"main">>} = ecai_repair_git:branch(Root),
    {ok, Head} = ecai_repair_git:head(Root),
    Head = digest(Head),
    Sources = [
        {learner, <<"learner">>, fun() -> learner(ecai_codebase_learner:status()) end},
        {repairs, <<"repairs">>, fun() ->
            [project(fun repair/1, R) || R <- ecai_codebase_learning:repairs()]
        end},
        {integration, <<"integration">>, fun() ->
            [project(fun integration/1, J) || J <- ecai_codebase_learning:integration_jobs()]
        end}
    ] ++ [
        {modules, <<"modules:", (atom_to_binary(A))/binary>>, fun() ->
            {ok, G} = ecai_learning_store:get_graph(A), graph(A, G)
        end} || A <- ?APPS
    ] ++ [
        {vulnerabilities, <<"vulnerabilities:", (atom_to_binary(A))/binary>>, fun() ->
            findings(A, ecai_vuln_monitor:app_findings(A))
        end} || A <- ?APPS
    ],
    Initial = #{schema => 1, producer => ?MODULE, branch => <<"main">>, head => Head, unavailable => [],
                learner => #{}, repairs => [], integration => [], modules => [], vulnerabilities => []},
    Data = lists:foldl(fun observe/2, Initial, Sources),
    {ok, Head} = ecai_repair_git:head(Root),
    {ok, <<"main">>} = ecai_repair_git:branch(Root),
    Data#{created_at => erlang:system_time(second)}.

observe({Key, Name, Read}, Acc) ->
    try Read() of
        Rows when is_list(Rows) ->
            Next = Acc#{Key := [R || R <- Rows, is_map(R)] ++ maps:get(Key, Acc)},
            case lists:member(incomplete, Rows) of
                true -> unavailable(Name, Next);
                false -> Next
            end;
        Info when is_map(Info) -> Acc#{Key := Info}
    catch _:_ -> unavailable(Name, Acc) end.

unavailable(Name, Acc) ->
    Acc#{unavailable := [Name | maps:get(unavailable, Acc)]}.

%% A bad historical entry must not hide the rest of a busy queue.
project(Fun, Item) ->
    try Fun(Item) catch _:_ -> incomplete end.

learner(#{phase := Phase, ready := Ready} = L) when is_boolean(Ready) ->
    Counts = maps:with([completed, queued, failed_count, inflight_count, total], L),
    true = lists:all(fun is_integer/1, maps:values(Counts)),
    Sha = case maps:get(source_commit, L, undefined) of
        undefined -> null;
        Id -> digest(Id)
    end,
    Counts#{phase => label(Phase), ready => Ready, source_commit => Sha}.

graph(App, #{modules := Modules} = G) ->
    [#{app => App, module => label(M),
       related => [label(N) || {N, 1} <- ecai_code_graph:neighborhood(G, M, 1)]}
     || M <- lists:sort(maps:keys(Modules))].

repair(#{fingerprint := F, finding_version := V} = R) ->
    Fp = digest(F),
    Version = digest(V),
    (target(R))#{id => <<Fp/binary, "-", Version/binary>>, fingerprint => Fp,
                 version => Version, status => label(maps:get(status, R)),
                 severity => severity(maps:get(finding, R, #{}))}.

integration(#{job_id := Id, patches := Patches, status := Status}) ->
    [First | _] = Targets = lists:usort([target(P) || P <- Patches]),
    First#{id => digest(Id), status => label(Status), targets => Targets}.

target(#{application := App, module := Module}) ->
    #{app => label(App), module => label(Module)}.

findings(App, Reports) ->
    lists:flatmap(fun(R) ->
        case project(fun(Report) -> report(App, Report) end, R) of
            incomplete -> [incomplete];
            Rows -> Rows
        end
    end, Reports).

report(App, R) ->
    %% A scan error may accompany earlier open findings. Keep both signals.
    Module = label(maps:get(<<"module">>, R)),
    [incomplete || maps:is_key(<<"last_scan_error">>, R)] ++
    [#{app => App, module => Module, id => digest(maps:get(<<"fingerprint">>, F)),
       status => <<"open">>, severity => severity(F)}
     || F <- maps:get(<<"findings">>, R), maps:get(<<"status">>, F) =:= <<"open">>].

severity(F) ->
    Value = label(maps:get(<<"severity">>, F, maps:get(severity, F, unknown))),
    case lists:member(Value, [<<"critical">>, <<"high">>, <<"medium">>, <<"low">>, <<"info">>]) of
        true -> Value;
        false -> <<"unknown">>
    end.

label(Atom) when is_atom(Atom) -> label(atom_to_binary(Atom));
label(Bin) when is_binary(Bin), byte_size(Bin) =< 255 ->
    match = re:run(Bin, <<"\\A[A-Za-z0-9_@.-]+\\z">>, [{capture, none}]),
    Bin.

digest(H) when is_binary(H), byte_size(H) =:= 40 orelse byte_size(H) =:= 64 ->
    _ = binary:decode_hex(H),
    H.

%% Explicit operator request only. Never consume filesystem requests or override
%% the configured source, branch admission, rate limit or learner checkpoint.
refresh(Expected) when is_binary(Expected) ->
    try
        case check_main(Expected, ecai_code_runtime_config:learning_admission()) of
            {ok, Root} ->
                case ecai_repair_git:run(Root, ["status", "--porcelain=v1"], 15000) of
                    {ok, <<>>} ->
                        #{phase := _} = ecai_codebase_learner:status(),
                        ecai_codebase_learning:refresh();
                    _ -> {error, clean_worktree_required}
                end;
            Error -> Error
        end
    catch _:_ -> {error, learner_unavailable} end;
refresh(_) -> {error, full_commit_required}.

check_main(Expected, {ok, #{branch := <<"main">>, head := Expected, working_root := Root,
                            allowed_branches := [<<"main">>]}}) ->
    Expected = digest(Expected),
    {ok, Root};
check_main(_, {error, _} = Error) -> Error;
check_main(_, _) -> {error, main_only_policy_and_matching_head_required}.

private(Path) ->
    try
        absolute = filename:pathtype(Path),
        ".json" = filename:extension(Path),
        {ok, #file_info{uid = Owner}} = file:read_file_info("/proc/self"),
        {ok, #file_info{uid = Owner, type = directory, mode = M}} =
            file:read_link_info(filename:dirname(Path)),
        8#700 = M band 8#777,
        case file:read_link_info(Path) of
            {error, enoent} -> true;
            {ok, #file_info{uid = Owner, type = regular, mode = Mode, size = Size}}
              when Mode band 8#777 =:= 8#600, Size =< 8388608 ->
                {ok, Previous} = file:read_file(Path),
                #{<<"producer">> := <<"erm_work_ecai">>} = json:decode(Previous),
                true;
            _ -> false
        end
    catch _:_ -> false end.

publish(Path, View) ->
    Tmp = Path ++ "." ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    try
        true = private(Path),
        {ok, File} = file:open(Tmp, [exclusive, write, raw, binary]),
        try
            try
                ok = file:change_mode(Tmp, 8#600),
                Data = [json:encode(View), $\n],
                true = iolist_size(Data) =< 8388608,
                ok = file:write(File, Data),
                ok = file:sync(File)
            after ok = file:close(File) end,
            ok = file:rename(Tmp, Path)
        after file:delete(Tmp) end
    catch _:_ -> {error, snapshot_write_failed} end.

%% One opt-in, non-overlapping publisher per VM. No start on application boot.
start(Path, Seconds) when is_integer(Seconds), Seconds >= 60, Seconds =< 86400 ->
    gen_server:start({local, ?MODULE}, ?MODULE, {Path, Seconds * 1000}, []);
start(_, _) -> {error, interval_out_of_range}.

stop() -> gen_server:stop(?MODULE).

init({Path, Delay}) ->
    case write(Path) of
        ok -> schedule(Delay), {ok, {Path, Delay}};
        {error, Reason} -> {stop, Reason}
    end.

schedule(Delay) -> erlang:send_after(Delay, self(), update).

handle_info(update, {Path, Delay} = State) ->
    case write(Path) of
        ok -> ok;
        {error, Reason} -> logger:warning("ERM Workbench snapshot failed (~p)", [Reason])
    end,
    schedule(Delay),
    {noreply, State};
handle_info(_, State) -> {noreply, State}.

handle_call(_, _, State) -> {reply, {error, unsupported}, State}.
handle_cast(_, State) -> {noreply, State}.
