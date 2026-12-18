%% Apache-2.0. Read-only study of an unquoted account. No worker control,
%% configuration writes, journal writes, wallet calls, cancellations or orders.
-module(damage_mm_bootstrap).
-export([options/1,report/8,watch/2,bounds/5]).
-ifdef(TEST).
-export([watch_with/4]).
-endif.
-import(damage_mm_math,[dec/1,fmt/1,scale/0,up/2,down/2,ceil_div/2]).
-define(S,<<"DAMAGEUSDT">>).
-define(INTERVAL,10000).

options(Opts) ->
    Defaults=#{target_usdt=><<"1.95">>,min_trade_usdt=><<"1">>,
               history_days=>30,shock_bps=>2000,reference=>none},
    try
        []=maps:keys(maps:without(maps:keys(Defaults),Opts)),
        #{target_usdt:=Target,min_trade_usdt:=Min,history_days:=Days,
          shock_bps:=Shock,reference:=Input}=All=maps:merge(Defaults,Opts),
        true=dec(Target)>0,
        true=dec(Min)>0 andalso dec(Min)=<dec(1000000000),
        true=is_integer(Days) andalso Days>=1 andalso Days=<90,
        true=is_integer(Shock) andalso Shock>=1 andalso Shock=<10000,
        ok=valid_input(Input),{ok,All}
    catch _:_ -> {error,invalid_bootstrap_options} end.

%% This is an operator-declared scenario, never evidence of a verified source.
%% Use a fixed observation and expiry even when polling for multiple samples.
valid_input(none) -> ok;
valid_input(#{price:=P,source:=Label,observed_ms:=At,expires_at_ms:=End}=In)
  when map_size(In)=:=4,is_binary(P),is_binary(Label),byte_size(Label)=<64,
       is_integer(At),At>0,is_integer(End),End>At,End-At=<3600000 ->
    match=re:run(Label,<<"^[a-zA-Z0-9][a-zA-Z0-9_.-]*\\z">>,[{capture,none}]),
    true=dec(P)>0,ok.

report(#{target_usdt:=Target}=Opts,C,#{symbol:=?S,bid:=B,ask:=A}=M,
       Snap,Active,J0,Pending,History) when B>0,A>B ->
    ok=damage_mm_plan:fresh(M,C),
    J=damage_mm_cycle:roll_day(J0),
    Book=damage_mm_depth:book(M),
    Guard=min(500,maps:get(max_spread_bps,C)),
    Starter=maps:merge(C,damage_mm_risk:starter_limits()),
    SavedBounds=bounds(C,M,Snap,Target,J), StarterBounds=bounds(Starter,M,Snap,Target,J),
    Account=[K||{K,true}<-[{worker_enabled,maps:get(enabled,C)},
                           {cleanup_pending,Pending},
                           {journal_orders_present,map_size(maps:get(orders,J))>0},
                           {account_orders_present,Active=/=[]},
                           {api_denied,damage_mm_restriction:denied(J)}]],
    Checks=[{public_spread_limit,maps:get(spread_bps_ceiling,Book)>Guard},
            {independent_reference_required,not maps:is_key(native_policy,C)},
            {depth_policy_off,maps:get(depth_policy,C,off)=:=off}],
    %% No price ever flows from the tape or the book into the simulation.
    Study=case Account of
        [] -> scenario(Opts,M,Snap,J,C,Starter);
        _ -> #{blocked=>account_not_clear}
    end,
    #{mode=>simulation_only,live_eligibility=>not_evaluated,symbol=>?S,enabled=>maps:get(enabled,C),
      gross_budget=>damage_mm_budget:report(J),
      timestamp_ms=>erlang:system_time(millisecond),account_order_count=>length(Active),
      target_per_side_usdt=>fmt(dec(Target)),public_mid_band=>Book,
      spread_guard_bps=>Guard,screen_blockers=>Account++[K||{K,true}<-Checks],
      trading_permission=>unverified,external_activity=>unverified,
      history=>History,saved_limits=>SavedBounds,starter_limits=>StarterBounds,
      simulation=>Study}.

%% Necessary condition for any hypothetical reference within [bid,ask].
%% Every counted SELL price is <= ask * 1.02. Apply tick and lot rounding.
%% The bound is optimistic even before considering the stricter spread target.
bounds(C,#{ask:=Ask,rules:=#{lot:=Lot,tick:=Tick}}=M,#{balances:=Balances}=Snap,Target,J) ->
    Capacity=damage_mm_capacity:report(C,M,Snap,Target,J),
    High=down(Ask*102 div 100,Tick), Budget=down(dec(maps:get(sell_budget_base,C)),Lot),
    Minimum=up(ceil_div(dec(Target)*scale(),High),Lot),
    %% The budget is principal. Wallet funds above reserve and the native
    %% daily debit must also cover the buffered fee, even for unfilled orders.
    Fee=dec(maps:get(fee_with_buffer,Capacity)),
    Available=maps:get(available,maps:get(<<"DAMAGE">>,Balances,#{available=>0})),
    Reserve=dec(maps:get(reserve_base,C)),
    Principal=fun(Debit) -> down(Debit*scale() div (scale()+Fee),Lot) end,
    Wallet=Principal(max(0,Available-Reserve)),
    Limits=maps:get(limits_usdt,Capacity),
    {Base,Extra}=case Capacity of
        #{native_limits:=#{sell_left_base:=Left}} ->
            Daily=Principal(dec(Left)),
            {min(Daily,min(Wallet,Budget)),[daily_sell_base||Daily<Minimum]};
        _ -> {min(Wallet,Budget),[]}
    end,
    Levels=dec(maps:get(levels_times_max_order,Limits)),
    GrossLeft=dec(maps:get(remaining_usdt,maps:get(gross_budget,Capacity))),
    AskUpper=lists:min([High*Base div scale(),Levels,GrossLeft*scale() div (scale()+Fee),
                        dec(maps:get(daily_remaining_usdt,Capacity)),
                        dec(maps:get(native_sell_principal,Limits,fmt(Levels)))]),
    Sym=min(AskUpper,dec(maps:get(two_sided_upper_per_side_usdt,Capacity))),
    CapacityBlocks=maps:get(blockers,Capacity),
    Summary=maps:with([reserve_usdt,minimum_available_usdt,shortfall_usdt,bid_upper_usdt,
                       daily_submitted_usdt,daily_remaining_usdt,native_limits],Capacity),
    Summary#{available_damage=>fmt(Available),reserve_damage=>fmt(Reserve),
      sell_principal_upper_damage=>fmt(Base),ask_upper_usdt=>fmt(AskUpper),
      two_sided_upper_per_side_usdt=>fmt(Sym),
      sell_budget_damage=>fmt(Budget),highest_in_band_price=>fmt(High),
      sell_budget_upper_usdt=>fmt(High*Budget div scale()),minimum_sell_budget_damage=>fmt(Minimum),
      necessary_condition_failures=>CapacityBlocks++[sell_budget_base||Budget<Minimum]++
          [available_base||Wallet<Minimum]++(Extra--CapacityBlocks)}.

scenario(#{reference:=none},_,_,_,_,_) -> #{blocked=>explicit_reference_required};
scenario(#{reference:=#{price:=Price,observed_ms:=At,expires_at_ms:=End}=Input,
           target_usdt:=Target,shock_bps:=Shock},#{bid:=Bid,ask:=Ask}=M,Snap,J,C,Starter) ->
    Now=erlang:system_time(millisecond), Ref=dec(Price),
    if
        At>Now -> #{blocked=>future_reference};
        End div 1000=<Now div 1000 -> #{blocked=>expired_reference};
        Ref<Bid orelse Ref>Ask -> #{blocked=>reference_outside_book};
        true ->
            Params=#{reference=>Ref,target=>Target,expires=>End div 1000,shock=>Shock},
            Saved=simulate(C,M,Snap,J,Params), Trial=simulate(Starter,M,Snap,J,Params),
            case erlang:system_time(millisecond) div 1000<End div 1000 of
                true -> #{reference=>Input,source_status=>operator_supplied_unverified,
                          saved=>Saved,starter=>Trial};
                false -> #{blocked=>expired_reference}
            end
    end.

%% Reuse fixed-price planning and the native size calculator locally. The
%% output is a diagnostic, never a configuration map or a live authorization.
simulate(C,M,Snap,J,#{reference:=Ref,target:=Target,expires:=T,shock:=Shock}) ->
    try
        {Sized,Info}=case maps:is_key(native_policy,C) of
            true -> damage_mm_inventory:size(C,M,Snap,[],Ref);
            false -> {C,static_budgets}
        end,
        Model=(maps:remove(native_policy,Sized))#{enabled=>false,reference_price=>fmt(Ref),
                 depth_policy=>#{target_usdt=>Target,expires_at_s=>T}},
        #{quotes:=Qs,fee:=Fee,skipped:=Skipped}=damage_mm_plan:quotes(?S,M,Snap,[],Model),
        Charge=damage_mm_depth:charge(Qs),
        DayLeft=max(0,dec(maps:get(max_daily_submitted_usdt,C))-maps:get(submitted,J)),
        Daily=try damage_mm_risk:check_charge(C,J,Qs,Fee)
              catch error:Why when is_atom(Why) -> Why end,
        Budget=try damage_mm_budget:check(J,Qs,Fee) catch error:BR -> BR end,
        Depth=damage_mm_depth:gate(Qs,Ref,Model),
        Checks=[{Budget,Budget=/=ok},{Depth,Depth=/=ok},{daily_submission_limit,Charge>DayLeft},
                {Daily,Daily=/=ok},{outside_depth_band,
                     lists:any(fun(#{price:=P})->abs(P-Ref)*10000>200*Ref end,Qs)}],
        #{inventory_sizing=>Info,proposed_depth=>damage_mm_depth:measure(Qs,Ref),
          skipped=>Skipped,depth_check=>Depth,model_blockers=>[K||{K,true}<-Checks],
          combined_submitted_usdt=>fmt(Charge),daily_remaining_usdt=>fmt(DayLeft),
          levels=>[#{side=>Side,price=>fmt(P),quantity_damage=>fmt(Q),
                     principal_usdt=>fmt(P*Q div scale())}
                    ||#{side:=Side,price:=P,quantity:=Q}<-Qs],
          stress=>damage_mm_stress:report(Qs,Ref,Fee,Shock)}
    catch error:R -> #{blocked=>damage_mm_cycle:safe_reason(R)} end.

%% One request group at a time. Stop on caller exit, explicit stop, an
%% unsuccessful read or the requested sample count. No worker registration.
watch(Opts,N) ->
    watch_with(Opts,N,fun damage_mm:bootstrap/1,fun(Sample)->io:format("~p~n",[Sample]) end).

watch_with(Opts,N,Read,Show) when is_integer(N),N>=1,N=<360 ->
    case options(Opts) of
        {ok,Settings} ->
            Parent=self(),
            {ok,spawn(fun()->poll(Settings,N,erlang:monitor(process,Parent),0,Read,Show) end)};
        Error -> Error
    end;
watch_with(_,_,_,_) -> {error,invalid_sample_count}.

poll(Opts,N,Mon,Delay,Read,Show) ->
    receive
        stop -> ok;
        {'DOWN',Mon,process,_,_} -> ok
    after Delay ->
        Result=Read(Opts),
        Show(compact(Result)),
        case Result of
            {ok,_} when N>1 -> poll(Opts,N-1,Mon,?INTERVAL,Read,Show);
            _ -> ok
        end
    end.

compact({ok,#{history:=H,simulation:=Sim}=Report}) ->
    Summary=case Sim of
        #{blocked:=_} -> Sim;
        _ -> maps:map(fun(_,V)->maps:with([blocked,proposed_depth,model_blockers],V) end,
                      maps:with([saved,starter],Sim))
    end,
    (maps:with([mode,timestamp_ms,account_order_count,screen_blockers,public_mid_band],Report))#{
        history=>maps:with([status,reason,newest_age_ms,qualifying],H),simulation=>Summary};
compact(Error) -> Error.
