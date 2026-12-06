%% DamageBDD step/6 adapter. Only the four packaged fixture IDs are accepted.
%% Discovery uses Damage's existing steps_* module discovery; no catch-all step.
-module(steps_ecai_flow).
-export([step/6]).
step(_Config, _Context, documentation, _Line, ["the ECAI Flow fixture", _Id], _Body) ->
    "GIVEN: load one of the four packaged ECAI Flow sandbox fixtures";
step(_Config, _Context, documentation, _Line, ["I replay the ECAI Flow fixture"], _Body) ->
    "WHEN: evaluate fixed baseline and candidate examples without external execution";
step(_Config, _Context, documentation, _Line, ["the ECAI Flow baseline exposes a failure"], _Body) ->
    "THEN: assert at least one baseline example fails";
step(_Config, _Context, documentation, _Line, ["the ECAI Flow candidate passes its bounded checks"], _Body) ->
    "THEN: assert all packaged candidate examples pass; no general correctness claim";
step(_Config, Context, _Keyword, _Line, ["the ECAI Flow fixture", Id0], _Body) ->
    Id = unicode:characters_to_binary(Id0),
    {_Index, Bundles} = ecai_flow_fixture:load(),
    case maps:find(Id, Bundles) of
        {ok, B} -> Context#{ecai_flow_bundle => B};
        error -> Context#{fail => <<"Unknown ECAI Flow fixture">>}
    end;
step(_Config, Context, _Keyword, _Line, ["I replay the ECAI Flow fixture"], _Body) ->
    case maps:find(ecai_flow_bundle, Context) of
        {ok, B} -> Context#{ecai_flow_run => ecai_flow_fixture:run(B)};
        error -> Context#{fail => <<"Load an ECAI Flow fixture first">>}
    end;
step(_Config, Context, _Keyword, _Line, ["the ECAI Flow baseline exposes a failure"], _Body) ->
    case maps:find(ecai_flow_run, Context) of
        {ok, #{<<"baseline_failed">> := N}} when N > 0 -> Context;
        _ -> Context#{fail => <<"Expected at least one baseline failure">>}
    end;
step(_Config, Context, _Keyword, _Line, ["the ECAI Flow candidate passes its bounded checks"], _Body) ->
    case maps:find(ecai_flow_run, Context) of
        {ok, #{<<"all_candidate_passed">> := true}} -> Context;
        _ -> Context#{fail => <<"Candidate did not pass its bounded checks">>}
    end.
