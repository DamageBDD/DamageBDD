-module(ecai_compute_meter_tests).
-include_lib("eunit/include/eunit.hrl").

metering_test_() ->
    {foreach, fun setup/0, fun cleanup/1,
        [fun(C) -> ?_test(replay_and_restart(C)) end,
         fun(C) -> ?_test(owner_isolation(C)) end,
         fun(C) -> ?_test(insufficient_funds(C)) end,
         fun(C) -> ?_test(uncertain_blocks(C)) end,
         fun(C) -> ?_test(concurrent_admission(C)) end,
         fun(C) -> ?_test(failure_is_charged(C)) end,
         fun(C) -> ?_test(worker_crash_blocks(C)) end,
         fun(C) -> ?_test(service_crash_blocks(C)) end,
         fun(C) -> ?_test(operator_closure(C)) end]}.

setup() ->
    T = ets:new(ecai_compute_meter_test_backend, [named_table, public, set]),
    ets:insert(T, [{calls, 0}, {<<"alice">>, 300}, {<<"bob">>, 300}]),
    Path = filename:join("/tmp", "ecai-compute-meter-test-" ++
        integer_to_list(erlang:unique_integer([positive, monotonic])) ++ ".dets"),
    Opts = #{path => Path, backend => ecai_compute_meter_test_backend, price_units => 100},
    {ok, Pid} = ecai_compute_meter:start_link(Opts), unlink(Pid),
    {Path, Opts}.
cleanup({Path, _}) ->
    case whereis(ecai_compute_meter) of undefined -> ok; P -> gen_server:stop(P) end,
    ets:delete(ecai_compute_meter_test_backend), file:delete(Path).
run(O, K, F) -> ecai_compute_meter:run(O, K, <<"fingerprint">>, F).
calls() -> ets:lookup_element(ecai_compute_meter_test_backend, calls, 2).

replay_and_restart({_Path, Opts}) ->
    {ok, answer, #{replayed := false, price_units := 100}} =
        run(<<"alice">>, <<"request-1">>, fun() -> answer end),
    gen_server:stop(ecai_compute_meter),
    {ok, Pid} = ecai_compute_meter:start_link(Opts), unlink(Pid),
    {ok, answer, #{replayed := true}} =
        run(<<"alice">>, <<"request-1">>, fun() -> error(must_not_run) end),
    ?assertEqual(1, calls()),
    ?assertEqual({error, idempotency_conflict},
        ecai_compute_meter:run(<<"alice">>, <<"request-1">>, <<"changed">>, fun() -> other end)).
owner_isolation(_) ->
    {ok, alice, _} = run(<<"alice">>, <<"same-key">>, fun() -> alice end),
    {ok, bob, _} = run(<<"bob">>, <<"same-key">>, fun() -> bob end),
    ?assertEqual(2, calls()),
    ?assertEqual(200, ets:lookup_element(ecai_compute_meter_test_backend, <<"alice">>, 2)),
    ?assertEqual(200, ets:lookup_element(ecai_compute_meter_test_backend, <<"bob">>, 2)).
insufficient_funds(_) ->
    ets:insert(ecai_compute_meter_test_backend, {<<"alice">>, 0}),
    ?assertEqual({error, insufficient_damage},
        run(<<"alice">>, <<"request-1">>, fun() -> error(must_not_dispatch) end)),
    ?assertEqual({error, insufficient_damage},
        run(<<"alice">>, <<"request-1">>, fun() -> error(must_not_dispatch) end)),
    ?assertEqual(1, calls()).
uncertain_blocks({_Path, Opts}) ->
    ets:insert(ecai_compute_meter_test_backend, {mode, uncertain}),
    ?assertEqual({error, compute_reconciliation_required},
        run(<<"alice">>, <<"request-1">>, fun() -> error(must_not_dispatch) end)),
    gen_server:stop(ecai_compute_meter),
    {ok, Pid} = ecai_compute_meter:start_link(Opts), unlink(Pid),
    ?assertEqual({error, compute_reconciliation_required},
        run(<<"alice">>, <<"request-2">>, fun() -> error(must_not_dispatch) end)),
    ?assertEqual(1, calls()),
    ?assertMatch(#{unresolved_count := 1}, ecai_compute_meter:public_status(<<"alice">>)).
concurrent_admission(_) ->
    Parent = self(),
    Caller = spawn(fun() -> Parent ! {answer, run(<<"alice">>, <<"request-1">>, fun() ->
        Parent ! {entered, self()}, receive continue -> answer end
    end)} end),
    Worker = receive {entered, W} -> W after 1000 -> error(no_worker) end,
    ?assertEqual({error, account_compute_busy},
        run(<<"alice">>, <<"request-2">>, fun() -> other end)),
    ?assertEqual({error, compute_request_in_progress},
        run(<<"alice">>, <<"request-1">>, fun() -> other end)),
    Worker ! continue,
    receive {answer, {ok, answer, _}} -> ok after 1000 -> exit(Caller, kill), error(no_answer) end,
    ?assertEqual(1, calls()).
failure_is_charged(_) ->
    {ok, {error, compute_execution_failed}, #{payment := _}} =
        run(<<"alice">>, <<"request-1">>, fun() -> error(#{api_key => secret}) end),
    {ok, {error, compute_execution_failed}, #{replayed := true}} =
        run(<<"alice">>, <<"request-1">>, fun() -> never end),
    ?assertEqual(1, calls()),
    ?assertEqual(200, ets:lookup_element(ecai_compute_meter_test_backend, <<"alice">>, 2)).
worker_crash_blocks(_) ->
    ets:insert(ecai_compute_meter_test_backend, {mode, crash}),
    ?assertEqual({error, compute_reconciliation_required},
        run(<<"alice">>, <<"request-1">>, fun() -> never end)),
    ?assert(is_pid(whereis(ecai_compute_meter))),
    ?assertEqual({error, compute_reconciliation_required},
        run(<<"alice">>, <<"request-2">>, fun() -> never end)).
service_crash_blocks({_Path, Opts}) ->
    Parent = self(),
    spawn(fun() -> try run(<<"alice">>, <<"request-1">>, fun() ->
        Parent ! {entered, self()}, receive continue -> answer end
    end) catch exit:_ -> ok end end),
    Worker = receive {entered, W} -> W after 1000 -> error(no_worker) end,
    WorkerRef = erlang:monitor(process, Worker),
    Meter = whereis(ecai_compute_meter), MeterRef = erlang:monitor(process, Meter),
    exit(Meter, kill),
    receive {'DOWN', MeterRef, process, Meter, _} -> ok after 1000 -> error(meter_alive) end,
    receive {'DOWN', WorkerRef, process, Worker, _} -> ok after 1000 -> error(worker_alive) end,
    {ok, Pid} = ecai_compute_meter:start_link(Opts), unlink(Pid),
    ?assertEqual({error, compute_reconciliation_required},
        run(<<"alice">>, <<"request-1">>, fun() -> never end)),
    ?assertEqual(1, calls()).

operator_closure(_) ->
    ets:insert(ecai_compute_meter_test_backend, {mode, uncertain}),
    ?assertEqual({error, compute_reconciliation_required},
        run(<<"alice">>, <<"r">>, fun() -> never end)),
    {ok, #{state := uncertain, possible_tx_hash := <<"th_test_unknown">>}} =
        ecai_compute_meter:receipt(<<"alice">>, <<"r">>),
    ?assertEqual({error, compute_receipt_not_found},
        ecai_compute_meter:receipt(<<"bob">>, <<"r">>)),
    {ok, Closed} = ecai_compute_meter:close_uncertain(<<"alice">>, <<"r">>, <<"Reviewed chain and dispatch">>),
    ?assertMatch(#{state := closed, possible_tx_hash := <<"th_test_unknown">>}, Closed),
    ?assertEqual({ok, Closed}, ecai_compute_meter:close_uncertain(<<"alice">>, <<"r">>, <<"Retry">>)),
    ?assertEqual({error, compute_request_closed}, run(<<"alice">>, <<"r">>, fun() -> never end)),
    ets:delete(ecai_compute_meter_test_backend, mode),
    {ok, next, _} = run(<<"alice">>, <<"next">>, fun() -> next end),
    ?assertEqual(2, calls()),
    ?assertMatch(#{unresolved_count := 0}, ecai_compute_meter:public_status(<<"alice">>)).

receipt_validation_test() ->
    Owner = <<"ak_owner">>, Contract = <<"ct_token">>, Hash = <<"th_receipt">>,
    Call = #{caller_id => Owner, contract_id => Contract, height => 2,
        caller_nonce => 1, return_type => <<"ok">>, return_value => {}},
    ?assertMatch({ok, #{tx_hash := Hash}},
        ecai_compute_damage:validate_receipt(Owner, Contract, Hash, Call)),
    ?assertMatch({uncertain, _},
        ecai_compute_damage:validate_receipt(Owner, Contract, Hash, Call#{height => 0})),
    ?assertMatch({uncertain, _},
        ecai_compute_damage:validate_receipt(Owner, Contract, Hash, Call#{caller_id => <<"ak_other">>})),
    ?assertEqual({error, damage_payment_reverted},
        ecai_compute_damage:validate_receipt(Owner, Contract, Hash, Call#{return_type => <<"revert">>})),
    ?assertMatch({uncertain, _}, ecai_compute_damage:validate_receipt(Owner, Contract, Hash,
        Call#{<<"caller_id">> => Owner})),
    ?assertMatch({uncertain, _}, ecai_compute_damage:validate_receipt(Owner, Contract,
        undefined, Call)).
