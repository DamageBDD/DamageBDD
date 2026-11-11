%% Fixed, bounded demonstrations. No submitted code, Gherkin, shell or network execution.
-module(ecai_flow_fixture).
-export([load/0, load/1, run/1, evaluate/3, sha256/1]).

load() -> load(filename:join(code:priv_dir(ecai), "static/flow")).
load(Dir) ->
    {ok, IndexBytes} = file:read_file(filename:join(Dir, "catalog.json")),
    Index = json:decode(IndexBytes),
    Bundles = lists:map(fun(Entry) ->
        Id = maps:get(<<"id">>, Entry),
        match = element(1, re:run(Id, <<"^[a-z0-9-]+$">>)),
        {ok, Bytes} = file:read_file(filename:join([Dir, "bundles", binary_to_list(Id) ++ ".json"])),
        Digest = sha256(Bytes),
        Digest = maps:get(<<"bundle_sha256">>, Entry),
        B = json:decode(Bytes),
        Id = maps:get(<<"id">>, B),
        <<"flow-fixture-v1">> = maps:get(<<"runner_version">>, B),
        {Id, B#{<<"bundle_sha256">> => Digest}}
    end, maps:get(<<"missions">>, Index)),
    {Index, maps:from_list(Bundles)}.

sha256(Data) -> string:lowercase(binary:encode_hex(crypto:hash(sha256, Data))).

run(B) ->
    Kind = maps:get(<<"fixture_kind">>, B),
    Checks = lists:map(fun(C) ->
        Input = maps:get(<<"input">>, C), Expected = maps:get(<<"expected">>, C),
        Base = evaluate(Kind, baseline, Input), Candidate = evaluate(Kind, candidate, Input),
        #{<<"id">> => maps:get(<<"id">>, C), <<"name">> => maps:get(<<"name">>, C),
          <<"input">> => Input, <<"expected">> => Expected,
          <<"baseline">> => Base, <<"candidate">> => Candidate,
          <<"baseline_pass">> => Base =:= Expected, <<"candidate_pass">> => Candidate =:= Expected}
    end, maps:get(<<"cases">>, B)),
    #{<<"runner_version">> => <<"flow-fixture-v1">>, <<"checks">> => Checks,
      <<"baseline_failed">> => length([C || C <- Checks, not maps:get(<<"baseline_pass">>, C)]),
      <<"candidate_passed">> => length([C || C <- Checks, maps:get(<<"candidate_pass">>, C)]),
      <<"total">> => length(Checks),
      <<"all_candidate_passed">> => lists:all(fun(C) -> maps:get(<<"candidate_pass">>, C) end, Checks)}.

evaluate(<<"payment">>, baseline, #{<<"requests">> := R, <<"amount">> := A}) -> length(R) * A;
evaluate(<<"payment">>, candidate, #{<<"requests">> := R, <<"amount">> := A}) -> length(lists:usort(R)) * A;
evaluate(<<"food">>, baseline, #{<<"lots">> := Lots}) -> [maps:get(<<"id">>, L) || L <- Lots];
evaluate(<<"food">>, candidate, #{<<"lots">> := Lots}) ->
    [maps:get(<<"id">>, L) || L <- Lots, not maps:get(<<"recalled">>, L), not maps:get(<<"expired">>, L)];
evaluate(<<"energy">>, baseline, #{<<"loads">> := Loads}) -> [maps:get(<<"proposed">>, L) || L <- Loads];
evaluate(<<"energy">>, candidate, #{<<"loads">> := Loads}) ->
    [case maps:get(<<"flexible">>, L) of true -> maps:get(<<"proposed">>, L); false -> maps:get(<<"at">>, L) end || L <- Loads];
evaluate(<<"logistics">>, baseline, #{<<"temperature_c">> := T}) -> decision(T =< 8);
evaluate(<<"logistics">>, candidate, #{<<"present">> := Present, <<"age_seconds">> := Age, <<"temperature_c">> := T}) ->
    decision(Present andalso Age >= 0 andalso Age =< 900 andalso T >= 2 andalso T =< 8).
decision(true) -> <<"accept">>;
decision(false) -> <<"quarantine">>.
