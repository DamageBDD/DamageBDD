%% Reuses Damage credentials; device credentials are exact-topic scoped hashes.
-module(damage_ntfy_auth).
-license("Apache-2.0").
-export([authenticate/1, authorize/3, rate/1, new_token/0, digest/1, device/2]).

new_token() ->
    Token = <<"ntfy_",(string:lowercase(binary:encode_hex(crypto:strong_rand_bytes(32))))/binary>>,
    #{token => Token,sha256 => digest(Token)}.
digest(B) -> string:lowercase(binary:encode_hex(crypto:hash(sha256,B))).

authenticate(Req) ->
    try
        case cowboy_req:header(<<"authorization">>,Req) of
            <<"Bearer ntfy_",_/binary>> = Header ->
                <<"Bearer ",Token/binary>> = Header, device(Token,damage_ntfy_config:get());
            <<"Basic ",Encoded/binary>> when byte_size(Encoded) =< 4096 ->
                case binary:split(base64:decode(Encoded),<<":">>) of
                    [<<"ntfy">>,Token] -> device(Token,damage_ntfy_config:get());
                    [Username,Password] when byte_size(Username) > 0, byte_size(Password) > 0 ->
                        case damage_accounts:authenticate_user(Username,Password) of
                            {ok,Account,_} -> account(Account,Username);
                            _ -> {error,unauthorized}
                        end;
                    _ -> {error,unauthorized}
                end;
            <<"Bearer ",Token/binary>> when byte_size(Token) > 0, byte_size(Token) =< 4096 ->
                %% Authenticate only: the execution HTTP wrapper can issue
                %% L402 invoices and send an HTTP response on auth failure.
                case damage_auth:authenticate(Req,#{action => ntfy}) of
                    {ok,#{public_key := Account}=State} ->
                        account(Account,maps:get(username,State,undefined));
                    _ -> {error,unauthorized}
                end;
            _ -> {error,unauthorized}
        end
    catch _:_ -> {error,unauthorized} end.

%% Cookie/query-only authentication is intentionally not accepted: no CSRF writes,
%% access tokens in URLs or accidental public-topic fallbacks.
device(Token,C) when is_binary(Token), byte_size(Token) >= 32, byte_size(Token) =< 512 ->
    Hash = digest(Token), Now = erlang:system_time(second),
    Matches = [T || #{sha256 := H}=T <- maps:get(tokens,C,[]), constant_equal(Hash,H),
        (maps:get(expires,T,0) =:= 0 orelse maps:get(expires,T) > Now)],
    case Matches of
        [T] -> {ok,maps:with([subject,read,write],T)};
        _ -> {error,unauthorized}
    end;
device(_,_) -> {error,unauthorized}.

constant_equal(A,B) when is_binary(A), is_binary(B), byte_size(A) =:= byte_size(B) ->
    0 =:= lists:foldl(fun({X,Y},N) -> N bor (X bxor Y) end,0,
        lists:zip(binary_to_list(A),binary_to_list(B)));
constant_equal(_,_) -> false.

account(Account0,Username0) ->
    Account = as_binary(Account0), Username = as_binary(Username0),
    true = is_binary(Account) andalso byte_size(Account) > 0,
    C = damage_ntfy_config:get(), AT = maps:get(account_topics,C),
    Topics = lists:usort([T || K <- [Account,Username],
        T <- [maps:get(K,AT,undefined)], is_binary(T)]),
    Write = case maps:get(account_publish,C) of true -> Topics; false -> [] end,
    {ok,#{subject => Account,read => Topics,write => Write}}.
as_binary(B) when is_binary(B) -> B;
as_binary(L) when is_list(L) -> unicode:characters_to_binary(L);
as_binary(_) -> undefined.

authorize(P,Topics,Operation) ->
    Allowed = maps:get(Operation,P,[]),
    C = damage_ntfy_config:get(),
    Reserved = [maps:get(system_topic,C),maps:get(llm_topic,C)],
    lists:all(fun(T) -> lists:member(T,Allowed) andalso
        (Operation =/= write orelse not lists:member(T,Reserved)) end,Topics).

rate(Req) ->
    try
        {IP,_} = cowboy_req:peer(Req),
        {M,F,Args} = maps:get(rate_limiter,damage_ntfy_config:get()),
        case apply(M,F,Args ++ [{ntfy,IP}]) of
            {limit_exceeded,_,_} -> {error,rate_limited};
            ok -> ok;
            {ok,_,_} -> ok;
            {ok,_} -> ok;
            _ -> {error,rate_limiter_unavailable}
        end
    catch _:_ -> {error,rate_limiter_unavailable} end.
