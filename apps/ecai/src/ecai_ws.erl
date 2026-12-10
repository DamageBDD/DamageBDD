-module(ecai_ws).

-author("Steven Joseph <steven@damagebdd.com>").
-copyright("Steven Joseph <steven@damagebdd.com>").
-license("Apache-2.0").
-include_lib("kernel/include/logger.hrl").
-include_lib("ecai.hrl").
-behaviour(cowboy_websocket).

-export([init/2, websocket_init/1, websocket_handle/2, websocket_info/2]).
-export([test/0]).

init(Req, State) ->
    %% or higher
    {cowboy_websocket, Req, State, #{idle_timeout => 60000}}.
%{cowboy_websocket, Req, #{}}.

websocket_init(State) ->
    erlang:send_after(30000, self(), ping),
    {ok, maps:put(keypair, undefined, State)}.

websocket_handle({text, Msg}, State) ->
    case jsx:decode(Msg, [return_maps, {labels, atom}]) of
        #{action := <<"get_price">>} ->
            {reply, {text, jsx:encode(#{type => <<"price">>, btc => price_feed:get_price()})},
                State};
        #{action := <<"ping">>} ->
            {reply, {text, jsx:encode(#{type => <<"pong">>})}, State};
        #{action := <<"pong">>} ->
            {reply, {text, jsx:encode(#{type => <<"pong">>})}, State};
        _ ->
            {reply, {text, jsx:encode(#{error => <<"invalid_request">>})}, State}
    end.

%% websocket_info/2 – ping every 30s
websocket_info(ping, State) ->
    erlang:send_after(30000, self(), ping),
    {reply, {text, jsx:encode(#{type => <<"ping">>})}, State};
websocket_info({chat, Chat}, #{session_id := SessionId} = State) ->
    %% A mailbox message and an ae_account field are not payment authority.
    Auth = try damage_auth:authenticated_account(State)
           catch _:_ -> {error, unauthenticated} end,
    Result = case Auth of
        {ok, Owner} when is_binary(Owner), byte_size(Owner) > 0 ->
            ecai_chat:get_reply(SessionId, Owner, Chat,
                #{compute_owner => Owner, self_store => false, include_retrieval_meta => true});
        _ -> {error, authenticated_account_required}
    end,
    Reply = case Result of
        {ok, Text, #{compute := Compute}} ->
            #{type => <<"reply">>, reply => Text,
              billing => maps:with([receipt_id, price_units, charged_units, decimals,
                  currency, unit, replayed, payer], maps:get(billing, Compute, #{}))};
        {ok, Text} -> #{type => <<"reply">>, reply => Text};
        {error, {compute_failed, _, Billing}} when is_map(Billing) ->
            #{type => <<"error">>, error => <<"compute_failed">>,
              billing => maps:with([receipt_id, price_units, decimals, currency,
                                    unit, replayed], Billing)};
        {error, Why} when is_atom(Why) ->
            #{type => <<"error">>, error => atom_to_binary(Why, utf8)};
        _ -> #{type => <<"error">>, error => <<"compute_unavailable">>}
    end,
    {reply, {text, jsx:encode(Reply)}, State}.

test() ->
    ok.
