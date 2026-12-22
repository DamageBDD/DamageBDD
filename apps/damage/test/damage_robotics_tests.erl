-module(damage_robotics_tests).
-include_lib("eunit/include/eunit.hrl").
protocol_test()->
 ?assertEqual(20,byte_size(damage_apitor_protocol:auth(j))),
 ?assertEqual(<<85,170,3,6,1,3>>,damage_apitor_protocol:motor(1,1,3)),
 ?assertEqual(<<85,170,3,16,0,0>>,damage_apitor_protocol:stop()),
 ?assertEqual(<<85,170,4,4,6,0,0>>,damage_apitor_protocol:led(blue)),
 ?assertError(unsafe_motor,damage_apitor_protocol:motor(3,1,1)),
 ?assertError(unsupported_model,damage_apitor_protocol:auth(x)).
bounds_test()->
 [?assertEqual({error,unsafe_plan},damage_robotics_plan:validate(P)) ||
  P<-[[],[{motor,1,1,4,500}],[{motor,1,1,1,1001}],[{motor,3,1,1,500}],
      [{wait,-1}],lists:duplicate(17,stop),lists:duplicate(11,{motor,1,1,1,1000})]].
simulation_test()->
 P=[{led,blue},{motor,1,2,1,500}],
 {ok,R}=damage_robotics_plan:simulate(P),
 ?assertMatch(#{evidence:=simulated,physical_verified:=false,motors:=stopped,led:=blue,wheel_units:=#{1:=-500,2:=0}},R),
 {ok,G}=damage_robotics_plan:gherkin(P),
 ?assertNotEqual(nomatch,binary:match(G,<<"Given a simulated Apitor lab">>)).
calibration_test()->
 ?assertEqual({error,uncalibrated},damage_robotics_plan:calibration(#{model=>j})),
 ?assertEqual(ok,damage_robotics_plan:calibration(#{model=>j,left=>1,right=>2,left_forward=>2,right_forward=>1,observed=>true})).
telemetry_test()->
 ?assertMatch(#{kind:=sensor,low_power:=true},damage_apitor_protocol:notification(<<85,170,5,128,0,0,0,2>>)),
 ?assertMatch(#{kind:=unknown},damage_apitor_protocol:notification(<<85>>)).
bdd_test()->
 C=steps_apitor_lab:step(#{},#{},<<"Given">>,1,["a simulated Apitor lab"],[]),
 C1=steps_apitor_lab:step(#{},C,<<"When">>,2,["I set Apitor lights to","blue"],[]),
 C2=steps_apitor_lab:step(#{},C1,<<"Then">>,3,["the simulated Apitor motors are stopped"],[]),
 ?assertMatch(#{apitor_lab_result:=#{evidence:=simulated}},C2),
 ?assertMatch(#{fail:=_},steps_apitor_lab:step(#{},C,<<"When">>,2,["I set Apitor lights to","unsafe"],[])).
tokenizer_contract_test()->
 P=[{led,blue},{motor,1,2,3,500},{wait,500},stop],
 C=steps_apitor_lab:step(#{},#{},<<"Given">>,1,["a simulated Apitor lab"],[]),
 End=lists:foldl(fun(B,Acc)->
   "When "++Line=lists:flatten(damage_robotics_plan:step(B)),
   Parts=damage_step_tokenizer:tokenize(Line),
   steps_apitor_lab:step(#{},Acc,<<"When">>,2,Parts,[])
 end,C,P),
 ?assertEqual(P,maps:get(apitor_lab_plan,End)),
 ?assertNot(maps:is_key(fail,End)).
