%% Apache-2.0. Pure allocation policy. No network, wallet mutations or floats.
-module(damage_mm_allocation).
-export([options/1, size/2, capacity/3, select_inputs/4, btc/1, request_hash/1]).
-define(MAX_SATS, 2100000000000000).

options(P) when is_map(P) ->
    Allowed=[amount,mode,request_id,reserve_sats,max_fee_sats,max_fee_bps,minconf,feerate],
    need(maps:keys(maps:without(Allowed,P))=:=[],invalid_allocation_option),
    M=maps:merge(#{mode=>preview,reserve_sats=>100000,max_fee_sats=>1000,
                  max_fee_bps=>50,minconf=>1,feerate=><<"slow">>},P),
    Amount=amount(maps:get(amount,M,undefined)),
    Mode=maps:get(mode,M),need(lists:member(Mode,[preview,prepare,send]),invalid_allocation_mode),
    lists:foreach(fun({K,Lo,Hi})->V=maps:get(K,M),
        need(is_integer(V) andalso V>=Lo andalso V=<Hi,invalid_allocation_limit)
    end,[{reserve_sats,0,?MAX_SATS},{max_fee_sats,1,10000000},
         {max_fee_bps,1,10000},{minconf,1,10000}]),
    Rate=maps:get(feerate,M),
    need(lists:member(Rate,[<<"slow">>,<<"normal">>]) orelse valid_rate(Rate),invalid_allocation_feerate),
    Id=maps:get(request_id,M,undefined),
    need((Mode=:=preview andalso Id=:=undefined) orelse valid_request_id(Id),allocation_request_id_required),
    M#{amount=>Amount};
options(_)->error(invalid_allocation_request).

amount({sats,N}) when is_integer(N),N>0,N=< ?MAX_SATS->{sats,N};
amount({btc,B}) when is_binary(B);is_list(B);is_integer(B) ->
    D=damage_mm_math:dec(B), Unit=10000000000,
    need(D rem Unit=:=0,btc_amount_has_sub_satoshi_precision),
    amount({sats,D div Unit});
amount({percent,V}) when is_binary(V);is_list(V);is_integer(V) ->
    D=damage_mm_math:dec(V), S=damage_mm_math:scale(),
    need(D>0 andalso D=<100*S,invalid_allocation_percentage),
    %% Canonical decimal string; 10 means 10 percent, not 0.10 percent.
    {percent,damage_mm_math:fmt(D)};
amount(_)->error(invalid_allocation_amount).

size(P,Wallet) ->
    need(maps:get(network,Wallet,undefined)=:= <<"bitcoin">>,node_wallet_not_bitcoin_mainnet),
    C=capacity(maps:get(outputs,Wallet),maps:get(reserve_sats,P),maps:get(minconf,P)),
    Absolute=maps:get(max_fee_sats,P),
    Base=max(0,maps:get(input_capacity_sats,C)-Absolute),
    N=case maps:get(amount,P) of
        {sats,V}->V;
        {percent,V}->Base*damage_mm_math:dec(V) div (100*damage_mm_math:scale())
    end,
    need(N>0,allocation_below_one_satoshi),
    Fee=min(Absolute,N*maps:get(max_fee_bps,P) div 10000),
    need(Fee>0,allocation_fee_limit_below_one_satoshi),
    need(N+Fee=<maps:get(input_capacity_sats,C),insufficient_allocation_capacity),
    C#{amount_sats=>N,amount_btc=>btc(N),percentage_base_sats=>Base,
       percentage_basis=>spendable_inputs_after_untouched_reserve_and_max_fee,
       requested_amount=>maps:get(amount,P),max_fee_sats=>Fee,
       absolute_fee_cap_sats=>Absolute,max_fee_bps=>maps:get(max_fee_bps,P),
       max_total_debit_sats=>N+Fee,reserve_sats=>maps:get(reserve_sats,P)}.

capacity(Outputs,Reserve,MinConf) ->
    {Free,Native,Eligible}=eligible_inputs(Outputs,Reserve,MinConf),
    #{confirmed_unreserved_sats=>sum(Free),confirmed_native_segwit_sats=>sum(Native),
      input_capacity_sats=>sum(Eligible),untouched_reserve_floor_sats=>Reserve,
      excluded_channel_funds=>true}.

select_inputs(Outputs,Need,Reserve,MinConf)->
    {_,_,Eligible}=eligible_inputs(Outputs,Reserve,MinConf),
    take_inputs(Eligible,Need,0,[]).
eligible_inputs(Outputs,Reserve,MinConf) when is_list(Outputs),length(Outputs)=<10000 ->
    Free=[U||U<-Outputs,maps:get(reserved,U)=:=false,maps:get(confirmations,U)>=MinConf],
    %% Larger-first selection avoids consuming a small reserve coin first and
    %% then discovering the remaining large coin would consume that reserve.
    %% Skip oversized coins; never count change as confirmed untouched funds.
    Native=lists:sort(fun(A,B)->
        {maps:get(sats,A),maps:get(outpoint,A)}>{maps:get(sats,B),maps:get(outpoint,B)}
    end,[U||U<-Free,maps:get(native_segwit,U)=:=true]),
    Eligible=fit_inputs(Native,max(0,sum(Free)-Reserve),0,[],0),
    {Free,Native,Eligible};
eligible_inputs(_,_,_)->error(invalid_wallet_outputs).
sum(Inputs)->lists:sum([maps:get(sats,U)||U<-Inputs]).
fit_inputs([U|Rest],Limit,Sum,Acc,Count) when Count<100 ->
    N=maps:get(sats,U),need(is_integer(N) andalso N>0,invalid_wallet_amount),
    case Sum+N=<Limit of
        true->fit_inputs(Rest,Limit,Sum+N,[U|Acc],Count+1);
        false->fit_inputs(Rest,Limit,Sum,Acc,Count)
    end;
fit_inputs(_,_,_,Acc,_)->lists:reverse(Acc).
take_inputs(_,Need,Sum,Acc) when Sum>=Need -> lists:reverse(Acc);
take_inputs([U|Rest],Need,Sum,Acc)->take_inputs(Rest,Need,Sum+maps:get(sats,U),[U|Acc]);
take_inputs([],_,_,_)->error(insufficient_allocation_capacity).

btc(N) when is_integer(N),N>=0->damage_mm_math:fmt(N*10000000000).
request_hash(P)->damage_mm_math:hex(crypto:hash(sha256,
    term_to_binary(maps:without([mode,request_id],P),[deterministic]))).
valid_request_id(B) when is_binary(B),byte_size(B)>=1,byte_size(B)=<128 ->
    re:run(B,<<"^[A-Za-z0-9._:-]+$">>,[{capture,none}])=:=match;
valid_request_id(_)->false.
valid_rate(B) when is_binary(B),byte_size(B)=<16 ->
    re:run(B,<<"^[1-9][0-9]{0,7}perkw$">>,[{capture,none}])=:=match;
valid_rate(_)->false.
need(true,_)->ok;
need(false,R)->error(R).
