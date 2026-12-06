%% Apache-2.0. Bounded decoder for the NON-WITNESS unsigned tx from CLN txprepare.
%% Exact integer satoshis; fail closed on unsupported encoding. No signing.
-module(damage_mm_topup_tx).
-export([decode/1,verify/4,unhex/1,txid/1]).

decode(Hex) ->
    Raw=unhex(Hex), true=byte_size(Raw)=<1000000,
    <<Version:32/little-unsigned,R0/binary>>=Raw,
    true=Version=:=1 orelse Version=:=2,
    {NI,R1}=compact(R0), true=NI>0 andalso NI=<100,
    {Inputs,R2}=inputs(NI,R1,[]),
    true=length(Inputs)=:=length(lists:usort(Inputs)),
    {NO,R3}=compact(R2), true=NO>0 andalso NO=<2,
    {Outputs,<<_LockTime:32/little-unsigned>>}=outputs(NO,R3,0,[]),
    #{txid=>txid(Raw),inputs=>Inputs,outputs=>Outputs}.
verify(Tx,Selected,ScriptHex,Amount) ->
    Script=unhex(ScriptHex),
    InputAmounts=maps:from_list([{maps:get(outpoint,U),maps:get(sats,U)}||U<-Selected]),
    TotalIn=lists:sum([maps:get(K,InputAmounts)||K<-maps:get(inputs,Tx)]),
    Os=maps:get(outputs,Tx), TotalOut=lists:sum([maps:get(sats,O)||O<-Os]),
    [Deposit]=[O||O<-Os,maps:get(script,O)=:=Script],
    Amount=maps:get(sats,Deposit), true=TotalIn>=TotalOut,
    #{fee_sats=>TotalIn-TotalOut,deposit_vout=>maps:get(index,Deposit),
      spent_inputs=>maps:get(inputs,Tx)}.
inputs(0,R,Acc)->{lists:reverse(Acc),R};
inputs(N,<<Hash:32/binary,Vout:32/little-unsigned,R0/binary>>,Acc)->
    {Len,R1}=compact(R0),true=Len=<10000,
    <<_Script:Len/binary,_Sequence:32/little-unsigned,R2/binary>>=R1,
    Id=damage_mm_math:hex(reverse(Hash)),
    inputs(N-1,R2,[<<Id/binary,":",(integer_to_binary(Vout))/binary>>|Acc]).
outputs(0,R,_,Acc)->{lists:reverse(Acc),R};
outputs(N,<<Value:64/little-unsigned,R0/binary>>,I,Acc)->
    true=Value>0 andalso Value=<2100000000000000,
    {Len,R1}=compact(R0),true=Len>0 andalso Len=<10000,
    <<Script:Len/binary,R2/binary>>=R1,
    outputs(N-1,R2,I+1,[#{index=>I,sats=>Value,script=>Script}|Acc]).
compact(<<N:8,R/binary>>) when N<253 -> {N,R};
compact(<<253,N:16/little-unsigned,R/binary>>) when N>=253 -> {N,R};
compact(<<254,N:32/little-unsigned,R/binary>>) when N>65535 -> {N,R};
compact(<<255,N:64/little-unsigned,R/binary>>) when N>4294967295 -> {N,R}.
unhex(B) when is_binary(B),byte_size(B)>0,byte_size(B)=<2000000,byte_size(B) rem 2=:=0 ->
    match=re:run(B,<<"^[0-9a-fA-F]+$">>,[{capture,none}]),
    << <<(binary_to_integer(<<A,C>>,16))>> || <<A,C>> <= B >>.
txid(Raw)->damage_mm_math:hex(reverse(crypto:hash(sha256,crypto:hash(sha256,Raw)))).
reverse(B)->list_to_binary(lists:reverse(binary_to_list(B))).
