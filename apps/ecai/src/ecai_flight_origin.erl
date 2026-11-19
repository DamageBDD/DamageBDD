%% Fetch Metadata protection for this PUBLIC, sessionless, synthetic/read-only API.
%% Do not reuse this policy for authenticated actions or persistent mutations.
-module(ecai_flight_origin).
-export([allowed/6, origin_key/1]).

allowed(<<"cross-site">>, _, _, _, _, _) -> false;
allowed(_Fetch, undefined, _, _, _, _) -> true; % CLI, no ambient authority
allowed(Fetch, Origin, Scheme, Host, Port, Configured) ->
    case origin_key(Origin) of
        error -> false;
        {ok, Key} ->
            case Configured of
                undefined ->
                    %% The browser computes same-origin against the PUBLIC URL.
                    %% This remains correct when TLS terminates before Cowboy.
                    %% Forwarded / X-Forwarded-* headers are deliberately ignored.
                    Fetch =:= <<"same-origin">> orelse
                        Key =:= {lower(Scheme), lower(Host), Port};
                _ -> origin_key(Configured) =:= {ok, Key}
            end
    end.

origin_key(Value) when is_list(Value) ->
    try origin_key(unicode:characters_to_binary(Value)) catch _:_ -> error end;
origin_key(Value) when is_binary(Value), byte_size(Value) =< 2048 ->
    try
        U = uri_string:parse(Value),
        S = lower(maps:get(scheme, U)), H = lower(maps:get(host, U)),
        true = (S =:= <<"https">> orelse S =:= <<"http">>),
        true = byte_size(H) > 0,
        false = maps:is_key(userinfo, U), false = maps:is_key(query, U),
        false = maps:is_key(fragment, U),
        <<>> = maps:get(path, U, <<>>),
        Default = case S of <<"https">> -> 443; _ -> 80 end,
        P = maps:get(port, U, Default), true = is_integer(P) andalso P > 0 andalso P =< 65535,
        {ok, {S, H, P}}
    catch _:_ -> error end;
origin_key(_) -> error.
lower(B) when is_binary(B) -> string:lowercase(B);
lower(L) when is_list(L) -> string:lowercase(unicode:characters_to_binary(L)).
