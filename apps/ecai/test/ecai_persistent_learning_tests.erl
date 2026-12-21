-module(ecai_persistent_learning_tests).
-include_lib("eunit/include/eunit.hrl").
-define(P,ecai_persistent_learning).
-define(Ref,ecai_merge_session).
-define(A,<<"a">>).
-define(B,<<"b">>).
-define(C,<<"c">>).
-define(D,<<"d">>).
-define(KEY,<<"cli">>).

%% Reuse the small Track 33 counterexample. The first test receives a
%% confident but incorrect prediction. Its evidence must survive a restart.
tr(X,Y,R)->[[X,?A,[],-1],[Y,?B,[],R]].
seed()->[tr(1,1,0),tr(2,1,0),tr(2,0,0)].
q(1)->#{id=><<"first">>,traces=>seed(),tests=>[[?A,0,[1,0]],[?B,0,[5,9]]]};
q(2)->#{id=><<"second">>,traces=>seed(),tests=>[[?C,0,[5,0]],[?D,0,[3,1]]]}.
opts(#{tests:=Xs})->#{profiles=>[[I,I]||[I,_,_]<-Xs],mode=><<"online">>,loss=>9,bins=>[[2,0,8]]}.
sha(B)->binary:encode_hex(crypto:hash(sha256,B),lowercase).
deps(H)->[[<<"entry.erl">>,sha(<<"main">>)],[<<"helper.erl">>,sha(H)]].
deps()->deps(<<"v1">>).
trace(?A)->tr(1,0,7);
trace(?B)->tr(5,9,2);
trace(?C)->tr(5,0,1);
trace(?D)->tr(3,1,0).

fixture(Fun)->
    Base=filename:absname(os:getenv("TMPDIR","/tmp")),
    Dir=filename:join(Base,"ecai-persist-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok=file:make_dir(Dir),
    try Fun(filename:join(Dir,"owner.db")) after ok=file:del_dir_r(Dir) end.
owner(File,Fun)->
    {ok,P}=?P:start_link(File),
    try Fun(P) after ?P:stop(P) end.

%% Reconstruct the expected model from scratch for every job. Only the
%% reference receives previous test traces and updated bins explicitly.
job(P,Key,Deps,Q,O,Earlier,Bins)->
    Q0=Q#{traces=>maps:get(traces,Q)++Earlier},
    {ok,Ref}=?Ref:start_link(Q0,O#{bins=>Bins}),
    try
        {ok,F}=?P:begin_job(P,Key,Deps,Q,O),
        ?assertEqual(?Ref:forecast(Ref),F),
        Out=lists:foldl(fun([I,_,_],{Ts,Bs})->
            {ok,#{receipt:=R,bin:=K,rawResult:=Y},Ph}=V=?Ref:next(Ref,[I]),
            ?assertEqual(V,?P:next(P,[I])),
            T=trace(I),
            {ok,[Digest,Ticket,_,Ph]}=?Ref:observe(Ref,[I],R,T),
            {ok,[Digest,Ticket,_,Ph]}=?P:observe(P,[I],R,T),
            {Ts++[T],ecai_online_learning:update(Bs,K,Y,lists:last(lists:last(T)))}
        end,{Earlier,Bins},maps:get(tests,Q)),
        ?assertEqual(done,?P:next(P,[])),
        ok=?P:finish(P),
        Out
    after ?Ref:stop(Ref) end.
first(P,Key,Deps)->
    Q=q(1),O=opts(Q),
    job(P,Key,Deps,Q,O,[],maps:get(bins,O)).
second(P,{Ts,Bins})->
    ?assertEqual({hit,seed(),2},?P:lookup(P,?KEY,deps())),
    ?assert(lists:member([2,1,9],Bins)),
    Q=q(2),
    job(P,?KEY,deps(),Q,opts(Q),Ts,Bins),
    ?assertEqual({hit,seed(),4},?P:lookup(P,?KEY,deps())).

resident_parity_test()->
    fixture(fun(File)->owner(File,fun(P)->
        ?assertEqual(miss,?P:lookup(P,?KEY,deps())),
        second(P,first(P,?KEY,deps()))
    end) end).

restored_parity_test()->
    fixture(fun(File)->
        Earlier=owner(File,fun(P)->first(P,?KEY,deps()) end),
        owner(File,fun(P)->second(P,Earlier) end),
        owner(File,fun(P)->?assertEqual({hit,seed(),4},?P:lookup(P,?KEY,deps())) end)
    end).

dependency_replacement_test()->
    fixture(fun(File)->
        Other= <<"share">>,Next=deps(<<"v2">>),
        owner(File,fun(P)->
            first(P,?KEY,deps()),
            first(P,Other,deps()),
            ?assertEqual(miss,?P:lookup(P,?KEY,Next)),
            ?assertEqual(miss,?P:lookup(P,?KEY,tl(deps()))),
            ?assertEqual({hit,seed(),2},?P:lookup(P,Other,deps())),
            %% The new helper permits the same inputs and a new calibration.
            Seed2=[tr(1,1,2),tr(2,1,2),tr(2,0,2)],
            Q=(q(1))#{traces=>Seed2},O=(opts(Q))#{loss=>7,bins=>[[2,0,15]]},
            job(P,?KEY,Next,Q,O,[],maps:get(bins,O)),
            ?assertEqual(miss,?P:lookup(P,?KEY,deps())),
            ?assertEqual({hit,Seed2,2},?P:lookup(P,?KEY,Next))
        end),
        owner(File,fun(P)->
            ?assertEqual({hit,seed(),2},?P:lookup(P,Other,deps())),
            ?assertEqual(miss,?P:lookup(P,?KEY,deps())),
            ?assertMatch({hit,_,2},?P:lookup(P,?KEY,Next))
        end)
    end).

historical_overlap_test()->
    fixture(fun(File)->
        E=owner(File,fun(P)->first(P,?KEY,deps()) end),
        owner(File,fun(P)->
            Q=q(2),O=opts(Q),
            [?assertMatch({error,_},?P:begin_job(P,?KEY,deps(),Q#{tests=>[[?C,0,W],[?D,0,[3,1]]]},O))||
                W<-[[1,0],[1,0,3],[2,1],[2,0,5]]],
            second(P,E)
        end)
    end).

configuration_drift_test()->
    fixture(fun(File)->owner(File,fun(P)->
        E=first(P,?KEY,deps()),Q=q(2),O=opts(Q),
        ?assertMatch({error,_},?P:begin_job(P,?KEY,deps(),Q#{traces=>tl(seed())},O)),
        [?assertMatch({error,_},?P:begin_job(P,?KEY,deps(),Q,Bad))||
            Bad<-[O#{loss=>10},O#{bins=>[[2,0,9]]}]],
        second(P,E)
    end) end).

bad_inputs_test()->
    fixture(fun(File)->owner(File,fun(P)->
        Q=q(1),O=opts(Q),
        [?assertMatch({error,_},?P:begin_job(P,?KEY,D,Q,O))||
            D<-[[],lists:reverse(deps()),[hd(deps()),hd(deps())],[[<<"x">>,<<"bad">>]],bad]],
        ?assertMatch({error,_},?P:begin_job(P,<<>>,deps(),Q,O)),
        ?assertMatch({error,_},?P:begin_job(P,?KEY,deps(),Q#{tests=>[]},O)),
        ?assertMatch({error,_},?P:begin_job(P,?KEY,deps(),Q,O#{profiles=>[[?A,?A],[?B,?A]]})),
        ?assertMatch({error,_},?P:begin_job(P,?KEY,deps(),Q,O#{bins=>[[2,3,2]]})),
        first(P,?KEY,deps())
    end) end).

pending_receipt_test()->
    fixture(fun(File)->owner(File,fun(P)->
        Q=q(1),
        {ok,_}=?P:begin_job(P,?KEY,deps(),Q,opts(Q)),
        ?assertMatch({error,_},?P:begin_job(P,?KEY,deps(),Q,opts(Q))),
        ?assertMatch({error,_},?P:next(P,[?C])),
        {ok,#{receipt:=R},_}=Choice=?P:next(P,[?A]),
        ?assertEqual(Choice,?P:next(P,[?A])),
        ?assertMatch({error,_},?P:next(P,[?B])),
        ?assertMatch({error,_},?P:observe(P,[?A],<<>>,trace(?A))),
        ?assertMatch({error,_},?P:observe(P,[?A],R,trace(?B))),
        ?assertEqual(Choice,?P:next(P,[?A])),
        {ok,_}=?P:observe(P,[?A],R,trace(?A)),
        ?assertMatch({error,_},?P:observe(P,[?A],R,trace(?A))),
        ?assertMatch({error,_},?P:finish(P))
    end) end).

unfinished_job_test()->
    fixture(fun(File)->
        E=owner(File,fun(P)->first(P,?KEY,deps()) end),
        {ok,Before}=file:read_file(File),
        owner(File,fun(P)->
            Q=q(2),
            {ok,_}=?P:begin_job(P,?KEY,deps(),Q,opts(Q)),
            {ok,#{receipt:=R},_}=?P:next(P,[?C]),
            {ok,_}=?P:observe(P,[?C],R,trace(?C)),
            ?assertMatch({error,_},?P:finish(P))
        end),
        ?assertEqual({ok,Before},file:read_file(File)),
        owner(File,fun(P)->second(P,E) end)
    end).

complete_unpublished_test()->
    fixture(fun(File)->
        owner(File,fun(P)->
            Q=q(1),{ok,_}=?P:begin_job(P,?KEY,deps(),Q,opts(Q)),
            [begin
                {ok,#{receipt:=R},_}=?P:next(P,[I]),
                {ok,_}=?P:observe(P,[I],R,trace(I))
             end||I<-[?A,?B]],
            ?assertEqual(done,?P:next(P,[]))
        end),
        owner(File,fun(P)->?assertEqual(miss,?P:lookup(P,?KEY,deps())) end)
    end).

bad_checkpoint_test()->
    fixture(fun(File)->
        owner(File,fun(P)->first(P,?KEY,deps()) end),
        {ok,Data}=file:read_file(File),
        <<Prefix:16,X,Suffix/binary>>=Data,
        [begin
            ok=file:write_file(File,Bad),
            ?assertEqual({error,invalid_checkpoint},?P:start_link(File)),
            ?assertEqual({ok,Bad},file:read_file(File))
         end||Bad<-[<<>>,<<"not a checkpoint">>,binary:part(Data,0,byte_size(Data)-1),
                     <<Prefix:16,(X bxor 1),Suffix/binary>>]]
    end).

same_file_owner_test()->
    fixture(fun(File)->owner(File,fun(P)->
        ?assertEqual({error,{already_started,P}},?P:start_link(File))
    end) end).

abort_replacement_test()->
    fixture(fun(File)->owner(File,fun(P)->
        E=first(P,?KEY,deps()),
        Q=q(1),Next=deps(<<"changed">>),
        {ok,_}=?P:begin_job(P,?KEY,Next,Q,opts(Q)),
        {ok,#{receipt:=R},_}=?P:next(P,[?A]),
        {ok,_}=?P:observe(P,[?A],R,trace(?A)),
        ok=?P:abort(P),
        ?assertEqual(miss,?P:lookup(P,?KEY,Next)),
        second(P,E)
    end) end).

rename_failure_test()->
    fixture(fun(File)->
        owner(File,fun(P)->
            Q=q(1),{ok,_}=?P:begin_job(P,?KEY,deps(),Q,opts(Q)),
            [begin
                {ok,#{receipt:=R},_}=?P:next(P,[I]),
                {ok,_}=?P:observe(P,[I],R,trace(I))
             end||I<-[?A,?B]],
            ok=file:make_dir(File),
            ?assertEqual({error,checkpoint_failed},?P:finish(P)),
            ?assertEqual(miss,?P:lookup(P,?KEY,deps())),
            ok=file:del_dir(File),
            ?assertEqual({ok,[]},file:list_dir(filename:dirname(File))),
            ok=?P:finish(P)
        end),
        owner(File,fun(P)->?assertEqual({hit,seed(),2},?P:lookup(P,?KEY,deps())) end)
    end).

%% Process death before finish must not expose a partially changed owner.
crash_recovery_test()->
    fixture(fun(File)->
        {ok,P}=?P:start_link(File),
        E=first(P,?KEY,deps()),
        Q=q(2),{ok,_}=?P:begin_job(P,?KEY,deps(),Q,opts(Q)),
        {ok,#{receipt:=R},_}=?P:next(P,[?C]),
        {ok,_}=?P:observe(P,[?C],R,trace(?C)),
        Mon=monitor(process,P),unlink(P),exit(P,kill),
        receive {'DOWN',Mon,process,P,killed}->ok after 1000->error(timeout) end,
        owner(File,fun(Fresh)->second(Fresh,E) end)
    end).
