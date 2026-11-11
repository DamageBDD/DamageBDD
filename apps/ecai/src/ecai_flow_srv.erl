%% Volatile, bounded, public practice sessions. NO live review queue/merge/payment APIs.
-module(ecai_flow_srv).
-behaviour(gen_server).
-export([start_link/0, child_specs/0, enabled/0, request/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-define(TTL, 7200000).

enabled() -> application:get_env(ecai, flow_demo_enabled, true) =:= true.
child_specs() ->
    case enabled() of
        true -> [#{id => ?MODULE, start => {?MODULE, start_link, []}, restart => permanent,
                   shutdown => 5000, type => worker, modules => [?MODULE]}];
        false -> []
    end.
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
request(R) ->
    case enabled() of
        false -> {error, demo_disabled};
        true -> try gen_server:call(?MODULE, R, 5000) catch exit:_ -> {error, demo_unavailable} end
    end.
init([]) ->
    {Index, Bundles} = ecai_flow_fixture:load(),
    erlang:send_after(60000, self(), prune),
    {ok, #{index => Index, bundles => Bundles, sessions => #{}, admission => #{}}}.
handle_call(R, _From, S0) ->
    S = prune(S0),
    try dispatch(R, S) of
        {Data, Next} -> {reply, {ok, Data}, Next}
    catch throw:{flow_error, Why} -> {reply, {error, Why}, S} end.
handle_cast(_, S) -> {noreply, S}.
handle_info(prune, S) -> erlang:send_after(60000, self(), prune), {noreply, prune(S)};
handle_info(_, S) -> {noreply, S}.
terminate(_, _) -> ok.
code_change(_, S, _) -> {ok, S}.

prune(S) ->
    N = erlang:monotonic_time(millisecond),
    S#{sessions => maps:filter(fun(_, V) -> maps:get(expires, V) > N end, maps:get(sessions, S)),
       admission => maps:filter(fun(_, V) -> maps:get(until, V) > N end, maps:get(admission, S))}.

dispatch(catalog, S) -> {maps:get(index, S), S};
dispatch({bundle, Id}, S) -> {bundle(Id, S), S};
dispatch({create, Body, Peer}, S) ->
    exact(Body, [<<"budget">>]), Budget = maps:get(<<"budget">>, Body, 3),
    ensure(lists:member(Budget, [1, 3, 5]), invalid_budget),
    Sessions = maps:get(sessions, S), Admission = maps:get(admission, S),
    N = erlang:monotonic_time(millisecond),
    A = maps:get(Peer, Admission, #{count => 0, until => N + 60000}),
    ensure(maps:get(count, A) < 10, rate_limited),
    ensure(map_size(Admission) < 1024 orelse maps:is_key(Peer, Admission), rate_limited),
    ensure(map_size(Sessions) < 256, demo_capacity_full),
    Token = random_id(32), Hash = ecai_flow_fixture:sha256(Token),
    Session = #{id => random_id(16), budget => Budget, expires => N + ?TTL,
                expires_at => timestamp(erlang:system_time(second) + (?TTL div 1000)),
                receipts => [], runs => #{}, once => #{}, actions => #{}, run_count => 0},
    {(public(Session))#{<<"token">> => Token},
     S#{sessions => Sessions#{Hash => Session}, admission => Admission#{Peer => A#{count => maps:get(count, A) + 1}}}};
dispatch({session, Token}, S) -> {_, Session} = session(Token, S), {public(Session), S};
dispatch({receipt, Token, Id}, S) ->
    {_, Session} = session(Token, S),
    case [R || R <- maps:get(receipts, Session), maps:get(<<"receipt_id">>, R) =:= Id] of
        [R] -> {R, S}; [] -> fail(receipt_not_found)
    end;
dispatch({run, Token, Id, Body, Key}, S) ->
    exact(Body, [<<"bundle_sha256">>]),
    B = bundle(Id, S), check_bundle(B, Body),
    {Hash, Session} = session(Token, S),
    {Result, Next} = once(Session, Key, {run, Id, Body}, fun(Current) ->
        ensure(maps:get(run_count, Current) < 24, replay_limit),
        Evidence = (ecai_flow_fixture:run(B))#{<<"schema">> => <<"ecai.flow.run.v1">>,
            <<"run_id">> => random_id(16), <<"mission_id">> => Id,
            <<"bundle_sha256">> => maps:get(<<"bundle_sha256">>, B),
            <<"mode">> => <<"sandbox">>, <<"authority">> => <<"none">>,
            <<"engine">> => <<"erlang-fixed-fixture">>, <<"damage_bdd_executed">> => false,
            <<"created_at">> => timestamp()},
        Payload = iolist_to_binary(json:encode(Evidence)),
        Run = Evidence#{<<"payload_json">> => Payload, <<"run_sha256">> => ecai_flow_fixture:sha256(Payload)},
        Runs = maps:get(runs, Current),
        {Run, Current#{runs => Runs#{Id => Run}, run_count => maps:get(run_count, Current) + 1}}
    end),
    {Result, put_session(Hash, Next, S)};
dispatch({contribute, Token, Id, Body, Key}, S) ->
    exact(Body, [<<"kind">>, <<"bundle_sha256">>, <<"note">>, <<"scenario">>,
                 <<"run_id">>, <<"run_sha256">>, <<"acknowledge_scope">>]),
    B = bundle(Id, S), check_bundle(B, Body),
    Kind = maps:get(<<"kind">>, Body, undefined),
    ensure(lists:member(Kind, maps:get(<<"allowed_actions">>, B)), action_not_permitted),
    Note = maps:get(<<"note">>, Body, <<>>), ensure(valid_text(Note, 8, 2000), note_required),
    Scenario = scenario(Kind, Body),
    {Hash, Session} = session(Token, S),
    {Result, Next} = once(Session, Key, {contribute, Id, Body}, fun(Current) ->
        Receipts = maps:get(receipts, Current), Actions = maps:get(actions, Current),
        ensure(length(Receipts) < maps:get(budget, Current), session_complete),
        ensure(not maps:is_key({Id, Kind}, Actions), already_contributed),
        Run = maps:get(Id, maps:get(runs, Current), #{}),
        case Kind of
            <<"practice_approve">> ->
                ensure(maps:get(<<"acknowledge_scope">>, Body, false) =:= true, scope_acknowledgement_required),
                ensure(map_size(Run) > 0 andalso
                    maps:get(<<"run_id">>, Run, none) =:= maps:get(<<"run_id">>, Body, undefined) andalso
                    maps:get(<<"run_sha256">>, Run, none) =:= maps:get(<<"run_sha256">>, Body, undefined), fresh_run_required),
                ensure(maps:get(<<"all_candidate_passed">>, Run, false), checks_not_passed);
            _ -> ok
        end,
        Data = #{<<"schema">> => <<"ecai.flow.receipt.v1">>, <<"receipt_id">> => random_id(16),
            <<"session_id">> => maps:get(id, Current), <<"mission_id">> => Id,
            <<"mission">> => maps:get(<<"mission">>, B), <<"kind">> => Kind,
            <<"bundle_sha256">> => maps:get(<<"bundle_sha256">>, B),
            <<"run_id">> => maps:get(<<"run_id">>, Run, null),
            <<"run_sha256">> => maps:get(<<"run_sha256">>, Run, null),
            <<"note">> => string:trim(Note), <<"scenario">> => Scenario,
            <<"status">> => <<"recorded_for_practice">>, <<"mode">> => <<"sandbox">>,
            <<"authority">> => <<"none">>, <<"policy_version">> => maps:get(<<"policy_version">>, B),
            <<"created_at">> => timestamp(), <<"real_world_outcome">> => <<"not_measured">>,
            <<"signature">> => <<"none">>},
        Payload = iolist_to_binary(json:encode(Data)),
        Receipt = Data#{<<"payload_json">> => Payload, <<"receipt_sha256">> => ecai_flow_fixture:sha256(Payload)},
        Updated = Current#{receipts => Receipts ++ [Receipt], actions => Actions#{{Id, Kind} => true}},
        {#{<<"receipt">> => Receipt, <<"session">> => public(Updated)}, Updated}
    end),
    {Result, put_session(Hash, Next, S)};
dispatch(_, _) -> fail(invalid_request).

bundle(Id, S) -> case maps:find(Id, maps:get(bundles, S)) of {ok, B} -> B; error -> fail(mission_not_found) end.
check_bundle(B, Body) -> ensure(maps:get(<<"bundle_sha256">>, B) =:= maps:get(<<"bundle_sha256">>, Body, undefined), stale_bundle).
session(Token, S) ->
    ensure(is_binary(Token) andalso byte_size(Token) =:= 64, demo_session_required),
    Hash = ecai_flow_fixture:sha256(Token),
    case maps:find(Hash, maps:get(sessions, S)) of {ok, Session} -> {Hash, Session}; error -> fail(session_expired) end.
put_session(Hash, Session, S) -> Sessions = maps:get(sessions, S), S#{sessions => Sessions#{Hash => Session}}.
public(S) -> #{<<"session_id">> => maps:get(id, S), <<"mode">> => <<"sandbox">>, <<"authority">> => <<"none">>,
    <<"storage">> => <<"volatile">>, <<"budget">> => maps:get(budget, S),
    <<"contribution_count">> => length(maps:get(receipts, S)),
    <<"complete">> => length(maps:get(receipts, S)) >= maps:get(budget, S),
    <<"expires_at">> => maps:get(expires_at, S), <<"receipts">> => lists:reverse(maps:get(receipts, S))}.
once(S, Key, Fingerprint, Fun) ->
    ensure(is_binary(Key) andalso byte_size(Key) >= 16 andalso byte_size(Key) =< 128, idempotency_key_required),
    ensure(re:run(Key, <<"^[A-Za-z0-9_-]+$">>, [{capture, none}]) =:= match, idempotency_key_required),
    Once = maps:get(once, S),
    case maps:find(Key, Once) of
        {ok, {Fingerprint, Value}} -> {Value, S};
        {ok, _} -> fail(idempotency_conflict);
        error ->
            ensure(map_size(Once) < 80, session_action_limit),
            {Value, Updated} = Fun(S),
            {Value, Updated#{once => Once#{Key => {Fingerprint, Value}}}}
    end.
scenario(<<"propose_scenario">>, Body) ->
    V = maps:get(<<"scenario">>, Body, #{}), exact(V, [<<"given">>, <<"when">>, <<"then">>]),
    ensure(lists:all(fun(K) -> valid_text(maps:get(K, V, <<>>), 3, 500) end,
                     [<<"given">>, <<"when">>, <<"then">>]), scenario_required), V;
scenario(_, Body) -> ensure(not maps:is_key(<<"scenario">>, Body), unexpected_scenario), null.
valid_text(V, Min, Max) when is_binary(V) ->
    case unicode:characters_to_list(V) of
        L when is_list(L) -> length(string:trim(L)) >= Min andalso length(L) =< Max;
        _ -> false
    end;
valid_text(_, _, _) -> false.
exact(Body, Keys) when is_map(Body) -> ensure(lists:all(fun(K) -> lists:member(K, Keys) end, maps:keys(Body)), unexpected_fields);
exact(_, _) -> fail(unexpected_fields).
ensure(true, _) -> ok;
ensure(false, Why) -> fail(Why).
fail(Why) -> throw({flow_error, Why}).
random_id(N) -> string:lowercase(binary:encode_hex(crypto:strong_rand_bytes(N))).
timestamp() -> timestamp(erlang:system_time(second)).
timestamp(T) -> list_to_binary(calendar:system_time_to_rfc3339(T, [{unit, second}, {offset, "Z"}])).
