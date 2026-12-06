%% Apache-2.0. Explicit node CLN ON-CHAIN wallet bridge. No Lightning payments.
-module(damage_mm_topup_wallet).
-export([info/0,balance_info/0,address/1,prepare/1,send/1,discard/1,transactions/0]).
-import(damage_mm_math,[field/3]).
-ifdef(TEST).
-export([lightning_summary/1]).
-endif.
info() ->
    I=object(cln:getinfo()), F=object(cln:list_funds()),
    wallet_info(I,F).

%% Read-only dashboard snapshot. Channel funds never enter allocation sizing.
balance_info() ->
    I=object(cln:getinfo()), F=object(cln:list_funds()),
    (wallet_info(I,F))#{lightning=>lightning_summary(field(channels,F,undefined))}.

wallet_info(I,F) ->
    <<"bitcoin">>=field(network,I,undefined),
    H=field(blockheight,I,undefined),true=is_integer(H) andalso H>0,
    Rows=field(outputs,F,undefined),true=is_list(Rows) andalso length(Rows)=<10000,
    #{node_id=>field(id,I,undefined),network=><<"bitcoin">>,height=>H,
      outputs=>[output(R,H)||R<-Rows]}.
output(R,H)->
    Tx=field(txid,R,undefined),true=is_binary(Tx) andalso byte_size(Tx)=:=64,
    _=damage_mm_topup_tx:unhex(Tx),
    V=field(output,R,undefined),true=is_integer(V) andalso V>=0,
    Ms=msats(field(amount_msat,R,undefined)),true=Ms rem 1000=:=0,
    Conf=case {field(status,R,undefined),field(blockheight,R,undefined)} of
        {<<"confirmed">>,BH} when is_integer(BH),BH>0,BH=<H -> H-BH+1;
        _ -> 0
    end,
    #{outpoint=><<(string:lowercase(Tx))/binary,":",(integer_to_binary(V))/binary>>,
      sats=>Ms div 1000,status=>field(status,R,undefined),
      confirmations=>Conf,reserved=>field(reserved,R,true),
      native_segwit=>native(field(scriptpubkey,R,<<>>))}.
native(<<"0014",H:40/binary>>)->hex_ok(H);
native(<<"0020",H:64/binary>>)->hex_ok(H);
native(<<"5120",H:64/binary>>)->hex_ok(H);
native(_)->false.
hex_ok(H)->try _=damage_mm_topup_tx:unhex(H),true catch _:_ -> false end.
msats(I) when is_integer(I),I>=0->I;
msats(B) when is_binary(B)->
    case re:run(B,<<"^([0-9]+)(msat)?$">>,[{capture,[1],binary}]) of
        {match,[N]}->binary_to_integer(N);
        _->error(invalid_wallet_amount)
    end.
address(Address) ->
    {ok,Chain}=bitcoin:getblockchaininfo(), <<"main">>=field(chain,Chain,undefined),
    {ok,V}=bitcoin:validateaddress(Address),true=field(isvalid,V,false),
    field(scriptPubKey,V,undefined).
prepare(P)->
    Address=maps:get(address,P), Amount=maps:get(amount_sats,P),
    object(cln:txprepare([#{Address=>Amount}],#{feerate=>maps:get(feerate,P),
        minconf=>maps:get(minconf,P),utxos=>[maps:get(outpoint,U)||U<-maps:get(selected,P)]})).
send(Txid)->object(cln:txsend(Txid)).
discard(Txid)->object(cln:txdiscard(Txid)).
transactions()->field(transactions,object(cln:list_transactions()),[]).
object({ok,M}) when is_map(M)->object(M);
object(M) when is_map(M)->
    case field(error,M,undefined) of undefined->M;_->error(node_wallet_rpc_failed) end;
object(_)->error(node_wallet_rpc_failed).

%% Report the local channel balance, NOT routing spendability or channel capacity.
%% Missing/malformed channel data is unknown, never a fabricated zero balance.
lightning_summary(Rows) when is_list(Rows),length(Rows)=<10000 ->
    try
        Local=lists:sum([msats(field(our_amount_msat,R,undefined))||R<-Rows]),
        #{state=>reported,local_msat=>integer_to_binary(Local),
          local_sats=>integer_to_binary(Local div 1000),channel_count=>length(Rows),
          connected_channels=>length([R||R<-Rows,field(connected,R,false)=:=true]),
          allocation_eligible=>false}
    catch _:_ -> #{state=>unavailable,allocation_eligible=>false} end;
lightning_summary(_) -> #{state=>unavailable,allocation_eligible=>false}.
