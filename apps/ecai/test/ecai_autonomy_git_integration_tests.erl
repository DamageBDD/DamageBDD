%% Local bare Git and real builder; only systemd supervision is substituted.
-module(ecai_autonomy_git_integration_tests).
-include_lib("eunit/include/eunit.hrl").

publish_promote_and_reconcile_test_() -> {timeout,60,fun()-> setup(fun(R,G,W,Repo,Remote)->
    {ok,Result}=ecai_autonomy_git:run(R,G,W),
    Commit=maps:get(commit,Result),
    ?assertEqual(true,maps:get(promoted,Result)),
    ?assertEqual(Commit,trim(git(Remote,["rev-parse","refs/heads/main"]))),
    ?assertEqual(maps:get(base_commit,R),trim(git(Repo,["rev-parse","HEAD"]))),
    {ok,Result2}=ecai_autonomy_git:run(R,G,W),
    ?assertEqual(Commit,maps:get(commit,Result2)),
    ?assertEqual(maps:get(artifact_sha256,Result),maps:get(artifact_sha256,Result2)),
    %% Dirty developer data survives detached build and remote publication.
    ?assertEqual({ok,<<"operator work\n">>},file:read_file(filename:join(Repo,"local-notes.txt"))),
    {ok,Events}=ecai_workflow_journal:events(W),
    ?assert(length(Events)>=6)
end) end}.

remote_advance_blocks_promotion_test_() -> {timeout,60,fun()-> setup(fun(R,G,W,Repo,Remote)->
    git(Repo,["checkout","-b","divergence"]),
    ok=file:write_file(filename:join(Repo,"independent.txt"),<<"new work\n">>),
    git(Repo,["add","independent.txt"]),commit(Repo,"independent"),
    Advanced=trim(git(Repo,["rev-parse","HEAD"])),
    git(Repo,["push","origin","HEAD:main"]),
    ?assertEqual({error,canonical_ref_advanced},ecai_autonomy_git:run(R,G,W)),
    ?assertEqual(Advanced,trim(git(Remote,["rev-parse","refs/heads/main"])))
end) end}.


sync_managed_source_after_release_test_() -> {timeout,60,fun()-> setup(fun(R,G,W,Repo,_Remote)->
    {ok,Result}=ecai_autonomy_git:run(R,G,W),
    Commit=maps:get(commit,Result),
    ok=file:delete(filename:join(Repo,"local-notes.txt")),
    {ok,Config}=application:get_env(ecai,autonomy_git),
    application:set_env(ecai,autonomy_git,Config#{sync_source_after_deploy=>true,managed_repository=>b(Repo)}),
    ?assertEqual({ok,Commit},ecai_autonomy_git:sync_repository(G,<<W/binary,":sync">>)),
    ?assertEqual(Commit,trim(git(Repo,["rev-parse","HEAD"]))),
    %% Replay is idempotent and retains the same revision-bound target.
    ?assertEqual({ok,Commit},ecai_autonomy_git:sync_repository(G,<<W/binary,":sync">>))
end) end}.

sync_refuses_dirty_developer_checkout_test_() -> {timeout,60,fun()-> setup(fun(R,G,W,Repo,_Remote)->
    {ok,_}=ecai_autonomy_git:run(R,G,W),
    Before=trim(git(Repo,["rev-parse","HEAD"])),
    {ok,Config}=application:get_env(ecai,autonomy_git),
    application:set_env(ecai,autonomy_git,Config#{sync_source_after_deploy=>true,managed_repository=>b(Repo)}),
    ?assertEqual({error,dirty_managed_repository},ecai_autonomy_git:sync_repository(G,<<W/binary,":sync">>)),
    ?assertEqual(Before,trim(git(Repo,["rev-parse","HEAD"]))),
    ?assertEqual({ok,<<"operator work\n">>},file:read_file(filename:join(Repo,"local-notes.txt")))
end) end}.

setup(Fun)->
    Root="/tmp/ecai-git-integration-"++integer_to_list(erlang:unique_integer([positive,monotonic])),
    Repo=filename:join(Root,"repo"),Remote=filename:join(Root,"remote.git"),
    State=filename:join(Root,"state"),Spool=filename:join(Root,"builds"),
    ok=filelib:ensure_dir(filename:join(Repo,"apps/ecai/src/sample.erl")),
    ok=filelib:ensure_dir(filename:join(Spool,"keep")),
    Token=crypto:strong_rand_bytes(32),
    {ok,Journal}=ecai_workflow_journal:start_link(#{state_root=>State}),
    {ok,Policy}=ecai_autonomy_policy:start_link(#{state_root=>State,owner_token=>Token}),
    try
        git(Root,["init","--bare",Remote]),git(Repo,["init","-b","main"]),
        ok=file:write_file(filename:join(Repo,"apps/ecai/src/sample.erl"),<<"-module(sample).\n-export([value/0]).\nvalue() -> old.\n">>),
        ok=file:write_file(filename:join(Repo,"rebar.lock"),<<"[].\n">>),
        git(Repo,["add","."]),commit(Repo,"base"),
        git(Repo,["remote","add","origin",Remote]),git(Repo,["push","origin","main"]),
        Base=trim(git(Repo,["rev-parse","HEAD"])),
        ok=file:write_file(filename:join(Repo,"apps/ecai/src/sample.erl"),<<"-module(sample).\n-export([value/0]).\nvalue() -> repaired.\n">>),
        Patch=git(Repo,["diff"]),git(Repo,["checkout","--","apps/ecai/src/sample.erl"]),
        ok=file:write_file(filename:join(Repo,"local-notes.txt"),<<"operator work\n">>),
        Rebar=filename:join(Root,"rebar3"),
        ok=file:write_file(Rebar,<<"#!/bin/sh\ncase \"$1\" in\n--version) echo 'rebar3 fixture';;\nas) mkdir -p _build/prod/rel/damage/bin; echo release > _build/prod/rel/damage/bin/damage;;\nesac\nexit 0\n">>),
        ok=file:change_mode(Rebar,8#755),
        Cfg=#{spool=>b(Spool),git=><<"/usr/bin/git">>,rebar3=>b(Rebar),tar=><<"/usr/bin/tar">>,
            profile=><<"prod">>,release_dir=><<"_build/prod/rel/damage">>,timeout_ms=>10000,
            platform=>#{os=>atom_to_binary(element(2,os:type()),utf8),arch=>b(erlang:system_info(system_architecture)),
              otp=>b(erlang:system_info(otp_release)),nif_abi=>b(erlang:system_info(nif_version))}},
        ConfigFile=filename:join(Root,"build.config"),
        ok=file:write_file(ConfigFile,io_lib:format("~p.~n",[Cfg])),
        Systemctl=filename:join(Root,"systemctl"),
        Erl=filename:join(code:root_dir(),"bin/erl"), Ebin=filename:dirname(code:which(ecai_autonomy_builder)),
        Script=iolist_to_binary(["#!/bin/sh\nunit=\"$2\"\njob=${unit#damage-ecai-build@}\njob=${job%.service}\n",
          "case \"$1\" in\nshow) if test -f '",Spool,"/'\"$job\"'/result.term'; then printf 'LoadState=loaded\\nActiveState=active\\nResult=success\\nExecMainStatus=0\\n'; else printf 'LoadState=loaded\\nActiveState=inactive\\nResult=success\\nExecMainStatus=0\\n'; fi;;\n",
          "start) '",Erl,"' +S 2:2 -noshell -pa '",Ebin,"' -eval '{ok,[C]}=file:consult(\"",ConfigFile,
          "\"),case ecai_autonomy_builder:run(\"'\"$job\"'\",C) of {ok,_}->halt(0); E->io:format(\"~p~n\",[E]),halt(1) end.';;\nesac\n"]),
        ok=file:write_file(Systemctl,Script),ok=file:change_mode(Systemctl,8#755),
        application:set_env(ecai,autonomy_git,#{enabled=>true,state_root=>b(State),git=><<"/usr/bin/git">>,
            systemctl=>b(Systemctl),builder_config=>b(ConfigFile),build_wait_ms=>20000}),
        Grant0=#{id=><<"owner-test">>,owner=><<"owner">>,enabled=>true,
            scope=>#{node=>atom_to_binary(node(),utf8),repo_root=>b(Repo),remote_url=>b(Remote),
                review_prefix=><<"refs/heads/ecai/autonomy/">>,canonical_ref=><<"refs/heads/main">>},
            actions=>#{build_patch=>true,push_review=>true,promote=>true,sync_repository=>true},
            build=>#{recipe_sha256=>ecai_autonomy_builder:recipe_hash(Cfg),run_ct=>false}},
        {ok,G}=ecai_autonomy_policy:install(Grant0,Token),
        R=#{id=><<"r1">>,fingerprint=><<"incident1">>,base_commit=>Base,patch=>Patch,patch_sha256=>hex(crypto:hash(sha256,Patch))},
        Fun(R,G,<<"workflow1">>,Repo,Remote)
    after
        gen_server:stop(Policy),gen_server:stop(Journal),application:unset_env(ecai,autonomy_git),
        file:del_dir_r(Root)
    end.
commit(Dir,Message)->git(Dir,["-c","user.name=Test","-c","user.email=test@localhost","commit","-m",Message]).
git(Dir,Args)->{ok,B}=ecai_autonomy_command:run("/usr/bin/git",Args,#{cwd=>Dir}),B.
trim(B)->unicode:characters_to_binary(string:trim(B)).
b(L)->unicode:characters_to_binary(L).
hex(B)->iolist_to_binary([io_lib:format("~2.16.0b",[N]) || <<N>> <= B]).
