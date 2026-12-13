%% Private, persistent music metadata retrieval. Audio remains in its source.
%% The playlist owns extraction; this worker only indexes its cached metadata.
-module(erm_music_index).
-behaviour(gen_server).

-export([start/0, start_link/0, child_spec/0, select/1, select/2, refresh/0,
         changed/0, status/0, path/0, default_path/0, export_ecai/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

child_spec() ->
    #{id => ?MODULE, start => {?MODULE, start_link, []}, restart => permanent,
      shutdown => 5000, type => worker, modules => [?MODULE]}.

start() ->
    case whereis(?MODULE) of
        P when is_pid(P) -> {ok, P};
        undefined ->
            case whereis(erm_sup) of
                undefined -> {error, music_index_not_started};
                _ ->
                    case supervisor:start_child(erm_sup, child_spec()) of
                        {error, already_present} -> supervisor:restart_child(erm_sup, ?MODULE);
                        {error, {already_started, P}} -> {ok, P};
                        R -> R
                    end
            end
    end.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Revision reads occur in the caller, never under the index server's lock.
%% A steady-state query neither scans the filesystem nor copies the playlist.
select(Context) -> select(Context, wait).

%% Mixed-library playback may already have catalog candidates. It can query
%% the current revision while a scan runs and decide whether to await it.
select(Context, Mode) when is_map(Context), (Mode =:= wait orelse Mode =:= available) ->
    case source_identity() of
        {ok, Identity} -> call({select, Context, Identity, Mode}, 65000);
        Error -> Error
    end;
select(_, _) -> {error, invalid_music_request}.

refresh() -> call(refresh, 65000).
status() -> call(status, 5000).

%% These helpers inspect configuration without starting a worker or a scan.
%% status/0 reports the path selected by an already running worker.
path() -> index_path().
default_path() ->
    filename:join(filename:dirname(playlist:state_file()), "music-metadata.index").

changed() ->
    case whereis(?MODULE) of
        undefined -> ok;
        P -> P ! catalogue_changed, ok
    end.

%% Exports are explicit because they contain private local paths. The adapter
%% emits genuine ECAI disk segments/docstore; it is optional in an ERM-only VM.
export_ecai(Dir) ->
    Fresh = case source_identity() of
        {ok, Identity} -> call({export_records, Identity}, 65000);
        Error0 -> Error0
    end,
    case Fresh of
        {ok, Tracks} ->
            case code:ensure_loaded(ecai_music_index) of
                {module, ecai_music_index} ->
                    try ecai_music_index:build(Tracks, Dir)
                    catch C:R -> {error, {ecai_export_failed, C, R}} end;
                _ -> {error, ecai_music_index_unavailable}
            end;
        Error -> Error
    end.

call(Request, Timeout) ->
    case whereis(?MODULE) of
        undefined -> {error, music_index_not_started};
        _ ->
            try gen_server:call(?MODULE, Request, Timeout)
            catch exit:{timeout, _} -> {error, music_index_timeout};
                  exit:_ -> {error, music_index_unavailable} end
    end.

init([]) ->
    process_flag(trap_exit, true),
    Path = index_path(),
    self() ! refresh_index,
    {ok, #{path => Path, index => undefined, identity => undefined,
           generation => 0, loaded => false, load_attempted => false,
           build => undefined, dirty => true,
           timer => undefined, waiters => [], last_error => undefined, pending_force => false,
           requested_identity => undefined, snapshot_dirty => false,
           last_build_ms => undefined, builds => 0, writes => 0,
           postings_builds => 0, postings_reuses => 0}}.

handle_call(status, _From, S) ->
    Stats = case maps:get(index, S) of
        undefined -> #{tracks => 0};
        I -> erm_music_index_data:stats(I)
    end,
    Reply = Stats#{tracks => index_count(S),
        phase => phase(S), generation => maps:get(generation, S),
        loaded => maps:get(loaded, S), path => maps:get(path, S),
        last_error => maps:get(last_error, S),
        last_build_ms => maps:get(last_build_ms, S),
        builds => maps:get(builds, S), writes => maps:get(writes, S),
        snapshot_dirty => maps:get(snapshot_dirty, S),
        postings_builds => maps:get(postings_builds, S),
        postings_reuses => maps:get(postings_reuses, S)},
    {reply, Reply, S};
handle_call({select, C, Identity, available}, _From, S=#{identity:=Identity,dirty:=false}) ->
    %% An in-progress refresh can publish more rows with the same configuration.
    %% Keep its pending state visible even when older postings can be queried.
    Reply = case {maps:get(build,S),query(C,S)} of
        {Build,{ok,Rows}} when Build =/= undefined -> {local_pending,Rows};
        {_,Result} -> Result
    end,
    {reply, Reply, S};
handle_call({select, _, Identity, available}, _From, S) ->
    {reply, {local_pending,[]}, ensure_build(S#{requested_identity => Identity},false)};
handle_call({select, C, Identity, wait}, From, S) ->
    case ready_for(Identity, S) of
        true -> {reply, query(C, S), S};
        false -> {noreply, ensure_build(add_waiter({From, {select, C}},
                              S#{requested_identity => Identity}), false)}
    end;
handle_call(refresh, From, S) ->
    %% Explicit refresh revalidates source files even if revision tokens match.
    S1 = add_waiter({From, refresh}, S#{dirty => true}),
    {noreply, ensure_build(S1, true)};
handle_call({export_records, Identity}, From, S) ->
    %% Obtain the same freshness guarantee as select, without doing disk work
    %% or a potentially expensive ECAI export in this server's loop.
    case ready_for(Identity, S) of
        true -> {reply, {ok, erm_music_index_data:records(maps:get(index, S))}, S};
        false -> {noreply, ensure_build(add_waiter({From, export_records},
                              S#{requested_identity => Identity}), false)}
    end;
handle_call(_, _From, S) -> {reply, {error, invalid_music_index_request}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info(catalogue_changed, S) ->
    {noreply, schedule_build(S#{dirty => true})};
handle_info(refresh_index, S) ->
    {noreply, ensure_build(S#{timer => undefined}, false)};
handle_info({snapshot_loaded, Ref, Result}, S = #{build := #{ref := Ref}}) ->
    case Result of
        loaded -> {noreply, S#{loaded => true}};
        {error, enoent} -> {noreply, S};
        {error, Error} -> {noreply, S#{last_error => {snapshot_load_failed, Error}}}
    end;
handle_info({index_built, Ref, Result, Millis}, S = #{build := #{ref := Ref, mon := Mon}}) ->
    erlang:demonitor(Mon, [flush]),
    S1 = S#{build => undefined, last_build_ms => Millis,
            builds => maps:get(builds, S) + 1},
    case Result of
        {ok, Index, Identity, Write, Reused, Loaded} ->
            S2 = accept_index(Index, Identity, Write,
                 S1#{loaded => Loaded,
                     postings_builds => maps:get(postings_builds, S1) + bool(not Reused),
                     postings_reuses => maps:get(postings_reuses, S1) + bool(Reused)}),
            %% A caller can observe a newer configuration after the worker's
            %% last revision check. Honour that caller before releasing waiters.
            Requested = maps:get(requested_identity, S2),
            MustRefresh = maps:get(dirty, S2) orelse
                (Requested =/= undefined andalso Requested =/= Identity),
            case MustRefresh of
                true -> {noreply, ensure_build(S2, false)};
                false -> {noreply, reply_waiters(S2)}
            end;
        {retry, _Reason} -> {noreply, ensure_build(S1#{dirty => true}, false)};
        {error, Reason} ->
            {noreply, fail_waiters(S1#{dirty => true, last_error => Reason})}
    end;
handle_info({'DOWN', Mon, process, _Pid, Reason}, S = #{build := #{mon := Mon}}) ->
    {noreply, fail_waiters(S#{build => undefined, dirty => true,
                            last_error => {index_worker_down, Reason}})};
handle_info({'EXIT', _Pid, _Reason}, S) -> {noreply, S};
handle_info(_, S) -> {noreply, S}.

ready_for(Identity, S) ->
    maps:get(index, S) =/= undefined andalso maps:get(identity, S) =:= Identity
    andalso not maps:get(dirty, S) andalso maps:get(build, S) =:= undefined.

add_waiter(Waiter, S) -> S#{waiters => [Waiter | maps:get(waiters, S)]}.

schedule_build(S = #{build := Build}) when Build =/= undefined -> S;
schedule_build(S = #{timer := Timer}) when Timer =/= undefined -> S;
schedule_build(S) -> S#{timer => erlang:send_after(25, self(), refresh_index)}.

ensure_build(S = #{build := Build}, ForceScan) when Build =/= undefined ->
    %% A force refresh arriving during an existing build must run once more.
    case ForceScan of true -> S#{dirty => true, pending_force => true}; false -> S end;
ensure_build(S0, ForceScan) ->
    S = cancel_timer(S0),
    Parent = self(), Ref = make_ref(),
    Mode = scan_mode(S, ForceScan orelse maps:get(pending_force, S)),
    OldIndex = maps:get(index, S),
    NeedSave = maps:get(snapshot_dirty, S),
    Path = maps:get(path, S),
    Restore = not maps:get(load_attempted, S), Loaded = maps:get(loaded, S),
    {Pid, Mon} = spawn_opt(fun() ->
        Started = erlang:monotonic_time(millisecond),
        NotifyLoad = fun(Result0) -> Parent ! {snapshot_loaded, Ref, Result0} end,
        Result = try build_index(Mode, OldIndex, NeedSave, Path, Restore, Loaded, NotifyLoad)
                 catch C:R -> {error, {index_build_failed, C, R}} end,
        Parent ! {index_built, Ref, Result,
                  erlang:monotonic_time(millisecond) - Started}
    end, [link, monitor]),
    S#{build => #{ref => Ref, pid => Pid, mon => Mon}, dirty => false,
       pending_force => false, requested_identity => undefined, load_attempted => true}.

scan_mode(_S, true) -> force;
scan_mode(#{identity := undefined}, false) -> ensure;
scan_mode(#{identity := {_, _, Config}}, false) ->
    case source_config() =:= Config of true -> none; false -> ensure end.

cancel_timer(S = #{timer := undefined}) -> S;
cancel_timer(S = #{timer := Timer}) ->
    _ = erlang:cancel_timer(Timer), S#{timer => undefined}.

build_index(ScanMode, PriorIndex, NeedSave, Path, Restore, WasLoaded, NotifyLoad) ->
    %% Snapshot reads and validation can be large; they share the monitored
    %% worker with extraction/reconciliation instead of delaying OTP startup.
    {OldIndex, Loaded} = case Restore of
        true ->
            case safe_load(Path) of
                {ok, Saved} -> NotifyLoad(loaded), {Saved, true};
                {error, _} = LoadError -> NotifyLoad(LoadError), {undefined, false}
            end;
        false -> {PriorIndex, WasLoaded}
    end,
    case maybe_scan(ScanMode) of
        ok ->
            Config = source_config(),
            {PlaylistRev, Rows} = playlist:music_snapshot(),
            case cached_snapshot() of
                {ok, DjRev, Cached} ->
                    Identity = {PlaylistRev, DjRev, Config},
                    Tracks = erm_dj_match:index_tracks(Rows, Cached),
                    case index_tracks(Tracks, OldIndex) of
                        {ok, Index, Reused} ->
                            case source_identity() of
                                {ok, Identity} ->
                                    Same = OldIndex =/= undefined andalso
                                        erm_music_index_data:digest(Index) =:=
                                        erm_music_index_data:digest(OldIndex),
                                    Write = case Same andalso not NeedSave of
                                        true -> unchanged;
                                        false -> erm_music_index_data:save(Index, Path)
                                    end,
                                    {ok, Index, Identity, Write, Reused, Loaded};
                                _ -> {retry, catalogue_changed_during_build}
                            end;
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

%% The loaded postings are reusable after reconciling the authoritative rows.
%% This comparison reads metadata only; it does not tokenize or rebuild them.
index_tracks(Tracks, OldIndex) ->
    Sorted = lists:sort(fun(A, B) -> maps:get(id, A) =< maps:get(id, B) end, Tracks),
    case OldIndex =/= undefined andalso
         Sorted =:= erm_music_index_data:records(OldIndex) of
        true -> {ok, OldIndex, true};
        false ->
            case erm_music_index_data:build(Tracks) of
                {ok, Index} -> {ok, Index, false};
                Error -> Error
            end
    end.

maybe_scan(none) -> ok;
maybe_scan(Mode) ->
    Result = case Mode of force -> playlist:rescan_all(); ensure -> playlist:ensure_scanned() end,
    case Result of
        {ok, _} -> ok;
        {error, {no_media_dirs_available, _}} -> ok;
        Error -> {error, {music_scan_failed, Error}}
    end.

cached_snapshot() ->
    case whereis(erm_dj) of
        undefined -> {ok, not_started, []};
        _ ->
            Before = erm_dj:music_revision(),
            case erm_dj:tracks() of
                {ok, Tracks} ->
                    case erm_dj:music_revision() of
                        Before -> {ok, Before, Tracks};
                        _ -> {retry, cached_catalogue_changed}
                    end;
                {error, dj_not_started} -> {ok, not_started, []};
                Error -> {error, {cached_catalogue_failed, Error}}
            end
    end.

source_identity() ->
    try
        P = playlist:music_revision(),
        D = case whereis(erm_dj) of
            undefined -> not_started;
            _ -> erm_dj:music_revision()
        end,
        {ok, {P, D, source_config()}}
    catch exit:_ -> {error, music_library_unavailable};
          error:undef -> {error, music_index_backend_unavailable}
    end.

source_config() ->
    {application:get_env(erm, dj, #{}), application:get_env(erm, media_dirs, undefined)}.

accept_index(Index, Identity, Write, S) ->
    Old = maps:get(index, S),
    Same = Old =/= undefined andalso
           erm_music_index_data:digest(Old) =:= erm_music_index_data:digest(Index),
    WriteError = case Write of
        ok -> undefined;
        unchanged -> undefined;
        Error -> {snapshot_save_failed, Error}
    end,
    S#{index => Index, identity => Identity,
       generation => maps:get(generation, S) + bool(not Same),
       writes => maps:get(writes, S) + case Write of ok -> 1; _ -> 0 end,
       snapshot_dirty => WriteError =/= undefined, last_error => WriteError}.

bool(true) -> 1;
bool(false) -> 0.

reply_waiters(S) ->
    lists:foreach(fun({From, Request}) ->
        Reply = case Request of
            {select, C} -> query(C, S);
            refresh -> {ok, index_count(S)};
            export_records -> {ok, erm_music_index_data:records(maps:get(index, S))}
        end,
        gen_server:reply(From, Reply)
    end, maps:get(waiters, S)),
    S#{waiters => []}.

fail_waiters(S) ->
    lists:foreach(fun({From, _}) -> gen_server:reply(From, {error, index_unavailable}) end,
                  maps:get(waiters, S)),
    S#{waiters => []}.

query(C, S) ->
    try {ok, erm_music_index_data:query(maps:get(index, S), C)}
    catch _:_ -> {error, invalid_music_request} end.

index_count(#{index := undefined}) -> 0;
index_count(#{index := Index}) -> maps:get(tracks, erm_music_index_data:stats(Index)).

phase(#{build := Build}) when Build =/= undefined -> indexing;
phase(#{identity := undefined}) -> warming;
phase(#{dirty := true}) -> stale;
phase(_) -> ready.

safe_load(Path) ->
    try erm_music_index_data:load(Path)
    catch C:R -> {error, {index_load_failed, C, R}} end.

index_path() ->
    Opts = case application:get_env(erm, music_index, #{}) of
        M when is_map(M) -> M;
        _ -> #{}
    end,
    filename:absname(maps:get(path, Opts, default_path())).

terminate(_, S) ->
    _ = cancel_timer(S),
    case maps:get(build, S) of
        undefined -> ok;
        #{pid := Pid} -> exit(Pid, kill)
    end,
    lists:foreach(fun({From, _}) -> gen_server:reply(From, {error, music_index_stopped}) end,
                  maps:get(waiters, S)),
    ok.

code_change(_, S, _) -> {ok, S}.
