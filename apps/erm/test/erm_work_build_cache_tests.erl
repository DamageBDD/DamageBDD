-module(erm_work_build_cache_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").
-ifdef(TEST).
-import(filename,[join/2]).

fixture(Fun) ->
    Root = <<"/tmp/erm-cache-test-", (erm_work_os:key())/binary>>,
    ok = erm_work_os:mkdir(Root),
    try
        Repo = join(Root,<<"repo">>),
        ok = erm_work_os:mkdir(Repo),
        git(Repo,["init","-q","-b","main"]),
        write(Repo,"rebar.config",<<"{deps,[alpha]}.\n">>),
        write(Repo,"rebar.lock",<<"[].\n">>),
        Main = commit(Repo),
        Base = join(Root,<<"bundle-root">>),
        ok = erm_work_os:mkdir(Base),
        Tmp = join(Base,<<"next">>),
        Deps = join(Tmp,<<"bundle/sources">>),
        ok = erm_work_os:mkdir(filename:dirname(Deps)),
        write(Deps,"alpha/src/alpha.app.src",<<"{application,alpha,[{vsn,\"1\"}]}.\n">>),
        write(Deps,"alpha/src/alpha.erl",<<"-module(alpha).\n-export([version/0]).\nversion() -> 1.\n">>),
        write(Deps,"alpha/src/other.erl",<<"-module(other).\n">>),
        write(Deps,"alpha/include/a.hrl",<<"-define(HEADER,1).\n">>),
        write(Deps,"native/src/native.erl",<<"-module(native).\n">>),
        write(Deps,"native/c_src/example.c",<<"int x;\n">>),
        write(Deps,"generates/src/generates.erl",<<"-module(generates).\n">>),
        write(Deps,"generates/rebar.config",<<"{pre_hooks,[]}.\n">>),
        #{<<"sources">>:=Sources} = erm_work_deps:publish(Base,Tmp,Main,#{}),
        Fun(#{root=>Root,repo=>Repo,main=>Main,deps=>Sources,dir=>filename:dirname(Sources)})
    after file:del_dir_r(Root) end.

git(Repo,Args) -> erm_work_git:git(Repo,Args).
commit(Repo) ->
    git(Repo,["add","-A"]),
    git(Repo,["-c","user.name=Fixtures","-c","user.email=fixture@example.invalid",
              "-c","commit.gpgsign=false","commit","-qm","fixture"]),
    git(Repo,["rev-parse","HEAD"]).

write(Base,Rel,B) ->
    File = join(Base,Rel),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File,B).

seed(#{repo:=R,main:=M,deps:=D}, P, Runner) ->
    erm_work_build_cache:seed(R,M,D,P,<<"tools">>,Runner).
restore(#{repo:=R,main:=M,deps:=D,root:=Root}, P, Tag) ->
    erm_work_build_cache:restore(R,M,D,P,<<"tools">>,join(Root,Tag)).

%% Real erlc output in the expected layout, plus material the cache must ignore.
build(Work, Args) ->
    Profile = case Args of
        ["compile","--deps_only"] -> "default";
        ["as","test","compile","--deps_only"] -> "test"
    end,
    ?assertNot(filelib:is_dir(join(Work,"apps"))),
    ?assert(filelib:is_dir(join(Work,"_checkouts/alpha/ebin"))),
    Root = filename:join([Work,"_build",Profile,"checkouts"]),
    File = join(Work,"_checkouts/alpha/src/alpha.erl"),
    {ok,alpha,Beam} = compile:noenv_file(binary_to_list(File), [binary,deterministic]),
    lists:foreach(fun(A) ->
        write(Root,A ++ "/ebin/" ++ A ++ ".beam",Beam)
    end,["alpha","native","generates"]),
    write(Root,"alpha/ebin/alpha.app",<<"ignored">>),
    write(Root,"alpha/ebin/extra.beam",Beam),
    write(Root,"alpha/priv/native.so",<<"ignored">>),
    write(Work,"_build/test/lib/project/ebin/project.beam",Beam),
    {0,<<"===> Verifying dependencies...\n">>}.

profiles_and_private_copy_test() ->
    fixture(fun(C=#{deps:=Deps,root:=Root}) ->
        ?assertEqual({miss,not_warmed},restore(C,<<"compile">>,"none")),
        #{<<"key">>:=Key,<<"beams">>:=1,<<"bytes">>:=Size} = seed(C,<<"eunit">>,fun build/2),
        ?assertEqual(64,byte_size(Key)),
        ?assertEqual({miss,not_warmed},restore(C,<<"compile">>,"wrong")),
        #{<<"key">>:=Other} = seed(C,<<"compile">>,fun build/2),
        ?assertNotEqual(Key,Other),
        lists:foreach(fun({P,Name}) ->
            {hit,1,Size} = restore(C,P,Name),
            Dir = join(Root,Name),
            Out = join(Root,Name ++ "-job"),
            ok = erm_work_os:mkdir(Out),
            ok = erm_work_verify:stage_cached(Deps,Out,P,Dir),
            Ebin = filename:join([Out,"_build",Name,"checkouts/alpha/ebin"]),
            ?assertEqual({ok,["alpha.beam"]},file:list_dir(Ebin)),
            Beam = join(Ebin,"alpha.beam"),
            {ok,#file_info{mtime=Stamp}} = file:read_file_info(Beam,[{time,posix}]),
            ?assertEqual(946684802,Stamp),
            {ok,#file_info{mtime=Src}} = file:read_file_info(join(Out,"_checkouts/alpha/include/a.hrl"),[{time,posix}]),
            ?assertEqual(946684800,Src),
            ?assertEqual({ok,["alpha"]},file:list_dir(join(Dir,"checkouts"))),
            ok = file:write_file(Beam,<<"candidate write">>),
            ?assertMatch({hit,1,Size},restore(C,P,Name ++ "-again")),
            ?assertNot(filelib:is_dir(join(Deps,"alpha/ebin")))
        end,[{<<"compile">>,"default"},{<<"eunit">>,"test"}])
    end).

compressed_file_roundtrip_test() ->
    fixture(fun(C=#{root:=Root}) ->
        lists:foreach(fun({P,Profile}) ->
            %% The compiler's binary return option bypasses file compression.
            %% Exercise the real on-disk format, including multiple inflate chunks.
            Runner = fun(Work,Args) ->
                Result = build(Work,Args),
                Out = filename:join([Work,"_build",Profile,"checkouts/alpha/ebin"]),
                File = join(Work,"_checkouts/alpha/src/alpha.erl"),
                Extra = {extra_chunks,[{<<"Tst0">>,binary:copy(<<42>>,100000)}]},
                {ok,alpha} = compile:noenv_file(binary_to_list(File),
                    [deterministic,compressed,Extra,{outdir,binary_to_list(Out)}]),
                {ok,<<31,139,8,_/binary>>=B} = file:read_file(join(Out,"alpha.beam")),
                write(Root,"expected",B),
                write(Out,"other.beam",<<"unsupported format">>),
                Result
            end,
            #{<<"beams">>:=1,<<"gzip_beams">>:=1,<<"skipped_beams">>:=1,
              <<"first_skipped">>:= <<"alpha/ebin/other.beam ",_/binary>>} = seed(C,P,Runner),
            {hit,1,_} = restore(C,P,Profile),
            Restored = filename:join([Root,Profile,"checkouts/alpha/ebin"]),
            ?assertEqual({ok,["alpha.beam"]},file:list_dir(Restored)),
            ?assertEqual(file:read_file(join(Root,"expected")),file:read_file(join(Restored,"alpha.beam")))
        end,[{<<"compile">>,"default"},{<<"eunit">>,"test"}])
    end).

invalid_gzip_test() ->
    fixture(fun(C=#{dir:=Dir,root:=Root}) ->
        P = <<"compile">>,
        #{<<"key">>:=Key} = seed(C,P,fun build/2),
        Pack = join(Dir,"ecai-compile-v1.pack"),
        {ok,Original} = file:read_file(Pack),
        Bad = fun(Work,Args) ->
            Result = build(Work,Args),
            write(Work,"_build/default/checkouts/alpha/ebin/alpha.beam",<<31,139,8>>),
            Result
        end,
        try seed(C,P,Bad) of
            _ -> error(invalid_pack_published)
        catch throw:{work_error,Message} ->
            ?assertNotEqual(nomatch,binary:match(Message,<<"alpha/ebin/alpha.beam">>))
        end,
        ?assertEqual({ok,Original},file:read_file(Pack)),
        <<"EWBC",1,Key:64/binary,_:32/binary,1:32,5:16,5:16,_:32,"alphaalpha",Beam/binary>> = Original,
        Gz = zlib:gzip(Beam),
        Len = byte_size(Gz)-8,
        <<Data:Len/binary,Crc:32,End:32>> = Gz,
        Large = zlib:gzip([<<"FOR1",16777212:32,"BEAM">>,binary:copy(<<0>>,16777208)]),
        lists:foreach(fun(B) ->
            %% Recompute the outer hash so rejection tests the inner format.
            Body = <<1:32,5:16,5:16,(byte_size(B)):32,"alphaalpha",B/binary>>,
            Hash = crypto:hash(sha256,[Key,Body]),
            ok = file:write_file(Pack,[<<"EWBC",1>>,Key,Hash,Body]),
            ?assertEqual({miss,invalid},restore(C,P,"rejected")),
            ?assertNot(filelib:is_dir(join(Root,"rejected")))
        end,[Data,<<Data/binary,(Crc bxor 1):32,End:32>>,<<Gz/binary,0>>,<<Gz/binary,Gz/binary>>,
             zlib:gzip(<<"not a BEAM">>),zlib:gzip(<<Beam/binary,0>>),Large])
    end).

config_and_toolchain_invalidation_test() ->
    fixture(fun(C=#{repo:=R,main:=M,deps:=D,root:=Root}) ->
        P = <<"compile">>,
        seed(C,P,fun build/2),
        ?assertEqual({miss,incompatible},erm_work_build_cache:restore(R,M,D,P,<<"changed">>,join(Root,"x"))),
        git(R,["checkout","-qb","topic"]),
        write(R,"apps/a/src/edit.erl",<<"-module(edit).\n">>),
        AppOnly = C#{main:=commit(R)},
        ?assertMatch({hit,1,_},restore(AppOnly,P,"fresh")),
        ?assertThrow({work_error,_},seed(AppOnly,P,fun build/2)),
        lists:foreach(fun(Path) ->
            git(R,["checkout","-q","-f","main"]),
            git(R,["checkout","-q","-B","topic"]),
            write(R,Path,<<"changed\n">>),
            Changed = C#{main:=commit(R)},
            ?assertMatch({miss,_},restore(Changed,P,"invalidated")),
            ?assertNot(filelib:is_dir(join(Root,"invalidated")))
        end,["rebar.config","rebar.lock","rebar.config.script","apps/erm/rebar.config.script",
             "apps/erm/include/defs.hrl","apps/erm/src/erm.app.src","_build/poison"])
    end).

pack_rejection_test() ->
    fixture(fun(C=#{dir:=Dir,root:=Root}) ->
        P = <<"compile">>,
        #{<<"key">>:=Key} = seed(C,P,fun build/2),
        Pack = join(Dir,"ecai-compile-v1.pack"),
        {ok,Original} = file:read_file(Pack),
        {ok,#file_info{mode=Mode}} = file:read_link_info(Pack),
        ?assertEqual(8#600,Mode band 8#777),
        ?assertThrow({work_error,_},seed(C,P,fun(_,_) -> {1,<<"compile failure">>} end)),
        ?assertEqual({ok,Original},file:read_file(Pack)),
        ?assertThrow({work_cancelled,_},erm_work_os:with_cancel(fun() -> true end,
            fun() -> restore(C,P,"cancelled") end)),
        ?assertNot(filelib:is_dir(join(Root,"cancelled"))),
        <<"EWBC",1,Key:64/binary,_:32/binary,1:32,Record/binary>> = Original,
        Encode = fun(Data) -> [<<"EWBC",1>>,Key,crypto:hash(sha256,[Key,Data]),Data] end,
        BadName = binary:replace(Record,<<"alpha">>,<<"../..">>),
        lists:foreach(fun(Bad) ->
            ok = file:write_file(Pack,Bad),
            ?assertMatch({miss,_},restore(C,P,"bad")),
            ?assertNot(filelib:is_dir(join(Root,"bad")))
        end,[<<"corrupt">>,[Original,0],Encode(<<1:32,BadName/binary>>),
             Encode(<<2:32,Record/binary,Record/binary>>),Encode(<<4294967295:32>>)]),
        ok = file:delete(Pack),
        write(Root,"external",Original),
        ok = file:make_symlink(join(Root,"external"),Pack),
        ?assertMatch({miss,_},restore(C,P,"bad")),
        ?assertEqual({ok,Original},file:read_file(join(Root,"external")))
    end).

opt_out_and_override_test() ->
    fixture(fun(#{repo:=R,main:=M,deps:=D,root:=Root}) ->
        Dest = join(Root,"unused"),
        Env = [{Name,os:getenv(Name)} || Name <- ["ERM_WORK_DEPS","ERM_WORK_BUILD_CACHE"]],
        try
            os:unsetenv("ERM_WORK_DEPS"),
            true = os:putenv("ERM_WORK_BUILD_CACHE","0"),
            ?assertEqual({miss,disabled},erm_work_build_cache:prepare(R,M,D,<<"compile">>,Dest)),
            true = os:putenv("ERM_WORK_BUILD_CACHE","1"),
            ?assertEqual({miss,not_warmed},erm_work_build_cache:prepare(R,M,D,<<"compile">>,Dest)),
            true = os:putenv("ERM_WORK_DEPS",binary_to_list(D)),
            ?assertEqual({miss,override},erm_work_build_cache:prepare(R,M,D,<<"compile">>,Dest)),
            ?assertThrow({work_error,_},erm_work_build_cache:warm(R,<<"compile">>)),
            ?assertNot(filelib:is_dir(Dest))
        after
            lists:foreach(fun({Name,false}) -> os:unsetenv(Name);
                             ({Name,Value}) -> os:putenv(Name,Value) end,Env)
        end
    end).

changed_while_warming_test() ->
    fixture(fun(C=#{repo:=R,main:=M,deps:=D,root:=Root}) ->
        Marker = join(Root,"tools"),
        P = <<"eunit">>,
        Reader = fun() -> case file:read_file(Marker) of
            {error,enoent} -> <<"tools">>;
            {ok,B} -> B
        end end,
        Runner = fun(Work,Args) ->
            ok = file:write_file(Marker,<<"upgraded">>),
            build(Work,Args)
        end,
        ?assertThrow({work_error,_},erm_work_build_cache:seed(R,M,D,P,Reader,Runner)),
        ?assertEqual({miss,not_warmed},restore(C,P,"no-pack")),
        Changes = fun(Work,Args) ->
            Result = build(Work,Args),
            write(Work,"_checkouts/alpha/src/alpha.erl",<<"generated">>),
            Result
        end,
        ?assertThrow({work_error,_},seed(C,P,Changes)),
        ?assertEqual({miss,not_warmed},restore(C,P,"no-pack"))
    end).

source_race_and_existing_output_test() ->
    fixture(fun(C=#{deps:=D,root:=Root}) ->
        P = <<"compile">>,
        seed(C,P,fun build/2),
        {hit,1,_} = restore(C,P,"seed"),
        Dest = join(Root,"seed"),
        Build = join(Root,"build"),
        ok = erm_work_os:mkdir(Build),
        ok = file:make_symlink(D,join(Build,"_build")),
        ?assertException(error,_,erm_work_verify:stage_cached(D,Build,P,Dest)),
        ok = file:delete(join(Build,"_build")),
        write(D,"alpha/include/a.hrl",<<"changed between lookup and copy">>),
        ?assertException(error,_,erm_work_verify:stage_cached(D,Build,P,Dest)),
        ?assertNot(filelib:is_dir(join(Build,"_build")))
    end).

sandbox_policy_test() ->
    Flags = erm_work_deps:compile_sandbox(<<"/private">>,["compile","--deps_only"]),
    ?assert(lists:member("--unshare-all",Flags)),
    ?assertNot(lists:member("--share-net",Flags)),
    ?assert(lists:member("REBAR_OFFLINE",Flags)),
    ?assert(lists:member("/build",Flags)),
    ?assertNot(lists:member("/seed",Flags)),
    Verify = erm_work_verify:sandbox(<<"/input-src">>,<<"/worker">>,<<"/deps">>,<<"/private">>),
    ?assertMatch(["--ro-bind",<<"/private">>,"/dependency-cache"|_],Verify),
    ?assertNot(lists:member("--bind",Verify)),
    ?assertEqual({miss,no_dependencies},erm_work_build_cache:prepare(undefined,undefined,undefined,<<"compile">>,undefined)).

cli_policy_test() ->
    lists:foreach(fun(Args) ->
        ?assertMatch({error,_},erm_work:request(Args))
    end,[["deps","--warm","--warm"],["deps","--profile","eunit"],["deps","--warm","--profile","check"],
         ["verify","--warm"],["deps","--warm=1"]]),
    {ok,#{<<"help">>:=Help}} = erm_work:request(["--help"]),
    ?assertNotEqual(nomatch,binary:match(Help,<<"deps --warm">>)).
parallel_restore_test() ->
    fixture(fun(C=#{root:=Root,deps:=Deps,dir:=PackDir}) ->
        P = <<"compile">>,
        #{<<"bytes">>:=Size}=seed(C,P,fun build/2),
        Pack=join(PackDir,"ecai-compile-v1.pack"),
        {ok,Before}=file:read_file(Pack),
        Parent=self(),
        Start=fun(Tag)->
            spawn_monitor(fun()->
                {hit,1,Size}=restore(C,P,Tag),
                Out=join(Root,Tag++"-build"), ok=erm_work_os:mkdir(Out),
                ok=erm_work_verify:stage_cached(Deps,Out,P,join(Root,Tag)),
                Parent!{staged,self(),Out},
                receive mutate->ok=file:write_file(join(Out,"_build/default/checkouts/alpha/ebin/alpha.beam"),<<"private">>) end
            end)
        end,
        {A,AR}=Start("parallel-a"), {B,BR}=Start("parallel-b"),
        try
            receive {staged,A,_}->ok after 5000->error(no_a) end,
            BO=receive {staged,B,OutB}->OutB after 5000->error(no_b) end,
            A!mutate,
            receive {'DOWN',AR,process,A,normal}->ok after 5000->error(a_timeout) end,
            ?assertMatch({ok,<<"FOR1",_/binary>>},file:read_file(join(BO,"_build/default/checkouts/alpha/ebin/alpha.beam"))),
            ?assertEqual({ok,Before},file:read_file(Pack)),
            B!mutate,
            receive {'DOWN',BR,process,B,normal}->ok after 5000->error(b_timeout) end,
            ?assertMatch({hit,1,Size},restore(C,P,"after-parallel"))
        after exit(A,kill),exit(B,kill) end
    end).

-endif.
