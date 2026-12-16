%% Copyright Steven Joseph. SPDX-License-Identifier: Apache-2.0
%%
%% SudarsanaFS records successful IPFS uploads in a durable local journal.
%% Upload transport stays outside this server, preventing an add/observer loop.
%% A recorded receipt acknowledges a synced journal entry and a durable desired
%% pin, not completed replication, indexing, or an authenticated channel update.
%%
%% Local manifests commit the resolved ROOT CID of each upload in admission
%% order. Child CIDs and the complete add response remain in each receipt.
%% Root format sudarfs-cid-list-v1:
%%   <<"sudarfs:cid-list:v1", 0, Count:64/unsigned-big>> followed by
%%   <<byte_size(Cid):32/unsigned-big, Cid/binary>> for every root CID.
%% Metadata, names, timestamps and pin/index status are NOT committed.
%%
%% Entries and immutable manifests are retained, without silent pruning. A
%% synced manifest is the commit point; startup derives the pending watermark
%% from the manifests themselves. An indeterminate disk write disables further
%% mutations until restart, so an uncertain entry ID cannot be reused.
%%
%% The legacy channel implementation self-acknowledges mocked updates and the
%% supplied vault has no commit_root entrypoint. Those options produce an
%% explicit unsupported_channel_protocol status; no channel or payment call is
%% made here. Local commitments remain useful without that external protocol.
-module(sudarfs).
-behaviour(gen_server).
-include_lib("kernel/include/logger.hrl").
-include_lib("kernel/include/file.hrl").

-export([
    start_link/1, put/3, record_add/4, commit_now/1, state/1,
    status/0, receipt/2, manifest/2
]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(CALL_TIMEOUT, 30000).
-define(MAX_METADATA_BYTES, 65536).
-define(MAX_RECORD_BYTES, 16777216).
-define(ROOT_FORMAT, <<"sudarfs-cid-list-v1">>).
-define(ROOT_SCOPE, <<"ordered-upload-root-cids">>).
-define(ROW_OVERHEAD, 128).

%% Public API --------------------------------------------------------

start_link(Options) ->
    try
        C = config(Options),
        case maps:get(name, C) of
            undefined -> gen_server:start_link(?MODULE, C, []);
            Name -> gen_server:start_link({local, Name}, ?MODULE, C, [])
        end
    catch
        throw:{invalid_config, Reason} -> {error, {invalid_sudarfs_config, Reason}};
        error:Reason -> {error, {invalid_sudarfs_config, Reason}}
    end.

%% Upload may take the full IPFS request deadline. It never runs in this server
%% and deliberately bypasses the facade's post-upload observation hook.
put(Server, Spec, Metadata) ->
    case {target(Spec), valid_metadata(Metadata, ?MAX_METADATA_BYTES)} of
        {{ok, _}, ok} ->
            try damage_ipfs:add_raw(Spec) of
                {ok, _} = Raw -> record_add(Server, Spec, Raw, Metadata);
                {error, _} = Error -> Error;
                _ -> {error, invalid_ipfs_add_response}
            catch
                Class:_ -> {error, {ipfs_add_exception, Class}}
            end;
        {{error, _} = Error, _} -> Error;
        {_, {error, _} = Error} -> Error
    end.

%% Do not send or persist the source data payload. Only the kind and bounded
%% name candidates are needed to resolve the response's root object.
record_add(Server, Spec, Raw, Metadata) ->
    case target(Spec) of
        {ok, Target} ->
            case call(Server, {record_add, Target, Raw, Metadata}, ?CALL_TIMEOUT) of
                {error, {partial_success, _}} = Error -> Error;
                {error, Reason} -> partial(service, Reason, Raw, #{});
                Reply -> Reply
            end;
        {error, Reason} -> partial(validation, Reason, Raw, #{})
    end.

commit_now(Server) -> call(Server, commit_now, ?CALL_TIMEOUT).
state(Server) -> call(Server, state, 5000).
status() -> state(?MODULE).
receipt(Server, Id) -> call(Server, {receipt, Id}, 5000).
manifest(Server, Id) -> call(Server, {manifest, Id}, 5000).

call(Server, Request, Timeout) ->
    try gen_server:call(Server, Request, Timeout) of
        Reply -> Reply
    catch
        exit:{noproc, _} -> {error, not_started};
        exit:{timeout, _} -> {error, timeout};
        exit:_ -> {error, unavailable};
        error:badarg -> {error, invalid_server}
    end.

%% Startup and durable recovery -------------------------------------

init(C) ->
    process_flag(trap_exit, true),
    Path0 = filename:join(maps:get(data_dir, C), "sudarfs.dets"),
    Result = case filelib:ensure_dir(Path0) of
        ok ->
            try
                Path = canonical_path(Path0),
                ok = claim_owner({path, Path}),
                ok = claim_inode(Path),
                open_journal(Path, C)
            catch
                throw:journal_already_open -> {stop, journal_already_open};
                Class:Reason -> {stop, {journal_open_failed, Class, safe_reason(Reason)}}
            end;
        {error, Reason} -> {stop, {journal_directory_failed, Reason}}
    end,
    case Result of
        {ok, _} -> Result;
        _ -> release_owner_locks(), Result
    end.

%% Locks are process-owned and disappear even after an untrappable kill. The
%% explicit local node list avoids cross-node startup coordination. A process
%% can own several locks, unlike global registered names. Resolve symlinks/dot
%% segments and also guard existing hard links by inode.
claim_owner(Key) ->
    Lock = {{?MODULE, node(), Key}, self()},
    case global:set_lock(Lock, [node()], 0) of
        true ->
            put(sudarfs_owner_locks, lists:usort([Lock | owner_locks()])),
            ok;
        false -> throw(journal_already_open)
    end.

owner_locks() ->
    case get(sudarfs_owner_locks) of
        undefined -> [];
        Locks -> Locks
    end.

release_owner_locks() ->
    lists:foreach(fun(Lock) -> global:del_lock(Lock, [node()]) end, owner_locks()),
    erase(sudarfs_owner_locks),
    ok.

claim_inode(Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = regular, inode = Inode, major_device = Major, minor_device = Minor}}
            when Inode > 0 ->
            claim_owner({inode, Major, Minor, Inode});
        {error, enoent} -> ok;
        {ok, #file_info{type = regular}} -> ok;
        {ok, _} -> error(invalid_journal_file);
        {error, Reason} -> error({journal_stat_failed, Reason})
    end.

canonical_path(Path) -> canonical_parts(filename:split(filename:absname(Path)), "", 0).
canonical_parts(_, _, Hops) when Hops > 40 -> error(journal_symlink_loop);
canonical_parts([], Acc, _) -> Acc;
canonical_parts(["/" | Rest], _, Hops) -> canonical_parts(Rest, "/", Hops);
canonical_parts(["." | Rest], Acc, Hops) -> canonical_parts(Rest, Acc, Hops);
canonical_parts([".." | Rest], Acc, Hops) ->
    canonical_parts(Rest, filename:dirname(Acc), Hops);
canonical_parts([Part | Rest], Acc, Hops) ->
    Candidate = filename:join(Acc, Part),
    case file:read_link(Candidate) of
        {ok, Link} ->
            Target = case filename:pathtype(Link) of
                absolute -> Link;
                _ -> filename:join(filename:dirname(Candidate), Link)
            end,
            Combined = filename:join([Target | Rest]),
            canonical_parts(filename:split(filename:absname(Combined)), "", Hops + 1);
        {error, einval} -> canonical_parts(Rest, Candidate, Hops);
        {error, enoent} -> canonical_parts(Rest, Candidate, Hops);
        {error, enotsup} -> canonical_parts(Rest, Candidate, Hops);
        {error, Reason} -> error({journal_path_failed, Reason})
    end.

open_journal(Path, C) ->
    %% DETS names are terms, so no dynamic atoms are allocated.
    Tab = {?MODULE, Path},
    case dets:info(Tab, users) of
        undefined ->
            case dets:open_file(Tab, [{file, Path}, {type, set}, {auto_save, infinity}]) of
                {ok, Tab} ->
                    try
                        ok = claim_inode(Path),
                        case dets:info(Tab, users) of
                            [Owner] when Owner =:= self() -> recover_journal(Tab, Path, C);
                            _ ->
                                _ = dets:close(Tab),
                                {stop, journal_already_open}
                        end
                    catch
                        throw:journal_already_open ->
                            _ = dets:close(Tab),
                            {stop, journal_already_open};
                        Class:Reason ->
                            _ = dets:close(Tab),
                            {stop, {journal_open_failed, Class, safe_reason(Reason)}}
                    end;
                {error, Reason} -> {stop, {journal_open_failed, Reason}}
            end;
        _ -> {stop, journal_already_open}
    end.

recover_journal(Tab, Path, C) ->
    try
        ensure_format(Tab),
        Entries = ets:new(sudarfs_entries, [ordered_set, private]),
        Manifests = ets:new(sudarfs_manifests, [ordered_set, private]),
        Bytes = dets:foldl(
            fun(Row, Acc) ->
                recover_row(Row, Entries, Manifests),
                Acc + row_bytes(Row)
            end,
            0,
            Tab
        ),
        LastEntry = validate_entry_sequence(Entries),
        {LastManifest, Committed} = validate_manifests(Tab, Entries, Manifests),
        case maps:get(anchor_status, C) of
            unsupported_channel_protocol ->
                ?LOG_WARNING(
                    "SudarFS channel anchoring is unsupported; only durable local commitments are produced"
                );
            _ -> ok
        end,
        S = #{
            tab => Tab, path => Path, entries => Entries, manifests => Manifests,
            config => C, recorded_count => LastEntry, committed_id => Committed,
            last_manifest_id => LastManifest, journal_bytes => Bytes,
            journal_error => undefined, record_failures => 0,
            last_admission_error => undefined, last_commit_error => undefined,
            commit_timer => undefined, commit_token => undefined,
            auto_commit_queued => false,
            index_queue => queue:new(), index_queued => 0, index_worker => undefined,
            index_completed => 0, index_failed => 0, index_dropped => 0,
            index_timeouts => 0
        },
        %% Do not re-pin or re-index old receipts. A later explicit unpin stays
        %% authoritative; best-effort indexing has no durable replay claim.
        {ok, maybe_auto_commit(arm_commit_timer(S))}
    catch
        Class:Reason ->
            _ = dets:close(Tab),
            {stop, {journal_recovery_failed, Class, safe_reason(Reason)}}
    end.

ensure_format(Tab) ->
    case dets:lookup(Tab, format) of
        [{format, 1}] -> ok;
        [] ->
            case dets:info(Tab, size) of
                0 ->
                    ok = dets:insert(Tab, {format, 1}),
                    ok = dets:sync(Tab);
                _ -> error(missing_journal_format)
            end;
        _ -> error(unsupported_journal_format)
    end.

recover_row({format, 1}, _, _) -> ok;
recover_row({{entry, Id}, Receipt}, Entries, _) when is_integer(Id), Id > 0, is_map(Receipt) ->
    #{id := Id, cid := Cid, cids := Cids, metadata := Metadata,
      status := recorded, durability := local, retention := Retention, raw := Raw,
      anchor_status := Anchor} = Receipt,
    true = valid_cid(Cid),
    true = is_list(Cids) andalso length(Cids) > 0 andalso length(Cids) =< 4096,
    true = lists:all(fun valid_cid/1, Cids),
    true = lists:member(Cid, Cids),
    true = Cids =:= [maps:get(cid, Row) || Row <- normalize_rows(Raw, 4096)],
    ok = valid_metadata(Metadata, ?MAX_METADATA_BYTES),
    true = is_map(Retention),
    true = (Anchor =:= not_configured orelse Anchor =:= unsupported_channel_protocol),
    true = erlang:external_size(Receipt) =< ?MAX_RECORD_BYTES,
    true = ets:insert_new(Entries, {Id, Cid}),
    ok;
recover_row({{manifest, Id}, M}, _, Manifests) when is_integer(Id), Id > 0, is_map(M) ->
    #{manifest_id := Id, status := local_commitment, durability := local,
      root_format := ?ROOT_FORMAT, root_scope := ?ROOT_SCOPE,
      metadata_committed := false, count := Count, entry_ids := Ids,
      cids := Cids, root := Root, anchor_status := Anchor} = M,
    true = is_integer(Count) andalso Count > 0 andalso Count =< 10000,
    true = is_list(Ids) andalso length(Ids) =:= Count,
    true = is_list(Cids) andalso length(Cids) =:= Count,
    true = lists:all(fun valid_cid/1, Cids),
    true = is_binary(Root) andalso byte_size(Root) =:= 32,
    true = Root =:= cid_root(Cids),
    true = (Anchor =:= not_configured orelse Anchor =:= unsupported_channel_protocol),
    true = ets:insert_new(Manifests, {Id, Count}),
    ok;
recover_row(_, _, _) -> error(invalid_journal_record).

validate_entry_sequence(Entries) ->
    ets:foldl(
        fun({Id, _}, Previous) ->
            true = Id =:= Previous + 1,
            Id
        end,
        0,
        Entries
    ).

validate_manifests(Tab, Entries, Manifests) ->
    ets:foldl(
        fun({Id, Count}, {PreviousManifest, PreviousEntry}) ->
            true = Id =:= PreviousManifest + 1,
            [{{manifest, Id}, M}] = dets:lookup(Tab, {manifest, Id}),
            Ids = lists:seq(PreviousEntry + 1, PreviousEntry + Count),
            true = maps:get(entry_ids, M) =:= Ids,
            Cids = [begin [{I, Cid}] = ets:lookup(Entries, I), Cid end || I <- Ids],
            true = maps:get(cids, M) =:= Cids,
            {Id, PreviousEntry + Count}
        end,
        {0, 0},
        Manifests
    ).

%% Server requests ---------------------------------------------------

handle_call({record_add, Target, Raw, Metadata}, _, S0) ->
    case prepare_record(Target, Raw, Metadata, maps:get(config, S0)) of
        {ok, Prepared} ->
            {Reply, S1} = admit(Prepared, Raw, S0),
            {reply, Reply, S1};
        {error, Reason} ->
            {reply, partial(validation, Reason, Raw, #{}), admission_failed(Reason, S0)}
    end;
handle_call(commit_now, _, S0) ->
    {Reply, S1} = commit(S0),
    {reply, Reply, S1};
handle_call(state, _, S) -> {reply, status_map(S), S};
handle_call({receipt, Id}, _, S) when is_integer(Id), Id > 0 ->
    {reply, read_row({entry, Id}, S), S};
handle_call({manifest, latest}, _, S) ->
    {reply, read_row({manifest, maps:get(last_manifest_id, S)}, S), S};
handle_call({manifest, Id}, _, S) when is_integer(Id), Id > 0 ->
    {reply, read_row({manifest, Id}, S), S};
handle_call({receipt, _}, _, S) -> {reply, {error, invalid_receipt_id}, S};
handle_call({manifest, _}, _, S) -> {reply, {error, invalid_manifest_id}, S};
handle_call(_, _, S) -> {reply, {error, unknown_call}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info(local_commit, S0 = #{auto_commit_queued := true}) ->
    {Reply, S1} = commit(S0#{auto_commit_queued => false}),
    S2 = case Reply of {ok, _} -> maybe_auto_commit(S1); _ -> S1 end,
    {noreply, S2};
handle_info({commit_tick, Token}, S0 = #{commit_token := Token}) when is_reference(Token) ->
    {_Reply, S1} = commit(S0#{commit_timer => undefined, commit_token => undefined}),
    {noreply, arm_commit_timer(S1)};
handle_info({index_timeout, Ref, Pid}, S0 = #{index_worker := Worker}) when is_map(Worker) ->
    case Worker of
        #{ref := Ref, pid := Pid, timed_out := false} ->
            exit(Pid, kill),
            %% Wait for DOWN before starting another task; concurrency is one
            %% even when completion and the deadline arrive together.
            S1 = S0#{
                index_worker => Worker#{timed_out => true},
                index_timeouts => maps:get(index_timeouts, S0) + 1,
                index_failed => maps:get(index_failed, S0) + 1
            },
            {noreply, S1};
        _ -> {noreply, S0}
    end;
handle_info({'DOWN', Ref, process, Pid, Result}, S0 = #{index_worker := Worker}) when is_map(Worker) ->
    case Worker of
        #{ref := Ref, pid := Pid, timer := Timer, tag := Tag, timed_out := TimedOut} ->
            _ = erlang:cancel_timer(Timer),
            S1 = S0#{index_worker => undefined},
            S2 = case {TimedOut, Result} of
                {true, _} -> S1;
                {false, {sudarfs_index_result, Tag, ok}} ->
                    S1#{index_completed => maps:get(index_completed, S1) + 1};
                _ -> S1#{index_failed => maps:get(index_failed, S1) + 1}
            end,
            {noreply, next_index(S2)};
        _ -> {noreply, S0}
    end;
handle_info(_, S) -> {noreply, S}.

terminate(_, S) ->
    cancel_timer(maps:get(commit_timer, S, undefined)),
    case maps:get(index_worker, S, undefined) of
        #{pid := Pid, ref := Ref, timer := Timer} ->
            cancel_timer(Timer),
            unlink(Pid),
            exit(Pid, kill),
            erlang:demonitor(Ref, [flush]);
        _ -> ok
    end,
    _ = dets:close(maps:get(tab, S)),
    release_owner_locks(),
    ok.

code_change(_, S, _) -> {ok, S}.

%% Admission ---------------------------------------------------------

prepare_record(Target, {ok, Rows}, Metadata, C) ->
    try
        check(valid_metadata(Metadata, maps:get(max_metadata_bytes, C))),
        require(erlang:external_size({Rows, Metadata}) =< maps:get(max_record_bytes, C), record_too_large),
        Normalized = normalize_rows(Rows, maps:get(max_cids_per_add, C)),
        Root = resolve_root(Target, Normalized),
        {ok, #{
            cid => Root, cids => [maps:get(cid, R) || R <- Normalized],
            raw => Rows, metadata => Metadata,
            source => #{kind => maps:get(kind, Target), name => maps:get(source_name, Target)}
        }}
    catch
        throw:{invalid, Reason} -> {error, Reason};
        _:_ -> {error, invalid_ipfs_add_response}
    end;
prepare_record(_, _, _, _) -> {error, invalid_ipfs_add_response}.

admit(Prepared, Raw, S0) ->
    C = maps:get(config, S0),
    case admission_allowed(Prepared, C, S0) of
        ok ->
            Cid = maps:get(cid, Prepared),
            case pin_intent(Cid) of
                {ok, Retention} ->
                    Id = maps:get(recorded_count, S0) + 1,
                    Receipt = Prepared#{
                        id => Id, status => recorded, durability => local,
                        recorded_at_ms => erlang:system_time(millisecond),
                        retention => Retention,
                        anchor_status => maps:get(anchor_status, C)
                    },
                    Row = {{entry, Id}, Receipt},
                    Persisted = case erlang:external_size(Receipt) =< maps:get(max_record_bytes, C) of
                        true -> persist(Row, S0);
                        false -> {error, record_too_large, S0}
                    end,
                    case Persisted of
                        {ok, S1} ->
                            true = ets:insert(maps:get(entries, S1), {Id, Cid}),
                            S2 = S1#{recorded_count => Id, last_admission_error => undefined},
                            S3 = enqueue_index(Cid, maps:get(metadata, Prepared), S2),
                            {{ok, Receipt}, maybe_auto_commit(S3)};
                        {error, Reason, S1} ->
                            Evidence = (evidence(Prepared))#{retention => Retention},
                            {partial(journal, Reason, Raw, Evidence), admission_failed(Reason, S1)}
                    end;
                {error, Reason} ->
                    {partial(retention, Reason, Raw, evidence(Prepared)), admission_failed(Reason, S0)}
            end;
        {error, Reason} ->
            {partial(admission, Reason, Raw, evidence(Prepared)), admission_failed(Reason, S0)}
    end.

admission_allowed(Prepared, C, S) ->
    case maps:get(journal_error, S) of
        undefined ->
            case maps:get(recorded_count, S) >= maps:get(max_entries, C) of
                true -> {error, entry_limit};
                false ->
                    %% Leave bounded space for receipt bookkeeping and the pin
                    %% intent receipt before changing the desired pin state.
                    Estimated = erlang:external_size(Prepared) + 2048 + ?ROW_OVERHEAD,
                    case Estimated > maps:get(max_record_bytes, C) of
                        true -> {error, record_too_large};
                        false ->
                            case maps:get(journal_bytes, S) + Estimated > maps:get(max_journal_bytes, C) of
                                true -> {error, journal_byte_limit};
                                false -> ok
                            end
                    end
            end;
        _ -> {error, journal_unavailable}
    end.

pin_intent(Cid) ->
    try damage_ipfs_store:desire(Cid, pinned) of
        {ok, Retention} when is_map(Retention) -> {ok, Retention};
        {error, Reason} -> {error, Reason};
        _ -> {error, invalid_pin_receipt}
    catch
        Class:_ -> {error, {pin_service_exception, Class}}
    end.

evidence(Prepared) -> maps:with([cid, cids], Prepared).

partial(Phase, Reason, Raw, Evidence) ->
    {error, {partial_success, Evidence#{
        phase => Phase, reason => Reason, upload_result => Raw,
        durability => not_acknowledged
    }}}.

admission_failed(Reason, S) ->
    S#{
        record_failures => maps:get(record_failures, S) + 1,
        last_admission_error => safe_reason(Reason)
    }.

%% Immutable local commitments --------------------------------------

commit(S0) ->
    case {maps:get(journal_error, S0), pending_count(S0)} of
        {undefined, 0} -> {{error, empty_buffer}, S0};
        {undefined, _} -> make_manifest(S0);
        {_, _} -> {{error, journal_unavailable}, S0}
    end.

make_manifest(S0) ->
    C = maps:get(config, S0),
    Count = min(pending_count(S0), maps:get(batch_size, C)),
    First = maps:get(committed_id, S0) + 1,
    Last = First + Count - 1,
    Ids = lists:seq(First, Last),
    Entries = maps:get(entries, S0),
    Cids = [begin [{I, Cid}] = ets:lookup(Entries, I), Cid end || I <- Ids],
    Id = maps:get(last_manifest_id, S0) + 1,
    M = #{
        manifest_id => Id, entry_ids => Ids, cids => Cids, count => Count,
        root => cid_root(Cids), root_format => ?ROOT_FORMAT, root_scope => ?ROOT_SCOPE,
        metadata_committed => false, status => local_commitment, durability => local,
        anchor_status => maps:get(anchor_status, C),
        created_at_ms => erlang:system_time(millisecond)
    },
    case persist({{manifest, Id}, M}, S0) of
        {ok, S1} ->
            true = ets:insert(maps:get(manifests, S1), {Id, Count}),
            S2 = S1#{
                committed_id => Last, last_manifest_id => Id,
                last_commit_error => undefined
            },
            {{ok, M}, S2};
        {error, Reason, S1} ->
            {{error, Reason}, S1#{last_commit_error => safe_reason(Reason)}}
    end.

cid_root(Cids) ->
    Count = length(Cids),
    crypto:hash(sha256, [
        <<"sudarfs:cid-list:v1", 0, Count:64/unsigned-big>>,
        [begin N = byte_size(Cid), <<N:32/unsigned-big, Cid/binary>> end || Cid <- Cids]
    ]).

persist(Row, S0) ->
    Bytes = row_bytes(Row),
    case maps:get(journal_bytes, S0) + Bytes > maps:get(max_journal_bytes, maps:get(config, S0)) of
        true -> {error, journal_byte_limit, S0};
        false ->
            Tab = maps:get(tab, S0),
            try
                ok = dets:insert(Tab, Row),
                ok = dets:sync(Tab),
                {ok, S0#{journal_bytes => maps:get(journal_bytes, S0) + Bytes}}
            catch
                Class:Reason ->
                    Error = {journal_write_failed, Class, safe_reason(Reason)},
                    {error, Error, S0#{journal_error => Error}}
            end
    end.

row_bytes(Row) -> erlang:external_size(Row) + ?ROW_OVERHEAD.

%% A failed sync can leave a visible but unacknowledged DETS insertion. Never
%% return that row as a durable receipt while this process remains degraded.
%% Recovery may admit it later only after reopening and validating the journal.
read_row({entry, Id} = Key, S = #{recorded_count := Count}) when Id > 0, Id =< Count ->
    read_acknowledged_row(Key, S);
read_row({manifest, Id} = Key, S = #{last_manifest_id := Count}) when Id > 0, Id =< Count ->
    read_acknowledged_row(Key, S);
read_row(_, #{journal_error := Error}) when Error =/= undefined ->
    {error, not_acknowledged};
read_row(_, _) -> {error, not_found}.

read_acknowledged_row(Key, S) ->
    try dets:lookup(maps:get(tab, S), Key) of
        [{Key, Value}] -> {ok, Value};
        [] -> {error, not_found};
        _ -> {error, invalid_journal_record}
    catch
        _:_ -> {error, journal_unavailable}
    end.

pending_count(S) -> maps:get(recorded_count, S) - maps:get(committed_id, S).

maybe_auto_commit(S = #{auto_commit_queued := true}) -> S;
maybe_auto_commit(S) ->
    Limit = maps:get(buffer_limit, maps:get(config, S)),
    case Limit > 0 andalso pending_count(S) >= Limit andalso maps:get(journal_error, S) =:= undefined of
        true ->
            self() ! local_commit,
            S#{auto_commit_queued => true};
        false -> S
    end.

arm_commit_timer(S) ->
    case maps:get(commit_interval_ms, maps:get(config, S)) of
        0 -> S;
        Interval ->
            Token = make_ref(),
            Timer = erlang:send_after(Interval, self(), {commit_tick, Token}),
            S#{commit_timer => Timer, commit_token => Token}
    end.

cancel_timer(undefined) -> ok;
cancel_timer(Ref) -> _ = erlang:cancel_timer(Ref), ok.

%% Bounded best-effort indexing -------------------------------------

enqueue_index(Cid, Metadata, S) ->
    C = maps:get(config, S),
    case {maps:get(index_fun, C), maps:get(index_worker, S)} of
        {undefined, _} -> S;
        {_, undefined} -> start_index({Cid, Metadata}, S);
        _ ->
            case maps:get(index_queued, S) < maps:get(index_queue_limit, C) of
                true -> S#{
                    index_queue => queue:in({Cid, Metadata}, maps:get(index_queue, S)),
                    index_queued => maps:get(index_queued, S) + 1
                };
                false -> S#{index_dropped => maps:get(index_dropped, S) + 1}
            end
    end.

start_index({Cid, Metadata}, S) ->
    C = maps:get(config, S),
    Callback = maps:get(index_fun, C),
    Tag = make_ref(),
    {Pid, Ref} = spawn_opt(
        fun() ->
            Outcome = try invoke_index(Callback, Cid, Metadata) of
                ok -> ok;
                {ok, _} -> ok;
                _ -> failed
            catch
                _:_ -> failed
            end,
            exit({sudarfs_index_result, Tag, Outcome})
        end,
        [link, monitor]
    ),
    Timer = erlang:send_after(maps:get(index_timeout_ms, C), self(), {index_timeout, Ref, Pid}),
    S#{index_worker => #{pid => Pid, ref => Ref, timer => Timer, tag => Tag, timed_out => false}}.

invoke_index({M, F}, Cid, Metadata) -> apply(M, F, [Cid, Metadata]);
invoke_index(Fun, Cid, Metadata) -> Fun(Cid, Metadata).

next_index(S) ->
    case queue:out(maps:get(index_queue, S)) of
        {empty, _} -> S;
        {{value, Item}, Queue} ->
            start_index(Item, S#{index_queue => Queue, index_queued => maps:get(index_queued, S) - 1})
    end.

%% Response identities and root resolution --------------------------

target({data, Bin, Name}) when is_binary(Bin) -> make_target(data, Name);
target({file, Path}) -> make_target(file, Path);
target({directory, Path}) -> make_target(directory, Path);
target(_) -> {error, invalid_spec}.

make_target(Kind, Value) ->
    try
        Name = name_binary(Value),
        Full = name_parts(Name),
        require(Full =/= [], invalid_source_name),
        Base = lists:last(Full),
        Absolute = case Kind of
            data -> [];
            _ -> [name_parts(filename:absname(Name))]
        end,
        {ok, #{
            kind => Kind, names => lists:usort([Full, [Base] | Absolute]),
            source_name => Base
        }}
    catch
        throw:{invalid, Reason} -> {error, Reason};
        _:_ -> {error, invalid_source_name}
    end.

name_binary(Value) ->
    Bin = case Value of
        B when is_binary(B) -> B;
        L when is_list(L) ->
            case unicode:characters_to_binary(L) of
                B1 when is_binary(B1) -> B1;
                _ -> throw({invalid, invalid_object_name})
            end;
        _ -> throw({invalid, invalid_object_name})
    end,
    require(byte_size(Bin) =< 4096 andalso binary:match(Bin, <<0>>) =:= nomatch, invalid_object_name),
    Bin.

%% Legacy importers emit full paths with or without a leading slash, while
%% others emit just the basename. Ignore only separators and harmless dots;
%% never resolve traversal, URI-decode, or match arbitrary path suffixes.
name_parts(Bin) ->
    Parts = [P || P <- binary:split(Bin, <<"/">>, [global]), P =/= <<>>, P =/= <<".">>],
    require(not lists:member(<<"..">>, Parts), invalid_object_name),
    Parts.

normalize_rows(Rows, _Limit) when is_map(Rows); is_binary(Rows) ->
    [normalize_row(Rows)];
normalize_rows(Rows, Limit) when is_list(Rows) ->
    case Rows of
        [] -> throw({invalid, empty_ipfs_response});
        [First | _] when is_integer(First) -> [normalize_row(Rows)];
        _ ->
            require(length(Rows) =< Limit, too_many_ipfs_objects),
            [normalize_row(R) || R <- Rows]
    end;
normalize_rows(_, _) -> throw({invalid, invalid_ipfs_add_response}).

normalize_row(Row) when is_map(Row) ->
    HashValues = values(Row, [<<"Hash">>, 'Hash', hash, <<"hash">>, cid, <<"cid">>]),
    Hash = case HashValues of
        [] ->
            case maps:find(<<"/">>, Row) of
                {ok, Value} -> cid_binary(Value);
                error -> throw({invalid, missing_ipfs_hash})
            end;
        _ -> unique_value([cid_binary(V) || V <- HashValues], ambiguous_ipfs_hash)
    end,
    Names = values(Row, [<<"Name">>, 'Name', name, <<"name">>]),
    Name = case Names of
        [] -> undefined;
        _ -> unique_value([name_parts(name_binary(N)) || N <- Names], ambiguous_ipfs_name)
    end,
    #{cid => Hash, name => Name};
normalize_row(Value) when is_binary(Value); is_list(Value) ->
    #{cid => cid_binary(Value), name => undefined};
normalize_row(_) -> throw({invalid, invalid_ipfs_add_row}).

values(Map, Keys) -> [V || Key <- Keys, {ok, V} <- [maps:find(Key, Map)]].

unique_value(Values, Reason) ->
    case lists:usort(Values) of
        [Value] -> Value;
        _ -> throw({invalid, Reason})
    end.

cid_binary(#{<<"/">> := Value} = Wrapper) when map_size(Wrapper) =:= 1 -> cid_binary(Value);
cid_binary(Value) ->
    Bin = case Value of
        B when is_binary(B) -> B;
        L when is_list(L) ->
            require(lists:all(fun(V) -> is_integer(V) andalso V >= 0 andalso V =< 127 end, L), invalid_cid),
            list_to_binary(L);
        _ -> throw({invalid, invalid_cid})
    end,
    require(valid_cid(Bin), invalid_cid),
    Bin.

valid_cid(Bin) -> is_binary(Bin) andalso damage_ipfs:valid_cid(Bin).

resolve_root(#{kind := Kind, names := Names}, Rows) ->
    Matches = [maps:get(cid, Row) || Row <- Rows, lists:member(maps:get(name, Row), Names)],
    case lists:usort(Matches) of
        [Cid] -> Cid;
        [] ->
            case {Kind, Rows} of
                {K, [#{cid := Cid, name := undefined}]} when K =/= directory -> Cid;
                _ -> throw({invalid, root_not_found})
            end;
        _ -> throw({invalid, ambiguous_root})
    end.

valid_metadata(Metadata, Limit) when is_map(Metadata) ->
    case erlang:external_size(Metadata) =< Limit of
        true -> ok;
        false -> {error, metadata_too_large}
    end;
valid_metadata(_, _) -> {error, invalid_metadata}.

check(ok) -> ok;
check({error, Reason}) -> throw({invalid, Reason}).
require(true, _) -> ok;
require(false, Reason) -> throw({invalid, Reason}).

%% Configuration and status -----------------------------------------

config(Options0) ->
    Options = case Options0 of
        M when is_map(M) -> M;
        L when is_list(L) ->
            config_require(lists:all(fun({K, _}) when is_atom(K) -> true; (_) -> false end, L), expected_key_value_tuples),
            maps:from_list(lists:reverse(L));
        _ -> throw({invalid_config, expected_map_or_proplist})
    end,
    DefaultDir = filename:join([damage_config:state_dir(), "runtime", "ipfs", "sudarfs"]),
    Defaults = #{
        name => undefined, data_dir => DefaultDir,
        max_entries => 100000, batch_size => 1000,
        max_metadata_bytes => ?MAX_METADATA_BYTES,
        max_record_bytes => 1048576, max_cids_per_add => 1024,
        max_journal_bytes => 268435456,
        buffer_limit => 0, commit_interval_ms => 0,
        index_fun => undefined, index_queue_limit => 64, index_timeout_ms => 5000
    },
    C0 = maps:merge(Defaults, Options),
    Name = maps:get(name, C0),
    config_require(Name =:= undefined orelse is_atom(Name), name),
    lists:foreach(fun({Key, Min, Max}) ->
        Value = maps:get(Key, C0),
        config_require(is_integer(Value) andalso Value >= Min andalso Value =< Max, Key)
    end, [
        {max_entries, 1, 1000000}, {batch_size, 1, 10000},
        {max_metadata_bytes, 1, ?MAX_METADATA_BYTES},
        {max_record_bytes, 4096, ?MAX_RECORD_BYTES}, {max_cids_per_add, 1, 4096},
        {max_journal_bytes, 1, 1073741824},
        {buffer_limit, 0, 1000000}, {commit_interval_ms, 0, 16#ffffffff},
        {index_queue_limit, 0, 1024}, {index_timeout_ms, 1, 16#ffffffff}
    ]),
    Index = maps:get(index_fun, C0),
    config_require(case Index of
        undefined -> true;
        {M1, F1} -> is_atom(M1) andalso is_atom(F1);
        F1 -> is_function(F1, 2)
    end, index_fun),
    Dir0 = maps:get(data_dir, C0),
    config_require(is_binary(Dir0) orelse is_list(Dir0), data_dir),
    Dir1 = case Dir0 of B when is_binary(B) -> binary_to_list(B); L1 -> L1 end,
    Dir = filename:absname(damage_config:normalize_path(Dir1)),
    Anchor = case maps:is_key(channel, Options) orelse maps:is_key(ct, Options) of
        true -> unsupported_channel_protocol;
        false -> not_configured
    end,
    C0#{data_dir => Dir, anchor_status => Anchor}.

config_require(true, _) -> ok;
config_require(false, Key) -> throw({invalid_config, Key}).

status_map(S) ->
    C = maps:get(config, S),
    Pending = pending_count(S),
    #{
        status => case maps:get(journal_error, S) of undefined -> ready; _ -> degraded end,
        durability => local, anchor_status => maps:get(anchor_status, C),
        recorded_count => maps:get(recorded_count, S), pending_count => Pending,
        buffer_len => Pending, manifest_count => maps:get(last_manifest_id, S),
        last_manifest_id => maps:get(last_manifest_id, S),
        max_entries => maps:get(max_entries, C), batch_size => maps:get(batch_size, C),
        buffer_limit => maps:get(buffer_limit, C),
        commit_interval_ms => maps:get(commit_interval_ms, C),
        commit_interval => maps:get(commit_interval_ms, C),
        journal_bytes => maps:get(journal_bytes, S),
        max_journal_bytes => maps:get(max_journal_bytes, C),
        journal_error => maps:get(journal_error, S),
        record_failures => maps:get(record_failures, S),
        last_admission_error => maps:get(last_admission_error, S),
        last_commit_error => maps:get(last_commit_error, S),
        indexing => #{
            enabled => maps:get(index_fun, C) =/= undefined,
            queued => maps:get(index_queued, S),
            running => maps:get(index_worker, S) =/= undefined,
            completed => maps:get(index_completed, S), failed => maps:get(index_failed, S),
            dropped => maps:get(index_dropped, S), timeouts => maps:get(index_timeouts, S),
            queue_limit => maps:get(index_queue_limit, C), timeout_ms => maps:get(index_timeout_ms, C)
        }
    }.

%% Status and log errors must not retain or print upload data, filenames,
%% caller metadata, callback return values, or unbounded exception terms.
safe_reason(Reason) when is_atom(Reason) -> Reason;
safe_reason({badmatch, {error, Reason}}) when is_atom(Reason) -> Reason;
safe_reason({Reason, _}) when is_atom(Reason) -> Reason;
safe_reason({Reason, _, _}) when is_atom(Reason) -> Reason;
safe_reason(_) -> operation_failed.
