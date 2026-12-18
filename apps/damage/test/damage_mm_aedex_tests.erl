%% Apache-2.0. Real journal and review logic. No HTTP client or signing key.
-module(damage_mm_aedex_tests).
-include_lib("eunit/include/eunit.hrl").
-define(M,damage_mm_aedex).
-define(TX,<<"tx_fixture">>).
-define(HASH,<<"th_fixture">>).

fixture() ->
    E = erlang:system_time(millisecond)+100000,
    C = #{owner=><<"ak_user">>,asset=>#{mode=>migrated,contract=><<"ct_v2">>},
          nonce=>12,ttl=>10000,gas_price=>1000000000,ae_balance=>100000000000000000,
          damage_balance=>5000000,pool=>absent,allowance=>10},
    Sim = fun(_,_) -> {[{tuple,{}}],#{tx=>?TX,max_fee=>2000}} end,
    {P,?TX}=?M:review(C,{revoke,damage},E,Sim),
    P.

with_store(F) ->
    Prev = [{K,application:get_env(damage,K)} || K<-[mm_state_dir,aedex_token]],
    Dir = filename:join("/tmp","damage-aedex-"++binary_to_list(
        binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok = file:make_dir(Dir),
    try
        application:set_env(damage,mm_state_dir,Dir),
        application:unset_env(damage,aedex_token),
        F(Dir)
    after
        lists:foreach(fun
            ({K,undefined}) -> application:unset_env(damage,K);
            ({K,{ok,V}}) -> application:set_env(damage,K,V)
        end,Prev),
        file:del_dir_r(Dir)
    end.

offline_test() ->
    with_store(fun(Dir) ->
        ?assertMatch(#{configured_mode:=legacy},?M:contracts()),
        ?assertMatch({ok,#{mode:=arithmetic_only,initial_ae_per_damage:= <<"0.5">>}},
            ?M:estimate_create(<<"2">>,<<"1">>)),
        ?assertEqual({error,legacy_origin_transfer},?M:create_preview(<<"2">>,<<"1">>)),
        ?assertEqual({error,legacy_origin_transfer},?M:add_preview(<<"2">>,<<"1">>,50)),
        ?assertEqual({error,legacy_origin_transfer},?M:remove_preview(all,50)),
        ?assertEqual({ok,none},?M:reconcile()),
        ?assertEqual({ok,[]},file:list_dir(Dir))
    end).

review_integrity_test() ->
    #{confirmation:=Hash,expires_ms:=End}=P = fixture(),
    Confirm = {confirm_aedex,Hash},
    ?assertEqual(ok,?M:verify(P,Confirm,End-1)),
    ?assertError(expired_preview,?M:verify(P,Confirm,End)),
    ?assertError(expired_preview,?M:verify(P,Confirm,End-120001)),
    ?assertEqual({error,explicit_confirmation_required},?M:confirm(P,{confirm_aedex,<<"bad">>})),
    lists:foreach(fun(K) ->
        ?assertEqual({error,preview_changed},?M:confirm(P#{K:=tampered},Confirm))
    end,[step,contract,owner,request,tx_sha256,maximum_debit_ae,asset,nonce,ttl,pool]),
    ?assertError(preview_changed,?M:submit(P,<<"tx_other">>,undefined,undefined)).

post(?TX,Save) ->
    ok = Save(?HASH),
    {ok,#{pending:=#{tx_hash:=?HASH,step:=reset_allowance}}} = ?M:journal(),
    {uncertain,?HASH,timeout}.

pending_and_reconciliation_test() ->
    with_store(fun(_) ->
        P = fixture(),
        ?assertMatch({error,#{status:=pending,tx_hash:=?HASH}},
            ?M:submit(P,?TX,fun post/2,fun(_) -> error(missing) end)),
        {ok,#{pending:=Pending,history:=[]}}=?M:journal(),
        ?assertNot(maps:is_key(tx,Pending)),
        ?assertError(pending_transaction,?M:submit(P,?TX,undefined,undefined)),
        ?assertMatch({error,#{status:=pending,reason:=mined_result_mismatch,action:=manual_review}},
            ?M:settle(Pending,fun(_) -> {ok,12,42} end)),
        ?assertMatch({error,#{status:=pending}},?M:settle(Pending,fun(_) -> {rejected,0} end)),
        ?assertMatch({ok,#{status:=mined,result:=allowance_updated}},
            ?M:settle(Pending,fun(_) -> {ok,15,{tuple,{}}} end)),
        ?assertMatch({ok,#{pending:=none,history:=[#{height:=15}]}},?M:journal()),
        ?assertError(nonce_already_mined,?M:submit(P,?TX,undefined,undefined))
    end).

expired_unknown_test() ->
    with_store(fun(_) ->
        ?assertMatch({error,#{status:=pending,reason:=missing_after_ttl,action:=manual_review}},
            ?M:submit(fixture(),?TX,fun post/2,fun(_) -> {unresolved,missing_after_ttl} end)),
        ?assertMatch({ok,#{pending:=#{tx_hash:=?HASH},history:=[]}},?M:journal()),
        ?assertError(pending_transaction,?M:submit(fixture(),?TX,undefined,undefined))
    end).

rejected_receipt_test() ->
    with_store(fun(_) ->
        ?assertMatch({error,#{status:=rejected,tx_hash:=?HASH}},
            ?M:submit(fixture(),?TX,fun post/2,fun(_) -> {rejected,55} end)),
        ?assertMatch({ok,#{pending:=none,history:=[#{status:=rejected}]}},?M:journal())
    end).

lost_reply_test() ->
    with_store(fun(_) ->
        Lost = fun(T,S) -> post(T,S),exit(simulated_disconnect) end,
        ?assertMatch({error,#{status:=pending}},?M:submit(fixture(),?TX,Lost,fun(_) -> timeout end)),
        ?assertMatch({ok,#{pending:=#{tx_hash:=?HASH}}},?M:journal())
    end).

failure_before_submission_test() ->
    with_store(fun(Dir) ->
        Pre = fun(_,_) -> {not_submitted,fate_preflight_failed} end,
        ?assertEqual({error,fate_preflight_failed},?M:submit(fixture(),?TX,Pre,undefined)),
        ?assertEqual({ok,[]},file:list_dir(Dir)),
        ok = file:write_file(filename:join(Dir,"aedex-mainnet.v1"),<<"bad">>),
        ?assertEqual({error,corrupt_market_maker_state},?M:journal()),
        ?assertError(corrupt_market_maker_state,?M:submit(fixture(),?TX,undefined,undefined))
    end).
