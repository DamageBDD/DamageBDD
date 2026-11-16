%% Apache-2.0. Narrow live-MM Coinstore adapter; no withdrawal capability.
%% REST contracts: https://coinstore-openapi.github.io/en/ and /cn/.
%% No implicit POST retries. Only explicit exchange rejections are definitive.
-module(damage_mm_coinstore).
-export([credentials/0, snapshot/1, market/2, active/2, order/2, place/2,
         cancel/2, public_book/1, sign/3, decode_rules/2, decode_book/2,
         decode_order/1, decode_balances/1, decode_reply/1, placement_error/1,
         diagnose/0, diagnose/1, safe_error/1, checked/2, safe_exception/3]).
-ifdef(TEST).
-export([prepare_request/5, decode_response/5, safe_message/2,
         proxy_option/0, proxy_kind/1, diagnose_checks/4]).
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
        <<"/api/trade/order/place">>, <<"/api/trade/order/cancelBatchByClOrdId">>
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
order(C, Id) ->
    R = try request(C, get, <<"/api/v2/trade/order/orderInfo">>, [{<<"clOrdId">>, Id}])
        catch
            error:{exchange_rejected, <<"3103">>} -> null;
            error:{exchange_rejected, <<"3103">>, _Details} -> null
        end,
    Rows = case R of L when is_list(L) -> L; null -> []; M when is_map(M) -> [M] end,
    case [X || X <- Rows, field(clOrdId, X, undefined) =:= Id] of
        [X] ->
            case field(ordStatus, X, field(ordState, X, undefined)) of
                <<"NOT_FOUND">> -> unknown;
                _ -> decode_order(X)
            end;
        [] -> unknown;
        _ -> error(ambiguous_order_lookup)
    end.
decode_order(R) ->
    Status = field(ordStatus, R, field(ordState, R, undefined)),
    true = lists:member(Status, [<<"SUBMITTING">>, <<"SUBMITTED">>, <<"PARTIAL_FILLED">>,
                                <<"CANCELING">>, <<"STOPPED">>, <<"CANCELED">>, <<"FILLED">>, <<"REJECTED">>, <<"EXPIRED">>]),
    Side = field(side, R, undefined), true = (Side =:= <<"BUY">> orelse Side =:= <<"SELL">>),
    Qty = dec(field(ordQty, R, undefined)), Cum = dec(field(cumQty, R, undefined)),
    Leaves = dec(field(leavesQty, R, undefined)),
    true = Cum =< Qty andalso Leaves =< Qty andalso Cum + Leaves =< Qty,
    #{client_id => text(field(clOrdId, R, undefined)),
      order_id => id(field(ordId, R, undefined)),
      symbol => damage_mm_math:symbol(field(symbol, R, undefined)), side => Side,
      price => dec(field(ordPrice, R, undefined)), quantity => Qty,
      remaining => Leaves, filled => Cum, status => Status}.
place(C, O) ->
    try
        R = request(C, post, <<"/api/trade/order/place">>,
            #{clOrdId => maps:get(client_id, O), symbol => maps:get(symbol, O),
              side => maps:get(side, O), ordType => <<"POST_ONLY">>, timeInForce => <<"GTC">>,
              ordPrice => fmt(maps:get(price, O)), ordQty => fmt(maps:get(quantity, O)),
              timestamp => erlang:system_time(millisecond)}),
        {ok, id(field(ordId, R, field(order_id, R, undefined)))}
    catch
        %% Duplicates and unclassified application failures retain the intent.
        error:{exchange_rejected, Code} -> placement_error(Code);
        error:{exchange_rejected, Code, _Details} -> placement_error(Code);
        error:exchange_rate_limited -> {rejected, <<"429">>};
        _:_ -> {unknown, exchange_write_outcome_unknown}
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
    _ = request(C, post, <<"/api/trade/order/cancelBatchByClOrdId">>,
         #{symbol => maps:get(symbol, O), clientOrderIds => [maps:get(client_id, O)]}),
    ok. %% ACK ONLY. Caller MUST query orderInfo for terminal confirmation.

text(B) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 128 -> B;
text(L) when is_list(L) -> text(unicode:characters_to_binary(L));
text(_) -> error(invalid_exchange_text).
id(N) when is_integer(N), N >= 0 -> integer_to_binary(N);
id(B) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 40 -> B;
id(_) -> error(invalid_exchange_identifier).
currency(V) ->
    B = string:uppercase(text(V)),
    match = re:run(B, <<"^[A-Z0-9]{1,20}$">>, [{capture, none}]), B.
