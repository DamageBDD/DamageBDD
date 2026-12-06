-module(damage_nsecbunker_handoff_freshness_tests).
-include_lib("eunit/include/eunit.hrl").

one_hour_boundary_test() ->
    E = evidence(),
    ?assertEqual(awaiting_acceptance, closure(E, 4600)),
    ?assertEqual(outstanding, closure(E, 4601)),
    ?assert(damage_nsecbunker_handoff:signing_fresh(E, <<"f">>, 4600)),
    ?assertNot(damage_nsecbunker_handoff:signing_fresh(E, <<"f">>, 4601)).

successful_progress_renews_without_rewriting_proof_test() ->
    E = evidence(), V = maps:get(verify, E),
    %% The work begins before expiry and completes after it.
    New = renew(E, healthy_at(E, 5000), health, 4500, 5000),
    ?assertEqual(V, maps:get(verify, New)),
    ?assertMatch(#{schema_version := 1, action := progress, status := passed,
        completed_at := 5000, valid_until := 8600, report_sha256 := <<"report">>,
        fingerprint := <<"f">>, sha256 := _}, maps:get(progress, New)),
    ?assertEqual(awaiting_acceptance, closure(New, 8600)),
    ?assertEqual(outstanding, closure(New, 8601)),
    Again = renew(New, healthy_at(New, 8700), health, 8500, 8700),
    ?assertEqual(V, maps:get(verify, Again)),
    ?assertEqual(awaiting_acceptance, closure(Again, 12300)).

expired_evidence_is_not_resurrected_test() ->
    E = evidence(),
    New = renew(E, healthy_at(E, 5000), health, 4601, 5000),
    ?assertNot(maps:is_key(progress, New)),
    ?assertEqual(outstanding, closure(New, 5000)).

failed_actions_do_not_renew_test_() ->
    E = renew(evidence(), healthy_at(evidence(), 4000), health, 3900, 4000),
    [?_assertEqual(maps:get(progress, E), maps:get(progress,
        renew(E, (healthy_at(E, 6000))#{Action => #{status => failed, completed_at => 6000}},
            Action, 5900, 6000))) || Action <- [health, verify, pending, recovery, restart]].

non_actions_cannot_renew_test_() ->
    E = evidence(),
    [?_test(begin
        New = (healthy_at(E, 4000))#{Action => #{status => passed, completed_at => 4000}},
        ?assertEqual(New, renew(E, New, Action, 3900, 4000))
    end) || Action <- [status, copy, accept, progress]].

old_failed_signing_is_never_revived_test() ->
    E = evidence(), Bad = E#{verify => (maps:get(verify, E))#{status => failed}},
    New = renew(Bad, healthy_at(Bad, 2000), health, 1900, 2000),
    ?assertNot(maps:is_key(progress, New)),
    ?assertNot(damage_nsecbunker_handoff:signing_fresh(New, <<"f">>, 2000)).

fresh_signing_replaces_old_lease_test_() ->
    Old = evidence(),
    [?_test(begin
        R = (maps:get(verify, Old))#{completed_at => 10000, sha256 => <<"new-report">>,
            fingerprint => <<"new-runtime">>},
        H = (maps:get(health, Old))#{completed_at => 10000, fingerprint => <<"new-runtime">>},
        New = renew(Old, Old#{health => H, verify => R, Action => R}, Action, 9900, 10000),
        ?assertMatch(#{report_sha256 := <<"new-report">>, fingerprint := <<"new-runtime">>},
            maps:get(progress, New)),
        ?assert(damage_nsecbunker_handoff:signing_fresh(New, <<"new-runtime">>, 13600)),
        ?assertNot(damage_nsecbunker_handoff:signing_fresh(New, <<"new-runtime">>, 13601))
    end) || Action <- [verify, restart]].

changed_runtime_cannot_extend_old_signing_test() ->
    E = evidence(), H = (maps:get(health, E))#{completed_at => 4000, fingerprint => <<"changed">>},
    New = renew(E, E#{health => H}, health, 3900, 4000),
    ?assertNot(maps:is_key(progress, New)),
    ?assertEqual(outstanding, damage_nsecbunker_handoff:closure(New, undefined, <<"changed">>, 4000)).

lease_binding_and_dates_test_() ->
    E = renew(evidence(), healthy_at(evidence(), 4000), health, 3900, 4000),
    P = maps:get(progress, E),
    [?_assertNot(damage_nsecbunker_handoff:signing_fresh(E#{progress => Changed}, <<"f">>, 5000)) ||
        Changed <- [P#{status => failed}, P#{report_sha256 => <<"other-report">>},
            P#{fingerprint => <<"changed">>}, P#{action => health}, P#{schema_version => 2},
            P#{completed_at => 5001, valid_until => 8601},
            P#{completed_at => 999, valid_until => 4599}, P#{valid_until => 100000}]].

progress_never_refreshes_actual_health_or_maintenance_test() ->
    E = renew(evidence(), healthy_at(evidence(), 5000), health, 4500, 5000),
    ?assertEqual(outstanding, closure(E#{health => maps:get(health, evidence())}, 5000)),
    ?assertEqual(outstanding, closure(E#{pending => (maps:get(pending, E))#{completed_at => -100000}}, 5000)).

status_read_does_not_renew_test() ->
    E = renew(evidence(), healthy_at(evidence(), 5000), health, 4500, 5000),
    State = #{busy => false, evidence => E, acceptance => undefined},
    {reply, _, After} = damage_nsecbunker_handoff:handle_call(status, undefined, State),
    ?assertEqual(State, After).

failed_operation_with_healthy_controls_does_not_renew_test() ->
    completion_case(failed, false).

storage_failure_does_not_install_renewal_test() ->
    completion_case(passed, true).

completion_case(ResultStatus, StorageFailure) ->
    Now = erlang:system_time(second),
    Offset = Now - 4700,
    E0 = maps:map(fun(_, R) ->
        R#{completed_at => maps:get(completed_at, R) + Offset}
    end, evidence()),
    E = renew(E0, healthy_at(E0, Now - 600), health, Now - 700, Now - 600),
    Report = (maps:get(health, E))#{action => pending, status => ResultStatus,
        completed_at => Now, checks => [#{status => passed}]},
    Token = make_ref(),
    Worker = spawn(fun() -> receive stop -> ok end end),
    Monitor = erlang:monitor(process, Worker),
    Timer = erlang:send_after(60000, self(), unused_deadline),
    Job = #{token => Token, monitor => Monitor, timer => Timer, pid => Worker,
        action => pending, started_at => Now - 10},
    State = #{busy => true, evidence => E, acceptance => undefined, job => Job},
    Dir = filename:join("/tmp", "bunker-progress-completion-" ++
        integer_to_list(erlang:unique_integer([positive]))),
    Previous = application:get_env(damage, nsecbunker),
    application:set_env(damage, nsecbunker, #{state_dir => Dir}),
    try
        case StorageFailure of true -> ok = file:write_file(Dir, <<"block-directory">>); false -> ok end,
        {noreply, After} = damage_nsecbunker_handoff:handle_info({completed, Token, Report}, State),
        AfterEvidence = maps:get(evidence, After),
        ?assertEqual(maps:get(progress, E), maps:get(progress, AfterEvidence)),
        ?assertEqual(false, maps:get(busy, After)),
        case StorageFailure of
            true -> ?assertEqual(evidence_write_failed, maps:get(last_error, After));
            false -> ?assertEqual(passed, maps:get(status, maps:get(health, AfterEvidence)))
        end
    after
        Worker ! stop,
        erlang:cancel_timer(Timer), erlang:demonitor(Monitor, [flush]),
        case Previous of
            {ok, Value} -> application:set_env(damage, nsecbunker, Value);
            undefined -> application:unset_env(damage, nsecbunker)
        end,
        case StorageFailure of true -> file:delete(Dir); false -> file:del_dir_r(Dir) end
    end.

progress_has_independently_verifiable_hash_test() ->
    E = renew(evidence(), healthy_at(evidence(), 4000), health, 3900, 4000),
    P = maps:get(progress, E),
    Expected = binary:encode_hex(crypto:hash(sha256,
        damage_nsecbunker_handoff:canonical(maps:remove(sha256, P)))),
    ?assertEqual(string:lowercase(Expected), maps:get(sha256, P)),
    File = filename:join("/tmp", "bunker-progress-" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".json"),
    try
        ok = file:write_file(File, jsx:encode(#{evidence => #{progress => P}})),
        ?assertMatch({ok, #{reports_checked := 1}}, damage_nsecbunker_handoff:verify_export(File))
    after file:delete(File) end.

old_failure_reason_remains_visible_test_() ->
    E = evidence(),
    [?_test(begin
        Bad = E#{pending => #{status => failed, reason => Reason, completed_at => 1}},
        [Task] = [T || T <- damage_nsecbunker_handoff:closure_tasks(Bad, undefined, <<"f">>, 100000),
            maps:get(id, T) =:= version_promotion],
        ?assertEqual(Expected, maps:get(status, Task))
    end) || {Reason, Expected} <- [{aws_retrieval_failed, failed}, {prerequisites_failed, blocked}]].

closure(E, Now) -> damage_nsecbunker_handoff:closure(E, undefined, <<"f">>, Now).
renew(Old, New, Action, Started, Now) ->
    damage_nsecbunker_handoff:renew_progress(Old, New, Action, Started, Now).
healthy_at(E, At) -> E#{health => (maps:get(health, E))#{completed_at => At}}.
evidence() ->
    Base = #{status => passed, completed_at => 1000, fingerprint => <<"f">>, target => <<"t">>,
        runtime_instance => <<"runtime">>, active_secret_version => <<"new">>},
    #{health => Base,
      verify => Base#{sha256 => <<"report">>, exchanges => [#{status => passed}],
        policy_checks => [#{status => passed}, #{status => passed}]},
      restart => Base,
      pending => Base#{completed_at => 900, recovery => #{secret_provenance => #{
        baseline_version_id => <<"old">>, version_id => <<"new">>}}},
      recovery => Base#{started_at => 950, recovery => #{backup_restored => true,
        wrong_unlock_rejected => true, metadata_restore => #{restored => true},
        secret_provenance => #{version_id => <<"new">>}}}}.
