-module(steps_apitor_lab).
-export([step/6]).
%% Only simulated BDD steps are registered; remote runners cannot actuate.
step(_,_,documentation,_,["a simulated Apitor lab"],_) -> "GIVEN: Start a local simulated Apitor plan.";
step(_,_,documentation,_,["I set Apitor lights to",_],_) -> "WHEN: Append a simulated colour command.";
step(_,_,documentation,_,["I pulse Apitor motor",_,"direction",_,"speed",_,"for",_,"ms"],_) -> "WHEN: Append a bounded simulated pulse.";
step(_,_,documentation,_,["I wait in the robotics lab for",_,"ms"],_) -> "WHEN: Append a bounded simulated wait.";
step(_,_,documentation,_,["I stop Apitor motors"],_) -> "WHEN: Append simulated stop.";
step(_,_,documentation,_,["the simulated Apitor motors are stopped"],_) -> "THEN: Evaluate the simulated plan with final stop.";
step(_,C,<<"Given">>,_,["a simulated Apitor lab"],_) ->
    maps:put(apitor_lab_plan,[],C);
step(_,C,<<"When">>,_,["I set Apitor lights to",Color],_) ->
    case color(Color) of undefined -> fail(C); A->push(C,{led,A}) end;
step(_,C,<<"When">>,_,["I pulse Apitor motor",M,"direction",D,"speed",S,"for",T,"ms"],_) ->
    try push(C,{motor,int(M),int(D),int(S),int(T)}) catch _:_ ->fail(C) end;
step(_,C,<<"When">>,_,["I wait in the robotics lab for",T,"ms"],_) ->
    try push(C,{wait,int(T)}) catch _:_ ->fail(C) end;
step(_,C,<<"When">>,_,["I stop Apitor motors"],_) ->push(C,stop);
step(_,C,<<"Then">>,_,["the simulated Apitor motors are stopped"],_) ->
    case damage_robotics_plan:simulate(maps:get(apitor_lab_plan,C,[])) of
        {ok,R}->C#{apitor_lab_result=>R}; _->fail(C)
    end.
int(X) when is_binary(X)->binary_to_integer(X);
int(X) when is_list(X)->list_to_integer(X).
color("off")->off; color("red")->red; color("yellow")->yellow; color("green")->green; color("blue")->blue;
color(B) when is_binary(B)->color(binary_to_list(B)); color(_)->undefined.
push(C,B)->
    case maps:find(apitor_lab_plan,C) of
        {ok,P}->P1=P++[B],case damage_robotics_plan:validate(P1) of ok->C#{apitor_lab_plan=>P1};_->fail(C) end;
        error->fail(C)
    end.
fail(C)->C#{fail=>"Invalid or unsafe simulated robotics plan"}.
