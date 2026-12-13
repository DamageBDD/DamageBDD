%% Narrow Aeternity transport for software-release anchoring. The maximum cost
%% is checked on the serialized unsigned call BEFORE signing or broadcasting.
%% No payment amount, paying-for wrapper, gas escalation or generic entrypoint.
-module(ecai_release_ae_chain).
-export([network_id/0, issuer/0, read/3, prepare/2, submit/1, contract_path/0,
         validate_call_fields/3]).

contract_path()->damage_ae:contract_path(ecai,"ecai_release_nft.aes").
network_id()->bin(vanillae:network_id()).
issuer()->account(maps:get(public_key,signer())).
read(Config,Function,Args)->
    damage_ae:contract_call_dry(signer(),maps:get(contract_id,Config),contract_path(),Function,Args).

prepare(Binding,Config)->
    KeyPair=signer(), Account=account(maps:get(public_key,KeyPair)),
    true=Account=:=maps:get(issuer,Binding), true=network_id()=:=maps:get(network_id,Binding),
    Ct=maps:get(contract_id,Binding),
    Gas=positive(maps:get(gas_limit,Config)), Price=positive(maps:get(gas_price,Config)),
    Fee=positive(maps:get(tx_fee_aettos,Config)), Cap=positive(maps:get(fee_max_aettos,Binding)),
    true=Fee+Gas*Price=<Cap,
    {ok,Nonce}=vanillae:next_nonce(Account),
    {ok,AACI}=vanillae:prepare_contract(contract_path()),
    Args=[binary:decode_hex(maps:get(operation_id,Binding)),
          binary:decode_hex(maps:get(release_id,Binding)),maps:get(manifest_uri,Binding),
          maps:get(recipient,Binding),{none}],
    {ok,Unsigned}=vanillae:contract_call(Account,Nonce,Gas,Price,Fee,0,AACI,Ct,"mint_release",Args),
    {transaction,TxBin}=aeser_api_encoder:decode(Unsigned),
    Template=[{caller_id,id},{nonce,int},{contract_id,id},{abi_version,int},{fee,int},
              {ttl,int},{amount,int},{gas,int},{gas_price,int},{call_data,binary}],
    Fields=maps:from_list(aeser_chain_objects:deserialize(contract_call_tx,1,Template,TxBin)),
    {account,CallerRaw}=aeser_id:specialize(maps:get(caller_id,Fields)),
    {contract,ContractRaw}=aeser_id:specialize(maps:get(contract_id,Fields)),
    {ok,CallerRaw}=aeser_api_encoder:safe_decode(account_pubkey,Account),
    {ok,ContractRaw}=aeser_api_encoder:safe_decode(contract_pubkey,Ct),
    ok=validate_call_fields(Fields,#{nonce=>Nonce,gas=>Gas,gas_price=>Price,fee=>Fee},Cap),
    %% Round-trip the decoded fields so an unsupported serializer cannot smuggle
    %% a second transaction or trailing bytes into the signed payload.
    TxBin=aeser_chain_objects:serialize(contract_call_tx,1,Template,
        [{K,maps:get(K,Fields)}||{K,_}<-Template]),
    Signature=damage_ae:make_transaction_signature_base58(maps:get(private_key,KeyPair),Unsigned),
    Signed=damage_ae:attach_signature_base58(Unsigned,Signature),
    {transaction,SignedBin}=aeser_api_encoder:decode(Signed),
    TxHash=aeser_api_encoder:encode(tx_hash,enacl:generichash(32,SignedBin)),
    {ok,#{signed_tx=>Signed,tx_hash=>TxHash,fee_max_aettos=>Fee+Gas*Price,nonce=>Nonce}}.

validate_call_fields(F,Expected,Cap) ->
    try
        0=maps:get(amount,F), 3=maps:get(abi_version,F),
        true=is_integer(maps:get(ttl,F)) andalso maps:get(ttl,F)>=0,
        positive(maps:get(nonce,F)), true=is_binary(maps:get(call_data,F)),
        true=byte_size(maps:get(call_data,F))>0,
        lists:foreach(fun(K)->true=maps:get(K,F)=:=maps:get(K,Expected) end,[nonce,gas,gas_price,fee]),
        Fee=positive(maps:get(fee,F)),Gas=positive(maps:get(gas,F)),Price=positive(maps:get(gas_price,F)),
        true=is_integer(Cap) andalso Fee+Gas*Price=<Cap, ok
    catch _:_->{error,transaction_fee_or_binding_mismatch} end.

submit(#{signed_tx:=Signed,tx_hash:=Expected}) ->
    {transaction,Bytes}=aeser_api_encoder:decode(Signed),
    Expected=aeser_api_encoder:encode(tx_hash,enacl:generichash(32,Bytes)),
    vanillae:post_tx(Signed).

signer()->case secrets:node_keypair() of
    #{public_key:=_,private_key:=_}=K->K; _->error(signer_unavailable)
end.
account(<<_:256>>=K)->aeser_api_encoder:encode(account_pubkey,K);
account(K)->bin(K).
bin(B) when is_binary(B)->B;bin(L) when is_list(L)->unicode:characters_to_binary(L).
positive(I) when is_integer(I),I>0->I;positive(_)->error(invalid_chain_fee_policy).
