-module(erm_work_pilot_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_git,[git/2,oid/2]).
-import(erm_work_pilot,[status/1,context/1,load/1,update/2,edit/3,plan/3]).

pilot_test_() ->
    [{Name,{timeout,60,fun()->fixture(F) end}} || {Name,F} <-
        [{"observer leaves prior evidence and refs byte-identical",fun observe/1},
         {"durable duplicate suppression and bounded capacity",fun duplicates/1},
         {"supervised assisted mode, dependency and restart recovery",fun assisted/1},
         {"unconfirmed send never replays after restart",fun uncertain/1},
         {"stale promotion, permissions and revoked trust",fun guards/1}]].

fixture(F) ->
    Root = <<"/tmp/erm-pilot-tests-",(erm_work_os:key())/binary>>,
    R=filename:join(Root,<<"repo">>),
    Env=[{"HOME",Root},{"XDG_STATE_HOME",filename:join(Root,<<"state">>)},
         {"XDG_CONFIG_HOME",filename:join(Root,<<"config">>)},{"ERM_WORK_MODEL",false},
         {"ERM_WORK_DOWNLOADS",filename:join(Root,<<"downloads">>)},
         {"ERM_WORK_ECAI",filename:join(Root,<<"missing">>)}],
    Old=[{K,os:getenv(K)} || {K,_} <- Env],
    ok=erm_work_os:mkdir(Root),
    try
        lists:foreach(fun env/1,Env),
        File=filename:join(R,<<"apps/erm/README.md">>),
        ok=filelib:ensure_dir(File),ok=file:write_file(File,<<"example\n">>),
        git(R,["init","-qb","main"]),git(R,["config","user.name","pilot"]),
        git(R,["config","user.email","pilot@example.invalid"]),
        git(R,["add","apps"]),git(R,["commit","-qm","initial"]),
        erm_work_trust:remember(R),
        F(R)
    after lists:foreach(fun env/1,Old),file:del_dir_r(Root) end.
env({K,false})->os:unsetenv(K);
env({K,V})->os:putenv(K,unicode:characters_to_list(V)).

request(R,A) -> erm_work:request(["--repo",R|A]).
run(R,A) ->
    {ok,O}=request(R,A), _=json:encode(O),O.
add(R,P) -> maps:get(<<"id">>,run(R,["pilot-add",P,"--scope","apps/erm"])).
pin(R,M) -> maps:get(M,maps:get(<<"confirm">>,run(R,["pilot"]))).
enable(R,M) -> run(R,["pilot-mode",M,"--confirm",pin(R,M)]).
snapshot(H) ->
    [{P,crypto:hash(sha256,element(2,file:read_file(P)))} ||
        P <- filelib:wildcard(filename:join(binary_to_list(H),"*")),filelib:is_regular(P)].

observe(R) ->
    #{<<"id">>:=Old}=run(R,["session","Existing work","--scope","apps/erm"]),
    H=erm_work_worker:home(R),
    Log=filename:join(H,<<"prior.log">>),
    ok=erm_work_os:atomic_write(Log,<<"existing verification evidence">>),
    erm_work_store:with(R,true,fun(S)->
        erm_work_store:save(erm_work_store:event(S,Old,<<"verification">>,#{<<"log">>=>Log}))
    end),
    Before=snapshot(H),Refs=git(R,["show-ref"]),
    P= <<"Preserve indentation\n    ",(binary:copy(<<"x">>,1800))/binary>>,
    A=erm_work_os:lock(filename:join(H,<<"native.lock">>),fun()->
        Id=add(R,P),
        #{<<"mode">>:= <<"observer">>,<<"jobs">>:=[#{<<"action">>:= <<"create">>,<<"item">>:=null,
          <<"mode_allows">>:=false}],<<"observed_only">>:=[#{<<"item">>:=Old}]}=run(R,["pilot"]),
        Id
    end),
    ?assertMatch(#{prompt:=P},run(R,["pilot-detail",A])),
    ?assertEqual(Refs,git(R,["show-ref"])),
    ?assertEqual(Before,snapshot(H)),
    ?assertNot(erm_work_pilot:managed(#{<<"request_id">>=> <<"pilot-",A/binary>>})),
    ?assertNot(erm_work_pilot:allowed(<<"observer">>,dispatch)).

duplicates(R) ->
    Me=self(),
    [spawn(fun()->Me!{saved,add(R,"one request")} end) || _ <- lists:seq(1,8)],
    [Id]=lists:usort([receive {saved,I}->I after 5000->error(timeout) end || _<-lists:seq(1,8)]),
    Args=["--request-id","retry-1","--scope","apps/erm"],
    ?assertMatch(#{<<"id">>:=Id},run(R,["pilot-add","one request"|Args])),
    ?assertMatch({error,_},request(R,["pilot-add","other"|Args])),
    ?assertMatch({error,_},request(R,["pilot-add"," ","--scope","apps/erm"])),
    ?assertMatch({error,_},request(R,["pilot-add","oops","--scope","apps/erm,apps/demo"])),
    ?assertMatch({error,_},request(R,["pilot-add","oops","--scope","apps/erm","--after","unknown"])),
    ?assertMatch({error,_},request(R,["pilot-add",binary:copy(<<"z">>,32769)|Args])),
    [add(R,integer_to_binary(N)) || N<-lists:seq(2,256)],
    ?assertMatch({error,_},request(R,["pilot-add","overflow","--scope","apps/erm"])),
    ?assertEqual(256,length(maps:get(<<"jobs">>,status(R)))),
    run(R,["pilot-detach",Id]),
    ?assertNotEqual(Id,add(R,"one request")),
    ?assertMatch(#{detached:=true,prompt:= <<"one request">>},run(R,["pilot-detail",Id])).

with_node(R,F) ->
    Prev=application:get_env(erm,work_verification),
    application:set_env(erm,work_verification,#{enabled=>true,profile=>eunit,fixture_repos=>[R]}),
    try
        {ok,Node}=erm_work_sup:start_link(),unlink(Node),
        try F() after gen_server:stop(Node) end
    after
        case Prev of undefined -> application:unset_env(erm,work_verification);
                     {ok,Val} -> application:set_env(erm,work_verification,Val) end
    end.
wait(F,0) -> ?assert(F());
wait(F,N) -> case F() of true->ok;false->timer:sleep(100),wait(F,N-1) end.

assisted(R) ->
    P= <<"New request\n  line 2: ",(binary:copy(<<"x">>,1800))/binary>>,
    A=add(R,P),
    #{<<"id">>:=B}=run(R,["pilot-add","second","--scope","apps/erm","--after",A]),
    run(R,["pilot-hold",A]),
    enable(R,<<"assisted">>),
    ?assertMatch(#{<<"jobs">>:=[#{<<"action">>:= <<"hold">>},#{<<"id">>:=B,<<"action">>:= <<"wait">>}]},status(R)),
    run(R,["pilot-resume",A]),
    Ready=fun()->
        case status(R) of
            #{<<"jobs">>:=[#{<<"action">>:= <<"dispatch">>,<<"mode_allows">>:=false},
                             #{<<"action">>:= <<"wait">>}]}->true;
            _->false
        end end,
    with_node(R,fun()->wait(Ready,100) end),
    #{<<"items">>:=[#{<<"intent">>:=P,<<"state">>:= <<"exported">>,<<"pilot_id">>:=A,
                      <<"id">>:=Item}]}=run(R,["status"]),
    with_node(R,fun()->timer:sleep(1400),?assert(Ready()) end),
    ?assertMatch(#{<<"items">>:=[#{<<"id">>:=Item}]},run(R,["status"])).

uncertain(R) ->
    A=add(R,"interrupted"),
    enable(R,<<"automatic">>),
    update(context(R),fun(Q)->edit(Q,A,fun(J)->J#{lease:=#{action=><<"dispatch">>}} end) end),
    with_node(R,fun()->wait(fun()->
        [#{<<"action">>:=Act}]=maps:get(<<"jobs">>,status(R)), Act=:= <<"hold">> end,100) end),
    run(R,["pilot-resume",A]),
    ?assertMatch(#{<<"jobs">>:=[#{<<"action">>:= <<"hold">>}]},status(R)),
    ?assertMatch(#{<<"items">>:=[]},run(R,["status"])).

guards(R) ->
    C=context(R),
    M= <<"autonomous">>,
    Pin=pin(R,M),add(R,"new"),
    ?assertMatch({error,_},request(R,["pilot-mode",M,"--confirm",Pin])),
    ?assertMatch({error,_},request(R,["pilot-mode",M])),
    ?assertEqual(<<"observer">>,maps:get(mode,load(C))),
    enable(R,<<"automatic">>),
    ?assertThrow({work_error,_},erm_work_pilot:enqueue(R,<<"draft">>,<<"apps/erm">>,<<"s">>,<<"observer">>)),
    run(R,["pilot-mode","observer"]),
    File=maps:get(file,C),
    ok=file:change_mode(File,8#644),
    ?assertThrow({work_error,_},load(C)),
    ok=file:change_mode(File,8#600),
    ok=file:write_file(File,<<"damaged">>),
    ?assertMatch({error,_},request(R,["pilot-add","do not overwrite","--scope","apps/erm"])),
    ?assertEqual({ok,<<"damaged">>},file:read_file(File)),
    erm_work_trust:forget(R),
    ?assertThrow({work_error,_},status(R)).

action_limits_test() ->
    M= <<"main">>,K=erm_work_os:key(), T= <<"t">>, Id= <<"i">>, Prompt= <<"p">>, C= <<"c">>,
    J=#{id=>K,token=>T,item=>Id,scope=><<"apps/erm">>,prompt=>Prompt,depends=>null,candidate=>C,attempts=>[]},
    I=#{<<"pilot_id">>=>K,<<"request_id">>=><<"pilot-",K/binary>>,<<"token">>=>T,
        <<"codex_token">>=>T,<<"scope">>=><<"apps/erm">>,<<"intent">>=>Prompt,<<"security">>=>null,
        <<"state">>=><<"review">>,<<"candidate">>=>C,<<"preview_main">>=>M,<<"resolution">>=>null,
        <<"auto_error">>=><<"Candidate verification failed. Sandboxed EUnit command exited with status 1.">>},
    V=#{main=>M,items=>#{Id=>I}},
    ?assertMatch({repair,_},plan(J,#{},V)),
    A=#{action=><<"repair">>,input=>erm_work_pilot:input(repair,I,M)},
    ?assertMatch({hold,_},plan(J#{attempts:=[A]},#{},V)),
    ?assertMatch({hold,_},plan(J#{attempts:=[A,A,A]},#{},V)),
    ?assertMatch({hold,_},plan(J#{token:= <<"different">>},#{},V)),
    ?assertMatch({hold,_},plan(J,#{},V#{items:=#{Id=>I#{<<"suspended">>=>true}}})),
    ?assertNot(erm_work_pilot:allowed(<<"automatic">>,merge)),
    ?assert(erm_work_pilot:allowed(<<"autonomous">>,merge)),
    ?assertNot(erm_work_pilot:allowed(<<"autonomous">>,release)).
