-module(erm_games_tests).
-include_lib("eunit/include/eunit.hrl").

native_lifecycle_duplicate_prevention_and_persistence_test()->with_service(fun(D)->
    Exe=filename:join(D,"test game"),
    ok=file:write_file(Exe,<<"#!/bin/sh\nprintf 'ready\\n'\nsleep 0.2\nexit 0\n">>),ok=file:change_mode(Exe,8#700),
    {ok,Id}=erm_games:save_game(#{title=><<"Test game">>,launch=>#{backend=>native,executable=>Exe}}),
    ok=erm_games:favorite(Id,true),
    {ok,launching}=erm_games:launch(Id),
    ?assertEqual({error,already_launching_or_running},erm_games:launch(Id)),
    wait(fun()->maps:get(status,game(Id))=:=running end),
    ?assertEqual({error,game_is_running},erm_games:remove(Id)),
    wait(fun()->maps:get(status,game(Id))=:=ready end),
    ?assertEqual(<<"ready\n">>,erm_games:log(Id)),
    ?assert(maps:get(last_played,game(Id))>0),
    ?assertEqual(true,maps:get(favorite,game(Id))),
    ?assertEqual(true,maps:get(custom,game(Id))),
    {ok,Prefs}=erm_games_store:load(filename:join(D,"games.json")),
    ?assert(maps:is_key(Id,maps:get(games,Prefs))),
    ok=erm_games:remove(Id),?assertEqual({error,game_not_found},erm_games:plan(Id))
end).

dispatcher_exit_is_not_game_completion_test()->with_service(fun(D)->
    E=filename:join(D,"steam"),ok=file:write_file(E,<<"#!/bin/sh\nexit 0\n">>),ok=file:change_mode(E,8#700),
    {ok,Id}=erm_games:save_game(#{title=><<"Dispatched game">>,launch=>#{backend=>steam,runner=>E,app_id=>"730"}}),
    {ok,launching}=erm_games:launch(Id),
    wait(fun()->maps:get(exit_code,maps:get(session,game(Id),#{}),undefined)=:=0 end),
    ?assertEqual(dispatched,maps:get(status,game(Id))),
    ?assertEqual(handoff,maps:get(tracking,maps:get(session,game(Id))))
end).

nonzero_exit_visible_and_retryable_test()->with_service(fun(D)->
    E=filename:join(D,"failure"),ok=file:write_file(E,<<"#!/bin/sh\necho failure >&2\nexit 7\n">>),ok=file:change_mode(E,8#700),
    {ok,Id}=erm_games:save_game(#{title=><<"Failure">>,launch=>#{executable=>E}}),
    {ok,launching}=erm_games:launch(Id),wait(fun()->maps:get(status,game(Id))=:=error end),
    ?assertEqual({launcher_exit,7},maps:get(error,maps:get(session,game(Id)))),
    ?assertEqual(<<"failure\n">>,erm_games:log(Id)),
    ?assertMatch({ok,launching},erm_games:launch(Id)),
    wait(fun()->maps:get(status,game(Id))=:=error end)
end).

unconfigured_catalog_entries_are_not_installed_test()->with_service(fun(_)->
    wait(fun()->maps:get(scanning,erm_games:snapshot())=:=false end),
    ?assert(length(maps:get(games,erm_games:snapshot()))>=16),
    ?assertEqual(false,maps:get(installed,game(<<"sandstorm">>))),
    ?assertEqual({error,not_configured},erm_games:launch(<<"sandstorm">>))
end).

corrupt_preferences_do_not_get_overwritten_test()->
    D=filename:join("/tmp","erm-games-corrupt-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(D),Path=filename:join(D,"games.json"),Bytes= <<"invalid preferences">>,
    ok=file:write_file(Path,Bytes),
    {ok,_}=erm_games:start_link(#{home=>D,config_path=>Path,game_dirs=>[],steam_roots=>[],heroic_roots=>[],legendary_roots=>[]}),
    try
        ?assertMatch({preferences_load_failed,_},maps:get(last_error,erm_games:snapshot())),
        ?assertMatch({error,{preferences_load_failed,_}},erm_games:favorite(<<"beamng">>,true)),
        ?assertEqual({ok,Bytes},file:read_file(Path))
    after erm_games:stop(),file:del_dir_r(D) end.

old_dispatcher_exit_does_not_overwrite_new_launch_test()->with_service(fun(D)->
    E=filename:join(D,"dispatcher"),ok=file:write_file(E,<<"#!/bin/sh\nsleep 0.2\nexit 0\n">>),ok=file:change_mode(E,8#700),
    {ok,Id}=erm_games:save_game(#{title=><<"Handoff retry">>,launch=>#{backend=>steam,runner=>E,app_id=>"730"}}),
    {ok,launching}=erm_games:launch(Id),wait(fun()->maps:get(status,game(Id))=:=dispatched end),
    [OldToken]=maps:keys(maps:get(jobs,sys:get_state(erm_games))),
    %% Deliver the real grace-period message without an eight-second test sleep.
    erm_games!{handoff_ready,OldToken},
    {ok,launching}=erm_games:launch(Id),wait(fun()->maps:get(status,game(Id))=:=dispatched end),
    erm_games!{game_exited,OldToken,7,<<"old failure">>},
    ?assertEqual(dispatched,maps:get(status,game(Id))),
    wait(fun()->maps:get(exit_code,maps:get(session,game(Id),#{}),undefined)=:=0 end),
    ?assertEqual(dispatched,maps:get(status,game(Id)))
end).

game(Id)->[G]=[G||G<-maps:get(games,erm_games:snapshot()),maps:get(id,G)=:=Id],G.
wait(F)->wait(F,200).
wait(_,0)->error(wait_timeout);
wait(F,N)->case F() of true->ok;false->timer:sleep(10),wait(F,N-1) end.
with_service(F)->
    D=filename:join("/tmp","erm-games-service-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(D),
    {ok,_}=erm_games:start_link(#{home=>D,config_path=>filename:join(D,"games.json"),
        data_dir=>D,game_dirs=>[],steam_roots=>[],heroic_roots=>[],legendary_roots=>[]}),
    try F(D) after erm_games:stop(),file:del_dir_r(D) end.
