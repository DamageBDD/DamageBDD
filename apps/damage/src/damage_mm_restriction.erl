%% Apache-2.0. Receipt-based rejection repair and persistent API permission gate.
%% A missing order is NEVER evidence. Only the complete observed 3130 placement
%% refusal is supported here. Unrecorded/quarantined outcomes remain unchanged.
-module(damage_mm_restriction).
-export([is_pair_refusal/1, resolve/3, denied/1, summary/1, validate_journal/1,
         acknowledge_exchange_resolution/2, acknowledge/4]).

-define(PLACE, <<"/api/trade/order/place">>).
-define(MESSAGE, <<"This currency pair does not support API Key trading.">>).

%% 3130 is not enumerated in the public documentation we could verify. Do not
%% generalize from a bare code: bind to the exact recorded application refusal.
is_pair_refusal({exchange_rejected, <<"3130">>,
        #{method := post, endpoint := ?PLACE, http_status := 200,
          message := ?MESSAGE}}) -> true;
is_pair_refusal(_) -> false.

denied(J) ->
    case maps:get(api_trading_block,J,undefined) of
        #{state := denied} -> true;
        _ -> false
    end.

%% Called within the owning worker's single cycle after UID verification and
%% an authenticated active-order read. For a just-observed rejection, the
%% caller has already checked active orders before POST and supplies [].
resolve(Symbol,J,Active) when is_list(Active) ->
    lists:foldl(fun({Id,O},Acc) ->
        case maps:get(submission,O,not_recorded) of
            #{reason := Reason} = Receipt ->
                case is_pair_refusal(Reason) of
                    true -> resolve_one(Symbol,Id,O,Receipt,Acc,Active);
                    false -> Acc
                end;
            _ -> Acc
        end
    end,J,lists:sort(maps:to_list(maps:get(orders,J)))).

resolve_one(Symbol,Id,O,R,J,Active) ->
    need(Id=:=maps:get(client_id,O) andalso
         Symbol=:=maps:get(symbol,O) andalso damage_mm_plan:owns(O,Symbol),
         rejection_receipt_identity_mismatch),
    need(maps:get(client_id,R,undefined)=:=Id andalso
         maps:get(symbol,R,undefined)=:=Symbol,
         rejection_receipt_identity_mismatch),
    need(lists:member(maps:get(outcome,R,undefined),[unknown,rejected]),
         rejection_receipt_conflicts_with_order_evidence),
    Created=maps:get(created_ms,O,undefined), Recorded=maps:get(recorded_ms,R,undefined),
    need(is_integer(Created) andalso Created>0 andalso is_integer(Recorded) andalso
         Recorded>=Created,rejection_receipt_invalid_timestamp),
    need(maps:get(order_id,O,undefined)=:=undefined andalso
         maps:get(order_id,R,undefined)=:=undefined andalso
         maps:get(filled,O,0)=:=0 andalso maps:get(status,O,unknown)=:=unknown andalso
         lists:member(maps:get(phase,O,undefined),[place_pending,cancel_pending]),
         rejection_receipt_conflicts_with_order_evidence),
    %% Economic similarity is only a conflict guard, never an ownership proof.
    need(not lists:any(fun(X)->conflict(O,X) end,Active),
         rejection_receipt_conflicts_with_order_evidence),
    Archive=maps:get(submission_rejections,J,#{}),
    need(is_map(Archive) andalso map_size(Archive)<128 andalso
         not maps:is_key(Id,Archive),rejection_archive_conflict_or_limit),
    Now=erlang:system_time(millisecond),
    Corrected=R#{outcome=>rejected,previous_outcome=>maps:get(outcome,R),
        classification=>exchange_api_trading_disabled,resolved_ms=>Now},
    Entry=#{original_intent=>O,original_submission=>R,submission=>Corrected,
        exchange_uid=>maps:get(uid,J),resolution=>explicit_placement_refusal,
        resolved_ms=>Now},
    Block=#{state=>denied,symbol=>Symbol,exchange_uid=>maps:get(uid,J),
        client_id=>Id,code=><<"3130">>,reason=>exchange_api_trading_disabled,
        recorded_ms=>Recorded},
    Last=case maps:get(last_submission,J,not_recorded) of
        #{client_id := Id} -> Corrected;
        not_recorded -> Corrected;
        Existing -> Existing
    end,
    %% Preserve counters, original receipts, holds and all unrelated orders.
    J#{version=>3,orders=>maps:remove(Id,maps:get(orders,J)),
       submission_rejections=>Archive#{Id=>Entry},api_trading_block=>Block,
       last_submission=>Last}.

conflict(O,X) ->
    maps:get(client_id,O)=:=maps:get(client_id,X,undefined) orelse
    lists:all(fun(K)->maps:get(K,O)=:=maps:get(K,X,undefined) end,
              [symbol,side,price,quantity]).

summary(J) ->
    case maps:get(api_trading_block,J,undefined) of
        B when is_map(B) ->
            #{api_trading=>maps:with([state,symbol,code,reason,client_id,
                                     recorded_ms,acknowledged_ms],B),
              rejected_submission_count=>map_size(maps:get(submission_rejections,J,#{}))};
        _ -> #{}
    end.

validate_journal(J) ->
    A=maps:get(submission_rejections,J,#{}), B=maps:get(api_trading_block,J,undefined),
    need(is_map(A) andalso map_size(A)=<128,invalid_rejection_archive),
    case {maps:get(version,J),map_size(A),B} of
        {V,0,undefined} when V=:=1; V=:=2 -> ok;
        {3,N,#{state:=State,symbol:=Symbol,exchange_uid:=Uid,client_id:=Id,
               code:= <<"3130">>,reason:=exchange_api_trading_disabled}}
                when N>0, (State=:=denied orelse State=:=operator_acknowledged) ->
            need(Uid=:=maps:get(uid,J),exchange_account_identity_changed),
            need(maps:is_key(Id,A),invalid_api_trading_block),
            lists:foreach(fun({K,E}) ->
                O=maps:get(original_intent,E), R=maps:get(original_submission,E),
                need(K=:=maps:get(client_id,O) andalso K=:=maps:get(client_id,R) andalso
                     Symbol=:=maps:get(symbol,O) andalso Symbol=:=maps:get(symbol,R) andalso
                     damage_mm_plan:owns(O,Symbol) andalso
                     maps:get(exchange_uid,E)=:=Uid andalso
                     maps:get(resolution,E)=:=explicit_placement_refusal andalso
                     is_pair_refusal(maps:get(reason,R)) andalso
                     not maps:is_key(K,maps:get(orders,J)),invalid_rejection_archive)
            end,maps:to_list(A));
        _ -> error(invalid_api_trading_block)
    end,
    ok.

%% Separate shell-only re-arm, AFTER the operator obtains exchange confirmation.
%% This records an operator acknowledgement, not proof of venue permission. It
%% neither enables quoting nor changes any key, pair, order type, budget or hold.
acknowledge_exchange_resolution(Symbol0,Options) ->
    try
        Symbol=damage_mm_math:symbol(Symbol0),
        case damage_mm:where(Symbol) of
            P when is_pid(P) -> gen_server:call(P,{acknowledge_api_resolution,Options},5000);
            _ -> {error,not_running}
        end
    catch _:_ -> {error,api_resolution_acknowledgement_failed} end.

%% Executed by the owning gen_server only, while paused and idle.
acknowledge(Symbol,C,Path,Options) ->
    try
        need(is_map(Options) andalso
             maps:keys(maps:without([allow_new_attempt,exchange_reference],Options))=:=[],
             invalid_api_resolution_options),
        need(maps:get(allow_new_attempt,Options,false)=:=true,explicit_api_retry_required),
        Reference=maps:get(exchange_reference,Options,<<>>),
        need(is_binary(Reference) andalso byte_size(Reference)>=4 andalso
             byte_size(Reference)=<240,exchange_resolution_reference_required),
        need(maps:get(enabled,C)=:=false,api_resolution_requires_pause),
        need(C=:=damage_mm_config:load(Symbol),api_resolution_policy_changed),
        J=damage_mm_cycle:journal(Path,C),
        need(maps:get(uid,J)=:=maps:get(expected_uid,C),exchange_account_identity_changed),
        need(map_size(maps:get(orders,J))=:=0,api_resolution_pending_orders),
        B=maps:get(api_trading_block,J), need(maps:get(symbol,B)=:=Symbol,invalid_api_trading_block),
        need(denied(J),no_api_trading_block),
        Updated=J#{api_trading_block=>B#{state=>operator_acknowledged,
                   acknowledged_ms=>erlang:system_time(millisecond),exchange_reference=>Reference}},
        ok=damage_mm_disk:write(Path,Updated),
        {ok,summary(Updated)}
    catch error:Why when is_atom(Why) -> {error,Why};
          _:_ -> {error,api_resolution_acknowledgement_failed} end.

need(true,_) -> ok;
need(false,R) -> error(R).
