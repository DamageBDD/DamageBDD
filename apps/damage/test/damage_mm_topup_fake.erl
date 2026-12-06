-module(damage_mm_topup_fake).
-compile({no_auto_import,[get/1]}).
-export([reset/0,get/1,set/2,credentials/0,snapshot/1,btc_deposit/1,btc_deposits/1,
         info/0,address/1,prepare/1,send/1,discard/1,transactions/0,fixture/0]).
reset()->
    U1=#{outpoint=><<(binary:copy(<<"01">>,32))/binary,":0">>,sats=>20000,
         confirmations=>6,reserved=>false,native_segwit=>true},
    U2=U1#{outpoint=><<(binary:copy(<<"02">>,32))/binary,":0">>,sats=>50000},
    case ets:info(?MODULE) of
        undefined -> ets:new(?MODULE,[named_table,public,set]);
        _ -> ets:delete_all_objects(?MODULE)
    end,
    ets:insert(?MODULE,{state,#{uid=><<"123">>,node_id=><<"node-1">>,outputs=>[U1,U2],mode=>normal,
        deposits=>[],posts=>0,prepares=>0,discards=>0}}),ok.
get(K)->[{state,S}]=ets:lookup(?MODULE,state),maps:get(K,S).
set(K,V)->[{state,S}]=ets:lookup(?MODULE,state),ets:insert(?MODULE,{state,S#{K=>V}}),ok.
credentials()->#{}.
snapshot(_)->#{uid=>get(uid),balances=>#{}}.
btc_deposit(_)->#{address=><<"fixture-address">>,chain=><<"BTC">>,deposit_min_btc=><<"0.0001">>}.
btc_deposits(_)->get(deposits).
info()->#{network=><<"bitcoin">>,node_id=>get(node_id),height=>1000,outputs=>get(outputs)}.
address(_)-><<"0014",(binary:copy(<<"11">>,20))/binary>>.
prepare(_)->
    set(prepares,get(prepares)+1),
    [U1,U2]=get(outputs),set(outputs,[U1#{reserved=>true},U2]),
    case get(mode) of
        prepare_timeout->error(timeout);
        _-> {Hex,Txid}=fixture(),#{unsigned_tx=>Hex,txid=>Txid}
    end.
send(T)->
    set(posts,get(posts)+1),
    case get(mode) of send_timeout->error(timeout);_->#{txid=>T} end.
discard(T)->set(discards,get(discards)+1),#{txid=>T}.
transactions()->[].
fixture()->
    Script=damage_mm_topup_tx:unhex(address(none)),Change= <<0,20,0:160>>,
    Raw= <<2:32/little,1,(binary:copy(<<1>>,32))/binary,0:32/little,0,
           16#fffffffd:32/little,2,10000:64/little,22,Script/binary,
           8800:64/little,22,Change/binary,0:32/little>>,
    {damage_mm_math:hex(Raw),damage_mm_topup_tx:txid(Raw)}.
