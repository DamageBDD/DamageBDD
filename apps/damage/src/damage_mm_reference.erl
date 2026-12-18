%% Apache-2.0. Fail-closed external observations for the DAMAGE/USDT planner.
%% The operator must authenticate the upstream observations and verify source
%% independence. Labels and prices in a local file cannot establish either.
-module(damage_mm_reference).
-export([validate/1, read/1, trade_window/1, history/3]).
-include_lib("kernel/include/file.hrl").
-import(damage_mm_math, [dec/1, fmt/1, scale/0, ceil_div/2]).
-define(MAX_BYTES, 262144).
-define(MAX_ROWS, 512).

defaults() -> #{max_age_ms=>60000, min_notional_usdt=><<"1">>,
                max_dispersion_bps=>200, max_divergence_bps=>200}.

validate(P) ->
    try
        Defaults = defaults(),
        [] = maps:keys(maps:without([path,sources|maps:keys(Defaults)],P)),
        #{path:=Path,sources:=Sources,max_age_ms:=Age,min_notional_usdt:=Min,
          max_dispersion_bps:=Disp,max_divergence_bps:=Div}=maps:merge(Defaults,P),
        true = is_binary(Path) orelse is_list(Path),
        <<"/",Rest/binary>> = unicode:characters_to_binary(Path),
        true = byte_size(Rest)>0 andalso byte_size(Rest)<4096,
        nomatch = binary:match(Rest,<<0>>),
        true = is_list(Sources) andalso length(Sources)>=2 andalso length(Sources)=<8,
        true = length(lists:usort(Sources))=:=length(Sources),
        true = lists:all(fun valid_source/1,Sources),
        true = is_integer(Age) andalso Age>=5000 andalso Age=<120000,
        true = is_integer(Disp) andalso Disp>=1 andalso Disp=<500,
        true = is_integer(Div) andalso Div>=1 andalso Div=<500,
        true = is_binary(Min) orelse is_integer(Min),
        true = dec(Min)>=dec(<<"0.01">>) andalso dec(Min)=<dec(1000000000),
        ok
    catch _:_ -> error(invalid_reference_config) end.

valid_source(S) when is_binary(S),byte_size(S)=<48 ->
    re:run(S,<<"^[a-z0-9][a-z0-9._-]{0,47}\\z">>,[{capture,none}])=:=match;
valid_source(_) -> false.

read(Config) ->
    ok=validate(Config),
    P=maps:merge(defaults(),Config),
    try
        Raw=read_local(maps:get(path,P)),
        %% Decode objects as pairs so duplicate keys cannot silently replace
        %% the symbol, price, source, quantity or timestamp.
        Top=object(jsx:decode(Raw,[strict,{return_maps,false}]),2),
        require(maps:get(<<"symbol">>,Top)=:= <<"DAMAGEUSDT">>,reference_symbol_mismatch),
        Rows=maps:get(<<"observations">>,Top),
        require(is_list(Rows) andalso length(Rows)=< ?MAX_ROWS,invalid_reference_observations),
        Sources=maps:get(sources,P),
        Min=dec(maps:get(min_notional_usdt,P)),
        Age=maps:get(max_age_ms,P),
        Now=erlang:system_time(millisecond),
        Groups=lists:foldl(fun(Row,G)->
            {S,Obs}=observation(Row,Sources,Min,Now,Age),
            maps:update_with(S,fun(L)->[Obs|L] end,[Obs],G)
        end,#{},Rows),
        MaxDisp=maps:get(max_dispersion_bps,P),
        Summaries=[summarize(S,maps:get(S,Groups,[]),MaxDisp)||S<-Sources],
        Centers=[M || {M,_}<-Summaries],
        Center=median(Centers),
        Div=ceil_div((lists:max(Centers)-lists:min(Centers))*10000,Center),
        require(Div=<maps:get(max_divergence_bps,P),reference_sources_diverge),
        Oldest=lists:min([T||{_,#{first_ms:=T}}<-Summaries]),
        End=Oldest+Age,
        Checked=erlang:system_time(millisecond),
        require(Checked>=Now andalso Checked<End,stale_reference),
        #{price=>Center,as_of_ms=>Oldest,expires_at_ms=>End,divergence_bps=>Div,
          sources=>[Summary||{_,Summary}<-Summaries]}
    catch
        throw:{reference_failure,R} -> error(R);
        _:_ -> error(invalid_reference_observations)
    end.

require(true,_) -> ok;
require(false,R) -> throw({reference_failure,R}).

%% Bound the actual read even when an upstream writer replaces the file.
read_local(Path) ->
    case file:read_link_info(Path) of
        {ok,#file_info{type=regular,size=N}} when N> ?MAX_BYTES ->
            require(false,reference_file_too_large);
        {ok,#file_info{type=regular}} -> ok;
        _ -> require(false,reference_file_unavailable)
    end,
    case file:open(Path,[read,raw,binary]) of
        {ok,Fd} ->
            try
                case file:read(Fd,?MAX_BYTES+1) of
                    {ok,B} when byte_size(B)=< ?MAX_BYTES -> B;
                    {ok,_} -> require(false,reference_file_too_large);
                    _ -> require(false,reference_file_unavailable)
                end
            after file:close(Fd) end;
        _ -> require(false,reference_file_unavailable)
    end.

object(Pairs,Size) ->
    true=length(Pairs)=:=Size,
    M=maps:from_list(Pairs),
    true=map_size(M)=:=Size,
    M.

observation(Row,Sources,Min,Now,Age) ->
    #{<<"source">>:=S,<<"ts_ms">>:=T,<<"price">>:=Price,<<"quantity">>:=Qty}=object(Row,4),
    require(lists:member(S,Sources),unknown_reference_source),
    require(is_integer(T) andalso T>0,invalid_reference_timestamp),
    require(T=<Now,future_reference),
    require(Now-T<Age,stale_reference),
    P=decimal(Price), Q=decimal(Qty),
    %% Compare the unrounded notional, without using a rounded-up debit.
    require(P*Q>=Min*scale(),reference_notional_too_small),
    {S,{T,P,Q}}.

decimal(B) when is_binary(B),byte_size(B)=<40 ->
    N=dec(B),
    require(N>0 andalso N=<dec(1000000000),invalid_reference_decimal),
    N;
decimal(_) -> require(false,invalid_reference_decimal).

summarize(S,Rows,MaxDisp) ->
    require(length(Rows)>=3,insufficient_reference_samples),
    Sorted=lists:sort(Rows),
    Times=[T||{T,_,_}<-Sorted],
    require(length(lists:usort(Times))=:=length(Times),duplicate_reference_timestamp),
    First=hd(Times), Last=lists:last(Times),
    require(Last-First>=1000,reference_span_too_short),
    Prices=[P||{_,P,_}<-Sorted],
    Center=median(Prices),
    Disp=ceil_div(lists:max([abs(P-Center)||P<-Prices])*10000,Center),
    require(Disp=<MaxDisp,reference_price_outlier),
    Volume=lists:sum([Q||{_,_,Q}<-Sorted]),
    VWAP=lists:sum([P*Q||{_,P,Q}<-Sorted]) div Volume,
    TWAP=weighted_time(Sorted,0) div (Last-First),
    {Center,#{source=>S,count=>length(Rows),first_ms=>First,last_ms=>Last,
              median=>fmt(Center),vwap=>fmt(VWAP),twap=>fmt(TWAP),dispersion_bps=>Disp}}.

%% Carry each price up to the next observation. Do not extrapolate the last.
weighted_time([_],Sum) -> Sum;
weighted_time([{T,P,_},{Next,_,_}=H|Tail],Sum) ->
    weighted_time([H|Tail],Sum+P*(Next-T)).

median(Values) ->
    Sorted=lists:sort(Values), N=length(Sorted),
    (lists:nth((N+1) div 2,Sorted)+lists:nth(N div 2+1,Sorted)) div 2.

%% Public Coinstore trades are read-only diagnostics. No source identity or
%% counterparty can be inferred from them. Do not promote this to a reference.
trade_window(Rows) when is_list(Rows),length(Rows)=<100 ->
    try
        Now=erlang:system_time(millisecond),
        Trades=[trade(R,Now)||R<-Rows],
        Ids=lists:usort([I||{I,_,_,_}<-Trades]),
        require(length(Ids)=:=length(Rows),duplicate_public_trade),
        Recent=[{T,P,Q}||{_,T,P,Q}<-Trades,Now-T<60000],
        Qualified=[X||{_,P,Q}=X<-Recent,P*Q>=scale()*scale()],
        Latest=case Trades of []->undefined;_->Now-lists:max([T||{_,T,_,_}<-Trades]) end,
        Base=#{source=>coinstore,mode=>diagnostic_only,window_ms=>60000,
               returned=>length(Rows),newest_age_ms=>Latest,recent=>length(Recent),
               qualifying=>length(Qualified),min_trade_usdt=><<"1">>},
        try summarize(<<"coinstore">>,Qualified,200) of
            {_,Stats} -> Base#{status=>single_venue_sample,statistics=>Stats}
        catch throw:{reference_failure,Reason} -> Base#{status=>insufficient,reason=>Reason} end
    catch
        throw:{reference_failure,R} -> error(R);
        _:_ -> error(invalid_public_trades)
    end;
trade_window(_) -> error(invalid_public_trades).

trade(R,Now) ->
    Field=fun(K)->damage_mm_math:field(K,R,undefined) end,
    <<"DAMAGEUSDT">>=damage_mm_math:symbol(Field(symbol)),
    T=Field(ts),true=is_integer(T) andalso T>0 andalso T=<Now,
    case Field(time) of undefined->ok; Sec->true=Sec=:=T div 1000 end,
    Id=case Field(tradeId) of
        I when is_integer(I) -> I;
        B when is_binary(B),byte_size(B)=<32 -> binary_to_integer(B)
    end,
    true=Id>0,
    {Id,T,decimal(Field(price)),decimal(Field(volume))}.

%% A bounded sample of public prints, not a complete tape for the requested
%% interval. No output is eligible to supply an execution reference.
history(Rows,MinUsdt,MaxAgeMs) when is_list(Rows),length(Rows)=<100 ->
    Min=try
        true=is_integer(MaxAgeMs) andalso MaxAgeMs>0 andalso MaxAgeMs=<90*86400000,
        true=is_binary(MinUsdt) orelse is_integer(MinUsdt) orelse is_list(MinUsdt),
        Threshold=dec(MinUsdt),true=Threshold=<dec(1000000000),Threshold
    catch _:_ -> error(invalid_history_config) end,
    try
        Now=erlang:system_time(millisecond),
        Trades=[history_trade(Row,Now)||Row<-Rows],
        Ids=lists:usort([Id||{Id,_,_,_}<-Trades]),
        require(length(Ids)=:=length(Trades),duplicate_public_trade),
        %% Disjoint counts. Stale prints are excluded before the size test.
        Fresh=[{T,P,Q}||{_,T,P,Q}<-Trades,Now-T<MaxAgeMs],
        Qualified=lists:sort([X||{_,P,Q}=X<-Fresh,P*Q>=Min*scale()]),
        {Last,Age}=last_print(Trades,Now),
        Base=#{mode=>diagnostic_only,source=>coinstore,window_ms=>MaxAgeMs,
               min_trade_usdt=>fmt(Min),returned=>length(Trades),newest_age_ms=>Age,
               last_trade=>Last,qualifying=>length(Qualified),
               stale=>length(Trades)-length(Fresh),subthreshold=>length(Fresh)-length(Qualified)},
        history_stats(Qualified,Now,Base)
    catch
        throw:{reference_failure,duplicate_public_trade} -> error(duplicate_public_trade);
        _:_ -> error(invalid_public_trades)
    end;
history(_,_,_) -> error(invalid_public_trades).

history_trade(Row,Now) ->
    %% Do not let atom keys shadow conflicting decoded JSON keys.
    true=lists:all(fun(K) ->
        not (maps:is_key(K,Row) andalso maps:is_key(atom_to_binary(K,utf8),Row))
    end,[tradeId,symbol,ts,time,price,volume]),
    case damage_mm_math:field(tradeId,Row,undefined) of
        I when is_integer(I),I>0,I<100000000000000000000000000000000 -> ok;
        B when is_binary(B),byte_size(B)=<32 ->
            match=re:run(B,<<"^[0-9]+\\z">>,[{capture,none}])
    end,
    trade(Row,Now).

%% Keep the latest print even when stale or subthreshold. Within one
%% millisecond the largest trade ID is the deterministic tie breaker.
last_print([],_) -> {undefined,undefined};
last_print(Trades,Now) ->
    {T,Id,P,Q}=lists:max([{Time,I,Price,Qty}||{I,Time,Price,Qty}<-Trades]),
    {#{id=>integer_to_binary(Id),ts_ms=>T,age_ms=>Now-T,price=>fmt(P),
       quantity=>fmt(Q),notional_usdt=>fmt(P*Q div scale())},Now-T}.

history_stats([],_,Base) ->
    Base#{status=>insufficient,statistics=>unavailable,flags=>[no_qualifying_prints]};
history_stats(Sorted,Now,Base) ->
    Prices=[P||{_,P,_}<-Sorted],
    %% Every distinct print counts in the median and VWAP. For TWAP, group
    %% simultaneous trades at their VWAP, then carry each to the next time.
    Groups=maps:groups_from_list(fun({T,_,_})->T end,Sorted),
    Series=lists:sort([{T,vwap(L),0}||{T,L}<-maps:to_list(Groups)]),
    {First,_,_}=hd(Series),{Last,_,_}=lists:last(Series),Span=Last-First,
    TWAP=case Span of 0->unavailable; _->fmt(weighted_time(Series,0) div Span) end,
    Stats=#{median=>fmt(median(Prices)),vwap=>fmt(vwap(Sorted)),twap=>TWAP,
            min=>fmt(lists:min(Prices)),max=>fmt(lists:max(Prices)),
            first_ms=>First,last_ms=>Last,newest_age_ms=>Now-Last,
            span_ms=>Span,distinct_times=>length(Series)},
    Flags=[K||{K,true}<-[{few_prints,length(Sorted)<3},{single_timestamp,Span=:=0}]],
    Status=case Flags of []->single_venue_sample;_->insufficient end,
    Base#{status=>Status,statistics=>Stats,flags=>Flags}.

vwap(Rows) ->
    lists:sum([P*Q||{_,P,Q}<-Rows]) div lists:sum([Q||{_,_,Q}<-Rows]).
