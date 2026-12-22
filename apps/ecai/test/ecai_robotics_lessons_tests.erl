-module(ecai_robotics_lessons_tests).
-include_lib("eunit/include/eunit.hrl").
catalogue_test()->
 L=ecai_robotics_lessons:all(),
 ?assertEqual(10,length(L)),
 [?assertEqual(ok,damage_robotics_plan:validate(P))||{_,_,_,P}<-L],
 ?assertMatch({ok,_},ecai_robotics_lessons:prompt(traffic)),
 ?assertEqual({error,unknown_lesson},ecai_robotics_lessons:prompt(unknown)).
tutor_test()->
 ?assertEqual({error,not_approved},ecai_robotics_tutor:approved_explanation(traffic,#{},fun(_)->error(should_not_run) end)),
 ?assertMatch({ok,#{source:=offline_lesson}},ecai_robotics_tutor:explain(traffic)),
 ?assertMatch({ok,#{executable:=false}},ecai_robotics_tutor:approved_explanation(traffic,#{approved=>true},fun(P)-> ?assert(is_binary(P)),{ok,<<"Colours form a sequence.">>} end)).
