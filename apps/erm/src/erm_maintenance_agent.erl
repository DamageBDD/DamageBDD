%% A small, separate, non-distributed VM owns installation and rollback.
%% Candidate code never supplies a command, executable, service name or path.
-module(erm_maintenance_agent).
-behaviour(gen_server).
-include_lib("kernel/include/file.hrl").
-export([start/0, start_link/0, start_link/1, status/0, deploy/1, rollback/1,
         submit/3, result/2, result/3, revoke/4, revocation_result/3, validate_request/1, validate_entries/3,
         authenticate/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-define(TAB, erm_maintenance_state).
-define(MAX_REQUEST, 16384).
-record(s, {config, tab, data, worker = undefined}).

%% erl -noshell -config /etc/damage-maintenance/sys -pa <trusted ebins>
%%     -s erm_maintenance_agent start
start() ->
    {ok, _} = application:ensure_all_started(crypto),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(ssl),
    {ok, Pid} = start_link(),
    Ref = monitor(process, Pid),
    receive {'DOWN', Ref, process, Pid, Why} -> erlang:error({maintenance_stopped, Why}) end.
start_link() -> start_link(application:get_env(erm, maintenance, #{})).
start_link(Config) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Config, []).
status() -> gen_server:call(?MODULE, status, 5000).
%% These APIs take the same authenticated envelope as the spool protocol.
deploy(Envelope) -> gen_server:call(?MODULE, {request, deploy, Envelope}, 5000).
rollback(Envelope) -> gen_server:call(?MODULE, {request, rollback, Envelope}, 5000).

submit(Request, KeyFile, Inbox) ->
    try
        ok = validate_request(Request),
        {ok, Key} = read_key(KeyFile),
        Payload = term_to_binary(Request, [deterministic]),
        Envelope = #{payload => Payload, mac => crypto:mac(hmac, sha256, Key, Payload)},
        File = filename:join(to_list(Inbox), binary_to_list(maps:get(request_id, Request)) ++ ".request"),
        case atomic_write(File, term_to_binary(Envelope, [deterministic]), 8#640) of
            ok -> {ok, maps:get(request_id, Request)};
            Error -> Error
        end
    catch _:_ -> {error, invalid_submission} end.
%% Negative-only delegation: a caller can remove authority, never add it.
revoke(GrantId, Revision, KeyFile, Inbox) ->
    try
        true = text(GrantId, 256), true = is_integer(Revision) andalso Revision > 0,
        {ok, Key} = read_key(KeyFile),
        R = #{action => revoke, grant_id => GrantId, grant_revision => Revision},
        Payload = term_to_binary(R, [deterministic]),
        Envelope = #{payload => Payload, mac => crypto:mac(hmac, sha256, Key, Payload)},
        Name = binary_to_list(grant_hash(GrantId)) ++ "-" ++ integer_to_list(Revision) ++ ".revoke",
        ok = atomic_write(filename:join(to_list(Inbox), Name), term_to_binary(Envelope, [deterministic]), 8#640),
        {ok, submitted}
    catch _:_ -> {error, revocation_submission_failed} end.
revocation_result(GrantId, Outbox, KeyFile) ->
    try
        true = text(GrantId, 256), {ok, Key} = read_key(KeyFile),
        Path = filename:join(to_list(Outbox), "revoke-" ++ binary_to_list(grant_hash(GrantId)) ++ ".receipt"),
        case read_term(Path, ?MAX_REQUEST) of
            {error, enoent} -> pending;
            {ok, E} ->
                {ok, #{action := revoke, grant_id := GrantId} = R} = authenticate_revocation(E, Key),
                {ok, R#{status => revoked}};
            _ -> {error, invalid_receipt}
        end
    catch _:_ -> {error, invalid_receipt} end.
result(Id, Outbox) -> read_result(Id, Outbox, undefined).
result(Id, Outbox, KeyFile) ->
    case read_key(KeyFile) of {ok, Key} -> read_result(Id, Outbox, Key); Error -> Error end.
read_result(Id, Outbox, Key) ->
    case valid_id(Id) of
        false -> {error, invalid_request_id};
        true ->
            File = filename:join(to_list(Outbox), binary_to_list(Id) ++ ".receipt"),
            case read_term(File, 1048576) of
                {error, enoent} -> pending;
                {ok, #{payload := Payload, mac := Mac}} ->
                    try
                        true = is_binary(Payload) andalso byte_size(Payload) =< ?MAX_REQUEST,
                        <<131, Tag, _/binary>> = Payload, true = Tag =/= 80,
                        true = Key =:= undefined orelse secure_equal(Mac, crypto:mac(hmac, sha256, Key, Payload)),
                        Receipt = binary_to_term(Payload, [safe]),
                        true = maps:get(request_id, Receipt) =:= Id,
                        {ok, Receipt}
                    catch _:_ -> {error, invalid_receipt} end;
                _ -> {error, invalid_receipt}
            end
    end.

authenticate(#{payload := Payload, mac := Mac}, Key) when is_binary(Payload),
        byte_size(Payload) =< ?MAX_REQUEST, is_binary(Mac), is_binary(Key) ->
    try
        true = secure_equal(Mac, crypto:mac(hmac, sha256, Key, Payload)),
        %% Compressed external terms are rejected before decoding to bound memory.
        <<131, Tag, _/binary>> = Payload,
        true = Tag =/= 80,
        Request = binary_to_term(Payload, [safe]),
        ok = validate_request(Request),
        {ok, Request, hex(crypto:hash(sha256, Payload))}
    catch _:_ -> {error, unauthenticated_request} end;
authenticate(_, _) -> {error, unauthenticated_request}.

validate_request(R) when is_map(R) ->
    Required = [action, request_id, workflow_id, grant_id, grant_revision, package_id, artifact_name],
    case lists:sort(maps:keys(R)) =:= lists:sort(Required) andalso
         lists:member(maps:get(action, R, undefined), [deploy, rollback]) andalso
         valid_id(maps:get(request_id, R, undefined)) andalso
         valid_id(maps:get(package_id, R, undefined)) andalso
         text(maps:get(workflow_id, R, undefined), 256) andalso
         text(maps:get(grant_id, R, undefined), 256) andalso
         is_integer(maps:get(grant_revision, R, undefined)) andalso
         maps:get(grant_revision, R, 0) > 0 andalso
         basename(maps:get(artifact_name, R, undefined)) of
        true -> ok;
        false -> {error, invalid_request}
    end;
validate_request(_) -> {error, invalid_request}.

init(Config) ->
    process_flag(trap_exit, true),
    try
        ok = validate_config(Config),
        {ok, _} = application:ensure_all_started(crypto),
        {ok, _} = application:ensure_all_started(inets),
        lists:foreach(fun(K) -> ok = directory(maps:get(K, Config)) end,
                      [state_root, release_root, cache_root, inbox, outbox]),
        StateFile = filename:join(to_list(maps:get(state_root, Config)), "maintenance.dets"),
        {ok, Tab} = dets:open_file(?TAB, [{file, StateFile}, {type, set}]),
        ok = file:change_mode(StateFile, 8#600),
        Data = case dets:lookup(Tab, checkpoint) of
            [] -> initial_data();
            [{checkpoint, D}] -> ok = verify_journal(D), D
        end,
        ok = republish_receipts(Data, Config),
        erlang:send_after(0, self(), tick),
        {ok, #s{config = Config, tab = Tab, data = Data}}
    catch Class:Why -> {stop, {invalid_maintenance_state_or_configuration, Class, Why}} end.

handle_call(status, _From, S) ->
    {reply, maps:with([active, healthy, intent, quarantine, last_error, sequence], S#s.data), S};
handle_call({request, Action, Envelope}, _From, S) ->
    S1 = process_revocations(S),
    case accept(Action, Envelope, S1) of
        {ok, Reply, Next} -> {reply, Reply, Next};
        {error, Why} -> {reply, {error, Why}, S1}
    end;
handle_call({authorize, Token, R}, {Pid, _},
            S = #s{worker = #{pid := Pid, token := Token}}) ->
    Next = process_revocations(S),
    {reply, authorize(R, Next#s.config, Next#s.data), Next};
handle_call({commit, Token, Event, Changes}, {Pid, _},
            S = #s{worker = #{pid := Pid, token := Token}}) ->
    case persist(Event, Changes, S) of
        {ok, Next} -> {reply, {ok, Next#s.data}, Next};
        {error, Why} -> {stop, {journal_write_failed, Why}, {error, journal_unavailable}, S}
    end;
handle_call(_, _, S) -> {reply, {error, unsupported_call}, S}.
handle_cast(_, S) -> {noreply, S}.
handle_info(tick, S = #s{worker = undefined}) ->
    erlang:send_after(maps:get(poll_ms, S#s.config, 2000), self(), tick),
    {noreply, next_work(process_revocations(S))};
handle_info(tick, S) ->
    erlang:send_after(maps:get(poll_ms, S#s.config, 2000), self(), tick),
    {noreply, process_revocations(S)};
handle_info({work_done, Token, Result}, S = #s{worker = #{token := Token, monitor := Mon}}) ->
    erlang:demonitor(Mon, [flush]),
    {noreply, finish(Result, S#s{worker = undefined})};
handle_info({'DOWN', Mon, process, _Pid, Why}, S = #s{worker = #{monitor := Mon}}) ->
    %% The durable intent is deliberately retained. next_work restores the known
    %% healthy release before accepting another request.
    Event = #{type => worker_interrupted, reason => safe_reason(Why)},
    case persist(Event, #{last_error => worker_interrupted}, S#s{worker = undefined}) of
        {ok, Next} -> {noreply, Next};
        {error, Error} -> {stop, {journal_write_failed, Error}, S}
    end;
handle_info(_, S) -> {noreply, S}.
terminate(_, #s{tab = Tab, worker = W}) ->
    case W of #{pid := Pid} -> exit(Pid, kill); _ -> ok end,
    dets:sync(Tab), dets:close(Tab), ok.
code_change(_, S, _) -> {ok, S}.

accept(_Action, _Envelope, #s{worker = W}) when W =/= undefined -> {error, busy};
accept(Action, Envelope, S) ->
    case read_key(maps:get(key_file, S#s.config)) of
        {ok, Key} ->
            case authenticate(Envelope, Key) of
                {ok, #{action := Action} = R, Digest} ->
                    Id = maps:get(request_id, R),
                    Requests = maps:get(requests, S#s.data),
                    case maps:find(Id, Requests) of
                        {ok, #{digest := Digest} = Existing} ->
                            case maps:find(receipt, Existing) of
                                {ok, Receipt} -> _ = write_receipt(R, with_checkpoint(Receipt, S#s.data), S#s.config);
                                error -> ok
                            end,
                            {ok, {ok, maps:get(status, Existing)}, S};
                        {ok, _} -> {error, request_id_conflict};
                        error ->
                            case authorize(R, S#s.config, S#s.data) of
                                ok -> start_request(R, Digest, S);
                                {error, Why} -> {error, Why}
                            end
                    end;
                {ok, _, _} -> {error, wrong_action};
                {error, Why} -> {error, Why}
            end;
        _ -> {error, authentication_key_unavailable}
    end.
start_request(R, Digest, S) ->
    case maps:get(intent, S#s.data, undefined) of
        undefined ->
            Id = maps:get(request_id, R),
            Req = #{digest => Digest, request => R, status => accepted},
            Requests = (maps:get(requests, S#s.data))#{Id => Req},
            Intent = #{request => R, phase => accepted, previous => maps:get(active, S#s.data),
                       target => maps:get(package_id, R), rollback_attempted => false},
            case persist(event(R, accepted), #{requests => Requests, intent => Intent}, S) of
                {ok, Next} -> {ok, {ok, accepted}, launch(execute, R, Next)};
                {error, Why} -> {error, Why}
            end;
        _ -> {error, recovery_pending}
    end.

next_work(S) ->
    case maps:get(intent, S#s.data, undefined) of
        I when is_map(I) -> launch(recover, maps:get(request, I), S);
        undefined ->
            case monitor_due(S#s.data) of
                true -> launch(monitor, undefined, S);
                false -> spool_next(S)
            end
    end.
spool_next(S) ->
    Pattern = filename:join(to_list(maps:get(inbox, S#s.config)), "*.request"),
    spool_files(lists:sort(filelib:wildcard(Pattern)), S).
spool_files([], S) -> S;
spool_files([File | Rest], S) ->
    case read_term(File, ?MAX_REQUEST + 2048) of
        {ok, Envelope} ->
            case read_key(maps:get(key_file, S#s.config)) of
                {ok, Key} ->
                    case authenticate(Envelope, Key) of
                        {ok, R, _} ->
                            case accept(maps:get(action, R), Envelope, S) of
                                {ok, _, Next} -> _ = file:delete(File), Next;
                                {error, busy} -> S;
                                {error, recovery_pending} -> S;
                                {error, request_id_conflict} ->
                                    Next = must_persist(event(R, request_id_conflict), #{}, S),
                                    _ = file:delete(File), spool_files(Rest, Next);
                                {error, Why} ->
                                    _ = write_receipt(R, #{status => rejected, reason => Why}, S#s.config),
                                    _ = file:delete(File), spool_files(Rest, S)
                            end;
                        _ -> _ = file:delete(File), spool_files(Rest, S)
                    end;
                _ -> S
            end;
        _ -> _ = file:delete(File), spool_files(Rest, S)
    end.
launch(Mode, R, S) ->
    Parent = self(), Token = make_ref(), C = S#s.config, D = S#s.data,
    {Pid, Mon} = spawn_monitor(fun() ->
        Result = try work(Mode, R, C, D, Parent, Token)
                 catch Class:Why -> {interrupted, {Class, safe_reason(Why)}} end,
        Parent ! {work_done, Token, Result}
    end),
    S#s{worker = #{pid => Pid, monitor => Mon, token => Token}}.

work(execute, R, C, D, Server, Token) ->
    I = maps:get(intent, D),
    case prepare(R, C, D) of
        {ok, Release} ->
            case gen_server:call(Server, {authorize, Token, R}, 30000) of
                ok ->
                    Target = maps:get(id, Release),
                    Releases = (maps:get(releases, D))#{Target => Release},
                    Ready = I#{phase => staged},
                    _ = commit(Server, Token, event(R, staged), #{intent => Ready, releases => Releases}),
                    activate(R, Release, Ready, C, D#{releases => Releases}, Server, Token);
                {error, Why} -> {failed, R, Why}
            end;
        {error, Why} -> {failed, R, Why}
    end;
work(recover, R, C, D, Server, Token) ->
    I = maps:get(intent, D),
    case maps:get(phase, I) of
        accepted -> {failed, R, interrupted_before_activation};
        staged -> {failed, R, interrupted_before_activation};
        rollback_started -> {halted, R, interrupted_during_rollback};
        _ -> fallback(R, interrupted_activation, I, C, D, Server, Token)
    end;
work(monitor, _, C, D, Server, Token) ->
    Id = maps:get(active, D), Release = maps:get(Id, maps:get(releases, D)),
    case health_once(Release, C) of
        ok -> {monitored, ok};
        {error, Why} ->
            Failures = maps:get(monitor_failures, D, 0) + 1,
            case Failures >= maps:get(monitor_failure_threshold, C, 3) of
                false -> {monitored, {failed, Failures, Why}};
                true ->
                    Last = maps:get(last_request, D),
                    Previous = previous_healthy(Id, [H || H <- maps:get(healthy, D),
                                      not maps:is_key(H, maps:get(quarantine, D))]),
                    I = #{request => Last, phase => regression, previous => Previous,
                          target => Id, rollback_attempted => false},
                    _ = commit(Server, Token, event(Last, regression), #{intent => I}),
                    fallback(Last, post_activation_health_failed, I, C, D, Server, Token)
            end
    end.

prepare(#{action := rollback, package_id := Id, artifact_name := Name}, C, D) ->
    case lists:member(Id, maps:get(healthy, D)) andalso Id =/= maps:get(active, D) of
        true -> case cached_release(Id, C, D) of
            {ok, #{artifact_name := Name}} = Ok -> Ok;
            {ok, _} -> {error, rollback_artifact_mismatch};
            Error -> Error
        end;
        false -> {error, rollback_target_not_previously_healthy}
    end;
prepare(R, C, D) ->
    Id = maps:get(package_id, R),
    case {maps:is_key(Id, maps:get(quarantine, D)), maps:get(active, D)} of
        {true, _} -> {error, release_quarantined};
        {false, undefined} ->
            case maps:get(allow_initial_install, C, false) of
                true -> stage(R, C);
                false -> {error, initial_install_not_authorized}
            end;
        {false, Id} -> {error, release_already_active};
        {false, Previous} ->
            case cached_release(Previous, C, D) of
                {ok, _} -> stage(R, C);
                {error, _} -> {error, verified_rollback_target_unavailable}
            end
    end.

stage(R, C) ->
    Id = maps:get(package_id, R),
    Cache = filename:join(to_list(maps:get(cache_root, C)), binary_to_list(Id)),
    ReleaseDir = filename:join(to_list(maps:get(release_root, C)), binary_to_list(Id)),
    try
        case file:read_link_info(Cache) of
            {error, enoent} ->
                Incoming = filename:join(to_list(maps:get(incoming_root, C)), binary_to_list(Id)),
                Tmp = Cache ++ ".staging",
                ok = fresh_directory(Tmp),
                ok = copy_package(Incoming, Tmp, C),
                {ok, _} = verify_package(Tmp, Id, C),
                ok = file:rename(Tmp, Cache);
            {ok, #file_info{type = directory}} -> ok
        end,
        {ok, Verified} = verify_package(Cache, Id, C),
        Manifest = maps:get(manifest, Verified),
        Name = maps:get(artifact_name, R),
        Artifacts = maps:get(artifacts, Verified),
        [Artifact] = [A || A <- Artifacts, maps:get(<<"name">>, A) =:= Name],
        true = lists:member(maps:get(<<"format">>, Artifact), [<<"otp_tar">>, <<"tar.gz">>]),
        Tar = filename:join(Cache, binary_to_list(Name)),
        case file:read_link_info(ReleaseDir) of
            {error, enoent} ->
                Extract = ReleaseDir ++ ".staging",
                ok = fresh_directory(Extract),
                ok = safe_extract(Tar, Extract, C),
                ok = file:rename(Extract, ReleaseDir);
            {ok, #file_info{type = directory}} ->
                %% A private completed tree is reusable only with a matching inventory.
                {ok, Existing} = read_term(filename:join(Cache, "tree.inventory"), 16777216),
                ok = verify_inventory(ReleaseDir, Existing)
        end,
        Inventory = inventory(ReleaseDir),
        ok = atomic_write(filename:join(Cache, "tree.inventory"), term_to_binary(Inventory, [deterministic]), 8#600),
        Commit = manifest_commit(Manifest),
        {ok, #{id => Id, directory => ReleaseDir, cache => Cache, artifact_name => Name,
               artifact_sha256 => maps:get(<<"sha256">>, Artifact), commit => Commit,
               inventory => Inventory, manifest => Manifest}}
    catch _:_ -> {error, package_staging_failed} end.

cached_release(Id, C, D) ->
    try
        false = maps:is_key(Id, maps:get(quarantine, D)),
        Release = maps:get(Id, maps:get(releases, D)),
        {ok, _} = verify_package(maps:get(cache, Release), Id, C),
        ok = verify_inventory(maps:get(directory, Release), maps:get(inventory, Release)),
        {ok, Release}
    catch _:_ -> {error, cached_release_verification_failed} end.
verify_package(Dir, Id, C) ->
    case ecai_release_package:verify_directory(Dir, maps:get(trusted_keys, C), maps:get(runtime, C)) of
        {ok, #{release_id := Id} = Verified} -> {ok, Verified};
        {ok, _} -> {error, package_id_mismatch};
        Error -> Error
    end.

activate(R, Release, I, C, D, Server, Token) ->
    _ = commit(Server, Token, event(R, activation_intent), #{intent => I#{phase => stopping}}),
    %% Recheck after journaling as well: a revoke marker may have arrived while
    %% the candidate was being staged or its activation intent was persisted.
    case gen_server:call(Server, {authorize, Token, R}, 30000) of
        ok -> activate_authorized(R, Release, I, C, D, Server, Token);
        {error, Why} -> {failed, R, Why}
    end.
activate_authorized(R, Release, I, C, D, Server, Token) ->
    case service(stop, C) of
        ok ->
            _ = commit(Server, Token, event(R, selector_intent), #{intent => I#{phase => switching}}),
            case switch_selector(maps:get(directory, Release), C) of
                ok ->
                    _ = commit(Server, Token, event(R, restart_intent), #{intent => I#{phase => starting}}),
                    case service(start, C) of
                        ok ->
                            case health_until(Release, C) of
                                ok -> {healthy, R, Release};
                                {error, Why} -> fallback(R, Why, I, C, D, Server, Token)
                            end;
                        {error, Why} -> fallback(R, Why, I, C, D, Server, Token)
                    end;
                {error, Why} -> fallback(R, Why, I, C, D, Server, Token)
            end;
        {error, Why} -> fallback(R, Why, I, C, D, Server, Token)
    end.

fallback(R, Reason, I, C, D, Server, Token) ->
    Previous = maps:get(previous, I, undefined),
    Failed = maps:get(target, I),
    Quarantine = (maps:get(quarantine, D))#{Failed => #{reason => Reason, at => now_ms()}},
    _ = commit(Server, Token, (event(R, rollback_intent))#{reason => safe_reason(Reason),
               previous_release => Previous},
               #{intent => I#{phase => rollback_started, rollback_attempted => true}, quarantine => Quarantine}),
    case Previous of
        undefined -> _ = service(stop, C), {halted, R, {no_rollback_target, Reason}};
        _ ->
            case cached_release(Previous, C, D) of
                {ok, Release} ->
                    case stop_and_switch(Release, C) of
                        ok ->
                            case service(start, C) of
                                ok ->
                                    case health_until(Release, C) of
                                        ok -> {rolled_back, R, Release, Reason};
                                        {error, Why} -> {halted, R, {rollback_health_failed, Why}}
                                    end;
                                {error, Why} -> {halted, R, {rollback_start_failed, Why}}
                            end;
                        _ -> {halted, R, rollback_switch_failed}
                    end;
                _ -> {halted, R, rollback_verification_failed}
            end
    end.

finish({interrupted, Why}, S) ->
    must_persist(#{type => worker_interrupted, reason => safe_reason(Why)}, #{last_error => worker_interrupted}, S);
finish({monitored, ok}, S) ->
    must_persist(#{type => health_check_passed}, #{monitor_failures => 0, last_monitor_at => now_ms()}, S);
finish({monitored, {failed, N, Why}}, S) ->
    must_persist(#{type => health_check_failed, reason => safe_reason(Why)},
                 #{monitor_failures => N, last_monitor_at => now_ms()}, S);
finish({healthy, R, Release}, S) ->
    Id = maps:get(id, Release),
    Healthy = [Id | lists:delete(Id, maps:get(healthy, S#s.data))],
    MonitorUntil = now_ms() + maps:get(monitor_window_ms, S#s.config, 300000),
    complete(R, #{status => healthy, release_id => Id, commit => maps:get(commit, Release), monitor_until => MonitorUntil},
             #{active => Id, healthy => Healthy, intent => undefined, last_error => undefined,
               last_request => R, monitor_until => MonitorUntil,
               last_monitor_at => now_ms(), monitor_failures => 0}, S);
finish({rolled_back, R, Release, Why}, S) ->
    Id = maps:get(id, Release),
    complete(R, #{status => rolled_back, release_id => Id, commit => maps:get(commit, Release), reason => safe_reason(Why)},
             #{active => Id, intent => undefined, last_error => safe_reason(Why), monitor_until => 0}, S);
finish({failed, R, Why}, S) ->
    complete(R, #{status => failed, reason => safe_reason(Why)}, #{intent => undefined, last_error => safe_reason(Why)}, S);
finish({halted, R, Why}, S) ->
    %% One rollback attempt per deployment. A parked state is not retried on boot.
    complete(R, #{status => halted, reason => safe_reason(Why)},
             #{active => undefined, intent => undefined, last_error => safe_reason(Why), monitor_until => 0}, S).
complete(R, Receipt, Changes, S) ->
    Id = maps:get(request_id, R),
    Requests = maps:get(requests, S#s.data), Existing = maps:get(Id, Requests),
    Updated = Existing#{status => maps:get(status, Receipt), receipt => Receipt},
    Next = must_persist((event(R, completed))#{outcome => Receipt}, Changes#{requests => Requests#{Id => Updated}}, S),
    case write_receipt(R, Receipt#{journal_sequence => maps:get(sequence, Next#s.data),
                                 journal_hash => maps:get(head, Next#s.data)}, S#s.config) of
        ok -> Next;
        {error, Why} -> must_persist(event(R, receipt_write_failed), #{last_error => {receipt_write_failed, Why}}, Next)
    end.

commit(Server, Token, Event, Changes) ->
    {ok, D} = gen_server:call(Server, {commit, Token, Event, Changes}, 30000), D.
must_persist(Event, Changes, S) ->
    case persist(Event, Changes, S) of {ok, Next} -> Next; {error, Why} -> exit({journal_write_failed, Why}) end.
persist(Event0, Changes, S) ->
    D = S#s.data, N = maps:get(sequence, D) + 1,
    Merged = maps:merge(D, Changes),
    StateHash = state_hash(Merged),
    Event = Event0#{sequence => N, previous_hash => maps:get(head, D), at_ms => now_ms(),
                    state_hash => StateHash,
                    transition => maps:with([active, intent, last_error], Merged)},
    Hash = hex(crypto:hash(sha256, term_to_binary(Event, [deterministic]))),
    Record = Event#{hash => Hash},
    Next = Merged#{sequence => N, head => Hash,
                                    journal => maps:get(journal, D) ++ [Record]},
    case dets:insert(S#s.tab, {checkpoint, Next}) of
        ok -> case dets:sync(S#s.tab) of ok -> {ok, S#s{data = Next}}; Error -> Error end;
        Error -> Error
    end.
initial_data() -> #{active => undefined, healthy => [], releases => #{}, requests => #{},
                    quarantine => #{}, intent => undefined, sequence => 0, head => <<>>,
                    journal => [], last_error => undefined, monitor_until => 0, revocations => #{}}.
verify_journal(D) ->
    {N, H, StateHash} = lists:foldl(fun(E, {Seq, Prev, _}) ->
        Seq1 = Seq + 1, Seq1 = maps:get(sequence, E), Prev = maps:get(previous_hash, E),
        Hash = hex(crypto:hash(sha256, term_to_binary(maps:remove(hash, E), [deterministic]))),
        Hash = maps:get(hash, E), {Seq1, Hash, maps:get(state_hash, E)}
    end, {0, <<>>, state_hash(initial_data())}, maps:get(journal, D)),
    N = maps:get(sequence, D), H = maps:get(head, D), StateHash = state_hash(D), ok.
state_hash(D) -> hex(crypto:hash(sha256, term_to_binary(maps:without([sequence, head, journal], D), [deterministic]))).
event(R, Type) -> #{type => Type, request_id => maps:get(request_id, R), workflow_id => maps:get(workflow_id, R),
                    grant_id => maps:get(grant_id, R), grant_revision => maps:get(grant_revision, R),
                    release_id => maps:get(package_id, R), action => maps:get(action, R)}.
with_checkpoint(Receipt, D) -> Receipt#{journal_sequence => maps:get(sequence, D), journal_hash => maps:get(head, D)}.
republish_receipts(D, C) ->
    maps:fold(fun(_, RequestState, ok) ->
        case maps:find(receipt, RequestState) of
            {ok, Receipt} -> ok = write_receipt(maps:get(request, RequestState), with_checkpoint(Receipt, D), C);
            error -> ok
        end
    end, ok, maps:get(requests, D)),
    {ok, Key} = read_key(maps:get(key_file, C)),
    maps:fold(fun(Id, Rev, ok) ->
        ok = write_revocation(#{action => revoke, grant_id => Id, grant_revision => Rev}, Key, C)
    end, ok, maps:get(revocations, D)).
write_receipt(R, Outcome, C) ->
    Id = maps:get(request_id, R),
    Receipt = maps:merge(maps:with([request_id, workflow_id, grant_id, grant_revision], R), Outcome),
    Payload = term_to_binary(Receipt, [deterministic]),
    case read_key(maps:get(key_file, C)) of
        {ok, Key} ->
            Envelope = #{payload => Payload, mac => crypto:mac(hmac, sha256, Key, Payload)},
            atomic_write(filename:join(to_list(maps:get(outbox, C)), binary_to_list(Id) ++ ".receipt"),
                         term_to_binary(Envelope, [deterministic]), 8#644);
        Error -> Error
    end.

authorize(R, C, D) ->
    Revoked = maps:get(maps:get(grant_id, R), maps:get(revocations, D), 0),
    case maps:get(grant_revision, R) =< Revoked of
        true -> {error, grant_revoked};
        false -> authorize_file(R, C)
    end.
authorize_file(R, C) ->
    case read_term(maps:get(authorization_file, C), 8192) of
        {ok, #{enabled := true, grant_id := Id, grant_revision := Rev, expires_at_ms := Expires}} ->
            case Id =:= maps:get(grant_id, R) andalso Rev =:= maps:get(grant_revision, R) andalso
                 is_integer(Expires) andalso Expires > now_ms() of
                true -> ok;
                false -> {error, grant_revoked_or_expired}
            end;
        _ -> {error, maintenance_not_authorized}
    end.

process_revocations(S) ->
    Pattern = filename:join(to_list(maps:get(inbox, S#s.config)), "*.revoke"),
    case read_key(maps:get(key_file, S#s.config)) of
        {ok, Key} -> lists:foldl(fun(File, Acc) ->
            case read_term(File, ?MAX_REQUEST) of
                {ok, E} -> case authenticate_revocation(E, Key) of
                    {ok, #{grant_id := Id, grant_revision := Rev} = R} ->
                        MaxRev = max(Rev, maps:get(Id, maps:get(revocations, Acc#s.data), 0)),
                        Next = case MaxRev > maps:get(Id, maps:get(revocations, Acc#s.data), 0) of
                            true ->
                                Revs = (maps:get(revocations, Acc#s.data))#{Id => MaxRev},
                                must_persist(#{type => authority_revoked, grant_id => Id, grant_revision => MaxRev},
                                             #{revocations => Revs}, Acc);
                            false -> Acc
                        end,
                        case write_revocation(R#{grant_revision => MaxRev}, Key, Acc#s.config) of
                            ok -> _ = file:delete(File);
                            _ -> ok
                        end,
                        Next;
                    _ -> _ = file:delete(File), Acc
                end;
                _ -> _ = file:delete(File), Acc
            end
        end, S, lists:sort(filelib:wildcard(Pattern)));
        _ -> S
    end.
authenticate_revocation(#{payload := P, mac := Mac}, Key) when is_binary(P), byte_size(P) =< ?MAX_REQUEST ->
    try
        true = secure_equal(Mac, crypto:mac(hmac, sha256, Key, P)),
        <<131, Tag, _/binary>> = P, true = Tag =/= 80,
        #{action := revoke, grant_id := Id, grant_revision := Rev} = R = binary_to_term(P, [safe]),
        true = map_size(R) =:= 3 andalso text(Id, 256) andalso is_integer(Rev) andalso Rev > 0,
        {ok, R}
    catch _:_ -> {error, invalid_revocation} end;
authenticate_revocation(_, _) -> {error, invalid_revocation}.
write_revocation(R, Key, C) ->
    P = term_to_binary(R, [deterministic]),
    E = #{payload => P, mac => crypto:mac(hmac, sha256, Key, P)},
    Name = "revoke-" ++ binary_to_list(grant_hash(maps:get(grant_id, R))) ++ ".receipt",
    atomic_write(filename:join(to_list(maps:get(outbox, C)), Name), term_to_binary(E, [deterministic]), 8#644).
grant_hash(Id) -> hex(crypto:hash(sha256, Id)).

%% All settings below come from the protected service config, never a request.
validate_config(C) ->
    true = is_map(C),
    true = maps:get(enabled, C, false),
    lists:foreach(fun(K) -> P = to_list(maps:get(K, C)), absolute = filename:pathtype(P) end,
        [state_root, release_root, cache_root, incoming_root, inbox, outbox, selector,
         key_file, authorization_file, systemctl]),
    true = is_map(maps:get(trusted_keys, C)), true = map_size(maps:get(trusted_keys, C)) > 0,
    true = is_map(maps:get(runtime, C)),
    true = text(maps:get(service, C), 128),
    true = lists:all(fun(X) -> (X >= $a andalso X =< $z) orelse (X >= $A andalso X =< $Z) orelse
                                (X >= $0 andalso X =< $9) orelse lists:member(X, "-_.@") end,
                     binary_to_list(maps:get(service, C))),
    Checks = maps:get(health_checks, C), true = is_list(Checks) andalso Checks =/= [],
    true = lists:any(fun(#{kind := version}) -> true; (_) -> false end, Checks),
    lists:foreach(fun(#{url := U, kind := K}) ->
        true = lists:member(K, [version, status]),
        true = is_binary(U) andalso (binary:match(U, <<"http://127.0.0.1:">>) =:= {0, 17} orelse
                                     binary:match(U, <<"http://localhost:">>) =:= {0, 17})
    end, Checks),
    {ok, _} = read_key(maps:get(key_file, C)), ok.

service(Action, C) ->
    Args = [atom_to_list(Action), binary_to_list(maps:get(service, C))],
    case command(maps:get(systemctl, C), Args, maps:get(service_timeout_ms, C, 30000)) of
        {ok, _} -> ok;
        _ -> {error, {service_action_failed, Action}}
    end.
command(Exe0, Args, Timeout) ->
    Exe = to_list(Exe0), Deadline = erlang:monotonic_time(millisecond) + Timeout,
    try
        Port = open_port({spawn_executable, Exe}, [binary, exit_status, stderr_to_stdout,
                          use_stdio, hide, {args, Args}, {env, [{"SYSTEMD_PAGER", ""}, {"SYSTEMD_COLORS", "0"}]}]),
        collect(Port, Deadline, <<>>)
    catch _:_ -> {error, command_unavailable} end.
collect(Port, Deadline, Acc) ->
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Bin}} ->
            Kept = case byte_size(Acc) + byte_size(Bin) =< 65536 of true -> <<Acc/binary, Bin/binary>>; false -> Acc end,
            collect(Port, Deadline, Kept);
        {Port, {exit_status, 0}} -> {ok, Acc};
        {Port, {exit_status, _}} -> {error, command_failed}
    after Left ->
        %% Only the fixed service-manager process can be run here. Closing its
        %% pipe does not claim to cancel an already-started systemd job.
        try port_close(Port) catch _:_ -> ok end,
        {error, command_timeout}
    end.
stop_and_switch(Release, C) ->
    case service(stop, C) of
        ok -> switch_selector(maps:get(directory, Release), C);
        Error -> Error
    end.
switch_selector(Directory, C) ->
    Selector = to_list(maps:get(selector, C)), Tmp = Selector ++ ".maintenance-next",
    case file:read_link_info(Selector) of
        {ok, #file_info{type = symlink}} -> ok;
        {error, enoent} -> ok;
        _ -> erlang:error(selector_is_not_symlink)
    end,
    _ = file:delete(Tmp),
    case file:make_symlink(Directory, Tmp) of ok -> file:rename(Tmp, Selector); Error -> Error end.
health_until(Release, C) ->
    Deadline = erlang:monotonic_time(millisecond) + maps:get(health_timeout_ms, C, 120000),
    health_loop(Release, C, Deadline).
health_loop(Release, C, Deadline) ->
    case health_once(Release, C) of
        ok -> ok;
        {error, Why} ->
            Left = Deadline - erlang:monotonic_time(millisecond),
            case Left =< 0 of
                true -> {error, Why};
                false -> receive after min(1000, Left) -> health_loop(Release, C, Deadline) end
            end
    end.
health_once(Release, C) ->
    case command(maps:get(systemctl, C), ["is-active", "--quiet", binary_to_list(maps:get(service, C))], 5000) of
        {ok, _} -> health_checks(maps:get(health_checks, C), Release);
        _ -> {error, service_not_active}
    end.
health_checks([], _) -> ok;
health_checks([Check | Rest], Release) ->
    Url = binary_to_list(maps:get(url, Check)),
    Reply = httpc:request(get, {Url, []}, [{timeout, 5000}, {connect_timeout, 2000}, {autoredirect, false}], [{body_format, binary}]),
    case Reply of
        {ok, {{_, Status, _}, _Headers, Body}} when byte_size(Body) =< 1048576 ->
            case Status =:= maps:get(status, Check, 200) andalso health_body(Check, Body, Release) of
                true -> health_checks(Rest, Release);
                false -> {error, health_response_mismatch}
            end;
        _ -> {error, health_request_failed}
    end.
health_body(#{kind := status}, _, _) -> true;
health_body(Check, Body, Release) ->
    try
        Map = jsx:decode(Body, [return_maps]),
        maps:get(maps:get(commit_key, Check, <<"commit_hash">>), Map) =:= maps:get(commit, Release)
    catch _:_ -> false end.
monitor_due(D) ->
    maps:get(active, D) =/= undefined andalso maps:get(monitor_until, D, 0) > now_ms() andalso
        now_ms() - maps:get(last_monitor_at, D, 0) >= 30000.
previous_healthy(Id, Healthy) ->
    case [H || H <- Healthy, H =/= Id] of [H | _] -> H; [] -> undefined end.
manifest_commit(M) ->
    Source = maps:get(<<"source">>, M),
    Commit = maps:get(<<"commit">>, Source),
    true = is_binary(Commit) andalso (byte_size(Commit) =:= 40 orelse byte_size(Commit) =:= 64), Commit.

copy_package(Source, Target, C) ->
    {ok, #file_info{type = directory}} = file:read_link_info(Source),
    {ok, Names} = file:list_dir(Source),
    true = length(Names) =< 32,
    Max = maps:get(max_package_bytes, C, 4294967296),
    _ = lists:foldl(fun(Name, Total) ->
        true = basename(unicode:characters_to_binary(Name)),
        Src = filename:join(Source, Name),
        {ok, #file_info{type = regular, size = Size}} = file:read_link_info(Src),
        true = Total + Size =< Max,
        {ok, Size} = file:copy(Src, filename:join(Target, Name)),
        ok = file:change_mode(filename:join(Target, Name), 8#600), Total + Size
    end, 0, Names), ok.
safe_extract(Tar, Target, C) ->
    {ok, Entries} = erl_tar:table(Tar, [compressed, verbose]),
    ok = validate_entries(Entries, maps:get(max_unpacked_bytes, C, 8589934592), maps:get(max_files, C, 200000)),
    ok = erl_tar:extract(Tar, [compressed, {cwd, Target}]),
    lists:foreach(fun({Name, Type, _, _, Mode, _, _}) ->
        Path = filename:join(Target, Name),
        case Type of
            regular -> ok = file:change_mode(Path, (Mode band 8#111) bor 8#444);
            directory -> ok = file:change_mode(Path, 8#555)
        end
    end, lists:reverse(Entries)),
    ok = file:change_mode(Target, 8#555), ok.
validate_entries(Entries, MaxBytes, MaxFiles) ->
    try
        true = is_list(Entries) andalso Entries =/= [] andalso length(Entries) =< MaxFiles,
        {_, Total} = lists:foldl(fun({Name, Type, Size, _Time, Mode, _Uid, _Gid}, {Seen, Count}) ->
            Normalized = normalize_member(Name),
            true = (Normalized =:= "" andalso Type =:= directory) orelse safe_member(Normalized),
            true = lists:member(Type, [regular, directory]),
            true = is_integer(Size) andalso Size >= 0,
            true = (Mode band 8#6000) =:= 0,
            Normal = case Normalized of "" -> ""; _ -> filename:join(filename:split(Normalized)) end,
            false = maps:is_key(Normal, Seen),
            true = Count + Size =< MaxBytes,
            {Seen#{Normal => true}, Count + Size}
        end, {#{}, 0}, Entries),
        true = Total > 0, ok
    catch _:_ -> {error, unsafe_release_archive} end.
normalize_member("./" ++ Rest) -> normalize_member(Rest);
normalize_member(".") -> "";
normalize_member(Name) -> Name.
safe_member(Name) when is_list(Name) ->
    Name =/= [] andalso filename:pathtype(Name) =:= relative andalso
    not lists:member(0, Name) andalso not lists:member($\\, Name) andalso
    lists:all(fun(P) -> P =/= ".." andalso P =/= "." andalso P =/= "" end, filename:split(Name));
safe_member(_) -> false.
inventory(Dir) -> lists:sort(inventory(Dir, "")).
inventory(Dir, Relative) ->
    Path = case Relative of "" -> Dir; _ -> filename:join(Dir, Relative) end,
    {ok, Names} = file:list_dir(Path),
    lists:flatmap(fun(Name) ->
        Rel = case Relative of "" -> Name; _ -> filename:join(Relative, Name) end,
        File = filename:join(Dir, Rel),
        case file:read_link_info(File) of
            {ok, #file_info{type = directory}} -> [{Rel, directory} | inventory(Dir, Rel)];
            {ok, #file_info{type = regular, mode = Mode, size = Size}} ->
                [{Rel, regular, Size, Mode band 8#777, file_sha(File)}];
            _ -> erlang:error(unsafe_release_tree)
        end
    end, Names).
verify_inventory(Dir, Expected) ->
    case inventory(Dir) =:= Expected of true -> ok; false -> {error, release_tree_changed} end.
file_sha(File) ->
    {ok, Io} = file:open(File, [read, binary, raw]),
    try hash_stream(Io, crypto:hash_init(sha256)) after file:close(Io) end.
hash_stream(Io, Ctx) ->
    case file:read(Io, 1048576) of
        {ok, Bin} -> hash_stream(Io, crypto:hash_update(Ctx, Bin));
        eof -> hex(crypto:hash_final(Ctx));
        {error, Why} -> erlang:error(Why)
    end.

read_key(Path) ->
    case file:read_link_info(to_list(Path)) of
        {ok, #file_info{type = regular, size = 32, mode = Mode}} when (Mode band 8#007) =:= 0 -> file:read_file(to_list(Path));
        _ -> {error, invalid_key_file}
    end.
read_term(Path, Limit) ->
    case file:read_link_info(to_list(Path)) of
        {ok, #file_info{type = regular, size = Size}} when Size =< Limit ->
            case file:read_file(to_list(Path)) of
                {ok, <<131, Tag, _/binary>> = B} when Tag =/= 80 ->
                    try {ok, binary_to_term(B, [safe])} catch _:_ -> {error, invalid_term} end;
                {ok, _} -> {error, invalid_term};
                Error -> Error
            end;
        {error, Why} -> {error, Why};
        _ -> {error, invalid_file}
    end.
atomic_write(Path, Bytes, Mode) ->
    Tmp = to_list(Path) ++ ".tmp." ++ integer_to_list(erlang:unique_integer([positive])),
    case file:open(Tmp, [write, binary, raw, exclusive]) of
        {ok, Io} ->
            Result = try
                ok = file:change_mode(Tmp, Mode), ok = file:write(Io, Bytes), ok = file:sync(Io), ok
            catch _:Why -> {error, Why} after file:close(Io) end,
            case Result of ok -> file:rename(Tmp, to_list(Path)); _ -> _ = file:delete(Tmp), Result end;
        Error -> Error
    end.
directory(P) ->
    Dir = to_list(P),
    case file:read_link_info(Dir) of
        {ok, #file_info{type = directory}} -> ok;
        {error, enoent} -> filelib:ensure_dir(filename:join(Dir, "placeholder"));
        _ -> {error, unsafe_directory}
    end.
fresh_directory(P) ->
    case file:read_link_info(P) of {error, enoent} -> file:make_dir(P); _ -> {error, staging_exists} end.
secure_equal(A, B) when is_binary(A), is_binary(B), byte_size(A) =:= byte_size(B) ->
    secure_equal(A, B, 0) =:= 0;
secure_equal(_, _) -> false.
secure_equal(<<>>, <<>>, N) -> N;
secure_equal(<<A, As/binary>>, <<B, Bs/binary>>, N) -> secure_equal(As, Bs, N bor (A bxor B)).
valid_id(B) when is_binary(B), byte_size(B) =:= 64 ->
    lists:all(fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end, binary_to_list(B));
valid_id(_) -> false.
basename(B) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 255 ->
    L = binary_to_list(B), filename:basename(L) =:= L andalso L =/= "." andalso L =/= ".." andalso
       not lists:member(0, L) andalso not lists:member($\\, L);
basename(_) -> false.
text(B, Limit) -> is_binary(B) andalso byte_size(B) > 0 andalso byte_size(B) =< Limit.
to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L.
hex(B) -> iolist_to_binary([io_lib:format("~2.16.0b", [X]) || <<X>> <= B]).
now_ms() -> erlang:system_time(millisecond).
safe_reason(A) when is_atom(A) -> A;
safe_reason({A, B}) when is_atom(A), is_atom(B) -> {A, B};
safe_reason(_) -> operation_failed.
