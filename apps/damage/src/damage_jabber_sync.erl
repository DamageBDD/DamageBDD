%% All ejabberd mutations are serialized through this SINGLE writer process.
%% Persist intent-before-effect. An interrupted/ambiguous effect is quarantined;
%% a restart never blindly executes its opposite. No automatic HA failover.
-module(damage_jabber_sync).
-behaviour(gen_server).
-export([start_link/0, wake/0, issue_session/2, revoke_session/2, clear_unknown/1,
         merge_snapshot/2, plan/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3,
         format_status/1]).
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
wake() -> gen_server:cast(?MODULE, wake).
issue_session(O, Key) -> gen_server:call(?MODULE, {issue, O, Key}, 60000).
revoke_session(O, ID) -> gen_server:call(?MODULE, {revoke, O, ID}, 60000).
%% LOCAL OPERATOR ONLY: first verify the old HTTP request has settled on ejabberd.
%% This clears only quarantine, not ownership proof or a moderation ban.
clear_unknown(O) -> gen_server:call(?MODULE, {clear_unknown, O}).
init([]) -> self() ! tick, {ok, #{timer => undefined}}.
handle_call({issue, O, Key}, _From, S) -> {reply, safe(fun() -> issue(O, Key) end), S};
handle_call({revoke, O, ID}, _From, S) ->
    {reply, safe(fun() -> revoke_one(O, ID), #{status => <<"revoked">>,
                disconnected => <<"all_current_sessions_for_jid">>} end), S};
handle_call({clear_unknown, O}, _From, S) ->
    Reply = safe(fun() -> update_account(O, fun(A) ->
        maps:remove(inflight, A#{sync_status => <<"pending">>}) end) end),
    self() ! tick,
    {reply, Reply, S};
handle_call(_, _From, S) -> {reply, {error, bad_request}, S}.
handle_cast(wake, S) ->
    %% Coalesce wakeups into one queued tick. Existing periodic timer is cancelled.
    cancel(maps:get(timer, S, undefined)),
    flush_ticks(),
    self() ! tick,
    {noreply, S#{timer => undefined}};
handle_cast(_, S) -> {noreply, S}.
handle_info(tick, S) ->
    cancel(maps:get(timer, S, undefined)),
    flush_ticks(),
    _ = safe(fun cycle/0),
    Ref = erlang:send_after(damage_jabber:get(sync_interval_ms, 15000), self(), tick),
    {noreply, S#{timer => Ref}};
handle_info(_, S) -> {noreply, S}.
terminate(_, _) -> ok.
code_change(_, S, _) -> {ok, S}.
format_status(Status) -> maps:without([message, log, reason], Status#{state => redacted}).
cancel(undefined) -> ok;
cancel(Ref) -> erlang:cancel_timer(Ref), ok.
flush_ticks() -> receive tick -> flush_ticks() after 0 -> ok end.
safe(F) ->
    try {ok, F()} catch throw:{bridge_error, C} -> {error, C}; _:_ -> {error, sync_unavailable} end.

cycle() ->
    Chain = damage_jabber:get(chain_module, damage_jabber_chain),
    case damage_jabber:call(Chain, snapshot, []) of
        {ok, Snapshot} ->
            ok = damage_jabber:need(damage_jabber_store:update(fun(S) ->
                {ok, merge_snapshot(S, Snapshot)} end));
        _ -> ok %% Last snapshot expires; no missing-page deletion inference.
    end,
    Owners = damage_jabber:need(damage_jabber_store:read(fun(S) ->
        {ok, maps:keys(maps:get(accounts, S))} end)),
    lists:foreach(fun(O) ->
        case safe(fun() -> reconcile(O) end) of
            {ok, _} -> ok;
            {error, C} ->
                _ = update_account(O, fun(A) -> A#{sync_status => error_status(C),
                                                  last_error => atom_to_binary(C)} end),
                ok
        end
    end, Owners),
    sweep_sessions(),
    ok.
error_status(ownership_conflict) -> <<"ownership_conflict">>;
error_status(operator_banned) -> <<"operator_blocked">>;
error_status(operation_unknown) -> <<"operation_unknown">>;
error_status(_) -> <<"error">>.

merge_snapshot(S, #{accounts := New, checked_at := Checked} = Snapshot)
  when is_map(New), is_integer(Checked), Checked > 0 ->
    Old = maps:get(accounts, S),
    Orphans = maps:map(fun(O, A) ->
        case maps:is_key(O, New) of
            true -> A;
            false ->
                D = maps:get(desired, A),
                A#{desired := D#{revoked := true, owner_enabled := false},
                   orphaned => true, sync_status => <<"pending">>}
        end
    end, Old),
    Accounts = maps:fold(fun(O, D, Acc) ->
        A = maps:get(O, Old, #{sync_status => <<"pending">>, owned => false}),
        %% Never transplant a credential onto a different localpart after a reorg.
        case maps:get(desired, A, D) of
            #{localpart := Name} when Name =/= map_get(localpart, D) ->
                damage_jabber:fail(identity_conflict);
            _ -> ok
        end,
        Status = case maps:get(desired, A, undefined) =:= D of
            true -> maps:get(sync_status, A, <<"pending">>);
            false -> <<"pending">>
        end,
        Acc#{O => A#{desired => D, sync_status => Status, orphaned => false}}
    end, Orphans, New),
    S#{accounts := Accounts, snapshot := maps:without([accounts], Snapshot)}.

plan(A, IsFresh) ->
    case maps:is_key(inflight, A) of
        true -> quarantine;
        false ->
            case IsFresh andalso damage_jabber:allowed(maps:get(desired, A), xmpp) of
                true -> activate;
                false -> suspend
            end
    end.

reconcile(O) ->
    A0 = damage_jabber:account(O),
    Plan = plan(A0, maps:get(chain_fresh, A0)),
    case Plan of quarantine -> damage_jabber:fail(operation_unknown); _ -> ok end,
    D = maps:get(desired, A0),
    User = maps:get(localpart, D),
    Exists = read_ej(exists, [User]),
    case {Exists, Plan} of
        {false, suspend} ->
            set_status(O, <<"suspended">>, D);
        _ ->
            ensure_owned(O, User, Exists),
            A = damage_jabber:account(O),
            Ban = read_ej(ban_details, [User]),
            Reason = maps:get(ban_reason, A),
            case Plan of
                activate ->
                    check_ban(Ban, Reason),
                    Epoch = maps:get(auth_epoch, D),
                    case maps:get(applied_epoch, A, Epoch) =:= Epoch of
                        true -> ok;
                        false ->
                            revoke_owner_sessions(O),
                            ensure_ban(O, User, Ban, Reason),
                            verify_disconnected(O, User)
                    end,
                    BanNow = read_ej(ban_details, [User]),
                    check_ban(BanNow, Reason),
                    case maps:is_key(<<"reason">>, BanNow) of
                        true -> effect(O, unban, [User]);
                        false -> ok
                    end,
                    FinalBan = read_ej(ban_details, [User]),
                    true = map_size(FinalBan) =:= 0,
                    set_status(O, <<"ready">>, D);
                suspend ->
                    revoke_owner_sessions(O),
                    ensure_ban(O, User, Ban, Reason),
                    verify_disconnected(O, User),
                    set_status(O, <<"suspended">>, D)
            end
    end.

ensure_owned(O, User, Exists) ->
    A0 = damage_jabber:account(O),
    case {maps:find(credential, A0), Exists} of
        {error, true} -> damage_jabber:fail(ownership_conflict);
        {error, false} ->
            Credential = base64:encode(crypto:strong_rand_bytes(32)),
            Reason = <<"damagebdd-jabber:", (damage_jabber:id())/binary>>,
            ok = update_account(O, fun(A) -> A#{credential => Credential,
                                                ban_reason => Reason, owned => false} end);
        _ -> ok
    end,
    A1 = damage_jabber:account(O),
    Credential1 = maps:get(credential, A1),
    case Exists of false -> effect(O, register, [User, Credential1]); true -> ok end,
    case read_ej(password_matches, [User, Credential1]) of
        true -> update_account(O, fun(A) -> A#{owned => true} end);
        false -> damage_jabber:fail(ownership_conflict)
    end.
check_ban(Ban, Reason) ->
    case maps:get(<<"reason">>, Ban, undefined) of
        undefined when map_size(Ban) =:= 0 -> ok;
        Reason -> ok;
        _ -> damage_jabber:fail(operator_banned)
    end.
ensure_ban(O, User, Ban, Reason) ->
    case maps:get(<<"reason">>, Ban, undefined) of
        undefined when map_size(Ban) =:= 0 -> effect(O, ban, [User, Reason]);
        _ -> ok %% Preserve an independent moderator's ban, including its reason.
    end.
verify_disconnected(O, User) ->
    case read_ej(sessions, [User]) of
        [] -> ok;
        _ ->
            effect(O, kick, [User]),
            case read_ej(sessions, [User]) of
                [] -> ok;
                _ -> damage_jabber:fail(disconnection_pending)
            end
    end.
read_ej(F, Args) ->
    M = damage_jabber:get(ejabberd_module, damage_ejabberd),
    damage_jabber:need(damage_jabber:call(M, F, Args)).

effect(O, F, Args) ->
    ok = update_account(O, fun(A) ->
        case maps:is_key(inflight, A) of true -> damage_jabber:fail(operation_unknown); false -> ok end,
        A#{inflight => #{command => F, started_at => damage_jabber:now()},
           sync_status => <<"pending">>}
    end),
    M = damage_jabber:get(ejabberd_module, damage_ejabberd),
    case damage_jabber:call(M, F, Args) of
        ok -> clear_effect(O), ok;
        {ok, Value} -> clear_effect(O), Value;
        _ -> damage_jabber:fail(operation_unknown)
    end.
clear_effect(O) -> update_account(O, fun(A) -> maps:remove(inflight, A) end).
update_account(O, F) ->
    damage_jabber:need(damage_jabber_store:update(fun(S) ->
        As = maps:get(accounts, S),
        case maps:find(O, As) of
            {ok, A} -> {ok, S#{accounts := As#{O := F(A)}}};
            error -> damage_jabber:fail(not_found)
        end
    end)).
set_status(O, Status, D) ->
    update_account(O, fun(A) ->
        case maps:get(desired, A) =:= D of
            true -> maps:remove(last_error, A#{sync_status => Status,
                applied_revision => maps:get(revision, D), applied_epoch => maps:get(auth_epoch, D)});
            false -> A#{sync_status => <<"pending">>}
        end
    end).

assert_ready(O) ->
    A = damage_jabber:account(O),
    D = maps:get(desired, A),
    case maps:get(chain_fresh, A) of true -> ok; false -> damage_jabber:fail(chain_stale) end,
    case damage_jabber:allowed(D, xmpp) of true -> ok; false -> damage_jabber:fail(account_suspended) end,
    case maps:get(sync_status, A) =:= <<"ready">> andalso not maps:is_key(inflight, A) of
        true -> ok; false -> damage_jabber:fail(account_not_ready)
    end,
    case read_ej(ban_details, [maps:get(localpart, D)]) of
        B when map_size(B) =:= 0 -> D;
        _ -> damage_jabber:fail(operator_banned)
    end.

issue(O, Key0) ->
    D = assert_ready(O),
    Key = damage_jabber_registry:idempotency_key(Key0),
    Scope = {O, xmpp_session, Key},
    Claim = damage_jabber:need(damage_jabber_store:update(fun(S) ->
        Index = maps:get(idempotency, S),
        Sessions = maps:get(sessions, S),
        case maps:find(Scope, Index) of
            {ok, {session, ID}} ->
                {{ok, {existing, damage_jabber_registry:owned(O, ID, Sessions)}}, S};
            error ->
                Active = [X || #{owner := Owner, status := St} = X <- maps:values(Sessions),
                               Owner =:= O, St =/= <<"revoked">>],
                case length(Active) < 8 of true -> ok; false -> damage_jabber:fail(session_limit) end,
                ID = damage_jabber:id(),
                Session = #{id => ID, owner => O, status => <<"issuing">>,
                    expires_at => damage_jabber:now() + damage_jabber:get(session_ttl, 300),
                    epoch => maps:get(auth_epoch, D)},
                {{ok, {new, Session}}, S#{sessions := Sessions#{ID => Session},
                                          idempotency := Index#{Scope => {session, ID}}}}
        end
    end)),
    case Claim of
        {existing, Session} -> session_result(Session, D);
        {new, Session0} ->
            User = maps:get(localpart, D),
            Token = effect(O, issue_token, [User, damage_jabber:get(session_ttl, 300)]),
            Session = Session0#{token => Token, status := <<"active">>},
            put_session(Session),
            %% Minting a credential is not a policy change; restore observed readiness.
            set_status(O, <<"ready">>, D),
            _ = assert_ready(O),
            session_result(Session, D)
    end.
session_result(#{status := <<"active">>, token := Token, expires_at := Exp,
                 id := ID, epoch := Epoch}, D) ->
    case Exp > damage_jabber:now() andalso Epoch =:= maps:get(auth_epoch, D) of
        true -> #{session_id => ID, token => Token, expires_at => Exp,
                  jid => <<(maps:get(localpart, D))/binary, "@", (damage_jabber:get(domain, <<>>))/binary>>,
                  websocket_url => damage_jabber:get(websocket_url, <<>>),
                  mechanism => <<"X-OAUTH2">>};
        false -> damage_jabber:fail(session_expired)
    end;
session_result(_, _) -> damage_jabber:fail(operation_pending).
put_session(Session) ->
    ID = maps:get(id, Session),
    damage_jabber:need(damage_jabber_store:update(fun(S) ->
        {ok, S#{sessions := (maps:get(sessions, S))#{ID := Session}}}
    end)).
revoke_owner_sessions(O) ->
    Sessions = damage_jabber:need(damage_jabber_store:read(fun(S) ->
        {ok, [X || #{owner := Owner, status := St} = X <- maps:values(maps:get(sessions, S)),
                    Owner =:= O, St =/= <<"revoked">>]}
    end)),
    lists:foreach(fun(X) -> revoke_one(O, maps:get(id, X)) end, Sessions).
revoke_one(O, ID) ->
    Session = damage_jabber:need(damage_jabber_store:read(fun(S) ->
        {ok, damage_jabber_registry:owned(O, ID, maps:get(sessions, S))} end)),
    A = damage_jabber:account(O),
    User = maps:get(localpart, maps:get(desired, A)),
    case maps:get(status, Session) of
        <<"revoked">> -> ok;
        _ ->
            case maps:find(token, Session) of
                {ok, Token} -> effect(O, revoke_token, [Token]);
                error -> ok %% Issuance interrupted before any credential was delivered.
            end,
            effect(O, kick, [User]),
            verify_disconnected(O, User),
            put_session(maps:remove(token, Session#{status := <<"revoked">>}))
    end.
sweep_sessions() ->
    Now = damage_jabber:now(),
    Expired = damage_jabber:need(damage_jabber_store:read(fun(S) ->
        {ok, [X || #{expires_at := Exp, status := St} = X <- maps:values(maps:get(sessions, S)),
                    Exp =< Now, St =/= <<"revoked">>]}
    end)),
    lists:foreach(fun(#{owner := O, id := ID}) -> _ = safe(fun() -> revoke_one(O, ID) end) end, Expired).
