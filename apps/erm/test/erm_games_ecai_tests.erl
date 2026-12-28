-module(erm_games_ecai_tests).
-include_lib("eunit/include/eunit.hrl").

native_is_one_launch_only_test() -> with_adapter(fun(D, O, Adapter) ->
    Exe = script(D,"game with spaces","exit 0"),
    Args = ["two words", "", "$(false)", "; echo nope"],
    L = #{executable=>Exe,cwd=>D,args=>Args,env=>[{"LEVEL","a b"}]},
    {ok,Plain} = erm_games_runner:plan(L,O),
    {ok,CPU} = erm_games_runner:plan(L,O,ecai),
    ?assertEqual(Adapter, maps:get(executable,CPU)),
    ?assertEqual(["--native","--",Exe|Args],maps:get(args,CPU)),
    ?assertEqual(Plain,maps:without([mode,ecai_backend],CPU#{executable:=Exe,args:=Args})),
    ?assertEqual({ok,Plain},erm_games_runner:plan(L,O,normal)),
    ?assertEqual({error,invalid_launch_mode},erm_games_runner:plan(L,O,unknown)),
    ?assertMatch({error,_},erm_games_runner:normalize(L#{mode=>ecai})),
    ok = file:delete(filename:join([D,"ecai","build","ecai-host"])),
    ?assertEqual({error,ecai_runtime_missing},erm_games_runner:plan(L,O,ecai)),
    ok = file:delete(Adapter),
    ?assertEqual({error,ecai_launcher_missing},erm_games_runner:plan(L,O,ecai)),
    ?assertEqual({ok,Plain},erm_games_runner:plan(L,O))
end).

prefixes_and_arguments_survive_test() -> with_adapter(fun(D,O,_) ->
    Runner = script(D,"compat","exit 0"),
    Game = filename:join(D,"a game.exe"),
    ok = file:write_file(Game,<<>>),
    lists:foreach(fun(B) ->
        L = #{backend=>B,runner=>Runner,executable=>Game,args=>["a b"],env=>[{"SAFE_KEY","2"}]},
        {ok,Plain} = erm_games_runner:plan(L,O),
        {ok,Wrapped} = erm_games_runner:plan(L,O,ecai),
        Keys = [backend,cwd,env,prefix,tracking],
        ?assertEqual(maps:with(Keys,Plain),maps:with(Keys,Wrapped)),
        ?assertEqual(["--software","--",Runner,Game,"a b"],maps:get(args,Wrapped))
    end,[wine,umu]),
    ?assertNot(filelib:is_dir(filename:join(D,"prefixes")))
end).

steam_uses_original_argv_test() -> with_adapter(fun(D,O,Legacy) ->
    Adapter = install_vk(D),
    Exe = script(D,"steam","exit 0"),
    L = #{backend=>steam,runner=>Exe,app_id=><<"782330">>,args=>["-windowed"]},
    {ok,#{id:= <<"steam-782330">>}} = erm_games_catalog:by_steam_id("782330"),
    {ok,#{tracking:=handoff,ecai_backend:=ecai_vk,args:=Args,executable:=Adapter}} = erm_games_runner:plan(L,O,ecai),
    ?assertEqual(["--steam","782330","--",Exe,"-silent","-applaunch","782330","-windowed"],Args),
    Probe = erm_games_ecai:probe(O),
    #{steam_option:=Option,driver:=ecai_vk} = erm_games_ecai:describe(L,Probe),
    ?assertMatch({ok,#{executable:=Legacy,ecai_backend:=steam}},
                 erm_games_runner:plan(L#{app_id:="999"},O,ecai)),
    ?assertMatch({ok,#{executable:=Exe,args:=["-silent","-applaunch","782330","-windowed"]}},
                 erm_games_runner:plan(L,O)),
    ?assertEqual(unicode:characters_to_binary(["'",Adapter,"' --steam-hook 782330 %command%"]),Option),
    ?assertMatch(#{reason:=ecai_unsafe_steam_path},erm_games_ecai:describe(L,Probe#{vk_path:="/bad%name"})),
    ?assertEqual({error,invalid_app_id},erm_games_runner:plan(L#{app_id:="abc"},O,ecai)),
    F = L#{flatpak_id=>"com.valvesoftware.Steam"},
    ?assertMatch({ok,_},erm_games_runner:plan(F,O)),
    ?assertEqual({error,ecai_flatpak_unsupported},erm_games_runner:plan(F,O,ecai)),
    lists:foreach(fun(B) ->
        Store = maps:remove(args,L#{backend:=B}),
        ?assertMatch({ok,_},erm_games_runner:plan(Store,O)),
        ?assertEqual({error,ecai_unsupported_store},erm_games_runner:plan(Store,O,ecai))
    end,[heroic,lutris,legendary])
end).

vk_only_route_never_uses_legacy_test() -> with_adapter(fun(D,O,Legacy) ->
    Exe = script(D,"steam","exit 0"),
    L = #{backend=>steam,runner=>Exe,app_id=>"782330"},
    {ok,Plain} = erm_games_runner:plan(L,O),
    Unavailable = fun() ->
        ?assertEqual({error,ecai_icd_missing},erm_games_runner:plan(L,O,ecai)),
        ?assertMatch(#{available:=false,reason:=ecai_icd_missing},
                     erm_games_ecai:describe(L,erm_games_ecai:probe(O))),
        ?assertEqual({ok,Plain},erm_games_runner:plan(L,O))
    end,
    Unavailable(),
    ?assertEqual({error,invalid_app_id},erm_games_runner:plan(L#{app_id:="0782330"},O,ecai)),
    Adapter = install_vk(D),
    Card = O#{id=><<"steam-782330">>},
    ?assertEqual({error,ecai_native_steam_required},erm_games_runner:plan(L#{app_id:="999"},Card,ecai)),
    ?assertEqual({error,ecai_native_steam_required},
                 erm_games_runner:plan(#{backend=>native,executable=>Exe},Card,ecai)),
    ?assertMatch({ok,#{executable:=Exe}},erm_games_runner:plan(#{backend=>native,executable=>Exe},Card)),
    ok = file:change_mode(Adapter,8#600),
    Unavailable(),
    ok = file:change_mode(Adapter,8#700),
    lists:foreach(fun(Name) ->
        Path = filename:join([D,"ecai-vk",Name]),
        ok = file:delete(Path),
        Unavailable(),
        ok = file:write_file(Path,<<>>),
        Unavailable(),
        ok = file:write_file(Path,<<"fixture">>)
    end,["ecai_icd.json","libvk_ecai.so"]),
    ok = file:delete(Legacy),
    ?assertMatch({ok,#{executable:=Adapter,ecai_backend:=ecai_vk}},
                 erm_games_runner:plan(L,Card,ecai)),
    ?assertEqual({error,ecai_launcher_missing},erm_games_runner:plan(L#{app_id:="999"},O,ecai))
end).

steam_failure_preserves_history_and_allows_play_test() -> with_adapter(fun(D,O,_) ->
    Adapter = install_vk(D),
    Exe = script(D,"steam","exit 0"),
    {ok,_} = erm_games:start_link(O),
    try
        wait(fun() -> not maps:get(scanning,erm_games:snapshot()) end),
        Id = <<"steam-782330">>,
        L = #{backend=>steam,app_id=>"782330",runner=>Exe},
        {ok,Id} = erm_games:save_game(#{id=>Id,title=><<"DOOM Eternal">>,launch=>L}),
        ok = erm_games:favorite(Id,true),
        {ok,Bytes} = file:read_file(maps:get(config_path,O)),
        {ok,Plain} = erm_games:plan(Id),
        ?assertMatch(#{ecai:=#{available:=true,driver:=ecai_vk}},game(Id)),
        ?assertMatch({ok,#{ecai_backend:=ecai_vk,executable:=Adapter}},erm_games:plan(Id,ecai)),
        ?assertEqual({error,invalid_launch_mode},erm_games:launch(Id,unknown)),
        {ok,launching} = erm_games:launch(Id,ecai),
        ?assertEqual({error,already_launching_or_running},erm_games:launch(Id)),
        wait(fun() -> maps:get(status,game(Id)) =:= error end),
        ?assertMatch(#{favorite:=true,last_played:=0,session:=#{mode:=ecai,exit_code:=7}},game(Id)),
        ?assertEqual(<<"preflight failed\n">>,erm_games:log(Id)),
        ?assertEqual({ok,Bytes},file:read_file(maps:get(config_path,O))),
        ?assertEqual({ok,Plain},erm_games:plan(Id)),
        {ok,launching} = erm_games:launch(Id),
        wait(fun() -> maps:get(exit_code,maps:get(session,game(Id)),undefined) =:= 0 end),
        ?assertMatch(#{status:=dispatched,session:=#{mode:=normal}},game(Id)),
        ?assert(maps:get(last_played,game(Id)) > 0)
    after erm_games:stop() end
end).

previous_rift_install_and_overrides_test() -> with_adapter(fun(D,O,_) ->
    Id = <<"ecai-rift-foundry">>,
    ?assertMatch({ok,#{id:=Id}},erm_games_catalog:by_title("Rift Foundry")),
    Old = script(D,"Games/RiftFoundry/rift-foundry","exit 0"),
    Guest = script(D,"ecai/build/rift-guest","exit 0"),
    ok = file:write_file(filename:join(D,"ecai/lighting.ptx"),<<>>),
    {ok,_} = erm_games:start_link(O#{game_dirs:=[filename:join(D,"Games")]}),
    try
        wait(fun() -> not maps:get(scanning,erm_games:snapshot()) end),
        ?assertMatch(#{installs:=[_,_]},game(Id)),
        ?assertMatch({ok,#{executable:=Old}},erm_games:plan(Id)),
        ?assertMatch({ok,#{args:=["--native","--",Guest]}},erm_games:plan(Id,ecai)),
        {ok,Id} = erm_games:configure(Id,#{backend=>native,executable=>Old,args=>["--verify"]}),
        ?assertMatch({ok,#{args:=["--native","--",Old,"--verify"]}},erm_games:plan(Id,ecai))
    after erm_games:stop() end
end).

bundled_guest_is_detected_after_build_test() -> with_adapter(fun(D,O,_) ->
    Root = filename:join(D,"ecai"),
    Probe = erm_games_ecai:probe(O),
    ?assertEqual([],erm_games_ecai:bundled(Probe)),
    Guest = script(Root,"build/rift-guest","exit 0"),
    ok = file:write_file(filename:join(Root,"lighting.ptx"),<<>>),
    ?assertMatch([#{executable:=Guest,cwd:=Root}],erm_games_ecai:bundled(Probe))
end).

game(Id) ->
    [G] = [X || X <- maps:get(games,erm_games:snapshot()), maps:get(id,X) =:= Id], G.
wait(F) -> wait(F,200).
wait(_,0) -> error(wait_timeout);
wait(F,N) -> case F() of true -> ok; false -> timer:sleep(10),wait(F,N-1) end.

script(D,Name,Body) ->
    P = filename:join(D,Name),
    ok = filelib:ensure_dir(P),
    ok = file:write_file(P,["#!/bin/sh\n",Body,"\n"]),
    ok = file:change_mode(P,8#700),P.

%% Only the routing contract is tested here. The fixture helper reports
%% failure before Steam is invoked. The native driver has separate checks.
install_vk(D) ->
    Dir = filename:join(D,"ecai-vk"),
    Exe = script(Dir,"erm-ecai-launch","sleep 0.2\necho preflight failed\nexit 7"),
    ok = file:write_file(filename:join(Dir,"ecai_icd.json"),<<"{}">>),
    ok = file:write_file(filename:join(Dir,"libvk_ecai.so"),<<"fixture">>),
    Exe.

with_adapter(F) ->
    D = filename:join("/tmp","erm ecai "++integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(D),
    try
        Dir = filename:join(D,"ecai"),
        A = script(Dir,"erm-ecai-launch","sleep 0.2\necho preflight failed\nexit 7"),
        [script(Dir,Name,"exit 0") || Name <- ["doom-eternal.sh","build/ecai-host",
            "run.py","local.py","host/lower.py","build/guest/libcuda.so.1"]],
        O = #{home=>D,config_path=>filename:join(D,"games.json"),data_dir=>D,
              game_dirs=>[],steam_roots=>[],heroic_roots=>[],legendary_roots=>[]},
        F(D,O,A)
    after file:del_dir_r(D) end.
