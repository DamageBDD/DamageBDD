-module(erm_work_ecai_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

main_only_test() ->
    Head = binary:copy(<<"e">>, 40),
    P = #{head => Head, branch => <<"main">>, working_root => <<"/checkout">>,
          allowed_branches => [<<"main">>]},
    ?assertEqual({ok, <<"/checkout">>}, erm_work_ecai:check_main(Head, {ok, P})),
    ?assertMatch({error, _}, erm_work_ecai:check_main(<<"eeeeeee">>, {ok, P})),
    ?assertMatch({error, _}, erm_work_ecai:check_main(Head, {ok, P#{branch => <<"develop">>}})),
    ?assertMatch({error, _}, erm_work_ecai:check_main(Head, {ok, P#{allowed_branches => []}})),
    ?assertEqual({error, dirty_worktree}, erm_work_ecai:check_main(Head, {error, dirty_worktree})).

learner_projection_test() ->
    L = #{phase => rate_limited, ready => false, total => 20, completed => 12,
          queued => 8, inflight_count => 0, failed_count => 0,
          last_error => <<"private receipt">>, runtime_policy => #{}, source_commit => undefined},
    View = erm_work_ecai:learner(L),
    ?assertEqual((maps:without([last_error, runtime_policy], L))#{
                      phase := <<"rate_limited">>, source_commit := null}, View).

graph_projection_test() ->
    Graph = ecai_code_graph:build([
        #{module => erm_panel, source => <<"private code">>,
          remote_calls => [#{module => erm_clock}, #{module => external}]},
        #{module => erm_clock, remote_calls => [#{module => erm_timer}]},
        #{module => erm_timer}
    ]),
    [Clock, Panel, Timer] = erm_work_ecai:graph(erm, Graph),
    ?assertEqual(#{app => erm, module => <<"erm_panel">>, related => [<<"erm_clock">>]}, Panel),
    ?assertEqual([<<"erm_panel">>, <<"erm_timer">>], maps:get(related, Clock)),
    ?assertEqual([<<"erm_clock">>], maps:get(related, Timer)).

private_queue_fields_test() ->
    Fp = binary:copy(<<"a">>, 64),
    Ver = binary:copy(<<"b">>, 64),
    Finding = #{<<"severity">> => <<"high">>, <<"fingerprint">> => Fp, <<"status">> => <<"open">>,
                <<"evidence">> => <<"secret evidence">>, <<"title">> => <<"secret title">>},
    Row = #{application => erm, module => erm_panel, patch => <<"secret patch">>,
            fingerprint => Fp, finding_version => Ver, status => retry_wait, finding => Finding},
    Repair = erm_work_ecai:repair(Row),
    Job = erm_work_ecai:integration(#{job_id => Fp, status => broken,
             patches => [Row, Row#{module => erm_timer}, Row], error => <<"secret logs">>}),
    Report = #{<<"module">> => <<"erm_panel">>, <<"findings">> => [
        Finding, Finding#{<<"status">> => <<"resolved">>}]},
    [incomplete, Open] = erm_work_ecai:findings(erm, [#{<<"last_scan_error">> => <<"secret">>}, Report]),
    ?assertEqual(#{app => erm, module => <<"erm_panel">>, id => Fp,
                   severity => <<"high">>, status => <<"open">>}, Open),
    ?assertMatch(#{fingerprint := Fp, version := Ver, status := <<"retry_wait">>}, Repair),
    ?assertMatch(#{id := Fp, targets := [_, _]}, Job),
    Json = iolist_to_binary(json:encode([Repair, Job, Open])),
    ?assertEqual(nomatch, binary:match(Json, <<"secret">>)).

private_destination_test() ->
    Dir = filename:join("/tmp", "erm-work-test-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    Path = filename:join(Dir, "ecai.json"),
    View = #{producer => erm_work_ecai, schema => 1},
    ok = file:make_dir(Dir),
    try
        ok = file:change_mode(Dir, 8#755),
        ?assertMatch({error, _}, erm_work_ecai:publish(Path, View)),
        ok = file:change_mode(Dir, 8#700),
        ok = erm_work_ecai:publish(Path, View),
        ok = erm_work_ecai:publish(Path, View#{created_at => 10}),
        {ok, #file_info{mode = M}} = file:read_file_info(Path),
        ?assertEqual(8#600, M band 8#777),
        {ok, Bytes} = file:read_file(Path),
        ?assertMatch(#{<<"created_at">> := 10}, json:decode(Bytes)),
        ok = file:write_file(Path, <<"{}">>),
        ?assertMatch({error, _}, erm_work_ecai:publish(Path, View)),
        ok = file:make_symlink(Path, Path ++ ".json"),
        ?assertMatch({error, _}, erm_work_ecai:publish(Path ++ ".json", View)),
        ?assertEqual({ok, <<"{}">>}, file:read_file(Path))
    after file:del_dir_r(Dir) end.
