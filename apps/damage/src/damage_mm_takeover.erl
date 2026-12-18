%% Apache-2.0. Account inspection and explicit paused-only external order cleanup.
-module(damage_mm_takeover).
-export([read/2, worker/4, ensure_clear/1, ensure_clear/2]).
-ifdef(TEST).
-export([run/3]).
-endif.
-import(damage_mm_math,[fmt/1,scale/0,hex/1]).
-define(S, <<"DAMAGEUSDT">>).
-define(BASE, <<"DAMAGE">>).
-define(QUOTE, <<"USDT">>).

read(S,Action) ->
    safe(fun() ->
        ?S=damage_mm_math:symbol(S),
        case Action of
            {resolve_pending,_,_,_} -> error(worker_required);
            {execute,_,_} -> error(worker_required);
            reconcile -> error(worker_required);
            _ -> run(Action,damage_mm_config:load(?S),damage_mm_coinstore)
        end
    end).

safe(F) ->
    try F() catch
        error:R when is_atom(R) -> {error,R};
        _:_ -> {error,takeover_check_failed}
    end.

need(true,_) -> ok;
need(false,R) -> error(R).

%% Only the active task in the registered, paused worker can execute.
worker(Parent,Action,C,A) ->
    safe(fun()->
        need(Parent=:=damage_mm:where(?S) andalso
             gen_server:call(Parent,{takeover_authorize,C,A},3000)=:=ok,worker_required),
        run(Action,C,A)
    end).
run(Action,C,A) ->
    safe(fun() ->
        Creds=A:credentials(),
        {B,Os}=snapshot(A,Creds,C),
        J=damage_mm_cycle:journal(damage_mm_disk:path(?S,journal),C),
        need(maps:get(uid,J)=:=maps:get(expected_uid,C),exchange_account_identity_changed),
        case Action of
            inventory -> {ok,inventory(B,Os)};
            external -> {ok,[display(O)||O<-Os,group(O)=/=native]};
            status -> {ok,status(C,J,B,Os)};
            _ ->
                paused(C),
                need(map_size(maps:get(orders,J))=:=0,native_journal_pending),
                case Action of
                    review_pending ->
                        {Report,_,_}=inspect(A,Creds,C,B,Os,erlang:system_time(millisecond)),
                        {ok,Report};
                    {resolve_pending,Review,Id,Hash} ->
                        resolve(A,Creds,C,B,Os,Review,Id,Hash);
                    reconcile -> finish_pending(A,Creds,C);
                    _ ->
                        ensure_clear(?S),
                        need(not lists:any(fun(O)->group(O)=:=native end,Os),native_orders_present),
                        action(Action,C,A,Creds,B,Os)
                end
        end
    end).

paused(C) ->
    need(not maps:get(enabled,C) andalso C=:=damage_mm_config:load(?S),pause_required).

snapshot(A,K,C) ->
    #{uid:=U,balances:=Bs}=A:snapshot(K),
    need(is_binary(U) andalso U=:=maps:get(expected_uid,C),exchange_account_identity_changed),
    Os=lists:sort(A:active(K,?S)),
    Ids=[maps:get(order_id,O)||O<-Os],
    need(length(Os)<1000 andalso length(lists:usort(Ids))=:=length(Os),ambiguous_active_orders),
    need(lists:all(fun(O)->maps:get(symbol,O)=:=?S end,Os),wrong_symbol),
    {maps:with([?BASE,?QUOTE],Bs),Os}.

group(O) ->
    case damage_mm_plan:owns(O,?S) of
        true -> native;
        false ->
            case lists:suffix("major",binary_to_list(maps:get(client_id,O))) of
                true -> major;
                false -> other
            end
    end.

display(O) ->
    (maps:with([order_id,client_id,side,status],O))#{group=>group(O),
        price=>fmt(maps:get(price,O)),remaining=>fmt(maps:get(remaining,O)),
        filled=>fmt(maps:get(filled,O))}.

locked(Os) ->
    #{?BASE=>lists:sum([Q||#{side:= <<"SELL">>,remaining:=Q}<-Os]),
      ?QUOTE=>lists:sum([Q*P||#{side:= <<"BUY">>,price:=P,remaining:=Q}<-Os]) div scale()}.

inventory(B,Os) ->
    L=locked(Os),
    #{count=>length(Os),groups=>maps:map(fun(_,Rows)->
        #{count=>length(Rows),principal=>format(locked(Rows))}
    end,maps:groups_from_list(fun group/1,Os)),
      balances=>maps:map(fun(Cur,#{available:=V,frozen:=F})->
        #{available=>fmt(V),frozen=>fmt(F),total=>fmt(V+F),
          order_principal=>fmt(maps:get(Cur,L)),matches_frozen=>F=:=maps:get(Cur,L)}
      end,B)}.
format(M) -> maps:map(fun(_,V)->fmt(V) end,M).

status(C,J,B,Os) ->
    Pending=pending(),
    Checks=[{worker_enabled,maps:get(enabled,C)},
            {native_pending,map_size(maps:get(orders,J))>0},
            {api_denied,damage_mm_restriction:denied(J)},
            {cleanup_pending,Pending=/=none},
            {account_orders_present,Os=/=[]},
            {balance_missing,map_size(B)/=2},
            {funds_frozen,lists:any(fun(#{frozen:=F})->F>0 end,maps:values(B))},
            {wide_midpoint_allowed,maps:get(reference_price,C)=:=book_mid andalso
                                   maps:get(max_spread_bps,C)>1000},
            {depth_policy_off,maps:get(depth_policy,C,off)=:=off}],
    #{symbol=>?S,enabled=>maps:get(enabled,C),
      policy=>maps:with([reference_price,max_spread_bps,buy_budget_usdt,
                         sell_budget_base,max_order_usdt,depth_policy],C),
      inventory=>inventory(B,Os),blockers=>[Name||{Name,true}<-Checks],
      pending_id=>case Pending of none->none; #{order:=O}->maps:get(order_id,O) end,
      trading_permission=>unverified,external_activity=>unverified}.

select(major,Os) -> [O||O<-Os,group(O)=:=major];
select(all_external,Os) -> [O||O<-Os,group(O)=/=native];
select({ids,Ids},Os) when is_list(Ids),length(Ids)=<100 ->
    Rows=[O||O<-Os,lists:member(maps:get(order_id,O),Ids)],
    need(length(Rows)=:=length(Ids),unknown_or_duplicate_order_id),Rows;
select(_,_) -> error(invalid_selection).

preview(Sel,T,C,B,Os) ->
    Rows=select(Sel,Os),
    need(length(Rows)=<100,select_at_most_100),
    Hash=hex(crypto:hash(sha256,term_to_binary({?S,C,B,Os,Sel,T},[deterministic]))),
    #{symbol=>?S,selection=>Sel,issued_ms=>T,confirmation=>Hash,
      count=>length(Rows),estimated_release=>format(locked(Rows)),
      orders=>[display(O)||O<-Rows]}.

action({preview,Sel},C,_,_,B,Os) ->
    {ok,preview(Sel,erlang:system_time(millisecond),C,B,Os)};
action({execute,#{selection:=Sel,issued_ms:=T,confirmation:=Hash}=P,
        {confirm_cancel,Hash}},C,A,K,B,Os) ->
    fresh(T),
    need(P=:=preview(Sel,T,C,B,Os),preview_changed),
    Rows=select(Sel,Os),
    need(Rows=/=[],empty_selection),
    execute(Rows,A,K,C,B,Os,T,[]);
action(_,_,_,_,_,_) -> error(explicit_confirmation_required).

fresh(T) ->
    Age=erlang:system_time(millisecond)-T,
    need(Age>=0 andalso Age=<300000,preview_expired).

execute([],_,_,_,B,Os,_,Done) ->
    {ok,#{confirmed=>lists:reverse(Done),inventory=>inventory(B,Os)}};
execute([O|Rest],A,K,C,B,Os,T,Done) ->
    %% After each confirmed cancellation the new snapshot becomes the baseline.
    Id=maps:get(order_id,O),
    Result=safe(fun()->
        need(map_size(B)=:=2,balance_missing),
        need(lists:member(maps:get(status,O),[<<"SUBMITTED">>,<<"PARTIAL_FILLED">>])
             andalso maps:get(remaining,O)>0,order_not_resting),
        Found=A:lookup(K,O),
        need(same_order(O,Found) andalso maps:get(filled,O)=:=maps:get(filled,Found)
             andalso maps:get(remaining,O)=:=maps:get(remaining,Found)
             andalso maps:get(status,O)=:=maps:get(status,Found),order_changed),
        paused(C),fresh(T),ensure_clear(?S),
        Intent=#{uid=>maps:get(expected_uid,C),order=>O,balances=>B,
                 remaining_hash=>digest(lists:delete(O,Os)),started_ms=>erlang:system_time(millisecond)},
        ok=damage_mm_disk:write(path(),Intent),
        paused(C),
        %% An ACK or transport failure alone never proves release. Never retry here.
        _=try A:cancel(K,O) catch _:_ -> uncertain end,
        verify(A,K,C,Intent)
    end),
    case Result of
        {ok,B1,Os1}->execute(Rest,A,K,C,B1,Os1,T,[Id|Done]);
        {error,Why}->{error,#{stopped_at=>Id,reason=>Why,confirmed=>lists:reverse(Done)}}
    end.

same_order(O,F) when is_map(F) ->
    lists:all(fun(Key)->maps:get(Key,O)=:=maps:get(Key,F) end,
              [symbol,order_id,client_id,side,price,quantity]);
same_order(_,_) -> false.

path()->damage_mm_disk:path(?S,takeover_pending).
pending()->damage_mm_disk:read(path(),none).
ensure_clear(?S)->ensure_clear(?S,damage_mm_disk:path(?S,journal));
ensure_clear(_)->ok.
ensure_clear(?S,Journal)->
    File=filename:join(filename:dirname(Journal),"DAMAGEUSDT.takeover_pending"),
    need(damage_mm_disk:read(File,none)=:=none,external_cleanup_pending);
ensure_clear(_,_) -> ok.
digest(Os)->crypto:hash(sha256,term_to_binary(Os,[deterministic])).

finish_pending(A,K,C) ->
    case pending() of
        none -> {ok,no_pending_cleanup};
        I ->
            {ok,B,Os}=verify(A,K,C,I),
            {ok,inventory(B,Os)}
    end.

verify(A,K,C,#{uid:=U,order:=O,balances:=Before,remaining_hash:=H}=I) ->
    need(U=:=maps:get(expected_uid,C),exchange_account_identity_changed),
    try poll_terminal(A,K,O,[200,500,1000]) of
        F -> verify_bound(A,K,C,I,O,Before,H,F)
    catch
        error:order_lookup_identity_mismatch -> verify_numeric_echo(A,K,C,I,O)
    end.

%% Only after a cancellation intent was persisted. Never used to select,
%% adopt, price or cancel an active order.
verify_numeric_echo(A,K,C,I,O) ->
    {Kind,_}=case echo_spec(O) of
        undefined -> error(order_lookup_identity_mismatch);
        Spec -> Spec
    end,
    {B,Os}=snapshot(A,K,C),
    {Report,Stored,F}=inspect(A,K,C,B,Os,erlang:system_time(millisecond)),
    need(Stored=:=I andalso matches_echo(O,F),order_lookup_identity_mismatch),
    need(maps:get(blockers,Report)=:=[],conflicting_cancellation_evidence),
    paused(C),need(pending()=:=I,pending_changed),
    Key=case Kind of major -> major_echo_review; uuid -> uuid_echo_review end,
    save_receipt(I#{Key=>Report},F,B,true),
    {ok,B,Os}.

%% The prefix is only a consistency check on a terminal venue-ID lookup.
%% Two different UUIDs can echo "9". Never use it as an order selector.
echo_spec(#{client_id:=Client,side:=Side}) ->
    case major_number(Client) of
        N when is_binary(N), Side=:= <<"SELL">> -> {major,N};
        undefined when Side=:= <<"SELL">> orelse Side=:= <<"BUY">> ->
            case uuid_prefix(Client) of
                undefined -> undefined;
                Prefix -> {uuid,Prefix}
            end;
        _ -> undefined
    end.

uuid_prefix(Client) when is_binary(Client), byte_size(Client)=:=32 ->
    case re:run(Client,<<"^[0-9a-f]{12}4[0-9a-f]{3}[89ab][0-9a-f]{15}$">>,[{capture,none}]) of
        match ->
            uuid_numeric_part(Client);
        nomatch -> undefined
    end;
uuid_prefix(_) -> undefined.

%% Observed on a canceled sell: 9e5e16... was returned as 900000.
%% Consume the full first exponent only. An oversized exponent fails closed
%% instead of falling back to the shorter significand. No float conversion.
uuid_numeric_part(Client) ->
    case re:run(Client,<<"^([0-9]+)e([0-9]+)">>,[{capture,[1,2],binary}]) of
        {match,[Digits,ExpDigits]} ->
            Coefficient=positive_decimal(Digits),
            Exp=binary_to_integer(ExpDigits),
            case is_binary(Coefficient) andalso byte_size(Coefficient)+Exp=<15 of
                true -> <<Coefficient/binary,(binary:copy(<<"0">>,Exp))/binary>>;
                false -> undefined
            end;
        nomatch ->
            case re:run(Client,<<"^([0-9]+)[a-f]">>,[{capture,[1],binary}]) of
                {match,[Digits]} -> positive_decimal(Digits);
                nomatch -> undefined
            end
    end.

major_number(<<Digits:20/binary,"major">>) ->
    case re:run(Digits,<<"^[0-9]{20}$">>,[{capture,none}]) of
        match -> positive_decimal(Digits);
        nomatch -> undefined
    end;
major_number(_) -> undefined.

positive_decimal(Digits) ->
    case binary_to_integer(Digits) of
        0 -> undefined;
        N -> integer_to_binary(N)
    end.

matches_echo(O,F) ->
    case echo_spec(O) of
        {_,Num} -> Num=:=maps:get(client_id,F);
        undefined -> false
    end.

%% Preserve the existing operator review of major sells. For UUID orders
%% neither automatic nor manual resolution can override a different echo.
reviewable(#{side:= <<"SELL">>}=O,F) ->
    group(O)=:=major orelse matches_echo(O,F);
reviewable(O,F) -> matches_echo(O,F).

unfilled_cancel(O,F) ->
    Qty=maps:get(quantity,O), Leaves=maps:get(remaining,F),
    maps:get(status,F)=:= <<"CANCELED">> andalso
    maps:get(filled,O)=:=0 andalso maps:get(filled,F)=:=0 andalso
    Qty>0 andalso maps:get(quantity,F)=:=Qty andalso maps:get(remaining,O)=:=Qty
    andalso (Leaves=:=0 orelse Leaves=:=Qty).

verify_bound(A,K,C,I,O,Before,H,F) ->
    {B,Os}=snapshot(A,K,C),
    need(not lists:any(fun(X)->maps:get(order_id,X)=:=maps:get(order_id,O) end,Os),
         order_still_active),
    Expected=expected(O,Before),
    Stable=maps:get(status,F)=:= <<"CANCELED">> andalso
           maps:get(filled,F)=:=maps:get(filled,O) andalso digest(Os)=:=H andalso B=:=Expected andalso map_size(B)=:=2,
    save_receipt(I,F,B,Stable),
    need(Stable,terminal_confirmed_review_balance_or_order_change),
    {ok,B,Os}.

expected(O,Before) ->
    L=locked([O]),
    maps:map(fun(Cur,#{available:=V,frozen:=Frozen})->
        Q=maps:get(Cur,L),#{available=>V+Q,frozen=>Frozen-Q}
    end,Before).

save_receipt(I,F,B,Stable) ->
    Receipt=I#{terminal=>F,after_balances=>B,matched=>Stable,
               verified_ms=>erlang:system_time(millisecond)},
    File=path()++"."++binary_to_list(hex(digest(I)))++".receipt",
    ok=damage_mm_disk:write(File,Receipt),
    ok=file:delete(path()).

%% Poll GETs only. A conflicting identity is never a retryable state.
poll_terminal(A,K,O,Delays) ->
    F=A:lookup(K,O),
    need(F=:=unknown orelse same_order(O,F),order_lookup_identity_mismatch),
    case is_map(F) andalso damage_mm_plan:terminal(F) of
        true -> F;
        false -> case Delays of
            [] -> error(terminal_confirmation_required);
            [D|More] -> timer:sleep(D),poll_terminal(A,K,O,More)
        end
    end.

inspect(A,K,C,B,Os,T) ->
    I=pending(),need(I=/=none,no_pending_cleanup),
    #{uid:=U,order:=O,balances:=Before,remaining_hash:=H}=I,
    need(U=:=maps:get(expected_uid,C),exchange_account_identity_changed),
    Id=maps:get(order_id,O),
    F=A:inspect_venue_order(K,Id),
    need(is_map(F),venue_order_unavailable),
    Client=maps:get(client_id,O), Echo=maps:get(client_id,F),
    ByClient=try A:order(K,Client) catch error:order_lookup_identity_mismatch -> conflict end,
    Check=case ByClient of
        unknown -> not_found;
        conflict -> conflict;
        _ when is_map(ByClient) ->
            case same_order(O,ByClient) andalso unfilled_cancel(O,ByClient) of
                true -> corroborated; false -> conflict
            end
    end,
    Checks=[
        {unsupported_client_echo,reviewable(O,F)},
        {venue_identity,maps:get(symbol,O)=:=?S andalso
            is_binary(Id) andalso re:run(Id,<<"^[1-9][0-9]*\\z">>,[{capture,none}])=:=match andalso
            maps:get(price,O)>0 andalso maps:get(status,O)=:= <<"SUBMITTED">> andalso
            lists:all(fun(Key)->maps:get(Key,O)=:=maps:get(Key,F) end,
                [order_id,symbol,side,price,quantity])},
        {changed_client_id,Client=/=Echo andalso Echo=/= <<"0">> andalso group(F)=/=native},
        {client_lookup,Check=/=conflict},
        {unfilled_cancel,unfilled_cancel(O,F) andalso
            (maps:get(remaining,F)=:=0 orelse matches_echo(O,F))},
        {no_active_collision,not lists:any(fun(X)->
            maps:get(order_id,X)=:=Id orelse lists:member(maps:get(client_id,X),[Client,Echo])
            orelse major_number(maps:get(client_id,X))=:=Echo
        end,Os)},
        {unchanged_other_orders,digest(Os)=:=H},
        {exact_release,map_size(B)=:=2 andalso
            B=/=Before andalso B=:=expected(O,Before)}],
    Blocked=[Name||{Name,false}<-Checks],
    Report=#{symbol=>?S,order_id=>Id,issued_ms=>T,original=>display(O),
             venue=>display(F),client_lookup=>Check,blockers=>Blocked,
             confirmation=>hex(digest({I,F,Check,B,Os,T,C}))},
    {Report,I,F}.

%% Local receipt correction only, serialized in the paused worker.
resolve(A,K,C,B,Os,Review,Id,Hash) ->
    T=maps:get(issued_ms,Review),fresh(T),
    {Current,I,F}=inspect(A,K,C,B,Os,T),
    need(Review=:=Current andalso Id=:=maps:get(order_id,Current) andalso
         Hash=:=maps:get(confirmation,Current),review_changed),
    need(maps:get(blockers,Current)=:=[],conflicting_cancellation_evidence),
    paused(C),fresh(T),need(pending()=:=I,pending_changed),
    save_receipt(I#{operator_review=>Current},F,B,true),
    {ok,#{resolved=>Id,inventory=>inventory(B,Os),enabled=>false}}.
