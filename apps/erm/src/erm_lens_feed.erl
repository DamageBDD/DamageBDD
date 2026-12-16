%%% Verified, bounded event store. Remote terms must never crash the feed.
-module(erm_lens_feed).
-ifdef(TEST).
-export([rejected/2, health/2]).
-endif.
-behaviour(gen_server).
-include_lib("kernel/include/logger.hrl").
-export([start_link/1, ingest/1, snapshot/1, ids/0, targets/0, mute/1, follow/1, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link(C) -> gen_server:start_link({local, ?MODULE}, ?MODULE, C, []).
ingest(E) -> gen_server:call(?MODULE, {ingest, E}, 10000).
snapshot(Mode) -> gen_server:call(?MODULE, {snapshot, Mode}, 10000).
ids() -> gen_server:call(?MODULE, ids).
targets() -> gen_server:call(?MODULE, targets).
mute(P) -> gen_server:call(?MODULE, {mute, P}).
follow(P) -> gen_server:call(?MODULE, {follow, P}).
status() -> gen_server:call(?MODULE, status).

init(C) ->
    process_flag(trap_exit, true),
    Timer = erlang:start_timer(30000, self(), prune),
    {ok, #{
        model => erm_lens_model:new(C),
        rejected => 0,
        verified => 0,
        rejection_counts => #{},
        revision => 0,
        epoch => make_ref(),
        timer => Timer,
        last_rejection => undefined
    }}.

handle_call({ingest, E}, _, S) ->
    case erm_lens_nostr:verify(E) of
        ok ->
            M = erm_lens_model:insert(E, erlang:system_time(second), maps:get(model, S)),
            {reply, ok, changed(M, S#{verified => maps:get(verified, S, 0) + 1})};
        Error ->
            {reply, Error, rejected(Error, S)}
    end;
handle_call({snapshot, Mode}, _, S) when Mode =:= shorts; Mode =:= popular; Mode =:= newest; Mode =:= following ->
    S1 = prune(S),
    {reply, erm_lens_model:rank(maps:get(model, S1), Mode, erlang:system_time(second)), S1};
handle_call({snapshot, _}, _, S) ->
    {reply, {error, invalid_feed_mode}, S};
handle_call(ids, _, S) ->
    S1 = prune(S),
    {reply, lists:sublist(erm_lens_model:ids(maps:get(model, S1)), 200), S1};
handle_call(targets, _, S) ->
    S1 = prune(S),
    {reply, erm_lens_model:targets(maps:get(model, S1), erlang:system_time(second)), S1};
handle_call({mute, P}, _, S) ->
    preference(mute, muted, P, S);
handle_call({follow, P}, _, S) ->
    preference(follow, following, P, S);
handle_call(status, _, S) ->
    M = maps:get(model, S),
    Verifier = erm_lens_nostr:verifier_status(),
    {reply,
        #{
            events => erm_lens_model:size(M),
            bytes => maps:get(bytes, M, 0),
            max_store_bytes => maps:get(byte_limit, M, 67108864),
            rejected => maps:get(rejected, S),
            verified => maps:get(verified, S, 0),
            rejection_counts => maps:get(rejection_counts, S, #{}),
            verifier => Verifier,
            health => health(S, Verifier),
            revision => maps:get(revision, S),
            epoch => maps:get(epoch, S),
            last_rejection => maps:get(last_rejection, S)
        },
        S};
handle_call(_, _, S) ->
    {reply, {error, unsupported_call}, S}.

handle_cast(_, S) -> {noreply, S}.
handle_info({timeout, Ref, prune}, S = #{timer := Ref}) ->
    Timer = erlang:start_timer(30000, self(), prune),
    {noreply, prune(S#{timer := Timer})};
handle_info(_, S) ->
    {noreply, S}.
terminate(_, S) ->
    erlang:cancel_timer(maps:get(timer, S)),
    ok.
code_change(_, S, _) ->
    Timer =
        case maps:get(timer, S, undefined) of
            Ref when is_reference(Ref) -> Ref;
            _ -> erlang:start_timer(30000, self(), prune)
        end,
    {ok, S#{epoch => maps:get(epoch, S, make_ref()), timer => Timer,
        verified => maps:get(verified, S, 0),
        rejection_counts => maps:get(rejection_counts, S, #{})}}.

preference(Fun, Key, P, S) ->
    M = maps:get(model, S),
    Prefs = maps:get(Key, M),
    case {erm_lens_nostr:is_hex(P, 64), maps:is_key(P, Prefs), map_size(Prefs) < 4096} of
        {false, _, _} -> {reply, {error, invalid_pubkey}, S};
        {true, false, false} -> {reply, {error, preference_limit}, S};
        _ -> {reply, ok, changed(apply(erm_lens_model, Fun, [P, M]), S)}
    end.

prune(S) -> changed(erm_lens_model:prune(erlang:system_time(second), maps:get(model, S)), S).
changed(M, S) ->
    case M =:= maps:get(model, S) of
        true -> S;
        false -> S#{model := M, revision := maps:get(revision, S) + 1}
    end.

%% Keep only fixed local categories. Never retain a remote event, pubkey, URL,
%% stack trace, or an unbounded term as a counter key or diagnostic message.
rejected(Error, S) ->
    Reason = rejection_reason(Error),
    Counts = maps:get(rejection_counts, S, #{}),
    Count = maps:get(Reason, Counts, 0) + 1,
    %% Log the first failure and powers of two to reveal sustained failures
    %% without producing a warning for every bad network event.
    case Count band (Count - 1) of
        0 -> log_rejection(Reason, Count);
        _ -> ok
    end,
    S#{rejected := maps:get(rejected, S) + 1,
        rejection_counts => Counts#{Reason => Count}, last_rejection := {error, Reason}}.

rejection_reason({error, Reason}) when Reason =:= invalid_event;
    Reason =:= bad_event_id; Reason =:= bad_signature;
    Reason =:= schnorr_verifier_unavailable; Reason =:= schnorr_verifier_failed;
    Reason =:= verification_failed -> Reason;
rejection_reason(_) -> other.

log_rejection(Reason, Count) when Reason =:= schnorr_verifier_unavailable;
    Reason =:= schnorr_verifier_failed; Reason =:= verification_failed ->
    ?LOG_ERROR("ERM Lens verification blocked reason=~p count=~p; inspect erm_lens_feed:status()", [Reason, Count]);
log_rejection(Reason, Count) ->
    ?LOG_DEBUG("ERM Lens rejected event reason=~p count=~p", [Reason, Count]).

health(_S, #{available := false, reason := Reason}) ->
    #{state => verifier_unavailable, reason => Reason,
        message => <<"Video verification is unavailable on this installation.">>,
        action => <<"Restore the nostrlib_schnorr module with verify/3 in the ERM release, then refresh.">>};
health(S, _Verifier) ->
    Reason = rejection_reason(maps:get(last_rejection, S, undefined)),
    case {erm_lens_model:size(maps:get(model, S)), maps:get(rejected, S),
        maps:get(verified, S, 0), Reason} of
        {0, N, _, R} when N > 0,
            (R =:= schnorr_verifier_failed orelse R =:= verification_failed) ->
            #{state => verifier_failed, reason => R,
                message => <<"Video verification encountered a local error.">>,
                action => <<"Check Lens diagnostics and the Erlang log, repair the verifier, then refresh.">>};
        {0, N, 0, R} when N > 0 ->
            #{state => events_rejected, reason => R,
                message => <<"Relay events arrived, but none passed verification.">>,
                action => <<"Open diagnostics for rejection reasons, then refresh or try another relay.">>};
        _ -> #{state => ready, reason => undefined, message => <<>>, action => <<>>}
    end.
