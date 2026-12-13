-module(ecai_release_nft_tests).
-include_lib("eunit/include/eunit.hrl").
-export([network_id/0,issuer/0,read/3,prepare/2,submit/1]).

network_id()-><<"ae_test">>.
issuer()-><<"11111111111111111111111111111111">>.
recipient()-><<"22222222222222222222222222222222">>.
read(_,"protocol_version",[])-><<"ecai-release-nft/1">>;
read(_,"minter",[])->issuer();
read(_,"receipt_for_release",[_])->maps:get(receipt,mock(),none).
prepare(B,_)->
    put_mock((mock())#{prepared=>B,prepares=>maps:get(prepares,mock(),0)+1}),
    {ok,#{signed_tx=><<"tx_fixed_nonce">>,tx_hash=><<"th_fixed">>,fee_max_aettos=>90,nonce=>1}}.
submit(#{signed_tx:=<<"tx_fixed_nonce">>,tx_hash:=<<"th_fixed">>})->
    put_mock((mock())#{posts=>maps:get(posts,mock(),0)+1}),{error,timeout}.
mock()->persistent_term:get({?MODULE,mock},#{}).
put_mock(M)->persistent_term:put({?MODULE,mock},M).

bounded_serialized_fee_test()->
    F=#{amount=>0,abi_version=>3,ttl=>0,call_data=><<"encoded calldata">>,nonce=>1,gas=>20,gas_price=>3,fee=>10},
    Expected=maps:with([nonce,gas,gas_price,fee],F),
    ?assertEqual(ok,ecai_release_ae_chain:validate_call_fields(F,Expected,70)),
    ?assertMatch({error,_},ecai_release_ae_chain:validate_call_fields(F,Expected,69)),
    ?assertMatch({error,_},ecai_release_ae_chain:validate_call_fields(F#{amount=>1},Expected,1000)),
    ?assertMatch({error,_},ecai_release_ae_chain:validate_call_fields(F#{gas=>100},Expected,1000)),
    ?assertMatch({error,_},ecai_release_ae_chain:validate_call_fields(F#{abi_version=>1},Expected,1000)).

identity_separates_chain_and_digest_test()->
    A=#{network_id=><<"ae_test">>,contract_id=><<"ct_one">>,issuer=>issuer(),release_id=><<"digest">>},
    ?assertNotEqual(ecai_release_nft:operation_id(A),ecai_release_nft:operation_id(A#{network_id=><<"ae_mainnet">>})),
    ?assertNotEqual(ecai_release_nft:operation_id(A),ecai_release_nft:operation_id(A#{release_id=><<"another">>})),
    ?assertEqual(ecai_release_nft:operation_id(A),ecai_release_nft:operation_id(A#{recipient=><<"different">>})).

ambiguous_post_restart_confirm_and_reorg_test()->with_services(fun(E,G,_Token)->
    {pending,A}=ecai_release_nft:publish(E,<<"ipfs://manifest">>,G,<<"workflow">>),
    ?assertEqual(reconcile_required,maps:get(status,A)),
    ?assertEqual(false,maps:is_key(transaction,A)),
    ?assertEqual(1,maps:get(posts,mock())),
    Id=maps:get(operation_id,A),
    ok=gen_server:stop(ecai_release_nft),{ok,_}=ecai_release_nft:start_link(),
    {pending,_}=ecai_release_nft:publish(E,<<"ipfs://manifest">>,G,<<"workflow">>),
    ?assertEqual(1,maps:get(posts,mock())),?assertEqual(1,maps:get(prepares,mock())),
    ?assertEqual(1,maps:get(reservation_count,ecai_autonomy_policy:status())),
    Receipt=receipt(A,10),put_mock((mock())#{receipt=>{some,Receipt}}),
    {pending,Pending}=ecai_release_nft:reconcile(Id),
    ?assertEqual(awaiting_confirmations,maps:get(status,Pending)),
    put_mock((mock())#{receipt=>{some,setelement(7,Receipt,12)}}),
    {ok,Confirmed}=ecai_release_nft:reconcile(Id),?assertEqual(confirmed,maps:get(status,Confirmed)),
    put_mock((mock())#{receipt=>none}),
    {pending,Reorg}=ecai_release_nft:reconcile(Id),?assertEqual(reconcile_required,maps:get(status,Reorg)),
    ?assertEqual(1,maps:get(posts,mock()))
end).

immutable_binding_and_receipt_test()->with_services(fun(E,G,_Token)->
    {pending,A}=ecai_release_nft:publish(E,<<"ipfs://manifest">>,G,<<"workflow">>),
    ?assertEqual({error,publication_binding_conflict},
        ecai_release_nft:publish(E,<<"ipfs://changed">>,G,<<"workflow">>)),
    R=receipt(A,12),
    ?assertMatch({ok,_},ecai_release_nft:verify_receipt(R,A)),
    ?assertEqual({error,receipt_binding_conflict},ecai_release_nft:verify_receipt(setelement(2,R,<<1:256>>),A)),
    ?assertEqual({error,receipt_binding_conflict},ecai_release_nft:verify_receipt(setelement(5,R,issuer()),A)),
    ?assertEqual(1,maps:get(posts,mock()))
end).

revocation_prevents_new_publication_test()->with_services(fun(E,G,Token)->
    {ok,_}=ecai_autonomy_policy:revoke(maps:get(id,G),Token),
    ?assertEqual({error,grant_inactive},ecai_release_nft:publish(E,<<"ipfs://manifest">>,G,<<"workflow">>)),
    ?assertEqual(0,maps:get(posts,mock(),0))
end).

receipt(A,Top)->{1,binary:decode_hex(maps:get(release_id,A)),maps:get(manifest_uri,A),issuer(),recipient(),10,Top}.

with_services(F)->
    Dir=filename:join("/tmp","ecai-release-nft-"++integer_to_list(erlang:unique_integer([positive]))),
    Token=crypto:strong_rand_bytes(32),
    C=#{enabled=>true,network_id=>network_id(),contract_id=><<"ct_mock">>,issuer=>issuer(),
        recipient=>recipient(),confirmations=>3,gas_limit=>20,gas_price=>3,tx_fee_aettos=>10},
    {Pub,Priv}=crypto:generate_key(eddsa,ed25519),
    {ok,Unsigned}=ecai_release_package:create(ecai_release_package:example()),
    {ok,E}=ecai_release_package:sign(Unsigned,<<"owner-release-key">>,Priv),
    Keys=[autonomy_state_root,release_nft,release_nft_chain_module,autonomy_trusted_release_keys],
    Previous=[{K,application:get_env(ecai,K)}||K<-Keys],
    application:set_env(ecai,autonomy_state_root,Dir),application:set_env(ecai,release_nft,C),
    application:set_env(ecai,release_nft_chain_module,?MODULE),
    application:set_env(ecai,autonomy_trusted_release_keys,#{<<"owner-release-key">>=>Pub}),
    put_mock(#{receipt=>none,posts=>0,prepares=>0}),
    {ok,_}=ecai_workflow_journal:start_link(#{state_root=>Dir}),
    {ok,_}=ecai_autonomy_policy:start_link(#{state_root=>Dir,owner_token=>Token}),
    {ok,_}=ecai_release_nft:start_link(),
    G0=#{id=><<"release-owner">>,owner=><<"owner">>,enabled=>true,actions=>#{mint_release=>true},
         scope=>#{node=>atom_to_binary(node(),utf8),nft=>maps:with([network_id,contract_id,issuer,recipient],C)},
         nft=>#{max_fee_aettos=>100},limits=>#{mint_release_daily_fee_aettos=>100}},
    {ok,G}=ecai_autonomy_policy:install(G0,Token),
    try F(E,G,Token)
    after
        lists:foreach(fun(N)->case whereis(N) of undefined->ok;_->gen_server:stop(N) end end,
                      [ecai_release_nft,ecai_autonomy_policy,ecai_workflow_journal]),
        lists:foreach(fun({K,undefined})->application:unset_env(ecai,K);
                         ({K,{ok,V}})->application:set_env(ecai,K,V) end,Previous),
        persistent_term:erase({?MODULE,mock}),file:del_dir_r(Dir)
    end.
