%% Apache-2.0. Single-writer reconciliation, durable intents, no blind order retries.
-module(damage_mm_cycle).
-export([run/5, journal/2, safe_reason/1]).
-import(damage_mm_math,[dec/1, mul/2, cost/3]).

journal(Path, C) ->
    J = damage_mm_disk:read(Path, #{version=>1, uid=>maps:get(expected_uid,C), orders=>#{},
        day=>day(), submitted=>0, last_quote_ms=>0, last_reference=>undefined,
        policy_hash=>undefined}),
    1=maps:get(version,J), true=is_map(maps:get(orders,J)),
    true=map_size(maps:get(orders,J))=<64, J.

run(S, C, A, Path, Guard) ->
    try
        J = journal(Path,C),
        case not maps:get(enabled,C) andalso map_size(maps:get(orders,J))=:=0 of
            true -> {ok, #{state=>paused, active_orders=>0}};
            false ->
                Creds=read_stage(credentials,fun A:credentials/0),
                Snapshot=read_stage(balances,fun()->A:snapshot(Creds) end),
                verify_uid(Snapshot,C,J),
                try work(S,C,A,Creds,Path,J,Snapshot,Guard)
                catch InnerClass:InnerWhy:InnerStack ->
                    %% Once identity is verified, pull our known quotes on risk/feed failure.
                    Cleanup=try cancel_all(A,Creds,Path,journal(Path,C))
                            catch _:_ -> pending end,
                    {error, #{reason=>damage_mm_coinstore:safe_exception(InnerClass,InnerWhy,InnerStack), cleanup=>cleanup_status(Cleanup)}}
                end
        end
    catch OuterClass:OuterWhy:OuterStack ->
        {error,#{reason=>damage_mm_coinstore:safe_exception(OuterClass,OuterWhy,OuterStack),
                 cleanup=>not_attempted}}
    end.

work(S,C,A,Creds,Path,J0,Snapshot,Guard) ->
    Active=read_stage(active_orders,fun()->A:active(Creds,S) end),
    J1=adopt(S,Active,J0), save(Path,J1),
    J2=reconcile(A,Creds,J1), save(Path,J2),
    case maps:get(enabled,C) of
        false ->
            J3=cancel_all(A,Creds,Path,J2),
            require_clear(J3), {ok,#{state=>paused,active_orders=>0}};
        true ->
            Unknown=lists:any(fun(O)->not damage_mm_plan:open(O) end,
                              maps:values(maps:get(orders,J2))),
            case Unknown of
                true ->
                    J3=cancel_all(A,Creds,Path,J2), require_clear(J3),
                    replace(S,C,A,Creds,Path,J3,Guard);
                false ->
                    M=read_stage(market,fun()->A:market(Creds,S) end),
                    Owned=maps:values(maps:get(orders,J2)),
                    KnownOrders=[O||O<-Active,not damage_mm_plan:owns(O,S)]++Owned,
                    Preview=damage_mm_plan:quotes(S,M,virtual_balance(Snapshot,Owned,M,C),
                         KnownOrders,C),
                    Ref=maps:get(reference,Preview), check_reference(Ref,C,J2),
                    Age=erlang:system_time(millisecond)-maps:get(last_quote_ms,J2),
                    SamePolicy=maps:get(policy_hash,J2)=:=policy_hash(C),
                    Keep=SamePolicy andalso Owned=/=[] andalso Age>=0 andalso
                        Age<maps:get(quote_lifetime_ms,C) andalso
                        damage_mm_plan:compatible(Owned,maps:get(quotes,Preview),maps:get(reprice_bps,C)),
                    case Keep of
                        true -> {ok,#{state=>quoting,active_orders=>length(Owned),reference=>damage_mm_math:fmt(Ref),
                                      funding=>maps:get(funding,Preview),skipped=>maps:get(skipped,Preview)}};
                        false ->
                            J3=cancel_all(A,Creds,Path,J2), require_clear(J3),
                            replace(S,C,A,Creds,Path,J3,Guard)
                    end
            end
    end.

replace(S,C,A,Creds,Path,J0,Guard) ->
    ok=Guard(),
    %% Never spend virtual released funds: re-read AFTER terminal cancellations.
    Snapshot=read_stage(balances,fun()->A:snapshot(Creds) end), verify_uid(Snapshot,C,J0),
    Active=read_stage(active_orders,fun()->A:active(Creds,S) end),
    false=lists:any(fun(O)->damage_mm_plan:owns(O,S) end,Active),
    M=read_stage(market,fun()->A:market(Creds,S) end),
    Plan=damage_mm_plan:quotes(S,M,Snapshot,Active,C),
    Ref=maps:get(reference,Plan), check_reference(Ref,C,J0),
    J1=roll_day(J0),
    J2=place_all(maps:get(quotes,Plan),Ref,S,C,A,Creds,Path,J1,Guard),
    J3=J2#{last_quote_ms=>erlang:system_time(millisecond),last_reference=>Ref,
           policy_hash=>policy_hash(C)}, save(Path,J3),
    Count=map_size(maps:get(orders,J3)),
    {ok,#{state=>case Count of 0->insufficient_funded_depth; _->quoting end,
          active_orders=>Count, reference=>damage_mm_math:fmt(Ref),
          daily_submitted_usdt=>damage_mm_math:fmt(maps:get(submitted,J3)),
          funding=>maps:get(funding,Plan),skipped=>maps:get(skipped,Plan)}}.

place_all([],_,_,_,_,_,_,J,_) -> J;
place_all([Q|Rest],Ref,S,C,A,Creds,Path,J0,Guard) ->
    ok=Guard(),
    Snapshot=read_stage(balances,fun()->A:snapshot(Creds) end), verify_uid(Snapshot,C,J0),
    Active=read_stage(active_orders,fun()->A:active(Creds,S) end), M=read_stage(market,fun()->A:market(Creds,S) end),
    Known=[O||O<-Active,not damage_mm_plan:owns(O,S)]++maps:values(maps:get(orders,J0)),
    CurrentRef=damage_mm_plan:reference(M,Known,C),
    case abs(CurrentRef-Ref)*10000=<Ref*maps:get(reprice_bps,C) of
        true->ok; false->error(market_changed_during_placement)
    end,
    ok=damage_mm_plan:affordable(Q,M,Snapshot,{Known,C}),
    J=roll_day(J0), N=mul(maps:get(price,Q),maps:get(quantity,Q)),
    case maps:get(submitted,J)+N=<dec(maps:get(max_daily_submitted_usdt,C)) of
        true->ok; false->error(daily_submission_limit)
    end,
    Id=damage_mm_plan:new_id(S),
    Intent=Q#{client_id=>Id,status=>unknown,phase=>place_pending,
              created_ms=>erlang:system_time(millisecond),filled=>0},
    Pending=J#{orders=>(maps:get(orders,J))#{Id=>Intent},submitted=>maps:get(submitted,J)+N},
    %% The disk sync and rename MUST complete before the POST is sent.
    save(Path,Pending),
    case A:place(Creds,Intent) of
        {ok, OrderId} ->
            Sent=put_order(Pending,Intent#{order_id=>OrderId}), save(Path,Sent),
            Next=refresh(A,Creds,Sent,Id), save(Path,Next),
            case maps:find(Id,maps:get(orders,Next)) of
                {ok,Confirmed}->
                    case damage_mm_plan:open(Confirmed) of
                        true->place_all(Rest,Ref,S,C,A,Creds,Path,Next,Guard);
                        false->error(order_outcome_unknown)
                    end;
                error -> error(order_closed_during_placement)
            end;
        {rejected,_Code}->
            Rejected=remove_order(Pending,Id), save(Path,Rejected),
            error(order_rejected);
        _ -> error(order_outcome_unknown)
    end.

adopt(S,Active,J) ->
    lists:foldl(fun(O,Acc)->
        Id=maps:get(client_id,O),
        case damage_mm_plan:owns(O,S) andalso not maps:is_key(Id,maps:get(orders,Acc)) of
            true->put_order(Acc,O#{created_ms=>0,phase=>recovered});
            false->Acc
        end
    end,J,Active).
reconcile(A,C,J) -> lists:foldl(fun(Id,Acc)->refresh(A,C,Acc,Id) end,J,
                               maps:keys(maps:get(orders,J))).
refresh(A,C,J,Id) ->
    Old=maps:get(Id,maps:get(orders,J)),
    case A:order(C,Id) of
        unknown -> put_order(J,Old#{status=>unknown});
        O when is_map(O) ->
            lists:foreach(fun(K)->true=maps:get(K,O)=:=maps:get(K,Old) end,
                          [client_id,symbol,side,price,quantity]),
            true=maps:get(filled,O)>=maps:get(filled,Old,0),
            case damage_mm_plan:terminal(O) of
                true->remove_order(J,Id);
                false->put_order(J,maps:merge(Old,O))
            end
    end.

cancel_all(A,C,Path,J) ->
    lists:foldl(fun(Id,Acc)->
        O=maps:get(Id,maps:get(orders,Acc)),
        Pending=put_order(Acc,O#{phase=>cancel_pending}), save(Path,Pending),
        %% An ACK, partial success list or failure alone never releases a reservation.
        _=try A:cancel(C,O) catch _:_ -> error end,
        New=try refresh(A,C,Pending,Id) catch _:_ -> Pending end,
        save(Path,New), New
    end,J,maps:keys(maps:get(orders,J))).
require_clear(J) ->
    case map_size(maps:get(orders,J)) of 0->ok; _->error(awaiting_terminal_order_confirmation) end.
cleanup_status(#{orders:=Orders}) when map_size(Orders)=:=0 -> confirmed;
cleanup_status(_) -> pending.
verify_uid(#{uid:=U},C,J) ->
    case U=:=maps:get(expected_uid,C) andalso U=:=maps:get(uid,J) of
        true->ok; false->error(exchange_account_identity_changed)
    end.

%% Preview only: own open reservations are released hypothetically, never for a POST.
virtual_balance(Snapshot,Owned,M,C) ->
    R=maps:get(rules,M), Base=maps:get(base,R), Quote=maps:get(quote,R),
    Fee=maps:get(fee,R)+maps:get(fee_buffer_bps,C)*damage_mm_math:scale() div 10000,
    Bs=maps:get(balances,Snapshot),
    New=lists:foldl(fun(O,Acc)->
        {Currency,Amount}=case maps:get(side,O) of
            <<"BUY">>->{Quote,cost(maps:get(price,O),maps:get(remaining,O),Fee)};
            <<"SELL">>->{Base,maps:get(remaining,O)}
        end,
        B=maps:get(Currency,Acc,#{available=>0,frozen=>0}),
        %% Do not manufacture more funds than the exchange says are frozen.
        Release=min(Amount,maps:get(frozen,B)),
        Acc#{Currency=>B#{available=>maps:get(available,B)+Release,frozen=>maps:get(frozen,B)-Release}}
    end,Bs,Owned), Snapshot#{balances=>New,virtual_own_ids=>[maps:get(client_id,O)||O<-Owned]}.
check_reference(Ref,C,J) ->
    case {maps:get(last_reference,J),maps:get(policy_hash,J)=:=policy_hash(C)} of
        {Old,true} when is_integer(Old),Old>0 ->
            case abs(Ref-Old)*10000=<Old*maps:get(max_reference_move_bps,C) of
                true->ok; false->error(reference_price_jump)
            end;
        _->ok
    end.
policy_hash(C) -> crypto:hash(sha256,term_to_binary(C,[deterministic])).
roll_day(J) ->
    Today=day(), Prev=maps:get(day,J),
    if Today>Prev -> J#{day=>Today,submitted=>0};
       Today=:=Prev -> J;
       true -> error(clock_moved_backwards)
    end.
day() -> {D,_}=calendar:universal_time(),calendar:date_to_gregorian_days(D).
put_order(J,O) -> J#{orders=>(maps:get(orders,J))#{maps:get(client_id,O)=>O}}.
remove_order(J,Id) -> J#{orders=>maps:remove(Id,maps:get(orders,J))}.
save(Path,J) -> damage_mm_disk:write(Path,J).
read_stage(Stage,F) -> damage_mm_coinstore:checked(Stage,F).
%% Keep the adapter's endpoint/status/redacted message; never return raw exceptions.
safe_reason(R) -> damage_mm_coinstore:safe_error(R).
