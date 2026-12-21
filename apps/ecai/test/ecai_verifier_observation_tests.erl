-module(ecai_verifier_observation_tests).
-include_lib("eunit/include/eunit.hrl").
-export([fixture/3]).

%% The worker binds its candidate, then adds one complete verifier result.
%% Native success records omit exit_status. A baseline warning can follow
%% an actual failed EUnit command even though the final status is validated.
fixture(Kind, Base, Source) ->
    Patch = <<"diff --git a/apps/erm/src/erm_tmux.erl b/apps/erm/src/erm_tmux.erl\n",
              "--- a/apps/erm/src/erm_tmux.erl\n+++ b/apps/erm/src/erm_tmux.erl\n",
              "@@ -1 +1 @@\n-old\n+new\n">>,
    File = <<"/private/repair.patch">>,
    Good = #{ok => true},
    Step = fun(Name) -> #{step => Name, result => Good} end,
    Start = [
        Step(worktree_add),
        (Step(patch_apply_check))#{patch_file => File, patch_index => 1},
        (Step(patch_apply))#{patch_file => File, patch_index => 1},
        Step(post_apply_integrity), Step(diff_check)
    ],
    End = [Step(final_diff_check), Step(post_validation_integrity)],
    Compile = command(compile, true),
    Eunit = command(eunit, true),
    Fail = fun(Name, Done) ->
        Bad = command(Name, false),
        {failed, Done ++ [Bad], [], #{phase => Name, result => maps:get(result, Bad)}}
    end,
    {Status, Steps, Warnings, Failure} = case Kind of
        compile_failed -> Fail(compile, Start);
        eunit_failed -> Fail(eunit, Start ++ [Compile]);
        other_failed -> Fail(ct, Start ++ [Compile, Eunit]);
        validation_without_eunit -> {validated, Start ++ [Compile] ++ End, [], undefined};
        eunit_validated -> {validated, Start ++ [Compile, Eunit] ++ End, [], undefined};
        validated_with_warning ->
            {failed, Failed, _, Warning} = Fail(eunit, Start ++ [Compile]),
            Neutral = #{ok => true, candidate_neutral => true},
            Compare = #{step => baseline_validation_compare, result => Neutral},
            Warn = #{step => baseline_validation_warning, result => Neutral#{warning => Warning}},
            {validated, Failed ++ [Compare, Warn] ++ End, [Warning], undefined}
    end,
    Verifier = #{status => Status, base_commit => Base, patch_files => [File],
        candidate_patch_file => File, patch_disposition => applied, steps => Steps,
        failure => Failure, validation_warnings => Warnings},
    R = #{application => erm, module => erm_tmux, base_commit => Base, source_sha256 => Source,
        patch => Patch, patch_file => File, patch_sha256 => hex(Patch), verifier_output => Verifier,
        attempt => 1, status => Status, stage => terminal},
    case Status of
        failed -> R#{failure_class => verification_failed, error => verification_failed};
        validated -> R
    end.

command(Name, Ok) ->
    Res = #{ok => Ok, executable => <<"rebar3">>, args => [atom_to_binary(Name)],
            output => <<"PRIVATE CONTENT">>},
    #{step => Name, result => case Ok of true -> Res; false -> Res#{exit_status => 1} end}.

hex(B) -> binary:encode_hex(crypto:hash(sha256, B), lowercase).
example(Kind) -> fixture(Kind, binary:copy(<<"ab">>, 20), hex(<<"source">>)).
observe(R) -> ecai_verifier_observation:summarize(R).
edit_verifier(#{verifier_output := V} = R, Change) -> R#{verifier_output := maps:merge(V,Change)}.

classifications_test_() ->
    [?_test(begin
        R = example(Kind),
        {ok, #{kind := Kind, application := erm, module := erm_tmux, id := Id,
               source_sha256 := Source, base_commit := Base} = O} = observe(R),
        ?assertEqual(6, map_size(O)),
        ?assertEqual(64, byte_size(Id)),
        ?assertEqual(Id, binary:encode_hex(binary:decode_hex(Id), lowercase)),
        ?assertEqual(maps:get(source_sha256, R), Source),
        ?assertEqual(maps:get(base_commit, R), Base),
        ?assertEqual(nomatch, binary:match(term_to_binary(O), <<"PRIVATE CONTENT">>))
    end) || Kind <- [compile_failed, eunit_failed, other_failed, validation_without_eunit,
                     validated_with_warning, eunit_validated]].

retry_replay_test() ->
    #{patch_sha256 := Hash} = R = example(eunit_failed),
    Retry = #{kind => verifier_rejected_patch, previous_attempt => 1, failed_patch_sha256 => Hash},
    Next = (maps:without([error, failure_class], R))#{status => running, stage => awaiting_inference,
                                                    attempt => 2, repair_retry => Retry},
    ?assertMatch({ok, #{kind := eunit_failed}}, observe(Next)),
    ?assertEqual(observe(R), observe(Next)),
    ?assertEqual(skip, observe(Next#{attempt := 3})),
    ?assertEqual(skip, observe(Next#{repair_retry := Retry#{failed_patch_sha256 := hex(<<"old">>)}})),
    ?assertEqual(skip, observe(Next#{stage := inference})),
    ?assertEqual(skip, observe(R#{error := {retry_exhausted, unrelated}})).

candidate_binding_test() ->
    R = example(eunit_validated),
    ?assertNotEqual(observe(R), observe(R#{module := erm_other})),
    ?assertNotEqual(observe(R), observe(example(eunit_failed))),
    ?assertEqual(observe(R), observe(R#{updated_at => 42, attempt => 9})),
    lists:foreach(fun(Input) -> ?assertEqual(skip, observe(Input)) end, [
        undefined, #{}, R#{module := undefined}, R#{application := undefined},
        R#{source_sha256 := <<"short">>}, R#{patch := <<"different">>},
        R#{patch := <<>>, patch_sha256 := hex(<<>>)}, R#{patch_file := <<"elsewhere">>},
        R#{status := proposed}, R#{stage := queued}, R#{base_commit := <<"HEAD">>},
        R#{verifier_output := #{status => verifier_error}}, edit_verifier(R, #{status => failed}),
        edit_verifier(R, #{candidate_patch_file => <<"elsewhere">>}),
        edit_verifier(R, #{patch_files => [<<"extra">>, maps:get(patch_file, R)]}),
        edit_verifier(R, #{base_commit => binary:copy(<<"1">>, 40)})
    ]).

step_consistency_test() ->
    #{verifier_output := #{steps := Steps}} = R = example(eunit_validated),
    Replace = fun(Result) ->
        edit_verifier(R, #{steps => [case S of
            #{step := eunit, result := Res} -> S#{result := maps:merge(Res, Result)};
            _ -> S
        end || S <- Steps]})
    end,
    lists:foreach(fun(Input) -> ?assertEqual(skip, observe(Input)) end, [
        edit_verifier(R, #{steps => []}), edit_verifier(R, #{steps => lists:reverse(Steps)}),
        edit_verifier(R, #{steps => lists:droplast(Steps)}),
        edit_verifier(R, #{validation_warnings => [#{}]}),
        edit_verifier(example(validated_with_warning), #{validation_warnings => []}),
        Replace(#{exit_status => 1}), Replace(#{ok => false}), Replace(#{args => [<<"help">>]}),
        Replace(#{error => timeout}),
        edit_verifier(example(eunit_failed), #{failure => #{phase => compile}}),
        edit_verifier(example(eunit_failed), #{steps => Steps})
    ]).

timeout_test() ->
    #{verifier_output := #{steps := Steps}} = R = example(eunit_failed),
    Timeout = #{ok => false, error => timeout},
    Updated = lists:droplast(Steps) ++ [#{step => eunit, result => Timeout}],
    Report = edit_verifier(R, #{steps => Updated, failure => #{phase => eunit, result => Timeout}}),
    ?assertMatch({ok, #{kind := other_failed}}, observe(Report)).
