-module(damage_robotics_plan).
-export([validate/1,gherkin/1,step/1,simulate/1,calibration/1]).
validate(P) when is_list(P), length(P)>0,length(P)=<16 ->
    case lists:all(fun valid/1,P) andalso lists:sum([duration(B)||B<-P])=<10000 of
        true -> ok; false -> {error,unsafe_plan}
    end;
validate(_) -> {error,unsafe_plan}.
valid({led,C})-> lists:member(C,[off,red,yellow,green,blue]);
valid({motor,M,D,S,T})-> lists:member(M,[1,2]) andalso lists:member(D,[1,2])
    andalso is_integer(S) andalso S>=1 andalso S=<3
    andalso is_integer(T) andalso T>=500 andalso T=<1000;
valid({wait,T})->is_integer(T) andalso T>=500 andalso T=<2000;
valid(stop)->true;
valid(_)->false.
duration({motor,_,_,_,T})->T;
duration({wait,T})->T;
duration(_)->0.
calibration(#{model:=j,left:=L,right:=R,left_forward:=D1,right_forward:=D2,
              observed:=true}) when (L=:=1 orelse L=:=2), (R=:=1 orelse R=:=2), L=/=R,
                                   (D1=:=1 orelse D1=:=2),(D2=:=1 orelse D2=:=2) -> ok;
calibration(_)->{error,uncalibrated}.
step({led,C})->io_lib:format("When I set Apitor lights to \"~s\"",[atom_to_list(C)]);
step({motor,M,D,S,T})->io_lib:format("When I pulse Apitor motor ~B direction ~B speed ~B for ~B ms",[M,D,S,T]);
step({wait,T})->io_lib:format("When I wait in the robotics lab for ~B ms",[T]);
step(stop)->"When I stop Apitor motors".
gherkin(P)->
    case validate(P) of
        ok -> {ok,iolist_to_binary(["Feature: ECAI robotics experiment\n  Scenario: Simulate my blocks\n    Given a simulated Apitor lab\n",
               [["    ",step(B),"\n"]||B<-P],"    Then the simulated Apitor motors are stopped\n"])};
        E->E
    end.
simulate(P)->
    case validate(P) of
        ok -> {ok,#{evidence=>simulated,physical_verified=>false,
                    trace=>P++[stop],duration_ms=>lists:sum([duration(B)||B<-P]),
                    motors=>stopped,wheel_units=>lists:foldl(fun virtual_motor/2,#{1=>0,2=>0},P),led=>lists:foldl(fun({led,C},_)->C;(_,C)->C end,off,P)}};
        E->E
    end.
%% Arbitrary signed speed*time units, never distances or measured rotation.
virtual_motor({motor,M,D,S,T},Acc)->
    Sign=case D of 1->1;2->-1 end,
    maps:update_with(M,fun(V)->V+Sign*S*T end,Acc);
virtual_motor(_,Acc)->Acc.
