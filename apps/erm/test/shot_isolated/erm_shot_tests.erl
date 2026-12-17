-module(erm_shot_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_shot,[initial/4,key/3,press/2,release/2,preview/1]).

fresh() -> initial({0,0,1920,1080},none,{60,70,800,480},{8,8}).
drag(S,A,B) -> release(press(S,A),B).

crop_test() ->
    S = drag(fresh(),{600,500},{200,180}),
    ?assertMatch(#{area:={200,180,400,320}},S),
    ?assertMatch(#{area:={200,180,400,320}},drag(S,{6,9},{6,111})),
    ?assertMatch(#{area:={10,15,1910,1065}},drag(S,{10,15},{3000,3000})),
    ?assertMatch(#{area:=none},key(fresh(),$s,4)),
    ?assertEqual(cancel,key(S,16#ff1b,0)).

keyboard_test() ->
    S = key(fresh(),$w,0),
    ?assertMatch(#{area:={60,70,800,480}},S),
    S1 = key(key(S,16#ff51,1),16#ff54,4),
    ?assertMatch(#{area:={50,70,800,481}},S1),
    ?assertMatch(#{area:={0,0,1920,1080}},key(key(S1,$f,0),16#ff53,0)),
    ?assertMatch(#{area:={1024,0,896,1080}},key(S1#{monitor=>{1024,0,896,1080}},$m,0)),
    ?assertMatch({export,copy,_},key(S1,16#ff0d,0)),
    ?assertMatch({export,save,_},key(S1,$s,4)).

edge_blackout_test() ->
    S = key(key(fresh(),$w,0),$b,0),
    Drawn = drag(S,{1,20},{300,200}),
    ?assertMatch(#{marks:=[{blackout,_,{60,70,240,130}}]},Drawn),
    Moved = key(Drawn,16#ff51,1),
    ?assertEqual(maps:get(marks,Drawn),maps:get(marks,Moved)),
    Undone = key(Drawn,$z,4),
    ?assertMatch(#{marks:=[],redo:=[_]},Undone),
    ?assertEqual(Drawn,key(Undone,$z,5)),
    ?assertMatch(#{redo:=[]},drag(Undone,{80,90},{300,250})).

label_commit_test() ->
    S = press(key(key(fresh(),$f,0),$t,0),{50,60}),
    Edited = lists:foldl(fun(K,A) -> key(A,K,0) end,S,[$a,$b,16#ff08,$c]),
    ?assertMatch(#{marks:=[{label,_,{_,"ac|"}}]},preview(Edited)),
    ?assertMatch({export,copy,#{marks:=[{label,_,{_,"ac"}}]}},key(Edited,$c,4)),
    ?assertMatch(#{drag:=none,marks:=[{label,_,{_,"ac"}}]},key(Edited,16#ff0d,0)).
