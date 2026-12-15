-module(erm_games_runner_tests).
-include_lib("eunit/include/eunit.hrl").

argv_and_working_directory_are_literal_test()->with_dir(fun(D)->
    Exe=script(D,"game with spaces",0),
    A=["a b","; touch never-created","$(touch never-created)","`touch never-created`",""],
    L=#{backend=>native,executable=>Exe,cwd=>D,args=>A,env=>[{"ERM_GAME_TEST","value with spaces"}]},
    {ok,P}=erm_games_runner:plan(L,#{home=>D}),
    ?assertEqual(A,maps:get(args,P)),
    Token=make_ref(),{_,Mon}=erm_games_runner:start(self(),Token,P),
    receive {game_started,Token,direct}->ok after 2000->error(start_timeout) end,
    receive {game_exited,Token,0,Output}->
        ?assertEqual(unicode:characters_to_binary([D,"\n",[[V,"\n"]||V<-A],"value with spaces\n"]),Output)
    after 2000->error(exit_timeout) end,
    erlang:demonitor(Mon,[flush]),
    ?assertNot(filelib:is_regular(filename:join(D,"never-created")))
end).

steam_plan_requires_numeric_id_test()->with_dir(fun(D)->
    Exe=script(D,"steam",0),
    {ok,P}=erm_games_runner:plan(#{backend=>steam,runner=>Exe,app_id=>"581320",args=>["-windowed"]},#{home=>D}),
    ?assertEqual(["-silent","-applaunch","581320","-windowed"],maps:get(args,P)),
    ?assertEqual(handoff,maps:get(tracking,P)),
    ?assertEqual({error,invalid_app_id},erm_games_runner:plan(#{backend=>steam,runner=>Exe,app_id=>"123;bad"},#{home=>D}))
end).

heroic_url_uses_encoded_real_id_test()->with_dir(fun(D)->
    Exe=script(D,"heroic",0),
    {ok,P}=erm_games_runner:plan(#{backend=>heroic,runner=>Exe,app_id=>"Epic & ID/123",store=>gog},#{home=>D}),
    ?assertEqual(["heroic://launch?appName=Epic%20%26%20ID%2F123&runner=gog"],maps:get(args,P)),
    ?assertEqual(handoff,maps:get(tracking,P))
end).

umu_does_not_invent_game_fix_identifier_test()->with_dir(fun(D)->
    Exe=script(D,"umu-run",0),Game=filename:join(D,"Game.exe"),ok=file:write_file(Game,<<>>),
    {ok,P}=erm_games_runner:plan(#{backend=>umu,runner=>Exe,executable=>Game},#{home=>D,id=><<"beamng">>,data_dir=>D}),
    ?assertEqual([Game],maps:get(args,P)),
    ?assertEqual(filename:join([D,"prefixes","beamng"]),proplists:get_value("WINEPREFIX",maps:get(env,P))),
    ?assertEqual("GE-Proton",proplists:get_value("PROTONPATH",maps:get(env,P))),
    ?assertEqual(undefined,proplists:get_value("GAMEID",maps:get(env,P))),
    ?assertNot(filelib:is_dir(filename:join(D,"prefixes")))
end).

invalid_data_cannot_reach_port_test()->
    ?assertMatch({error,_},erm_games_runner:normalize(#{backend=>"unknown_new_atom_zz"})),
    ?assertMatch({error,_},erm_games_runner:normalize(#{executable=><<"/bin/true",0,"oops">>})),
    ?assertMatch({error,_},erm_games_runner:normalize(#{args=>"not an argv array"})),
    ?assertMatch({error,_},erm_games_runner:normalize(#{env=>[{"KEY=bad","x"}]})),
    ?assertMatch({error,_},erm_games_runner:normalize(#{shell=>"echo anything"})).

unknown_backend_names_do_not_create_atoms_test()->
    _=erm_games_runner:normalize(#{backend=><<"warmup">>}),
    N=erlang:system_info(atom_count),
    [erm_games_runner:normalize(#{backend=><<"never_backend_",(integer_to_binary(I))/binary>>})||I<-lists:seq(1,1000)],
    ?assertEqual(N,erlang:system_info(atom_count)).

missing_executable_and_workdir_are_actionable_test()->with_dir(fun(D)->
    ?assertMatch({error,{missing_executable,_}},erm_games_runner:plan(#{executable=>filename:join(D,"missing")},#{home=>D})),
    E=script(D,"game",0),
    ?assertMatch({error,{missing_directory,_}},erm_games_runner:plan(#{executable=>E,cwd=>filename:join(D,"gone")},#{home=>D}))
end).

flatpak_plan_is_an_argument_vector_test()->with_dir(fun(D)->
    E=script(D,"flatpak",0),
    {ok,P}=erm_games_runner:plan(#{backend=>steam,runner=>E,flatpak_id=>"com.valvesoftware.Steam",app_id=>"730"},#{home=>D}),
    ?assertEqual(["run","com.valvesoftware.Steam","-silent","-applaunch","730"],maps:get(args,P)),
    ?assertMatch({error,invalid_flatpak_id},erm_games_runner:plan(#{backend=>steam,runner=>E,flatpak_id=>"--command=bad",app_id=>"730"},#{home=>D}))
end).

script(D,N,Exit)->
    P=filename:join(D,N),
    ok=file:write_file(P,["#!/bin/sh\nprintf '%s\\n' \"$PWD\" \"$@\" \"$ERM_GAME_TEST\"\nexit ",integer_to_list(Exit),"\n"]),
    ok=file:change_mode(P,8#700),P.
with_dir(F)->
    D=filename:join("/tmp","erm-games-runner-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(D),try F(D) after file:del_dir_r(D) end.
