%% Pure response validation and chain identity tests.
-module(damage_mm_aedex_chain_tests).
-include_lib("eunit/include/eunit.hrl").
-define(M,damage_mm_aedex_chain).
-define(H,<<"th_fixture">>).
-define(O,<<"ak_caller">>).
-define(T,<<"ct_target">>).
some(N) -> {variant,[0,1],1,{N}}.

receipt_identity_test() ->
    Pending = #{tx_hash=>?H,owner=>?O,nonce=>2,contract=>?T},
    Inner = #{<<"caller_id">>=>?O,<<"contract_id">>=>?T,<<"nonce">>=>2},
    Tx = #{<<"hash">>=>?H,<<"block_height">>=>45,<<"tx">>=>Inner},
    Call = #{<<"caller_id">>=>?O,<<"contract_id">>=>?T,<<"caller_nonce">>=>2,
             <<"return_type">>=><<"revert">>,<<"height">>=>45},
    Info = #{<<"call_info">>=>Call},
    ?assertEqual({rejected,45},?M:parse_receipt(Pending,Tx,Info)),
    ?assertError(_,?M:parse_receipt(Pending,Tx#{<<"block_height">> := -1},Info)),
    ?assertError(_,?M:parse_receipt(Pending,Tx#{<<"hash">> := <<"th_other">>},Info)),
    lists:foreach(fun(K) ->
        ?assertError(_,?M:parse_receipt(Pending,Tx,#{<<"call_info">>=>Call#{K:=wrong}}))
    end,maps:keys(Call)),
    lists:foreach(fun(K) ->
        ?assertError(_,?M:parse_receipt(Pending,Tx#{<<"tx">>:=Inner#{K:=wrong}},Info))
    end,maps:keys(Inner)).

simulation_identity_test() ->
    Call = #{<<"caller_id">>=>?O,<<"contract_id">>=>?T,<<"caller_nonce">>=>1,
             <<"return_type">>=><<"ok">>,<<"return_value">>=><<"cb_fixture">>},
    Attempt = fun(C) ->
        ?M:decode(#{<<"result">>=><<"ok">>,<<"call_obj">>=>C},
                  {?T,add_liquidity_ae,[],1},#{owner=>?O},1)
    end,
    lists:foreach(fun(K) ->
        ?assertError({simulation_failed,add_liquidity_ae},Attempt(Call#{K:=wrong}))
    end,[<<"return_type">>,<<"caller_id">>,<<"contract_id">>,<<"caller_nonce">>]),
    ?assertError({simulation_failed,add_liquidity_ae},Attempt(#{})).

reserve_order_test() ->
    #{wae:=WAE}=?M:contracts(),
    {contract_pubkey,Raw}=aeser_api_encoder:decode(WAE),
    Wrapped = {contract,Raw}, Token={contract,<<0:256>>}, Id=?M:contract(Token),
    Pool = fun(T0,T1,D,A) ->
        ?M:position(Id,?T,T0,T1,{tuple,{D,A,123}},30,some(3),some(0),
                    {some(20),some(10)},some(0))
    end,
    P = Pool(Wrapped,Token,10,20),
    ?assertEqual(P,Pool(Token,Wrapped,20,10)),
    ?assertMatch(#{damage:=20,ae:=10,lp:=3,synchronized:=true},P),
    ?assertMatch(#{synchronized:=false},Pool(Wrapped,Token,11,20)),
    ?assertError(wrong_pool_tokens,Pool(Token,Token,20,10)).

migrated_asset_pin_test() ->
    Address = <<"ct_candidate">>,
    Digest = binary:copy(<<"a">>,64),
    Setting = #{contract=>Address,mode=>migrated,code_sha256=>Digest},
    Inspect = fun(Id) -> #{contract=>Id,code_sha256=>Digest} end,
    ?assertMatch(#{symbol:= <<"DAMAGE">>,contract:=Address},?M:asset(Setting,Inspect)),
    ?assertError(aedex_code_mismatch,
        ?M:asset(Setting#{code_sha256:=binary:copy(<<"0">>,64)},Inspect)),
    lists:foreach(fun(Id) ->
        ?assertError(invalid_aedex_token,?M:asset(Setting#{contract:=Id},undefined))
    end,maps:values(?M:contracts())),
    lists:foreach(fun(Input) ->
        ?assertError(invalid_aedex_token,?M:asset(Input,undefined))
    end,[Setting#{allow_legacy=>true},Setting#{mode:=legacy},maps:remove(code_sha256,Setting),
         Setting#{code_sha256:= <<>>},Setting#{contract:= <<"ak_owner">>}]).
