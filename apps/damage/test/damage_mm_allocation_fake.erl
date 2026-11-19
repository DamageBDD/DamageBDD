-module(damage_mm_allocation_fake).
-compile({no_auto_import,[get/1]}).
-export([reset/0,get/1,set/2,credentials/0,snapshot/1,btc_deposit/1,btc_deposits/1,
         info/0,address/1,prepare/1,send/1,discard/1,transactions/0]).
reset()->
    U=#{outpoint=><<(binary:copy(<<"01">>,32))/binary,":0">>,sats=>20000,
        confirmations=>6,reserved=>false,native_segwit=>true},
    V=U#{outpoint=><<(binary:copy(<<"02">>,32))/binary,":0">>,sats=>50000},
    case ets:info(?MODULE) of undefined->ets:new(?MODULE,[named_table,public,set]);_->ets:delete_all_objects(?MODULE) end,
    ets:insert(?MODULE,{state,#{uid=><<"123">>,node_id=><<"node-1">>,address=><<"fixture-address">>,
        mode=>normal,fee=>250,snapshots=>0,outputs=>[U,V],prepares=>0,posts=>0,discards=>0,deposits=>[]}}),ok.
get(K)->[{state,S}]=ets:lookup(?MODULE,state),maps:get(K,S).
set(K,V)->[{state,S}]=ets:lookup(?MODULE,state),ets:insert(?MODULE,{state,S#{K=>V}}),ok.
credentials()->#{}.
snapshot(_)->
    N=get(snapshots)+1,set(snapshots,N),
    case {get(mode),N} of {fail_second_snapshot,2}->error(exchange_transport_error);_->ok end,
    #{uid=>get(uid),balances=>#{}}.
btc_deposit(_)->#{address=>get(address),chain=><<"BTC">>,deposit_min_btc=><<"0.00001">>}.
btc_deposits(_)->get(deposits).
info()->#{network=><<"bitcoin">>,node_id=>get(node_id),height=>1000,outputs=>get(outputs)}.
address(_)-><<"0014",(binary:copy(<<"11">>,20))/binary>>.
prepare(P)->
    set(prepares,get(prepares)+1),Sel=maps:get(selected,P),
    Keys=[maps:get(outpoint,U)||U<-Sel],
    set(outputs,[case lists:member(maps:get(outpoint,U),Keys) of true->U#{reserved=>true};false->U end||U<-get(outputs)]),
    case get(mode) of
        prepare_timeout->error(timeout);
        _->
            In=iolist_to_binary([input(U)||U<-Sel]),NI=length(Sel),N=maps:get(amount_sats,P),
            Script=damage_mm_topup_tx:unhex(address(none)),Change= <<0,20,0:160>>,
            Left=lists:sum([maps:get(sats,U)||U<-Sel])-N-get(fee),true=Left>0,
            Raw= <<2:32/little,NI,In/binary,2,N:64/little,22,Script/binary,
                   Left:64/little,22,Change/binary,0:32/little>>,
            #{txid=>damage_mm_topup_tx:txid(Raw),unsigned_tx=>damage_mm_math:hex(Raw)}
    end.
input(U)->
    [Id,V]=binary:split(maps:get(outpoint,U),<<":">>),Hash=damage_mm_topup_tx:unhex(Id),
    Rev=list_to_binary(lists:reverse(binary_to_list(Hash))),Index=binary_to_integer(V),
    <<Rev/binary,Index:32/little,0,16#fffffffd:32/little>>.
send(Id)->set(posts,get(posts)+1),case get(mode) of send_timeout->error(timeout);_->#{txid=>Id} end.
discard(Id)->set(discards,get(discards)+1),#{txid=>Id}.
transactions()->[].
