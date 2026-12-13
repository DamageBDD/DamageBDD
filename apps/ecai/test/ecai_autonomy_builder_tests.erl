-module(ecai_autonomy_builder_tests).
-include_lib("eunit/include/eunit.hrl").

builder_success_test_() -> {timeout,20,fun()-> with_build(false,fun(Job,Cfg,Dir)->
    {ok,R}=ecai_autonomy_builder:run(Job,Cfg),
    ?assertEqual(5,length(maps:get(checks,R))),
    ?assertEqual(maps:get(platform,Cfg),maps:get(platform,R)),
    {ok,Bytes}=file:read_file(maps:get(artifact_relative,R)),
    ?assertEqual(byte_size(Bytes),maps:get(artifact_size,R)),
    ?assert(filelib:is_regular(filename:join(Dir,"result.term"))),
    ?assertEqual(64,byte_size(maps:get(lock_sha256,R)))
end) end}.

failed_eunit_blocks_package_test_() -> {timeout,20,fun()-> with_build(true,fun(Job,Cfg,Dir)->
    ?assertMatch({error,{stage_failed,<<"eunit">>,_}},ecai_autonomy_builder:run(Job,Cfg)),
    ?assertNot(filelib:is_regular(filename:join(Dir,"result.term"))),
    ?assertNot(filelib:is_regular(filename:join(Dir,"release.tar.gz")))
end) end}.

recipe_mismatch_test_() -> {timeout,20,fun()-> with_build(false,fun(Job,Cfg,_)->
    ?assertMatch({error,_},ecai_autonomy_builder:run(Job,Cfg#{timeout_ms=>1}))
end) end}.

with_build(Fail,Fun)->
    Root="/tmp/ecai-builder-test-"++integer_to_list(erlang:unique_integer([positive,monotonic])),
    Job= <<"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa">>,
    Dir=filename:join(Root,binary_to_list(Job)), Work=filename:join(Dir,"source"),
    ok=filelib:ensure_dir(filename:join(Work,"file.erl")),
    try
        ok=file:write_file(filename:join(Work,"file.erl"),<<"source\n">>),
        ok=file:write_file(filename:join(Work,"rebar.lock"),<<"[].\n">>),
        git(Work,["init"]),git(Work,["add","."]),
        git(Work,["-c","user.name=Test","-c","user.email=test@localhost","commit","-m","base"]),
        Commit=string:trim(git(Work,["rev-parse","HEAD"])),
        Rebar=filename:join(Root,"rebar3"),
        Exit=case Fail of true->"exit 7";false->"exit 0" end,
        Script=iolist_to_binary(["#!/bin/sh\ncase \"$1\" in\n--version) echo 'rebar3 fixture'; exit 0;;\neunit) ",Exit,
            ";;\nas) mkdir -p _build/prod/rel/damage/bin; printf '#!/bin/sh\\nexit 0\\n' > _build/prod/rel/damage/bin/damage; exit 0;;\n*) exit 0;;\nesac\n"]),
        ok=file:write_file(Rebar,Script),ok=file:change_mode(Rebar,8#755),
        Cfg=#{spool=>list_to_binary(Root),git=><<"/usr/bin/git">>,rebar3=>list_to_binary(Rebar),
            tar=><<"/usr/bin/tar">>,profile=><<"prod">>,release_dir=><<"_build/prod/rel/damage">>,timeout_ms=>10000,
            platform=>#{os=>atom_to_binary(element(2,os:type()),utf8),
                arch=>list_to_binary(erlang:system_info(system_architecture)),
                otp=>list_to_binary(erlang:system_info(otp_release)),nif_abi=>list_to_binary(erlang:system_info(nif_version))}},
        Req=#{schema=>1,job=>Job,commit=>Commit,recipe_sha256=>ecai_autonomy_builder:recipe_hash(Cfg),run_ct=>true},
        ok=file:write_file(filename:join(Dir,"request.term"),term_to_binary(Req,[deterministic])),
        Fun(Job,Cfg,Dir)
    after file:del_dir_r(Root) end.

git(Dir,Args)-> {ok,B}=ecai_autonomy_command:run("/usr/bin/git",Args,#{cwd=>Dir}),B.
