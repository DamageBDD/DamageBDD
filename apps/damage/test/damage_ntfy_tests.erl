-module(damage_ntfy_tests).
-include_lib("eunit/include/eunit.hrl").
-export([with_service/2,options/1,await/1]).

with_service(Overrides,Fun) ->
    undefined = whereis(damage_ntfy),
    {ok,_} = application:ensure_all_started(crypto),
    Old = application:get_env(damage,ntfy),
    C = maps:merge(#{enabled => true,cache_file => memory,watched_processes => [],
        health_probes => [],supervisor_notifications => false},Overrides),
    application:set_env(damage,ntfy,damage_ntfy_config:to_proplist(C)),
    try
        {ok,Pid} = damage_ntfy:start_link(), unlink(Pid), Fun()
    after
        case whereis(damage_ntfy) of undefined -> ok; P -> gen_server:stop(P) end,
        case Old of undefined -> application:unset_env(damage,ntfy); {ok,V} -> application:set_env(damage,ntfy,V) end,
        flush()
    end.
flush() -> receive {ntfy_message,_,_} -> flush(); {ntfy_close,_,_} -> flush() after 0 -> ok end.
options(Since) -> #{poll => true,since => Since,filter => #{}}.
poll(T) -> {ok,undefined,Es,_} = damage_ntfy:subscribe([T],options(all),<<"reader">>), Es.
pub(T,M) -> {ok,E} = damage_ntfy:publish(T,#{message => M}), E.
barrier() -> #{ready := true} = damage_ntfy:status(), ok.
await(F) -> await(F,100).
await(F,0) -> ?assert(F());
await(F,N) -> case F() of true -> ok; false -> timer:sleep(10), await(F,N-1) end.

priority_aliases_test() ->
    lists:foreach(fun({A,N}) -> ?assertEqual(N,damage_ntfy_protocol:priority(A)) end,
        [{<<"min">>,1},{<<"low">>,2},{<<"default">>,3},{<<"high">>,4},
         {<<"urgent">>,5},{<<"max">>,5},{<<"4">>,4},{3,3}]),
    ?assertEqual(invalid,damage_ntfy_protocol:priority(6)).

topic_validation_test() ->
    ?assert(damage_ntfy_protocol:valid_topic(<<"damage-system_1">>)),
    lists:foreach(fun(T) -> ?assertNot(damage_ntfy_protocol:valid_topic(T)) end,
        [<<>>,<<"a/b">>,<<"a,b">>,<<"../x">>,<<"v1">>,binary:copy(<<"a">>,65)]),
    ?assertEqual({ok,[<<"a">>,<<"b">>]},damage_ntfy_protocol:topics(<<"b,a,a">>,2)),
    ?assertMatch({error,_},damage_ntfy_protocol:topics(<<"a,b">>,1)).

message_validation_test() ->
    C = damage_ntfy_config:get(),
    {ok,E,true} = damage_ntfy_protocol:message(<<"test">>,#{message => <<"hello">>,
        title => <<"Health">>,priority => <<"high">>,tags => <<"warning,robot">>},C),
    ?assertEqual(4,maps:get(priority,E)),
    ?assertEqual([<<"warning">>,<<"robot">>],maps:get(tags,E)),
    ?assertMatch({error,_},damage_ntfy_protocol:message(<<"test">>,#{id => <<"forged">>},C)),
    ?assertMatch({error,_},damage_ntfy_protocol:message(<<"test">>,#{message => <<255>>},C)),
    ?assertMatch({error,_},damage_ntfy_protocol:message(<<"test">>,#{message => binary:copy(<<"x">>,4097)},C)),
    ?assertMatch({error,_},damage_ntfy_protocol:message(<<"test">>,#{delay => <<"1h">>},C)).

view_actions_only_test() ->
    C = damage_ntfy_config:get(), A = #{action => <<"view">>,label => <<"Status">>,url => <<"https://example.invalid/status">>},
    {ok,WithAction,true} = damage_ntfy_protocol:message(<<"test">>,#{actions => [A]},C),
    [WireAction] = maps:get(actions,WithAction),
    ?assertEqual(10,byte_size(maps:get(id,WireAction))),
    ?assertMatch({error,_},damage_ntfy_protocol:message(<<"test">>,#{actions => [A#{action := <<"http">>}]},C)),
    ?assertMatch({error,_},damage_ntfy_protocol:message(<<"test">>,#{click => <<"javascript:alert(1)">>},C)),
    ?assertMatch({error,_},damage_ntfy_protocol:message(<<"test">>,#{click => <<"https://user:secret@example.invalid/">>},C)).

since_options_test() ->
    ?assertEqual({ok,{time,940}},damage_ntfy_protocol:since(<<"1m">>,1000)),
    ?assertEqual({ok,{time,100}},damage_ntfy_protocol:since(<<"100">>,1000)),
    ?assertEqual({ok,{id,<<"Abcd1234efgh">>}},damage_ntfy_protocol:since(<<"Abcd1234efgh">>,1000)),
    ?assertMatch({error,_},damage_ntfy_protocol:since(<<"-1h">>,1000)),
    {ok,Poll} = damage_ntfy_protocol:options(#{<<"poll">> => <<"1">>},undefined,1000),
    ?assertEqual(all,maps:get(since,Poll)),
    {ok,Live} = damage_ntfy_protocol:options(#{},undefined,1000),
    ?assertEqual(none,maps:get(since,Live)).

frames_test() ->
    E = #{id => <<"Abcd1234efgh">>,time => 1000,event => <<"message">>,topic => <<"test">>,message => <<"one\ntwo">>},
    JSON = iolist_to_binary(damage_ntfy_protocol:frame(json,E)),
    ?assertEqual(2,length(binary:split(JSON,<<"\n">>,[global]))),
    SSE = iolist_to_binary(damage_ntfy_protocol:frame(sse,E)),
    ?assertMatch({0,_},binary:match(SSE,<<"id: Abcd1234efgh\ndata: ">>)),
    ?assertEqual(nomatch,binary:match(SSE,<<"event: message">>)),
    ?assertEqual(<<"one two\n">>,iolist_to_binary(damage_ntfy_protocol:frame(raw,E))).

publish_poll_test() -> with_service(#{},fun() ->
    E = pub(<<"a">>,<<"one">>), ?assertEqual(12,byte_size(maps:get(id,E))),
    ?assert(is_integer(maps:get(time,E))), ?assertEqual([E],poll(<<"a">>)),
    ?assertEqual([],poll(<<"b">>))
end).

same_second_id_cursor_test() -> with_service(#{},fun() ->
    A = pub(<<"a">>,<<"one">>), B = pub(<<"a">>,<<"two">>),
    {ok,_,Es,_} = damage_ntfy:subscribe([<<"a">>],options({id,maps:get(id,A)}),<<"r">>),
    ?assertEqual([B],Es)
end).

unknown_id_replays_retained_test() -> with_service(#{},fun() ->
    E = pub(<<"a">>,<<"one">>),
    {ok,_,Es,_} = damage_ntfy:subscribe([<<"a">>],options({id,<<"xxxxxxxxxxxx">>}),<<"r">>),
    ?assertEqual([E],Es)
end).

latest_is_per_topic_test() -> with_service(#{},fun() ->
    _ = pub(<<"a">>,<<"old">>), B = pub(<<"b">>,<<"b">>), A = pub(<<"a">>,<<"new">>),
    {ok,_,Es,_} = damage_ntfy:subscribe([<<"a">>,<<"b">>],options(latest),<<"r">>),
    ?assertEqual([B,A],Es)
end).

cache_limit_test() -> with_service(#{max_messages => 2},fun() ->
    _ = pub(<<"a">>,<<"one">>), B = pub(<<"a">>,<<"two">>), C = pub(<<"a">>,<<"three">>),
    ?assertEqual([B,C],poll(<<"a">>))
end).

no_cache_test() -> with_service(#{},fun() ->
    {ok,_,_,_} = damage_ntfy:subscribe([<<"a">>],(options(none))#{poll := false},<<"r">>),
    {ok,E} = damage_ntfy:publish(<<"a">>,#{message => <<"ephemeral">>,cache => false}),
    receive {ntfy_message,_,E} -> ok after 1000 -> error(no_delivery) end,
    ?assertEqual([],poll(<<"a">>))
end).

live_replay_order_test() -> with_service(#{},fun() ->
    A = pub(<<"a">>,<<"old">>),
    {ok,Ref,[A],_} = damage_ntfy:subscribe([<<"a">>],(options(all))#{poll := false},<<"r">>),
    B = pub(<<"a">>,<<"new">>),
    receive {ntfy_message,Ref,B} -> damage_ntfy:ack(Ref) after 1000 -> error(no_live_message) end,
    receive {ntfy_message,Ref,A} -> error(duplicated_replay) after 10 -> ok end,
    damage_ntfy:unsubscribe(Ref), barrier(),
    ?assertMatch(#{subscribers := 0},damage_ntfy:status())
end).

subscriber_limit_test() -> with_service(#{max_subscribers_per_subject => 1},fun() ->
    O = (options(none))#{poll := false},
    {ok,R,[],_} = damage_ntfy:subscribe([<<"a">>],O,<<"r">>),
    ?assertEqual({error,too_many_subscribers},damage_ntfy:subscribe([<<"b">>],O,<<"r">>)),
    damage_ntfy:unsubscribe(R), barrier(),
    ?assertMatch({ok,_,[],_},damage_ntfy:subscribe([<<"b">>],O,<<"r">>))
end).

subscriber_death_cleanup_test() -> with_service(#{},fun() ->
    Parent = self(), P = spawn(fun() ->
        {ok,_,_,_} = damage_ntfy:subscribe([<<"a">>],(options(none))#{poll := false},<<"r">>),
        Parent ! subscribed, receive stop -> ok end
    end),
    receive subscribed -> ok after 1000 -> error(no_subscription) end,
    P ! stop,
    await(fun() -> maps:get(subscribers,damage_ntfy:status()) =:= 0 end)
end).

slow_consumer_test() -> with_service(#{max_pending_per_subscriber => 1},fun() ->
    {ok,R,[],_} = damage_ntfy:subscribe([<<"a">>],(options(none))#{poll := false},<<"r">>),
    _ = pub(<<"a">>,<<"one">>), _ = pub(<<"a">>,<<"two">>),
    receive {ntfy_close,R,slow_consumer} -> ok after 1000 -> error(not_closed) end,
    ?assertMatch(#{subscribers := 0},damage_ntfy:status()),
    ?assertEqual(2,length(poll(<<"a">>)))
end).

bounded_admission_test() -> with_service(#{max_queue => 1},fun() ->
    P = whereis(damage_ntfy), ok = sys:suspend(P),
    try
        ?assertEqual(ok,damage_ntfy:emit(<<"a">>,#{message => <<"one">>},undefined)),
        ?assertEqual({error,overloaded},damage_ntfy:emit(<<"a">>,#{message => <<"two">>},undefined))
    after ok = sys:resume(P) end,
    await(fun() -> case damage_ntfy:status() of #{messages := 1} -> true; _ -> false end end)
end).

health_transitions_test() -> with_service(#{},fun() ->
    H = fun(S) -> ok = damage_ntfy:health(llm,<<"primary">>,S),barrier() end,
    H(healthy),H(healthy), ?assertEqual([],poll(<<"damage-llm">>)),
    H(down), ?assertEqual([],poll(<<"damage-llm">>)),
    H(down),H(down), ?assertEqual(1,length(poll(<<"damage-llm">>))),
    H(healthy),H(healthy), ?assertEqual(2,length(poll(<<"damage-llm">>))),
    H(down),H(down), ?assertEqual(3,length(poll(<<"damage-llm">>)))
end).

classification_test() ->
    ?assertEqual(down,damage_ntfy_events:classify({ok,#{healthy => false}})),
    ?assertEqual(unknown,damage_ntfy_events:classify({ok,#{models => []}})),
    ?assertEqual(healthy,damage_ntfy_events:classify(#{<<"status">> => <<"healthy">>})),
    ?assertEqual(unknown,damage_ntfy_events:classify(#{prompt => <<"not health">>})).

health_wrapper_preserves_semantics_test() ->
    ?assertEqual({ok,#{status => healthy}},damage_ntfy_events:check_llm(<<"test">>,fun() -> {ok,#{status => healthy}} end)),
    ?assertException(error,example,damage_ntfy_events:check_llm(<<"test">>,fun() -> error(example) end)).

event_deduplication_test() -> with_service(#{},fun() ->
    ok = damage_ntfy_events:system(schedule_failed,#{component => scheduler}),
    ok = damage_ntfy_events:system(schedule_failed,#{component => scheduler}),barrier(),
    ?assertEqual(1,length(poll(<<"damage-system">>)))
end).

account_notifications_are_opt_in_test() -> with_service(#{account_topics => #{<<"alice">> => <<"account-a">>}},fun() ->
    ok = damage_ntfy_events:account(<<"bob">>,<<"secret">>),barrier(),
    ?assertEqual([],poll(<<"account-a">>)),
    ok = damage_ntfy_events:account(<<"alice">>,#{password => <<"SECRET">>}),barrier(),
    [E] = poll(<<"account-a">>), ?assertEqual(nomatch,binary:match(jsx:encode(E),<<"SECRET">>))
end).

run_hook_skips_dry_run_and_raw_context_test() -> with_service(#{account_topics => #{<<"alice">> => <<"account-a">>}},fun() ->
    C = #{public_key => <<"alice">>,fail => <<"secret password">>,feature_title => <<"private prompt">>},
    ok = damage_ntfy_events:run([{dry_run,true}],C),barrier(), ?assertEqual([],poll(<<"account-a">>)),
    ok = damage_ntfy_events:run([],C),barrier(), [E] = poll(<<"account-a">>),
    ?assertEqual(4,maps:get(priority,E)),
    ?assertEqual(nomatch,binary:match(jsx:encode(E),<<"secret password">>)),
    ?assertEqual(nomatch,binary:match(jsx:encode(E),<<"private prompt">>))
end).

token_acl_and_expiry_test() -> with_service(#{},fun() ->
    #{token := T,sha256 := H} = damage_ntfy_auth:new_token(),
    Token = #{sha256 => H,subject => <<"phone">>,read => [<<"damage-system">>],write => [<<"damage-system">>]},
    C = (damage_ntfy_config:get())#{tokens := [Token]},
    {ok,P} = damage_ntfy_auth:device(T,C),
    ?assert(damage_ntfy_auth:authorize(P,[<<"damage-system">>],read)),
    ?assertNot(damage_ntfy_auth:authorize(P,[<<"damage-system">>,<<"other">>],read)),
    ?assertNot(damage_ntfy_auth:authorize(P,[<<"damage-system">>],write)),
    ?assertEqual({error,unauthorized},damage_ntfy_auth:device(T,C#{tokens := [Token#{expires => 1}]})),
    ?assertEqual({error,unauthorized},damage_ntfy_auth:device(T,C#{tokens := []}))
end).

filter_and_ttl_test() ->
    E = #{id => <<"Abcd1234efgh">>,time => 100,topic => <<"a">>,priority => 4,tags => [<<"x">>,<<"y">>]},
    ?assertEqual([E],damage_ntfy_protocol:select([{1,E}],[<<"a">>],all,#{priorities => [3,4],tags => [<<"x">>,<<"y">>]},110,60)),
    ?assertEqual([],damage_ntfy_protocol:select([{1,E}],[<<"a">>],all,#{tags => [<<"z">>]},110,60)),
    ?assertEqual([],damage_ntfy_protocol:select([{1,E}],[<<"a">>],all,#{},200,60)).

persistent_restart_test() ->
    Path = filename:join("/tmp","damage-ntfy-"++integer_to_list(erlang:unique_integer([positive]))++".dets"),
    try with_service(#{cache_file => Path},fun() ->
        E = pub(<<"a">>,<<"survives restart">>),
        ok = gen_server:stop(damage_ntfy),
        {ok,P} = damage_ntfy:start_link(),unlink(P),
        ?assertEqual([E],poll(<<"a">>))
    end) after _ = file:delete(Path) end.

expired_admission_lease_is_reclaimed_test() -> with_service(#{max_queue => 1},fun() ->
    %% Simulates a caller dying after taking its slot, before sending its request.
    Lease = {{slot,0},make_ref(),erlang:monotonic_time(millisecond)-1},
    true = ets:insert_new(damage_ntfy_admission,Lease),
    whereis(damage_ntfy) ! admission_sweep,
    await(fun() -> ets:lookup(damage_ntfy_admission,{slot,0}) =:= [] end),
    ?assertMatch(#{ready := true,queued := 0},damage_ntfy:status())
end).

explicit_binary_account_metadata_test() ->
    with_service(#{account_topics => #{<<"alice">> => <<"account-a">>}},fun() ->
        ok = damage_ntfy_events:account(<<"alice">>,#{ntfy => #{<<"title">> => <<"Chosen title">>,
            <<"message">> => <<"Chosen body">>}}),barrier(),
        [E] = poll(<<"account-a">>),
        ?assertEqual(<<"Chosen title">>,maps:get(title,E)),
        ?assertEqual(<<"Chosen body">>,maps:get(message,E))
    end).

bunker_hook_is_narrow_test() -> with_service(#{},fun() ->
    ok = damage_ntfy_events:bunker_rejected(client_not_authorized),barrier(),
    ?assertEqual([],poll(<<"damage-system">>)),
    ok = damage_ntfy_events:bunker_rejected(vault_sealed),barrier(),
    [E] = poll(<<"damage-system">>),?assertEqual(5,maps:get(priority,E))
end).

storage_failure_is_fail_closed_test() -> with_service(#{},fun() ->
    _ = sys:replace_state(damage_ntfy,fun(S) -> S#{db := ntfy_unopened_test_store} end),
    ?assertEqual({error,storage_unavailable},damage_ntfy:publish(<<"a">>,#{message => <<"no false ack">>})),
    ?assertMatch(#{ready := false,messages := 0},damage_ntfy:status()),
    ?assertEqual({error,unavailable},damage_ntfy:subscribe([<<"a">>],options(all),<<"r">>))
end).

supervisor_logger_redaction_test() -> with_service(#{},fun() ->
    Report = fun(Reason) -> #{msg => {report,#{label => {supervisor,child_terminated},
        report => [{supervisor,{local,damage_sup}},{reason,Reason},
            {offender,[{id,worker},{mfargs,{private_module,start,[<<"SECRET">>]}}]}]}}} end,
    ok = damage_ntfy_logger:log(Report(normal),#{}),barrier(),
    ?assertEqual([],poll(<<"damage-system">>)),
    ok = damage_ntfy_logger:log(Report({crash,<<"SECRET">>}),#{}),barrier(),
    [E] = poll(<<"damage-system">>),
    ?assertEqual(nomatch,binary:match(jsx:encode(E),<<"SECRET">>))
end).
