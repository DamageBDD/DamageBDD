%% Apache-2.0. Narrow live-MM Coinstore adapter; no withdrawal capability.
%% REST contracts: https://coinstore-openapi.github.io/en/ and /cn/.
%% No implicit POST retries. Only explicit exchange rejections are definitive.
-module(damage_mm_coinstore).
-export([credentials/0, snapshot/1, market/2, active/2, order/2, lookup/2, place/2,
         cancel/2, public_book/1, sign/3, decode_rules/2, decode_book/2,
         decode_order/1, bind_order/2, decode_balances/1, decode_reply/1, placement_error/1,
         diagnose/0, diagnose/1, safe_error/1, checked/2, safe_exception/3]).
-export([inspect_venue_order/2,public_trades/1]).
-export([btc_deposit/1, btc_deposits/1]).
-ifdef(TEST).
-export([prepare_request/5, decode_response/5, safe_message/2,
         proxy_option/0, proxy_kind/1, diagnose_checks/4, lookup_with/2,
         order_with/3, missing_order_error/1, cancel_request/1, place_with/2]).
-endif.
-import(damage_mm_math, [dec/1, fmt/1, field/3, hex/1]).

credentials() ->
    try
        {ok, K0} = secrets:retrieve_decrypt(coinstore_api_key),
        {ok, S0} = secrets:retrieve_decrypt(coinstore_api_secret),
        K = unicode:characters_to_binary(K0), S = unicode:characters_to_binary(S0),
        true = is_binary(K) andalso byte_size(K) > 0,
        true = is_binary(S) andalso byte_size(S) > 0,
        #{api_key => K, api_secret => S}
    catch _:_ -> error(coinstore_credentials_unavailable) end.

sign(Secret, Expires, Payload) ->
    Slot = integer_to_binary(Expires div 30000),
    Key = hex(crypto:mac(hmac, sha256, Secret, Slot)),
    hex(crypto:mac(hmac, sha256, Key, Payload)).

%% Build once: the exact query/body bytes signed below are sent unchanged.
%% No private headers or payloads are included in an error or diagnostic.
prepare_request(C, Method, Path, Params, T) ->
    {Query, Body} = case Method of
        get -> {iolist_to_binary(uri_string:compose_query(Params)), <<>>};
        post -> {<<>>, jsx:encode(Params)}
    end,
    H0 = [{<<"content-type">>, <<"application/json">>}, {<<"accept">>, <<"application/json">>}],
    H = case C of
        public -> H0;
        #{api_key := K, api_secret := Secret} ->
            [{<<"x-cs-apikey">>, K}, {<<"x-cs-expires">>, integer_to_binary(T)},
             {<<"x-cs-sign">>, sign(Secret, T, <<Query/binary, Body/binary>>)} | H0]
    end,
    Target = case Query of <<>> -> Path; _ -> <<Path/binary, "?", Query/binary>> end,
    {Target, H, Body}.

request(C, Method, Path, Params) ->
    {Target, H, Body} = prepare_request(C, Method, Path, Params, erlang:system_time(millisecond)),
    Proxy = proxy_option(),
    Kind = proxy_kind(Proxy),
    Opts = #{timeout => 5000, connect_timeout => 3000, close => true, decode => raw,
             transport => tls, protocols => [http], proxy => Proxy,
             tls_opts => damage_gun:tls_opts("api.coinstore.com")},
    Response = case Method of
        get -> damage_gun:get("api.coinstore.com", 443, Target, H, Opts);
        post -> damage_gun:post("api.coinstore.com", 443, Target, H, Body, Opts)
    end,
    Redact = case C of
        public -> [];
        #{api_key := K, api_secret := Secret} ->
            [K, Secret, proplists:get_value(<<"x-cs-sign">>, H)]
    end,
    case decode_response(Response, Method, Path, Kind, Redact) of
        {ok, Data} -> Data;
        {error, Why} -> error(Why)
    end.

%% Preserve existing node routing unless the operator explicitly sets a
%% Coinstore-only override. Never silently bypass a proxy or TLS verification.
proxy_option() ->
    case application:get_env(damage, mm_coinstore_proxy, auto) of
        auto -> valid_proxy(damage_gun:proxy_for_host("api.coinstore.com"));
        P -> valid_proxy(P)
    end.
valid_proxy(none) -> none;
valid_proxy(direct) -> direct;
valid_proxy({socks5, H, P} = Proxy) when
        (is_list(H) orelse is_binary(H)), is_integer(P), P > 0, P =< 65535 -> Proxy;
valid_proxy(_) -> error(invalid_coinstore_proxy).
proxy_kind(none) -> direct;
proxy_kind(direct) -> direct;
proxy_kind({socks5, _, _}) -> socks5.

%% Keep the original decode_reply/1 API for existing callers. Request errors
%% now retain a bounded, redacted exchange explanation and request context.
decode_reply(Raw) ->
    case reply_envelope(Raw) of
        {ok, J} ->
            case reply_code(J) of
                <<"0">> -> reply_data(J);
                undefined -> {error, invalid_exchange_response};
                Code -> {error, {exchange_rejected, Code}}
            end;
        error -> {error, invalid_exchange_response}
    end.

reply_envelope(Raw) when is_binary(Raw), byte_size(Raw) =< 2000000 ->
    try jsx:decode(Raw, [return_maps]) of
        J when is_map(J) -> {ok, J};
        _ -> error
    catch _:_ -> error end;
reply_envelope(_) -> error.
reply_code(J) ->
    case field(code, J, undefined) of
        I when is_integer(I), I >= 0, I =< 999999999999 -> integer_to_binary(I);
        B when is_binary(B), byte_size(B) > 0, byte_size(B) =< 40 ->
            case re:run(B, <<"^[0-9]+$">>, [{capture, none}]) of
                match -> B;
                _ -> undefined
            end;
        _ -> undefined
    end.
reply_data(J) ->
    case maps:find(<<"data">>, J) of
        {ok, Data} -> {ok, Data};
        error -> {error, invalid_exchange_response}
    end.

decode_response({ok, #{status := 429}}, _Method, _Path, _Proxy, _Redact) ->
    {error, exchange_rate_limited};
decode_response({ok, #{status := Status} = R}, Method, Path, Proxy, Redact)
        when is_integer(Status), Status >= 100, Status =< 599 ->
    Context = #{method => Method, endpoint => Path, http_status => Status, proxy => Proxy},
    case reply_envelope(maps:get(body, R, <<>>)) of
        {ok, J} ->
            Message = safe_message(field(message, J, field(msg, J, <<>>)), Redact),
            Details = Context#{message => Message},
            case {Status, reply_code(J)} of
                {200, <<"0">>} -> reply_data(J);
                {_, Code} when is_binary(Code), Code =/= <<"0">> ->
                    {error, {exchange_rejected, Code, Details}};
                {200, _} -> {error, invalid_exchange_response};
                _ -> {error, {exchange_http_error, Status, Details}}
            end;
        error when Status =:= 200 -> {error, invalid_exchange_response};
        error ->
            %% An HTML/WAF 403 is NOT an exchange application code 1401.
            {error, {exchange_http_error, Status, Context#{message => <<>>}}}
    end;
decode_response(_, _Method, _Path, _Proxy, _Redact) ->
    {error, exchange_transport_error}.

safe_message(B, Secrets) when is_binary(B), byte_size(B) =< 4096 ->
    %% Redact before truncation so a key crossing the truncation boundary
    %% cannot leak a prefix. Also suppress long token-like strings.
    Clean = lists:foldl(fun
        (Secret, Acc) when is_binary(Secret), byte_size(Secret) > 0 ->
            binary:replace(Acc, Secret, <<"[redacted]">>, [global]);
        (_, Acc) -> Acc
    end, B, Secrets),
    Tokens = re:replace(Clean, <<"[A-Za-z0-9_+/=-]{24,}">>, <<"[redacted]">>,
                        [global, {return, binary}]),
    Printable = << <<(case C < 32 orelse C =:= 127 of true -> 32; false -> C end)>>
                   || <<C>> <= Tokens >>,
    binary:part(Printable, 0, min(240, byte_size(Printable)));
safe_message(_, _) -> <<>>.

%% Used by the worker's existing redaction boundary. Do not expose arbitrary
%% exception maps, stack traces, request headers or successful response bodies.
safe_error({mm_stage, Stage, Reason}) ->
    {mm_stage, safe_stage(Stage), safe_error(Reason)};
safe_error({invalid_market_metadata, Field, Problem, Type}) ->
    {invalid_market_metadata, safe_metadata_field(Field),
     safe_metadata_problem(Problem), safe_value_type(Type)};
safe_error({unexpected_exception, D}) when is_map(D) ->
    {unexpected_exception, #{class => safe_class(maps:get(class,D,unknown)),
        reason => exception_tag(maps:get(reason,D,unknown)),
        location => sanitize_location(maps:get(location,D,#{}))}};
safe_error(R) when is_atom(R) -> R;
safe_error({exchange_rejected, C}) ->
    case valid_code(C) of true -> {exchange_rejected, C}; false -> exchange_error end;
safe_error({exchange_rejected, C, D}) when is_map(D) ->
    case valid_code(C) of
        true -> {exchange_rejected, C, safe_details(D)};
        false -> exchange_error
    end;
safe_error({exchange_http_error, Status, D}) when
        is_integer(Status), Status >= 100, Status =< 599, is_map(D) ->
    {exchange_http_error, Status, safe_details(D)};
safe_error(_) -> market_maker_cycle_failed.
%% Capture a precise stage without exposing exception arguments, request bodies,
%% credentials, balances, or raw response maps. Nested checked calls keep the
%% innermost failing stage. Existing exchange errors retain their redaction.
checked(Stage, F) when is_function(F,0) ->
    try F()
    catch
        error:{mm_stage, InnerStage, InnerReason} -> error({mm_stage,InnerStage,InnerReason});
        Class:Reason:Stack ->
            error({mm_stage, safe_stage(Stage), safe_exception(Class,Reason,Stack)})
    end.
safe_exception(Class, Reason, Stack) ->
    case safe_error(Reason) of
        market_maker_cycle_failed ->
            {unexpected_exception, #{class => safe_class(Class),
                reason => exception_tag(Reason), location => stack_location(Stack)}};
        Safe -> Safe
    end.
safe_stage(S) ->
    case lists:member(S,[config,credentials,balances,active_orders,market,planning,
                         symbol_metadata_request,symbol_metadata_decode,
                         public_book_request,public_book_decode]) of
        true -> S; false -> unknown
    end.
safe_class(error) -> error;
safe_class(exit) -> exit;
safe_class(throw) -> throw;
safe_class(_) -> unknown.
exception_tag({badmatch,_}) -> badmatch;
exception_tag({badkey,_}) -> badkey;
exception_tag({badmap,_}) -> badmap;
exception_tag({case_clause,_}) -> case_clause;
exception_tag({try_clause,_}) -> try_clause;
exception_tag(R) ->
    case lists:member(R,[badmatch,badkey,badmap,case_clause,try_clause,badarg,
                         function_clause,undef,badarith,timeout,system_limit]) of
        true -> R; false -> unexpected_exception
    end.
stack_location([{M,F,A,Info}|_]) when is_atom(M),is_atom(F),is_list(Info) ->
    %% Some stack frames carry ARGUMENTS rather than an arity: never copy them.
    Arity=case A of N when is_integer(N),N>=0 -> N;
                         L when is_list(L) -> length(L); _ -> 0 end,
    sanitize_location(#{module=>M,function=>F,arity=>Arity,
                        line=>proplists:get_value(line,Info,0)});
stack_location(_) -> #{}.
sanitize_location(#{module:=M,function:=F,arity:=A,line:=L}) when
        is_atom(M),is_atom(F),is_integer(A),A>=0,A=<255,is_integer(L),L>=0 ->
    #{module=>M,function=>F,arity=>A,line=>L};
sanitize_location(_) -> #{}.
safe_metadata_field(K) ->
    case lists:member(K,[rows,symbolCode,openTrade,tickSz,lotSz,minLmtPr,minLmtSz,
                         minLmtVa,makerFee,tradeCurrencyCode,quoteCurrencyCode]) of
        true -> K; false -> unknown
    end.
safe_metadata_problem(P) ->
    case lists:member(P,[missing,invalid_type,invalid_value,no_matching_symbol,
                         duplicate_symbol,unsupported_precision]) of
        true -> P; false -> invalid_value
    end.
safe_value_type(T) ->
    case lists:member(T,[missing,null,boolean,integer,float,binary,list,map,other]) of
        true -> T; false -> other
    end.
value_type(undefined) -> missing;
value_type(null) -> null;
value_type(V) when is_boolean(V) -> boolean;
value_type(V) when is_integer(V) -> integer;
value_type(V) when is_float(V) -> float;
value_type(V) when is_binary(V) -> binary;
value_type(V) when is_list(V) -> list;
value_type(V) when is_map(V) -> map;
value_type(_) -> other.
metadata_error(K,P,V) -> error({invalid_market_metadata,K,P,value_type(V)}).

valid_code(C) when is_binary(C), byte_size(C) > 0, byte_size(C) =< 40 ->
    re:run(C, <<"^[0-9]+$">>, [{capture, none}]) =:= match;
valid_code(_) -> false.
safe_details(D) ->
    Method = case maps:get(method, D, undefined) of get -> get; post -> post; _ -> unknown end,
    Path = maps:get(endpoint, D, <<>>),
    Endpoint = case lists:member(Path, [
        <<"/api/spot/accountList">>, <<"/api/v2/public/config/spot/symbols">>,
        <<"/api/v1/market/depth/DAMAGEUSDT">>, <<"/api/v1/market/depth/BTCUSDT">>,
        <<"/api/v2/trade/order/active">>, <<"/api/v2/trade/order/orderInfo">>,
        <<"/api/trade/order/place">>, <<"/api/trade/order/cancelBatchByClOrdId">>,
        <<"/api/trade/order/cancelBatch">>, <<"/api/fi/v1/common/currency">>,
        <<"/api/fi/v3/asset/deposit/do">>, <<"/api/fi/v3/asset/deposit/record/list">>
    ]) of true -> Path; false -> <<"[unknown endpoint]">> end,
    Status = case maps:get(http_status, D, undefined) of
        N when is_integer(N), N >= 100, N =< 599 -> N;
        _ -> unknown
    end,
    Proxy = case maps:get(proxy, D, undefined) of
        direct -> direct; socks5 -> socks5; _ -> unknown
    end,
    #{method => Method, endpoint => Endpoint, http_status => Status, proxy => Proxy,
      message => safe_message(maps:get(message, D, <<>>), [])}.

%% Read-only diagnostics: no place/cancel, no persisted changes, no credentials
%% or account balances in the result. An ok read does not prove trade permission.
diagnose() -> diagnose(<<"DAMAGEUSDT">>).
diagnose(Symbol0) ->
    try
        Symbol = damage_mm_math:symbol(Symbol0),
        Route = read_check(fun() -> proxy_kind(proxy_option()) end),
        Public = read_check(fun() ->
            _ = public_book(Symbol), #{decoded => true}
        end),
        Base = #{symbol => Symbol, mode => read_only, proxy => Route,
                 local_time_ms => erlang:system_time(millisecond),
                 signing_self_test => signing_self_test(), public_book => Public},
        try credentials() of
            C -> diagnose_checks(Symbol, C, Base, fun diagnostic_read/3)
        catch _:CredWhy -> Base#{credentials => {error, safe_error(CredWhy)}} end
    catch _:DiagWhy -> {error, safe_error(DiagWhy)} end.

diagnose_checks(S, C, Base, Read) ->
    Base#{credentials => available,
          balances => read_check(fun() -> Read(balances, C, S) end),
          active_orders => read_check(fun() -> Read(active_orders, C, S) end),
          market => read_check(fun() -> Read(market, C, S) end)}.
diagnostic_read(balances, C, _S) ->
    Snap = snapshot(C), #{decoded => true, currencies => map_size(maps:get(balances, Snap))};
diagnostic_read(active_orders, C, S) -> #{decoded => true, count => length(active(C, S))};
diagnostic_read(market, C, S) -> _ = market(C, S), #{decoded => true}.
read_check(F) ->
    try {ok, F()} catch Class:Why:Stack -> {error, safe_exception(Class,Why,Stack)} end.
signing_self_test() ->
    try sign(<<"test-only-secret">>, 1700000000000, <<"symbol=DAMAGEUSDT">>) of
        <<"a8520df0d928eda51af16170a9f07cf8a8ca2c3bc7e522e83544e1ee0bd6face">> -> passed;
        _ -> failed
    catch _:_ -> failed end.

snapshot(C) -> decode_balances(request(C, post, <<"/api/spot/accountList">>, #{})).
decode_balances(Rows) when is_list(Rows), length(Rows) > 0, length(Rows) =< 10000 ->
    {Uids, Balances} = lists:foldl(fun(R, {Us, Bs}) ->
        U = id(field(uid, R, field(userId, R, undefined))),
        match = re:run(U, <<"^[0-9]+$">>, [{capture, none}]),
        Currency = currency(field(currency, R, undefined)),
        Amount = dec(field(balance, R, undefined)),
        Type = case id(field(type, R, undefined)) of
            <<"1">> -> available;
            <<"4">> -> frozen;
            _ -> error(unknown_balance_type)
        end,
        Old = maps:get(Currency, Bs, #{available => 0, frozen => 0}),
        {[U | Us], Bs#{Currency => Old#{Type := maps:get(Type, Old) + Amount}}}
    end, {[], #{}}, Rows),
    [Uid] = lists:usort(Uids), #{uid => Uid, balances => Balances};
decode_balances(_) -> error(invalid_balance_response).

market(C, Symbol0) ->
    Symbol = damage_mm_math:symbol(Symbol0),
    Started = erlang:monotonic_time(millisecond),
    Rows = checked(symbol_metadata_request, fun() ->
        request(C, post, <<"/api/v2/public/config/spot/symbols">>,
                #{symbolCodes => [Symbol]})
    end),
    Rules = checked(symbol_metadata_decode, fun() -> decode_rules(Rows,Symbol) end),
    B = public_book(Symbol),
    B#{rules => Rules, fetched_mono => Started}.
%% Coinstore latest prints are evidence from one venue only.
public_trades(Symbol) ->
    S=damage_mm_math:symbol(Symbol),
    request(public,get,<<"/api/v1/market/trade/", S/binary>>,[{<<"size">>,<<"100">>}]).
public_book(Symbol) ->
    S = damage_mm_math:symbol(Symbol), T = erlang:monotonic_time(millisecond),
    Rows = checked(public_book_request, fun() ->
        request(public, get, <<"/api/v1/market/depth/", S/binary>>,
                [{<<"depth">>, <<"100">>}])
    end),
    B = checked(public_book_decode, fun() -> decode_book(Rows,S) end),
    B#{fetched_mono => T}.
decode_rules(Rows,S0) when is_list(Rows),length(Rows)=<10000 ->
    S=damage_mm_math:symbol(S0),
    Matches=[X || X<-Rows,is_map(X),symbol_matches(field(symbolCode,X,undefined),S)],
    R=case Matches of
        [One] -> One;
        [] -> metadata_error(symbolCode,no_matching_symbol,undefined);
        _ -> metadata_error(symbolCode,duplicate_symbol,Rows)
    end,
    require_open(field(openTrade,R,undefined)),
    Fee0=field(makerFee,R,undefined),
    Fee=case Fee0 of
        <<"-",F/binary>> -> _=metadata_decimal(makerFee,F),0;
        _ -> metadata_decimal(makerFee,Fee0)
    end,
    case Fee=<dec(1) of true->ok; false->metadata_error(makerFee,invalid_value,Fee0) end,
    %% minMktVa applies to MARKET orders, not our POST_ONLY limit orders.
    %% Respect a limit-notional field when supplied, but never fabricate one.
    MinVa=case field(minLmtVa,R,undefined) of
        undefined -> 0;
        V -> metadata_decimal(minLmtVa,V)
    end,
    #{tick=>metadata_step(tickSz,field(tickSz,R,undefined)),
      lot=>metadata_step(lotSz,field(lotSz,R,undefined)),
      min_price=>metadata_decimal(minLmtPr,field(minLmtPr,R,undefined)),
      min_qty=>metadata_decimal(minLmtSz,field(minLmtSz,R,undefined)),
      min_notional=>MinVa,
      limit_notional_reported=>field(minLmtVa,R,undefined)=/=undefined,
      fee=>Fee,
      base=>metadata_currency(tradeCurrencyCode,field(tradeCurrencyCode,R,undefined)),
      quote=>metadata_currency(quoteCurrencyCode,field(quoteCurrencyCode,R,undefined))};
decode_rules(Rows,_) -> metadata_error(rows,invalid_type,Rows).
symbol_matches(B,S) when is_binary(B),byte_size(B)=<32 -> string:uppercase(B)=:=S;
symbol_matches(_,_) -> false.
require_open(true) -> ok;
require_open(1) -> ok;
require_open(<<"true">>) -> ok;
require_open(<<"1">>) -> ok;
require_open(false) -> error(symbol_not_trading);
require_open(0) -> error(symbol_not_trading);
require_open(<<"false">>) -> error(symbol_not_trading);
require_open(<<"0">>) -> error(symbol_not_trading);
require_open(V) -> metadata_error(openTrade,invalid_value,V).
metadata_decimal(K,V) ->
    try dec(V)
    catch _:_ -> metadata_error(K,case V of undefined->missing; _->invalid_value end,V) end.
metadata_step(K,V) ->
    try damage_mm_math:step(V)
    catch _:_ -> metadata_error(K,case V of undefined->missing; _->unsupported_precision end,V) end.
metadata_currency(K,V) ->
    try currency(V)
    catch _:_ -> metadata_error(K,case V of undefined->missing; _->invalid_value end,V) end.
decode_book(B, S) ->
    S = field(symbol, B, undefined),
    Asks = levels(field(a, B, undefined)), Bids = levels(field(b, B, undefined)),
    true = Asks =/= [] andalso Bids =/= [],
    A = lists:min([P || {P, _} <- Asks]), D = lists:max([P || {P, _} <- Bids]),
    true = A > D andalso D > 0,
    #{symbol => S, bid => D, ask => A, asks => Asks, bids => Bids}.
levels(Rows) when is_list(Rows), length(Rows) =< 1000 ->
    lists:filtermap(fun([P0, Q0 | _]) ->
        P = dec(P0), Q = dec(Q0), true = P > 0,
        case Q > 0 of true -> {true, {P, Q}}; false -> false end
    end, Rows).

active(C, S) ->
    Rows = request(C, get, <<"/api/v2/trade/order/active">>, [{<<"symbol">>, S}]),
    true = is_list(Rows) andalso length(Rows) =< 1000,
    Orders = [decode_order(R) || R <- Rows],
    true = lists:all(fun(O) -> maps:get(symbol, O) =:= S end, Orders), Orders.
%% order/2 preserves the client-ID-only API. The journaled worker uses
%% lookup/2 so an acknowledged exchange ordId is not thrown away.
order(C, Id) -> order_with(clOrdId, text(Id), fun(Key, Value) ->
    request(C, get, <<"/api/v2/trade/order/orderInfo">>,
            [{atom_to_binary(Key, utf8), Value}])
end).

lookup(C, Intent) ->
    lookup_with(Intent, fun(Key, Value) ->
        request(C, get, <<"/api/v2/trade/order/orderInfo">>,
                [{atom_to_binary(Key, utf8), Value}])
    end).

%% Only the request function is injectable, and only exported in TEST builds.
%% Prefer the venue-assigned ID; fall back to the original client ID only on
%% a genuine missing result. Authentication/transport errors are NOT absence.
lookup_with(#{client_id := ClientId} = Intent, Request) ->
    Id = text(ClientId),
    Selectors = case maps:get(order_id, Intent, undefined) of
        undefined -> [{clOrdId, Id}];
        ExchangeId -> [{ordId, exchange_order_id(ExchangeId)}, {clOrdId, Id}]
    end,
    lookup_candidates(Selectors, Intent, Request).

lookup_candidates([], _Intent, _Request) -> unknown;
lookup_candidates([{Key, Value} | Rest], Intent, Request) ->
    case order_with(Key, Value, Request) of
        unknown -> lookup_candidates(Rest, Intent, Request);
        Found -> bind_order(Intent, Found)
    end.

%% Coinstore has returned clOrdId="0" for a journaled, acknowledged ordId.
%% Treat ONLY that observed placeholder as an unavailable client-ID echo.
%% This is NOT permission to match orders by price/quantity or drop a real
%% conflicting client ID. The caller verifies the exchange UID before use.
%% Keep the local intent key stable; never re-key the journal under "0".
bind_order(Intent, Found) when is_map(Intent), is_map(Found) ->
    Client = text(maps:get(client_id, Intent)),
    Reported = maps:get(exchange_client_id, Found, maps:get(client_id, Found)),
    Known = maps:get(order_id, Intent, undefined),
    Returned = maps:get(order_id, Found),
    case Known of
        undefined -> ok;
        _ -> identity_check(identifier_text(Known) =:= identifier_text(Returned))
    end,
    case Reported of
        Client when Client =/= <<"0">> ->
            Found#{client_id => Client, exchange_client_id => Client,
                   identity_match => client_id};
        <<"0">> ->
            %% A saved, positive venue ID is mandatory. Without an ACK (or a
            %% prior exact client-ID match), placeholder orders stay unowned.
            identity_check(Known =/= undefined andalso Client =/= <<"0">>),
            VenueId = exchange_order_id(Known),
            identity_check(VenueId =:= exchange_order_id(Returned)),
            identity_check(lists:all(fun(K) ->
                case {maps:find(K, Intent), maps:find(K, Found)} of
                    {{ok, V}, {ok, V}} -> true;
                    _ -> false
                end
            end, [symbol, side, price, quantity])),
            Found#{client_id => Client, exchange_client_id => <<"0">>,
                   identity_match => order_id};
        _ -> error(order_lookup_identity_mismatch)
    end.
identity_check(true) -> ok;
identity_check(false) -> error(order_lookup_identity_mismatch).
identifier_text(I) when is_integer(I), I > 0 -> integer_to_binary(I);
identifier_text(B) when is_binary(B), byte_size(B) > 0 -> B;
identifier_text(_) -> error(order_lookup_identity_mismatch).

order_with(Key, Value, Request) ->
    R = try Request(Key, Value)
        catch error:Why ->
            case missing_order_error(Why) of
                true -> null;
                false -> error(Why)
            end
        end,
    Rows = case R of
        null -> [];
        L when is_list(L), length(L) =< 100 -> L;
        M when is_map(M) -> [M];
        _ -> error(invalid_order_lookup_response)
    end,
    true = lists:all(fun erlang:is_map/1, Rows),
    case [X || X <- Rows, matches_selector(Key, Value, X)] of
        [X] ->
            case field(ordStatus, X, field(ordState, X, undefined)) of
                <<"NOT_FOUND">> -> unknown;
                _ -> decode_order(X)
            end;
        [] ->
            case Rows of
                [] -> unknown;
                %% Some replies have only a NOT_FOUND status, without IDs.
                [Only] ->
                    case field(ordStatus, Only, field(ordState, Only, undefined)) of
                        <<"NOT_FOUND">> -> unknown;
                        _ -> error(order_lookup_identity_mismatch)
                    end;
                _ -> error(order_lookup_identity_mismatch)
            end;
        _ -> error(ambiguous_order_lookup)
    end.

matches_selector(clOrdId, Value, Row) -> field(clOrdId, Row, undefined) =:= Value;
matches_selector(ordId, Value, Row) ->
    case field(ordId, Row, undefined) of
        I when is_integer(I), I >= 0 -> integer_to_binary(I) =:= Value;
        B when is_binary(B) -> B =:= Value;
        _ -> false
    end.

%% 3103 is documented. 4003 + "Order Not Found" was observed on the
%% deployed V2 endpoint. Do not generalize that code to POST responses, HTTP
%% failures, or an unrelated 4003 message. Missing is UNKNOWN, never terminal.
missing_order_error({exchange_rejected, <<"3103">>}) -> true;
missing_order_error({exchange_rejected, <<"3103">>, _}) -> true;
missing_order_error({exchange_rejected, <<"4003">>,
    #{method := get, endpoint := <<"/api/v2/trade/order/orderInfo">>,
      http_status := 200, message := Message}}) when is_binary(Message) ->
    string:lowercase(string:trim(Message)) =:= <<"order not found">>;
missing_order_error(_) -> false.

exchange_order_id(I) when is_integer(I), I > 0 -> integer_to_binary(I);
exchange_order_id(B) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 40 ->
    case re:run(B, <<"^[0-9]+$">>, [{capture, none}]) of
        match ->
            case binary_to_integer(B) > 0 of
                true -> B;
                false -> error(invalid_exchange_identifier)
            end;
        _ -> error(invalid_exchange_identifier)
    end;
exchange_order_id(_) -> error(invalid_exchange_identifier).

decode_order(R) ->
    Status = field(ordStatus, R, field(ordState, R, undefined)),
    true = lists:member(Status, [<<"SUBMITTING">>, <<"SUBMITTED">>, <<"PARTIAL_FILLED">>,
                                <<"CANCELING">>, <<"STOPPED">>, <<"CANCELED">>, <<"FILLED">>, <<"REJECTED">>, <<"EXPIRED">>]),
    Side = field(side, R, undefined), true = (Side =:= <<"BUY">> orelse Side =:= <<"SELL">>),
    Qty = dec(field(ordQty, R, undefined)), Cum = dec(field(cumQty, R, undefined)),
    Leaves = dec(field(leavesQty, R, undefined)),
    true = Cum =< Qty andalso Leaves =< Qty andalso Cum + Leaves =< Qty,
    Decoded=#{client_id => returned_client_id(field(clOrdId, R, undefined)),
      order_id => id(field(ordId, R, undefined)),
      symbol => damage_mm_math:symbol(field(symbol, R, undefined)), side => Side,
      price => dec(field(ordPrice, R, undefined)), quantity => Qty,
      remaining => Leaves, filled => Cum, status => Status},
    %% Missing/malformed economic evidence must never prevent cancellation.
    case Cum>0 of
        true ->
            Amount=try dec(field(cumAmt,R,undefined)) catch _:_ -> unavailable end,
            Decoded#{cum_amount=>Amount};
        false -> Decoded
    end.
place(C, O) ->
    place_with(O, fun(Body) ->
        request(C, post, <<"/api/trade/order/place">>, Body)
    end).

%% A single POST only. Keep the bounded/redacted reply already produced by
%% request/4: discarding it made an unclassified exchange reply indistinguishable from
%% a timeout after acceptance. This seam is exported only in TEST builds.
place_with(O, Request) ->
    try
        R = Request(#{clOrdId => maps:get(client_id, O), symbol => maps:get(symbol, O),
              side => maps:get(side, O), ordType => <<"POST_ONLY">>, timeInForce => <<"GTC">>,
              ordPrice => fmt(maps:get(price, O)), ordQty => fmt(maps:get(quantity, O)),
              timestamp => erlang:system_time(millisecond)}),
        %% A zero or non-numeric ACK cannot be used by orderInfo or cancelBatch.
        %% Leave the client-ID intent unresolved for lookup, never resubmit it.
        {ok, exchange_order_id(field(ordId, R, field(order_id, R, undefined)))}
    catch
        Class:Reason:Stack -> placement_exception(Class, Reason, Stack)
    end.

placement_exception(error, {exchange_rejected, Code} = Reason, _) ->
    placement_reply(Code, Reason);
placement_exception(error, {exchange_rejected, Code, _Details} = Reason, _) ->
    placement_reply(Code, Reason);
%% Preserve the previous rejection policy; do not widen its allowlist.
placement_exception(error, exchange_rate_limited, _) -> {rejected, exchange_rate_limited};
placement_exception(Class, Reason, Stack) -> {unknown, safe_exception(Class, Reason, Stack)}.

placement_reply(Code, Reason) ->
    case damage_mm_restriction:is_pair_refusal(Reason) of
        true -> {rejected, safe_error(Reason)};
        false ->
            {Outcome, _} = placement_error(Code),
            {Outcome, safe_error(Reason)}
    end.
%% Only documented pre-execution failures release a pending intent.
placement_error(Code) ->
    case lists:member(Code, [<<"401">>, <<"1401">>, <<"3005">>, <<"3011">>,
                            <<"3012">>, <<"3013">>, <<"3014">>, <<"3015">>,
                            <<"3113">>, <<"6001">>, <<"101040502">>]) of
        true -> {rejected, Code};
        false -> {unknown, {exchange_rejected, Code}}
    end.

cancel(C, O) ->
    {Path, Body} = cancel_request(O),
    _ = request(C, post, Path, Body),
    ok. %% ACK ONLY. Caller MUST query orderInfo for terminal confirmation.

cancel_request(O) ->
    Symbol = damage_mm_math:symbol(maps:get(symbol, O)),
    case maps:get(order_id, O, undefined) of
        undefined ->
            Client = text(maps:get(client_id, O)),
            identity_check(Client =/= <<"0">>),
            {<<"/api/trade/order/cancelBatchByClOrdId">>,
             #{symbol => Symbol, clientOrderIds => [Client]}};
        Known ->
            %% A single journaled ordId only; never an account-wide cancel.
            %% JSON integer, matching the documented orderIds array schema.
            Id = binary_to_integer(exchange_order_id(Known)),
            {<<"/api/trade/order/cancelBatch">>,
             #{symbol => Symbol, orderIds => [Id]}}
    end.

returned_client_id(0) -> <<"0">>;
returned_client_id(V) -> text(V).

text(B) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 128 -> B;
text(L) when is_list(L) -> text(unicode:characters_to_binary(L));
text(_) -> error(invalid_exchange_text).
id(N) when is_integer(N), N >= 0 -> integer_to_binary(N);
id(B) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 40 -> B;
id(_) -> error(invalid_exchange_identifier).
currency(V) ->
    B = string:uppercase(text(V)),
    match = re:run(B, <<"^[A-Z0-9]{1,20}$">>, [{capture, none}]), B.

%% Receiving-side only. Never grants an exchange WITHDRAW permission.
btc_deposit(C) ->
    Meta=request(C,get,<<"/api/fi/v1/common/currency">>,[{<<"currencyCode">>,<<"BTC">>}]),
    <<"BTC">>=currency(field(code,Meta,undefined)),
    Chains=field(chainDataList,Meta,[]),true=is_list(Chains),
    [Chain]=[R||R<-Chains,is_map(R),currency(field(chainName,R,undefined))=:= <<"BTC">>],
    <<"BTC">>=currency(field(currencyCode,Chain,undefined)),
    true=lists:member(field(depositOpen,Chain,undefined),[1,<<"1">>,true]),
    Address=request(C,post,<<"/api/fi/v3/asset/deposit/do">>,
                    #{currencyCode=><<"BTC">>,chain=>field(chainName,Chain,undefined)}),
    true=is_map(Address),
    Tag=field(tag,Address,<<>>),true=(Tag=:= <<>> orelse Tag=:=null),
    %% No wrapped BTC/alternate-chain routes or guessed deposit minima.
    Minimum=max(deposit_decimal(field(depositMin,Chain,undefined)),
                deposit_decimal(field(depositMin,Address,undefined))),
    #{address=>text(field(address,Address,undefined)),chain=><<"BTC">>,tag=><<"">>,
      deposit_min_btc=>fmt(Minimum),deposit_open=>true}.
btc_deposits(C) ->
    R=request(C,post,<<"/api/fi/v3/asset/deposit/record/list">>,
              #{currencyCode=><<"BTC">>,limit=>1000}),
    Rows=field(depositList,R,undefined),
    true=is_list(Rows) andalso length(Rows)=<1000,Rows.
%% Metadata sometimes encodes the minimum as a JSON float. Conservatively
%% round it UP to whole satoshis; do not use floats for an order or transfer.
deposit_decimal(F) when is_float(F),F>=0,F=<21000000 ->
    erlang:ceil(F*100000000)*10000000000;
deposit_decimal(V) -> dec(V).

%% Read-only diagnostics. Match the exchange ID exactly but preserve the
%% reported client ID. Never substitute this result for a bound live order.
inspect_venue_order(C,Id) ->
    order_with(ordId,exchange_order_id(Id),fun(Key,Value) ->
        request(C,get,<<"/api/v2/trade/order/orderInfo">>,
                [{atom_to_binary(Key,utf8),Value}])
    end).
