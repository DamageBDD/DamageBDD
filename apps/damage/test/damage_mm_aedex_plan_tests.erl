%% Apache-2.0. Exercise the real planner with ordered unsigned chain responses.
-module(damage_mm_aedex_plan_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_aedex_plan, [prepare/4, receipt/2]).

-define(TOKEN, <<"ct_migrated_fixture">>).
-define(OWNER, <<"ak_owner_fixture">>).
-define(END, 1797582812000).
-define(UNIT, {tuple,{}}).
-define(AE, 1000000000000000000).
-define(D, 100000000).
-define(TX, <<"tx_reviewed_head">>).

pair() -> aeser_api_encoder:encode(contract_pubkey, <<1:256>>).
router() -> maps:get(router, damage_mm_aedex_chain:contracts()).
some(X) -> {variant,[0,1],1,{X}}.
lookup() ->
    #{factory:=F,wae:=W} = damage_mm_aedex_chain:contracts(),
    {F,get_pair,[{ct,?TOKEN},{ct,W}],0}.
pool() ->
    #{id=>pair(),damage=>30000,ae=>20000,lp=>600,supply=>10000,
      allowance=>none,synchronized=>true,held_lp=>0}.
context(Pool) ->
    #{owner=>?OWNER,asset=>#{contract=>?TOKEN,mode=>migrated},
      nonce=>25,ttl=>301,gas_price=>1000000000,pool=>Pool,
      ae_balance=>2*?AE,damage_balance=>2*?D,allowance=>none}.
balances() ->
    [{?TOKEN,balance,[{ak,?OWNER}],0},{?TOKEN,balance,[{ak,pair()}],0}].
add(D,MinD,MinA,A) ->
    {router(),add_liquidity_ae,[{ct,?TOKEN},D,MinD,MinA,{ak,?OWNER},{some,1000},?END],A}.
burn(L,D,A) ->
    {router(),remove_liquidity_ae,[{ct,?TOKEN},L,D,A,{ak,?OWNER},?END],0}.
approve(T,Type,N) -> {T,Type,[{ak,router()},N],0}.
deposit(D,A) ->
    #{damage=>damage_mm_aedex_math:text(damage,D),ae=>damage_mm_aedex_math:text(ae,A)}.
withdraw() -> {remove,#{lp=>damage_mm_aedex_math:text(lp,100)},50}.

%% Check the exact argument order, recipient, amount, deadline, allowance
%% target and second-pass prefix. A changed snapshot must also fail.
simulate(C,Request,Steps) ->
    Ref = make_ref(),
    put(Ref,Steps),
    Sim = fun(Snapshot,Calls) ->
        ?assertEqual(C,Snapshot),
        [{Expected,Result,First}|Rest] = get(Ref),
        ?assertEqual(Expected,Calls),
        put(Ref,Rest),
        {Result,#{tx=>First,max_fee=>41}}
    end,
    try
        {Preview,?TX} = prepare(C,Request,?END,Sim),
        ?assertEqual([],get(Ref)),
        Preview
    after erase(Ref) end.

create_steps() ->
    L = 9999999999000,
    OutD = ?D-1,
    OutA = ?AE-100000000,
    Prefix = [approve(?TOKEN,create_allowance,?D),add(?D,?D,?AE,?AE)],
    Exit = [approve(pair(),create_allowance,L),burn(L,OutD,OutA)],
    Added = [?UNIT,{tuple,{?D,?AE,L}}],
    [{Prefix++[lookup()],Added++[some({contract,<<1:256>>})],?TX},
     {Prefix++Exit++balances(),Added++[?UNIT,{tuple,{OutD,OutA}},some(?D+OutD),some(1)],?TX}].

create_requires_separate_approval_test() ->
    P = simulate(context(absent),{create,deposit(?D,?AE),0},create_steps()),
    ?assertMatch(#{mode:=review_only,owner:=?OWNER,contract:=?TOKEN,
                   step:=create_allowance,requires_new_preview:=true,
                   attached_ae:= <<"0">>,checks:=round_trip_verified,
                   amounts:=#{max_ae:= <<"1">>,max_damage:= <<"1">>,
                              approval_asset:=damage,required_allowance:= <<"1">>,
                              ae_per_damage:= <<"1">>}}, P),
    ?assertEqual(allowance_updated,receipt(P,?UNIT)),
    ?assertEqual(binary:encode_hex(crypto:hash(sha256,?TX),lowercase),maps:get(tx_sha256,P)),
    ?assertEqual(binary:encode_hex(crypto:hash(sha256,term_to_binary(
                  maps:remove(confirmation,P),[deterministic])),lowercase),maps:get(confirmation,P)).

create_already_approved_test() ->
    Steps = [{tl(Calls),tl(Values),Tx} || {Calls,Values,Tx} <- create_steps()],
    C = (context(absent))#{allowance:=?D},
    P = simulate(C,{create,deposit(?D,?AE),0},Steps),
    ?assertMatch(#{step:=add_liquidity_ae,requires_new_preview:=false,
                   attached_ae:= <<"1">>,maximum_debit_ae:= <<"1.000000000000000041">>}, P),
    ?assertEqual(router(),maps:get(contract,P)).

add_steps() ->
    %% The router consumes 200 of the 201 aettos attached. Burning the new
    %% LP immediately returns 300 DAMAGE base units for the 301 deposited.
    Add = add(301,298,198,201),
    Added = {tuple,{301,200,100}},
    Exit = [approve(pair(),change_allowance,50),burn(100,300,200)],
    [{[Add,lookup()],[Added,some({contract,<<1:256>>})],?TX},
     {[Add|Exit]++balances(),[Added,?UNIT,{tuple,{300,200}},some(2*?D-1),some(30001)],?TX}].

add_existing_pool_test() ->
    C = (context((pool())#{allowance:=50}))#{allowance:=301},
    P = simulate(C,{add,deposit(301,201),100},add_steps()),
    ?assertMatch(#{step:=add_liquidity_ae,requires_new_preview:=false,
                   pool:=#{share_bps_floor:=600},checks:=round_trip_verified,
                   amounts:=#{max_ae:= <<"0.000000000000000201">>,
                              ae:= <<"0.0000000000000002">>}},P),
    ?assertEqual(#{damage=><<"0.00000298">>,ae=><<"0.000000000000000201">>,
                   lp=><<"0.0000000000000001">>},receipt(P,{tuple,{298,201,100}})),
    lists:foreach(fun(V) -> ?assertError(_,receipt(P,{tuple,V})) end,
                  [{297,201,1},{298,197,1},{302,200,1},{298,202,1},{301,200,0},{301,200,1.5}]).

withdraw_steps() ->
    [{[burn(100,299,199)|balances()],[{tuple,{300,200}},some(2*?D+300),some(29700)],?TX}].

remove_existing_pool_test() ->
    C = context((pool())#{allowance:=100}),
    P = simulate(C,withdraw(),withdraw_steps()),
    ?assertMatch(#{step:=remove_liquidity_ae,checks:=exit_verified,
                   attached_ae:= <<"0">>,requires_new_preview:=false,
                   amounts:=#{approval_asset:=lp}},P),
    ?assertEqual(#{damage=><<"0.00000299">>,ae=><<"0.000000000000000199">>},
                 receipt(P,{tuple,{299,199}})),
    ?assertMatch(#{damage:=_,ae:=_},receipt(P,{tuple,{319,207}})),
    lists:foreach(fun(V) -> ?assertError(_,receipt(P,{tuple,V})) end,
                  [{298,200},{300,198},{300,0},{300,200,0},{}]).

remove_approval_deltas_test() ->
    [{Calls,Out,Tx}] = withdraw_steps(),
    lists:foreach(fun({Old,Type,Amount}) ->
        C = context((pool())#{allowance:=Old}),
        Steps = [{[approve(pair(),Type,Amount)|Calls],[?UNIT|Out],Tx}],
        P = simulate(C,withdraw(),Steps),
        ?assertEqual(pair(),maps:get(contract,P)),
        ?assertMatch(#{step:=Type,requires_new_preview:=true,checks:=exit_verified},P)
    end,[{none,create_allowance,100},{0,change_allowance,100},{35,change_allowance,65}]).

legacy_revoke_only_test() ->
    Legacy = maps:get(damage,damage_mm_aedex_chain:contracts()),
    C = (context(absent))#{asset:=#{contract=>Legacy,mode=>legacy},allowance:=10},
    ?assertError(legacy_origin_transfer,simulate(C,{create,deposit(?D,?AE),0},[])),
    ?assertError(legacy_origin_transfer,simulate(C#{asset:=#{contract=>Legacy,mode=>migrated}},
                                               {create,deposit(?D,?AE),0},[])),
    P = simulate(C,{revoke,damage},[{[{Legacy,reset_allowance,[{ak,router()}],0}],[?UNIT],?TX}]),
    ?assertMatch(#{checks:=reset_verified,step:=reset_allowance,contract:=Legacy},P),
    ?assertError(no_allowance_to_revoke,
                 simulate(C#{allowance:=0},{revoke,damage},[])).

bad_router_response_test() ->
    C = (context((pool())#{allowance:=50}))#{allowance:=301},
    Add = {add,deposit(301,201),100},
    [{Entry,[Result,Pair],Tx}=First,{All,Values,_}] = add_steps(),
    ?assertError(pool_identity_changed,
                 simulate(C,Add,[{Entry,[Result,some({contract,<<2:256>>})],Tx}])),
    ?assertError(_,simulate(C,Add,[{Entry,[{tuple,{301,201,100}},Pair],Tx}])),
    ?assertError(simulation_prefix_changed,
                 simulate(C,Add,[First,{All,Values,<<"tx_changed">>}])),
    ?assertError(damage_redemption_mismatch,
                 simulate(C,Add,[First,{All,lists:sublist(Values,3)++[some(2*?D-301),some(30301)],Tx}])).

bad_exit_test() ->
    C = context((pool())#{allowance:=100}),
    [{Calls,[Out,Owner,Pair],Tx}] = withdraw_steps(),
    lists:foreach(fun({O,P}) ->
        ?assertError(damage_redemption_mismatch,
                     simulate(C,withdraw(),[{Calls,[Out,O,P],Tx}]))
    end,[{some(2*?D),Pair},{Owner,some(30000)},{Owner,{variant,[0,1],0,{}}}]),
    ?assertError(_,simulate(C,withdraw(),[{Calls,[{tuple,{299,200}},Owner,Pair],Tx}])).

unsafe_snapshot_test() ->
    C = context(absent),
    Create = {create,deposit(?D,?AE),0},
    ?assertError(insufficient_damage,simulate(C#{damage_balance:=?D-1},Create,[])),
    ?assertError(insufficient_ae,simulate(C#{ae_balance:=?AE},Create,[])),
    ?assertError(revoke_excess_allowance,simulate(C#{allowance:=?D+1},Create,[])),
    ?assertError(unsynchronized_reserves,simulate(context((pool())#{synchronized:=false}),withdraw(),[])),
    ?assertError(pair_holds_lp,simulate(context((pool())#{held_lp:=1}),withdraw(),[])),
    ?assertError(insufficient_lp,simulate(context((pool())#{lp:=99}),withdraw(),[])),
    ?assertError(revoke_excess_allowance,simulate(context((pool())#{allowance:=101}),withdraw(),[])).
