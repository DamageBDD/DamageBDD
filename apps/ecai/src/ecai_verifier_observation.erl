%% Classify the local patch worker's verifier reports for advisory learning.
%% Only the worker can supply the evidence. This is never a verification gate.
-module(ecai_verifier_observation).
-export([summarize/1]).

-spec summarize(term()) -> {ok, map()} | skip.
summarize(Repair) ->
    try classify(Repair)
    catch error:_ -> skip
    end.

classify(#{application := App, module := Mod, base_commit := Base, source_sha256 := Source,
           patch := Patch, patch_sha256 := SHA, patch_file := File, verifier_output := V} = R)
  when (App =:= damage orelse App =:= ecai orelse App =:= erm),
       is_atom(Mod), Mod =/= undefined, Mod =/= null, Mod =/= true, Mod =/= false,
       is_binary(Patch), byte_size(Patch) > 0, is_binary(File), byte_size(File) > 0,
       is_binary(Base), (byte_size(Base) =:= 40 orelse byte_size(Base) =:= 64),
       is_binary(Source), byte_size(Source) =:= 64 ->
    Base = binary:encode_hex(binary:decode_hex(Base), lowercase),
    SourceHex = binary:encode_hex(binary:decode_hex(Source), lowercase),
    SHA = hash(Patch),
    %% A stacked integration run could be failing in a different patch.
    %% Attribute only single-candidate runs to this module.
    #{base_commit := Base, candidate_patch_file := File, patch_files := [File],
      status := Status, steps := Steps, validation_warnings := Warnings, failure := Failure} = V,
    Status = worker_status(R),
    true = is_list(Steps) andalso is_list(Warnings),
    %% Never assign credit to a different diff or a pre-applied dependency.
    true = lists:all(fun(S) -> maps:get(patch_file, S, File) =:= File end, Steps),
    true = lists:all(fun valid_step/1, Steps),
    [#{step := worktree_add, result := #{ok := true}},
     #{step := patch_apply_check, patch_file := File} | _] = Steps,
    Kind = outcome(Status, Steps, Warnings, Failure),
    %% Replayed checkpoints and retries of identical candidate evidence
    %% get one vote, independent of logs, attempt count and local filenames.
    Id = hash(term_to_binary({ecai_verifier_observation, 1, App, Mod, Base,
                              SourceHex, SHA, Kind}, [deterministic])),
    {ok, #{application => App, module => Mod, base_commit => Base,
           source_sha256 => SourceHex, id => Id, kind => Kind}}.

hash(Bytes) -> binary:encode_hex(crypto:hash(sha256, Bytes), lowercase).

worker_status(#{status := validated, stage := terminal}) -> validated;
worker_status(#{status := failed, stage := terminal, failure_class := verification_failed,
                error := verification_failed}) -> failed;
worker_status(#{status := running, stage := awaiting_inference, attempt := Next,
                patch_sha256 := SHA, repair_retry := #{kind := verifier_rejected_patch,
                previous_attempt := Prior, failed_patch_sha256 := SHA}})
  when is_integer(Prior), Prior > 0, Next =:= Prior + 1 -> failed.

valid_step(#{step := Name, result := #{ok := true} = Result}) when is_atom(Name) ->
    maps:get(exit_status, Result, 0) =:= 0 andalso not maps:is_key(error, Result);
valid_step(#{step := Name, result := #{ok := false} = Result}) when is_atom(Name) ->
    maps:get(exit_status, Result, undefined) =/= 0;
valid_step(_) -> false.

outcome(validated, Steps, Warnings, undefined) ->
    [#{step := post_validation_integrity, result := #{ok := true}},
     #{step := final_diff_check, result := #{ok := true}} | _] = lists:reverse(Steps),
    Failures = [Name || #{step := Name, result := #{ok := false}} <- Steps],
    %% A reverse-checked, already-present patch may have a failed apply check.
    Checked = case Failures of
        [patch_apply_check | Rest] ->
            [_,_,#{step := patch_reverse_check, result := #{ok := true}},
                 #{step := patch_already_present, result := #{ok := true}} | _] = Steps,
            Rest;
        _ ->
            [_,_,#{step := patch_apply, result := #{ok := true}} | _] = Steps,
            Failures
    end,
    [post_apply_integrity, diff_check] =
        [N || #{step := N} <- Steps, N =:= post_apply_integrity orelse N =:= diff_check],
    WarningSteps = [R || #{step := baseline_validation_warning, result := R} <- Steps],
    case {Warnings, WarningSteps, Checked} of
        {[#{phase := Phase} = W], [#{ok := true, candidate_neutral := true,
                                     warning := W}], [Phase]} ->
            validated_with_warning;
        {[], [], []} ->
            [compile | More] = [command(N, R) || #{step := N, result := R} <- Steps,
                                                  N =:= compile orelse N =:= eunit],
            case More of
                [eunit] -> eunit_validated;
                [] -> validation_without_eunit
            end
    end;
outcome(failed, Steps, _, #{phase := Phase, result := Failure})
  when Phase =:= compile; Phase =:= eunit ->
    [Failure] = [R || #{step := N, result := R} <- Steps, N =:= Phase],
    #{ok := false} = Failure,
    case Failure of
        #{error := _} -> other_failed;
        #{exit_status := Code} when is_integer(Code), Code > 0 ->
            case command(Phase, Failure) of
                compile -> compile_failed;
                eunit ->
                    [#{ok := true} = C] = [R || #{step := compile, result := R} <- Steps],
                    compile = command(compile, C),
                    eunit_failed
            end
    end;
outcome(failed, Steps, _, #{phase := Phase}) when Phase =/= compile, Phase =/= eunit ->
    true = lists:any(fun
        (#{step := Name, result := #{ok := false}}) when Name =:= Phase -> true;
        (#{result := #{ok := false, failure := #{phase := P}}}) when P =:= Phase -> true;
        (_) -> false
    end, Steps),
    other_failed.

%% A user-defined command can be named eunit. Verify the actual built-in invocation.
command(Name, #{executable := <<"rebar3">>, args := [Arg]}) ->
    Arg = atom_to_binary(Name),
    Name.
