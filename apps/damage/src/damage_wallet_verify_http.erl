%% Narrow bearer-only API. No URL/session cookies, identity hydration,
%% implicit L402 invoice, signer selection or client-provided transactions.
-module(damage_wallet_verify_http).
-export([trails/0, init/2]).

trails() ->
    [trails:trail(Path, ?MODULE, #{action => Action},
        #{Method => #{tags => ["Wallet verification"], produces => ["application/json"]}})
     || {Path, Action, Method} <- [
        {"/accounts/wallet/quote", quote, post},
        {"/accounts/wallet/execute", execute, post},
        {"/accounts/wallet/receipt/:quote_id", receipt, get}
    ]].

init(Req0, #{action := Action} = State) ->
    Req = try
        Address = principal(cowboy_req:header(<<"authorization">>, Req0)),
        Method = cowboy_req:method(Req0),
        case damage_wallet_policy:allowed(Method, cowboy_req:path(Req0), wallet) of
            true -> dispatch(Action, Address, Method, Req0);
            false -> reply(Req0, {405, #{error => method_not_allowed}})
        end
    catch
        throw:{wallet_error, Code, Error} -> reply(Req0, {Code, #{error => Error}});
        _:_ -> reply(Req0, {503, #{error => wallet_verification_unavailable, retry_feature => false}})
    end,
    {ok, Req, State}.

principal(<<"Bearer ae1.", _/binary>> = Header) ->
    <<"Bearer ", Token/binary>> = Header,
    case damage_access_token:verify_token(Token) of
        {ok, A, _} -> A;
        _ -> deny()
    end;
principal(<<"Bearer ds1.", _/binary>> = Header) ->
    <<"Bearer ", Token/binary>> = Header,
    case damage_browser_auth:lookup(Token) of
        {ok, #{mode := wallet, address := A}} -> A;
        _ -> deny()
    end;
principal(_) -> deny().
deny() -> throw({wallet_error, 401, wallet_bearer_required}).

dispatch(receipt, A, <<"GET">>, Req) ->
    Id = cowboy_req:binding(quote_id, Req),
    reply(Req, damage_wallet_verification:receipt(A, hex_id(Id)));
dispatch(Action, A, <<"POST">>, Req) when Action =:= quote; Action =:= execute ->
    case cowboy_req:parse_header(<<"content-type">>, Req) of
        {<<"application">>, <<"json">>, _} -> ok;
        _ -> throw({wallet_error, 415, json_required})
    end,
    {Peer, _} = cowboy_req:peer(Req),
    case damage_browser_auth:attempt({wallet_verification, Peer}) of
        ok -> ok;
        {error, rate_limited} -> throw({wallet_error, 429, rate_limited});
        _ -> throw({wallet_error, 503, auth_unavailable})
    end,
    case cowboy_req:read_body(Req, #{length => 393728, period => 10000}) of
        {ok, Body, R} when byte_size(Body) =< 393728 ->
            Data = try jsx:decode(Body, [return_maps]) catch _:_ -> invalid end,
            reply(R, request(Action, A, Data));
        {_, _, R} -> reply(R, {413, #{error => request_too_large}})
    end;
dispatch(_, _, _, Req) -> reply(Req, {405, #{error => method_not_allowed}}).

request(quote, A, #{<<"feature">> := F} = D) when map_size(D) =:= 1 ->
    damage_wallet_verification:quote(A, feature(F));
request(execute, A, #{<<"feature">> := F, <<"quote_id">> := Id, <<"signature">> := S} = D)
        when map_size(D) =:= 3, is_binary(S), byte_size(S) =:= 128 ->
    Sig = try binary:decode_hex(S) catch _:_ -> invalid() end,
    damage_wallet_verification:execute(A, hex_id(Id), feature(F), Sig);
request(_, _, _) -> invalid().

feature(F) when is_binary(F), byte_size(F) > 0, byte_size(F) =< 65536 -> F;
feature(_) -> invalid().
hex_id(Id) when is_binary(Id), byte_size(Id) =:= 64 ->
    case re:run(Id, <<"^[0-9a-f]{64}$">>, [{capture, none}]) of
        match -> Id;
        _ -> invalid()
    end;
hex_id(_) -> invalid().
invalid() -> throw({wallet_error, 400, invalid_wallet_request}).

reply(Req, {Code, Body}) ->
    cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>,
        <<"cache-control">> => <<"no-store">>}, jsx:encode(Body), Req).
