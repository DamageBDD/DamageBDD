%% This is an explicitly documented bridge protocol, not a claim about pre-existing
%% ECAI URL paths. Configure all three paths to an adapter implementing this contract.
-module(damage_ecai_http_backend).
-behaviour(damage_ecai_chat_backend).
-export([capabilities/1, retrieve/3, converse/4]).
capabilities(Principal) ->
    request(capabilities_path, #{principal => Principal}).
retrieve(Principal, Query, Options) ->
    case request(retrieve_path, #{principal => Principal, query => Query, options => Options}) of
        {ok, #{<<"sources">> := Sources}} when is_list(Sources) -> {ok, Sources};
        _ -> {error, ecai_unavailable}
    end.
converse(Principal, Messages, Sources, Options) ->
    request(converse_path, #{principal => Principal, messages => Messages,
                             sources => Sources, options => Options,
                             tools => [], actions_enabled => false}).
request(PathKey, Body) ->
    C = damage_jabber:get(ecai_api, #{}),
    case maps:find(PathKey, C) of
        {ok, <<"/", _/binary>> = Path} ->
            case damage_jabber_net:request(C, post, Path, Body) of
                {ok, 200, V} when is_map(V) -> {ok, V};
                _ -> {error, ecai_unavailable}
            end;
        error -> {error, ecai_unavailable}
    end.
