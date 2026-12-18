%% Apache-2.0. Local service tariff or a clean, timestamped spot sample.
%% No private exchange calls, inferred prices or writes to maker state.
-module(damage_billing).
-export([status/0, source/0, stamp/0, verify/2, amount/1, quote/4, inverse/2]).
-import(damage_mm_math,[dec/1,fmt/1,scale/0,ceil_div/2]).

source() ->
    case application:get_env(damage,billing_sats_per_damage) of
        undefined -> spot;
        {ok,Rate} ->
            try
                true=is_binary(Rate) orelse is_integer(Rate),
                P=dec(Rate), true=P>0 andalso P=<dec(100000000),
                {fixed,P}
            catch _:_ -> {error,invalid_billing_tariff} end
    end.

status() ->
    case source() of
        {fixed,P} -> #{source=>operator_tariff,isolated=>true,sats_per_damage=>fmt(P)};
        {error,R} -> #{source=>unavailable,isolated=>false,reason=>R};
        spot ->
            case inspect_makers() of
                {blocked,Blockers} ->
                    #{source=>unavailable,isolated=>false,reason=>maker_state_unavailable_or_live,
                      maker_blockers=>Blockers};
                _ -> #{source=>coinstore_ask,isolated=>false,requires_clean_sample=>true}
            end
    end.

%% A local maker can change either ask in the conversion. A poll is eligible
%% only if both workers are paused with no intents and the same durable state
%% before the GET, after the GET and when using the result. Standalone nodes
%% with no maker files can still use the original price_feed protocol.
stamp() ->
    {Stamp,_}=inspect_makers(),
    Stamp.

%% Evaluate the guard and diagnostics together. The clean-state hash must
%% remain byte-compatible with existing proofs. Never return journal data,
%% UIDs, order IDs, filesystem paths or exception terms in the public status.
inspect_makers() ->
    try
        Rows=[{S,inspect_symbol(S)}||S<-damage_mm_config:symbols()],
        Blocks=maps:from_list([{S,Why}||{S,{blocked,Why}}<-Rows]),
        case {map_size(Blocks),[V||{_,{ok,V}}<-Rows]} of
            {0,[absent,absent]} -> {standalone,#{}};
            {0,[_,_]=States} ->
                {crypto:hash(sha256,term_to_binary(States,[deterministic])),#{}};
            _ -> {blocked,Blocks}
        end
    catch _:_ -> {blocked,#{local_state=>[inspection_failed]}} end.

inspect_symbol(S) ->
    try
        ok=damage_mm_takeover:ensure_clear(S),
        case state(S) of
            absent -> {ok,absent};
            {C,J}=Pair ->
                Reasons=[Why || {Why,true}<-[
                    {worker_enabled,maps:get(enabled,C)=/=false},
                    {journal_orders_present,map_size(maps:get(orders,J))>0},
                    {trial_open,maps:get(trial_open,J,false)=/=false},
                    {quarantine_present,damage_mm_recovery:has_quarantine(J)}]],
                case Reasons of [] -> {ok,Pair}; _ -> {blocked,Reasons} end
        end
    catch
        error:external_cleanup_pending -> {blocked,[cleanup_pending]};
        error:corrupt_market_maker_state -> {blocked,[corrupt_state]};
        error:unreadable_market_maker_state -> {blocked,[unreadable_state]};
        error:invalid_market_maker_config -> {blocked,[invalid_config]};
        _:_ -> {blocked,[inspection_failed]}
    end.

state(S) ->
    case {file:read_link_info(damage_mm_disk:path(S,config)),
          file:read_link_info(damage_mm_disk:path(S,journal))} of
        {{error,enoent},{error,enoent}} -> absent;
        {Config,Journal} ->
            case readable(Config) andalso readable(Journal) of
                true -> ok;
                false -> error(unreadable_market_maker_state)
            end,
            C=damage_mm_config:load(S),
            J=damage_mm_cycle:journal(damage_mm_disk:path(S,journal),C),
            {C,J}
    end.

readable({error,enoent}) -> true;
readable({ok,_}) -> true;
readable(_) -> false.

verify(Updated,Proof) ->
    case stamp() of
        standalone when Proof=:=none; Proof=:={Updated,standalone} -> ok;
        standalone -> {error,clean_price_refresh_required};
        blocked -> {error,maker_state_unavailable_or_live};
        Hash when Proof=:={Updated,Hash} -> ok;
        _ -> {error,clean_price_refresh_required}
    end.

%% Preserve the existing API for decimal and floating point DAMAGE inputs.
%% Parse the shortest round-tripping decimal, including scientific notation.
amount(F) when is_float(F),F>=0 ->
    case binary:split(float_to_binary(F,[short]),<<"e">>) of
        [D] -> dec(D);
        [D,E] ->
            Exp=binary_to_integer(E),
            Shift=binary_to_integer(<<"1",(binary:copy(<<"0">>,abs(Exp)))/binary>>),
            V=dec(D),
            if Exp>=0 -> V*Shift; V rem Shift=:=0 -> V div Shift;
               true -> error(unsupported_billing_precision) end
    end;
amount(D) -> dec(D).

quote(Damage,P,Rounding,Min) ->
    S=scale(), N=amount(Damage)*P, Den=S*S,
    Sats=case Rounding of
        up -> ceil_div(N,Den);
        nearest -> (N+Den div 2) div Den
    end,
    {ok,#{source=><<"operator_tariff">>,price_side=><<"fixed">>,
          sats_per_damage=>fmt(P),damage_amount=>Damage,sats=>max(Min,Sats),
          quoted_at_ms=>erlang:system_time(millisecond)}}.

inverse(Sats,P) -> (Sats*scale()+P div 2) div P.
