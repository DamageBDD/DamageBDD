%% Apache-2.0. Shell-only transaction planner. No keys or broadcast path.
-module(damage_mm_aedex_plan).
-export([prepare/4, amounts/1, pool_view/1, price/2, receipt/2]).
-import(damage_mm_aedex_math,[text/2]).

%% The chain module supplies the result of sequential, unsigned simulations.
%% Bind the simulation to both amounts, the receiver and the exact bytes of
%% the first transaction. Later steps always need a fresh preview.
prepare(C, Request, Deadline, Simulate) ->
    #{owner:=Owner,asset:=Asset,nonce:=Nonce,ttl:=TTL,gas_price:=Price,
      pool:=Pool,ae_balance:=AE,damage_balance:=D} = C,
    #{network:=Net,router:=Router,damage:=Legacy} = damage_mm_aedex_chain:contracts(),
    #{contract:=Token,mode:=Mode} = Asset,
    CanRoute = Mode =:= migrated andalso Token =/= Legacy,
    require(CanRoute orelse element(1,Request) =:= revoke, legacy_origin_transfer),
    {Calls,Quote,Verification,Info} = plan(C,Request,Router,Deadline,Simulate),
    [{Contract,Step,_,Value}|_] = Calls,
    #{tx:=Tx,max_fee:=MaxFee} = Info,
    require(AE >= Value+MaxFee,insufficient_ae),
    P = #{mode=>review_only,network=>Net,owner=>Owner,asset=>Asset,
          router=>Router,contract=>Contract,step=>Step,request=>Request,
          pool=>pool_view(Pool),nonce=>Nonce,ttl=>TTL,expires_ms=>Deadline,
          ae_balance=>text(ae,AE),damage_balance=>text(damage,D),
          damage_allowance=>allow(damage,maps:get(allowance,C)),
          amounts=>Quote,attached_ae=>text(ae,Value),gas_price_aettos=>Price,
          maximum_network_cost_ae=>text(ae,MaxFee),
          maximum_debit_ae=>text(ae,MaxFee+Value),
          checks=>Verification,tx_sha256=>digest(Tx),
          requires_new_preview=>length(Calls)>1},
    {P#{confirmation=>digest(term_to_binary(P,[deterministic]))},Tx}.

digest(B) -> binary:encode_hex(crypto:hash(sha256,B),lowercase).

plan(C,{revoke,Asset},R,_,Sim) ->
    {T,Prev} = token_allowance(C,Asset),
    require(is_integer(Prev) andalso Prev > 0,no_allowance_to_revoke),
    Calls = [{T,reset_allowance,[{ak,R}],0}],
    {[{tuple,{}}],Info} = Sim(C,Calls),
    {Calls,#{asset=>Asset,previous=>text(Asset,Prev),new=><<"0">>},reset_verified,Info};
plan(#{asset:=#{contract:=T},owner:=O,pool:=Pool}=C,{Action,Input,Bps},R,End,Sim)
  when Action=:=create; Action=:=add; Action=:=remove ->
    check_pool(Pool),
    Q = damage_mm_aedex_math:quote(Action,Input,Pool,Bps),
    #{damage:=D,ae:=A,lp:=L,min_damage:=MD,min_ae:=MA}=Q,
    {Asset,Need,Op} = case Action of
        remove ->
            require(maps:get(lp,Pool) >= L,insufficient_lp),
            {lp,L,{R,remove_liquidity_ae,[{ct,T},L,MD,MA,{ak,O},End],0}};
        _ ->
            MaxD = maps:get(max_damage,Q), MaxA = maps:get(max_ae,Q),
            require(maps:get(damage_balance,C) >= MaxD,insufficient_damage),
            require(maps:get(ae_balance,C) > MaxA,insufficient_ae),
            {damage,MaxD,{R,add_liquidity_ae,[{ct,T},MaxD,MD,MA,{ak,O},{some,1000},End],MaxA}}
    end,
    {Approved,Prev} = token_allowance(C,Asset),
    require(Prev=:=none orelse Prev=<Need,revoke_excess_allowance),
    Calls = approve(Approved,R,Prev,Need)++[Op],
    Info = case Action of
        remove -> simulate_exit(C,Calls,Sim,D,A);
        _ -> simulate_entry(C,Calls,Sim,Q,End)
    end,
    View = (amounts(Q))#{ae_per_damage=>price(D,A),approval_asset=>Asset,
                         required_allowance=>text(Asset,Need)},
    {Calls,View,case Action of remove -> exit_verified; _ -> round_trip_verified end,Info}.

check_pool(absent) -> ok;
check_pool(#{synchronized:=true,held_lp:=0}) -> ok;
check_pool(#{synchronized:=false}) -> error(unsynchronized_reserves);
check_pool(_) -> error(pair_holds_lp).

token_allowance(#{asset:=#{contract:=T},allowance:=N},damage) -> {T,N};
token_allowance(#{pool:=#{id:=P,allowance:=N}},lp) -> {P,N};
token_allowance(_,_) -> error(invalid_allowance_asset).

approve(_,_,N,N) -> [];
approve(T,R,none,N) -> [{T,create_allowance,[{ak,R},N],0}];
approve(T,R,Old,N) -> [{T,change_allowance,[{ak,R},N-Old],0}].

%% A router's return tuple alone is insufficient: the wrong transfer source
%% can make a successful burn leave DAMAGE inside the pair.
simulate_exit(#{asset:=#{contract:=T},owner:=O,damage_balance:=Start,
                pool:=#{id:=P,damage:=Reserve}}=C,Calls,Sim,D,A) ->
    {Out,Info} = Sim(C,Calls++balances(T,O,P)),
    [{tuple,{D,A}},Owner,Pair] = strip_approval(Calls,Out),
    deltas(Owner,Pair,Start+D,Reserve-D),
    Info.

simulate_entry(#{asset:=#{contract:=T},owner:=O,damage_balance:=Start,
                 pool:=Pool}=C,Calls,Sim,#{damage:=D,ae:=A,lp:=L},End) ->
    #{factory:=F,wae:=W,router:=R}=damage_mm_aedex_chain:contracts(),
    Lookup = {F,get_pair,[{ct,T},{ct,W}],0},
    {Added,Info} = Sim(C,Calls++[Lookup]),
    [{tuple,{D,A,L}},{variant,[0,1],1,{Id}}] = strip_approval(Calls,Added),
    P = damage_mm_aedex_chain:contract(Id),
    {Before,Supply,Prev} = case Pool of
        absent -> {0,L+1000,none};
        #{id:=P,damage:=RD,supply:=S,allowance:=N} -> {RD,S+L,N};
        _ -> error(pool_identity_changed)
    end,
    OutD = L*(Before+D) div Supply,
    OutA = L*(case Pool of absent -> A; #{ae:=RA} -> RA+A end) div Supply,
    require(OutD>0 andalso OutA>0,aedex_liquidity_dust),
    %% Repeat the same prefix from the same top. No LP approval or removal
    %% created for this proof can ever reach the signer.
    Exit = approve(P,R,Prev,L)++[{R,remove_liquidity_ae,[{ct,T},L,OutD,OutA,{ak,O},End],0}],
    {All,#{tx:=First}} = Sim(C,Calls++Exit++balances(T,O,P)),
    require(First=:=maps:get(tx,Info),simulation_prefix_changed),
    [{tuple,{D,A,L}}|Burned] = strip_approval(Calls,All),
    [{tuple,{OutD,OutA}},Owner,Pair] = strip_approval(Exit,Burned),
    deltas(Owner,Pair,Start-D+OutD,Before+D-OutD),
    Info.

strip_approval([_],Values) -> Values;
strip_approval([_,_],[{tuple,{}}|Values]) -> Values;
strip_approval(_,_) -> error(approval_simulation_mismatch).

balances(T,O,P) -> [{T,balance,[{ak,O}],0},{T,balance,[{ak,P}],0}].
deltas({variant,[0,1],1,{Owner}},{variant,[0,1],1,{Pair}},Owner,Pair) -> ok;
deltas(_,_,_,_) -> error(damage_redemption_mismatch).

%% A mined transaction may execute against a later pool state. Accept the
%% reviewed bounds, report actual amounts and never silently accept a zero LP.
receipt(#{step:=Step,amounts:=Q},V) ->
    case {Step,V} of
        {add_liquidity_ae,{tuple,{D,A,L}}} ->
            true = positive(L),
            true = within(D,min_damage,max_damage,damage,Q) andalso within(A,min_ae,max_ae,ae,Q),
            amounts(#{damage=>D,ae=>A,lp=>L});
        {remove_liquidity_ae,{tuple,{D,A}}} ->
            true = minimum(D,min_damage,damage,Q) andalso minimum(A,min_ae,ae,Q),
            amounts(#{damage=>D,ae=>A});
        {F,{tuple,{}}} when F=:=create_allowance; F=:=change_allowance; F=:=reset_allowance ->
            allowance_updated
    end.
positive(N) -> is_integer(N) andalso N>0.
minimum(N,Key,Unit,Q) ->
    positive(N) andalso N>=damage_mm_aedex_math:atoms(Unit,maps:get(Key,Q)).
within(N,Lower,Upper,Unit,Q) ->
    minimum(N,Lower,Unit,Q) andalso N=<damage_mm_aedex_math:atoms(Unit,maps:get(Upper,Q)).

amounts(Map) ->
    maps:map(fun(K,V) ->
        case K of
            lp -> text(lp,V);
            A when A=:=ae; A=:=min_ae; A=:=max_ae -> text(ae,V);
            _ -> text(damage,V)
        end
    end,Map).

price(D,A) when D>0 -> text(ae,A*100000000 div D);
price(_,_) -> undefined.

pool_view(absent) -> absent;
pool_view(#{damage:=D,ae:=A,lp:=LP,supply:=S,allowance:=N,held_lp:=H}=P) ->
    Share = case S of 0 -> 0; _ -> LP*10000 div S end,
    P#{damage:=text(damage,D),ae:=text(ae,A),lp:=text(lp,LP),supply:=text(lp,S),
       ae_per_damage=>price(D,A),allowance:=allow(lp,N),held_lp:=text(lp,H),
       share_bps_floor=>Share}.

allow(_,none) -> none;
allow(Asset,N) -> text(Asset,N).
require(true,_) -> ok;
require(false,Reason) -> error(Reason).
