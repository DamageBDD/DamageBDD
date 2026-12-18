%% Run with real vanillae + aeserialization + aebytecode. No wallet or HTTP.
-module(damage_mm_aedex_wire_tests).
-include_lib("eunit/include/eunit.hrl").

payable_wire_test() ->
    #{router:=Router,wae:=Wae,factory:=Factory,damage:=Legacy} =
        damage_mm_aedex_chain:contracts(),
    lists:foreach(fun(Id) ->
        {contract_pubkey,Raw} = aeser_api_encoder:decode(Id),
        ?assertEqual(Id,aeser_api_encoder:encode(contract_pubkey,Raw))
    end,[Router,Wae,Factory,Legacy]),
    O = aeser_api_encoder:encode(account_pubkey,<<7:256>>),
    T = aeser_api_encoder:encode(contract_pubkey,<<8:256>>),
    C = #{owner=>O,gas_price=>1000000000,ttl=>129},
    End = 1797582812000,
    Amount = 500000000000000000,
    Call = {Router,add_liquidity_ae,[{ct,T},100,100,Amount,{ak,O},{some,1000},End],Amount},
    #{tx:=Tx,max_fee:=Max} = damage_mm_aedex_chain:build(C,Call,42),
    #{contract_id:=Target,amount:=Amount,ttl:=129,nonce:=42,abi_version:=3,
      caller_id:=Caller,call_data:=Data,gas:=Gas,gas_price:=Price} =
        vanillae:decode_contract_call(Tx),
    ?assertEqual(Router,aeser_api_encoder:encode(contract_pubkey,
                 aeser_id:specialize(Target,contract))),
    ?assertEqual(<<7:256>>,aeser_id:specialize(Caller,account)),
    ?assert(Max > Gas*Price),
    ?assertEqual({ok,[{contract,<<8:256>>},100,100,Amount,{address,<<7:256>>},
                      {variant,[0,1],1,{1000}},End]},
                 aeb_fate_abi:decode_calldata("add_liquidity_ae",Data)).
