%% Apache-2.0. Read-only constrained search on a single Coinstore snapshot.
%% No models, orders, worker configuration or journal writes in this module.
-module(damage_mm_strategy).
-export([report/7,evidence/1]).
-import(damage_mm_math,[dec/1,fmt/1,scale/0,mul/2]).
-define(S,<<"DAMAGEUSDT">>).

report(C,#{symbol:=?S}=M,Snap,Active,J0,Pending,Billing) ->
    ok=damage_mm_plan:fresh(M,C),
    J=damage_mm_cycle:roll_day(J0), Budget=damage_mm_budget:report(J),
    Book=damage_mm_depth:book(M),
    Guard=min(500,maps:get(max_spread_bps,C)),
    Wide=maps:get(spread_bps_ceiling,Book)>Guard,
    Target=maps:get(target_usdt,maps:get(depth_policy,C,#{}),<<"1.95">>),
    Bounds=damage_mm_bootstrap:bounds(C,M,Snap,Target,J),
    StarterC=maps:merge(C,damage_mm_risk:starter_limits()),
    Starter=damage_mm_bootstrap:bounds(StarterC,M,Snap,Target,J),
    Failures=maps:get(necessary_condition_failures,Bounds),
    Daily=lists:any(fun(K)->lists:member(K,Failures) end,
                    [max_daily_submitted_usdt,daily_buy_usdt,daily_sell_base]),
    Fee=maps:get(fee,maps:get(rules,M))+maps:get(fee_buffer_bps,C)*scale() div 10000,
    MinGross=2*(dec(Target)+mul(dec(Target),Fee)),
    Left=dec(maps:get(remaining_usdt,Budget)),
    %% This is a lower bound on inventory concentration across the entire
    %% external spread. It never sets a price for a trade.
    Heavy=case damage_mm_plan:external(maps:get(bids,M),<<"BUY">>,Active) of
        [] -> false;
        Bs -> heavy(Snap,lists:max(Bs))
    end,
    Isolated=maps:get(isolated,Billing),
    Checks=[{worker_enabled,maps:get(enabled,C)},
            {cleanup_pending,Pending orelse maps:get(trial_open,J,false) orelse
                              damage_mm_recovery:has_quarantine(J)},
            {journal_orders_present,map_size(maps:get(orders,J))>0},
            {account_orders_present,Active=/=[]},
            {api_denied,damage_mm_restriction:denied(J)},
            {public_spread_limit,Wide},
            {unsafe_spread_guard,maps:is_key(native_policy,C) andalso maps:get(max_spread_bps,C)>500},
            {independent_reference_required,not maps:is_key(native_policy,C)},
            {depth_policy_off,not maps:is_key(depth_policy,C)},
            {budget_exhausted,Left<MinGross},
            {daily_submission_limit,Daily},
            {capacity_shortfall,Failures=/=[]}],
    Blocks=[K||{K,true}<-Checks],
    Search=case Blocks of
        [] -> search(C,M,Snap,J);
        _ -> #{status=>blocked,evaluated=>0,qualified=>0,best=>none}
    end,
    Best=maps:get(best,Search),
    Extra=case Search of
        #{status:=reference_unavailable} -> [independent_reference_invalid];
        #{status:=no_match,rejections:=Rs} ->
            [no_qualifying_candidate]++[R||R<-maps:keys(Rs),
                lists:member(R,[budget_exhausted,daily_submission_limit,
                  insufficient_both_sides,insufficient_bid_depth,insufficient_ask_depth])];
        _ -> []
    end,
    BillingIssue=case maps:get(source,Billing) of
        unavailable -> [billing_unavailable];
        coinstore_ask -> [billing_exposed];
        operator_tariff -> []
    end,
    %% The starter comparison is informational. Never let it veto the
    %% evaluated policy, or present its daily allowance as the wallet.
    StarterDaily=lists:member(max_daily_submitted_usdt,maps:get(necessary_condition_failures,Starter)),
    Issues=Blocks++Extra++[sell_budget_base||lists:member(sell_budget_base,Failures)]++
           [starter_daily_limit||StarterDaily andalso not Daily]++
           BillingIssue++[inventory_heavy||Heavy],
    Brief=#{issues=>Issues,target_met=>Best=/=none,wide_book=>Wide,
            independent_feed=>maps:is_key(reference,Search),
            daily_limited=>Daily orelse lists:member(daily_submission_limit,Extra),
            billing_isolated=>Isolated,inventory_heavy=>Heavy},
    Summary=#{symbol=>?S,mode=>read_only,objective=>maximize_smaller_in_band_side,
      enabled=>maps:get(enabled,C),account_order_count=>length(Active),
      public_mid_band=>Book,spread_guard_bps=>Guard,target_per_side_usdt=>fmt(dec(Target)),
      gross_budget=>Budget,minimum_gross_usdt=>fmt(MinGross),
      next_utc_day=>project_reset(J,C,StarterC,M,Snap,Target),
      last_trial=>trial_result(J),limits=>Bounds,starter_limits=>Starter,billing=>Billing,
      blockers=>Blocks++Extra,search=>Search,brief=>Brief,
      trading_permission=>unverified,external_activity=>unverified},
    Summary#{evidence=>evidence(Summary)}.

%% Capacity only, keeping today's snapshot and cumulative debit. Never
%% write a reset, carry a quote across midnight or skip a live check.
project_reset(J,C,StarterC,M,Snap,Target) ->
    Day=maps:get(day,J)+1,
    Tomorrow=maps:without([native_buy_debit,native_sell_debit],
        (damage_mm_budget:carry(J))#{day=>Day,submitted=>0}),
    Seconds=(Day-calendar:date_to_gregorian_days({1970,1,1}))*86400,
    Bounds=fun(Policy) ->
        maps:with([daily_remaining_usdt,two_sided_upper_per_side_usdt,
                   necessary_condition_failures],
                  damage_mm_bootstrap:bounds(Policy,M,Snap,Target,Tomorrow))
    end,
    #{mode=>capacity_only,reset_at_utc=>list_to_binary(
         calendar:system_time_to_rfc3339(Seconds,[{unit,second},{offset,"Z"}])),
      gross_remaining_usdt=>maps:get(remaining_usdt,damage_mm_budget:report(Tomorrow)),
      evaluated_policy=>Bounds(C),starter=>Bounds(StarterC)}.

%% Summarize the last verified pair separately from today's public book.
%% No client or exchange IDs leave the journal in this report.
trial_result(J) ->
    case damage_mm_trial:status(J) of
        #{trial_open:=false,verified_mid_band:=Band,trial_orders:=Rows,
          pair_verified_ms:=When,last_public_visible:=Visible} when is_map(Band) ->
            #{verified_ms=>When,depth=>Band,last_public_visible=>Visible,
              filled_damage=>fmt(lists:sum([dec(maps:get(filled,O))||O<-Rows]))};
        _ -> none
    end.

%% Deterministic ECAI fingerprint for comparing reports. No authorization.
evidence(Report) ->
    maps:without([digest],ecai_mm_curve:chain_event(<<0:256>>,{mm_depth_v1,Report})).

heavy(#{balances:=Balances},Bid) ->
    Total=fun(K) -> #{available:=A,frozen:=F}=maps:get(K,Balances), A+F end,
    Total(<<"DAMAGE">>)*Bid>9*Total(<<"USDT">>)*scale().

search(C,M,Snap,J) ->
    %% Load one validated observation set for comparison. Re-read it for
    %% the winning preview to reject changes during the search.
    try damage_mm_plan:reference_info(M,[],C) of
        {Ref,Feed} ->
            H=maps:get(half_spread_bps,C),
            Grid=[#{levels=>N,half_spread_bps=>Half}
                  || N<-lists:seq(1,maps:get(levels,C)),
                     Half<-lists:seq(min(75,H),74)],
            {Best,Count,Reasons}=lists:foldl(fun(Tune,{Old,Passed,Rs}) ->
                case candidate(Tune,C,M,Snap,J,Ref) of
                    {ok,Score,Candidate} ->
                        Better=case Old of
                            {Prev,_} when Prev>=Score -> Old;
                            _ -> {Score,Candidate}
                        end,
                        {Better,Passed+1,Rs};
                    {error,R} -> {Old,Passed,maps:update_with(R,fun(N)->N+1 end,1,Rs)}
                end
            end,{none,0,#{}},Grid),
            Base=#{evaluated=>length(Grid),qualified=>Count,rejections=>Reasons,
                   reference=>damage_mm_risk:public_reference(Feed)},
            finish(Best,Base,C,M,Snap,J);
        _ -> unavailable(invalid_reference)
    catch error:R -> unavailable(damage_mm_cycle:safe_reason(R)) end.

unavailable(Why) ->
    #{status=>reference_unavailable,reason=>Why,evaluated=>0,qualified=>0,best=>none}.

finish(none,Base,_,_,_,_) -> Base#{status=>no_match,best=>none};
finish({_,#{tuning:=T,depth:=Depth}=Winner},#{reference:=Feed}=Base,C,M,Snap,J) ->
    Preview=damage_mm_cycle:depth_preview(?S,(maps:merge(C,T))#{enabled=>true},M,Snap,[],J),
    case Preview of
        #{blocked:=Reason} -> unavailable(Reason);
        #{depth_check:=ok,reference_data:=Feed,planned:=Depth} ->
            Base#{status=>review_only,best=>Winner};
        _ -> unavailable(changed_during_search)
    end.

candidate(Tune,C,M,Snap,J,Ref) ->
    Settings=maps:merge(C,Tune),
    try
        #{quotes:=Qs,fee:=Fee,inventory_sizing:=Sizing}=Plan=
            damage_mm_plan:native_ladder(?S,M,Snap,[],Settings,Ref),
        case damage_mm_depth:gate(Qs,Ref,Settings) of ok->ok; Why->error(Why) end,
        ok=damage_mm_risk:check_charge(Settings,J,Qs,Fee),
        Debit=damage_mm_depth:charge(Qs),
        case Debit+maps:get(submitted,J)=<dec(maps:get(max_daily_submitted_usdt,C)) of
            true -> ok; false -> error(daily_submission_limit)
        end,
        ok=damage_mm_budget:check(J,Qs,Fee),
        lists:foreach(fun(Q)->ok=damage_mm_plan:affordable(Q,M,Snap,{[],Settings}) end,Qs),
        D=damage_mm_depth:measure(Qs,Ref),
        Min=min(dec(maps:get(bid_usdt,D)),dec(maps:get(ask_usdt,D))),
        Gross=damage_mm_budget:charge(Qs,Fee),
        %% Prefer less charged exposure and then tighter quotes on exact ties.
        Score={Min,-Gross,-maps:get(spread_bps_ceiling,D)},
        {ok,Score,#{depth=>D,tuning=>Tune,inventory=>Sizing,
          paired_depth_usdt=>fmt(Min),submitted_usdt=>fmt(Debit),gross_usdt=>fmt(Gross),
          skipped=>maps:get(skipped,Plan),
          orders=>[#{side=>Side,price=>fmt(P),quantity_damage=>fmt(Q)}
                   ||#{side:=Side,price:=P,quantity:=Q}<-Qs],
          stress=>damage_mm_stress:report(Qs,Ref,Fee,2000)}}
    catch error:R -> {error,damage_mm_cycle:safe_reason(R)} end.
