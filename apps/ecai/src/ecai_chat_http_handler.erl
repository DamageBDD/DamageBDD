-module(ecai_chat_http_handler).

-author("Steven Joseph <steven@stevenjoseph.in>").
-copyright("Steven Joseph <steven@stevenjoseph.in>").
-license("Apache-2.0").

-include_lib("kernel/include/logger.hrl").

-export([
    init/2,
    is_authorized/2,
    trails/0,
    allowed_methods/2,
    content_types_provided/2,
    content_types_accepted/2,
    to_json/2,
    from_json/2
]).

-define(TRAILS_TAG, ["ECAI Chat"]).
%% 8MB
-define(DEFAULT_MAX_BODY, 8388608).

trails() ->
    [
        trails:trail(
            "/ecai/chat",
            ?MODULE,
            #{action => chat},
            #{
                get =>
                    #{
                        tags => ?TRAILS_TAG,
                        description => "Health check for the local ECAI chat endpoint.",
                        produces => ["application/json"]
                    },
                post =>
                    #{
                        tags => ?TRAILS_TAG,
                        description =>
                            "Ask the ECAI-backed local chat assistant using session/user context.",
                        consumes => ["application/json"],
                        produces => ["application/json"],
                        parameters =>
                            [
                                #{
                                    name => <<"session_id">>,
                                    description => <<"Stable chat session id. Defaults to emacs.">>,
                                    in => <<"body">>,
                                    required => false,
                                    type => <<"string">>
                                },
                                #{
                                    name => <<"user_id">>,
                                    description =>
                                        <<"Ignored; account identity comes from authentication.">>,
                                    in => <<"body">>,
                                    required => false,
                                    type => <<"string">>
                                },
                                #{
                                    name => <<"message">>,
                                    description => <<"Prompt/message to send to ECAI chat.">>,
                                    in => <<"body">>,
                                    required => true,
                                    type => <<"string">>
                                }
                            ]
                    }
            }
        ),
        trails:trail(
            "/ecai/chat/",
            ?MODULE,
            #{action => chat},
            #{
                get =>
                    #{
                        tags => ?TRAILS_TAG,
                        description => "Health check for the local ECAI chat endpoint.",
                        produces => ["application/json"]
                    },
                post =>
                    #{
                        tags => ?TRAILS_TAG,
                        description =>
                            "Ask the ECAI-backed local chat assistant using session/user context.",
                        consumes => ["application/json"],
                        produces => ["application/json"]
                    }
            }
        )
    ].

init(Req, Opts) ->
    {cowboy_rest, Req, Opts}.

%% The health endpoint stays public. Inference requires a validated account.
is_authorized(Req, State) ->
    case cowboy_req:method(Req) of
        <<"GET">> -> {true, Req, State};
        <<"OPTIONS">> -> {true, Req, State};
        _ -> damage_http:is_authorized(Req, State)
    end.

allowed_methods(Req, State) ->
    {[<<"GET">>, <<"POST">>, <<"OPTIONS">>], Req, State}.

content_types_provided(Req, State) ->
    {
        [
            {{<<"application">>, <<"json">>, '*'}, to_json}
        ],
        Req,
        State
    }.

content_types_accepted(Req, State) ->
    {
        [
            {{<<"application">>, <<"json">>, '*'}, from_json}
        ],
        Req,
        State
    }.

to_json(Req, State = #{action := chat}) ->
    Body =
        jsx:encode(#{
            status => <<"ok">>,
            service => <<"ecai_chat">>,
            endpoint => <<"/ecai/chat">>,
            retrieval => #{index_selection => true, direct_chat => true, matching => bool_prefix,
                           scope => authenticated_account,
                           learning => application:get_env(ecai, chat_learning_enabled, true) =:= true},
            inference => #{authentication_required => true, default_compute => node,
                           metering => damage}
        }),
    {Body, Req, State}.

from_json(Req0, State = #{action := chat}) ->
    MaxBody = application:get_env(ecai, ecai_chat_max_body, ?DEFAULT_MAX_BODY),

    case read_full_body(Req0, <<>>, MaxBody) of
        {ok, Raw, Req1} ->
            handle_chat_json(Raw, Req1, State);
        {error, Reason, Req1} ->
            reply_json(
                413,
                #{status => <<"error">>, error => format_bin("body_error: ~p", [Reason])},
                Req1,
                State
            )
    end.

handle_chat_json(Raw, Req, State) ->
    try jsx:decode(Raw, [return_maps]) of
        Json when is_map(Json) ->
            SessionID = to_bin(maps:get(<<"session_id">>, Json, <<"emacs">>)),
            %% User IDs in request JSON never select an account or payer.
            UserID = authenticated_owner(State),
            Message = case maps:get(<<"message">>, Json, undefined) of
                B when is_binary(B) -> case string:trim(B) of <<>> -> <<>>; _ -> B end;
                _ -> <<>>
            end,

            case {UserID, Message} of
                {undefined, _} ->
                    reply_json(401, #{status => <<"error">>,
                        error => <<"authenticated_account_required">>}, Req, State);
                {_, <<>>} ->
                    reply_json(
                        400,
                        #{status => <<"error">>, error => <<"empty_message">>},
                        Req,
                        State
                    );
                _ ->
                    case authorize_chat_indexes(UserID, maps:get(<<"indexes">>, Json, <<"all">>)) of
                        {ok, Canonical} ->
                            Key = cowboy_req:header(<<"idempotency-key">>, Req, undefined),
                            Resp = ask_ecai(SessionID, UserID, Message, Canonical, Key),
                            reply_json(chat_status(Resp), Resp, Req, State);
                        {error, funded_indexes_unavailable} ->
                            reply_json(503, #{status => <<"error">>, error => <<"funded_indexes_unavailable">>}, Req, State);
                        {error, _} ->
                            reply_json(400, #{status => <<"error">>, error => <<"invalid_index_selection">>}, Req, State)
                    end
            end;
        _ ->
            reply_json(
                400,
                #{status => <<"error">>, error => <<"json_body_must_be_object">>},
                Req,
                State
            )
    catch
        _:_ ->
            reply_json(
                400,
                #{status => <<"error">>, error => <<"invalid_chat_request">>},
                Req,
                State
            )
    end.

%% Direct generation is an explicit chat mode. It never discovers a catalog.
authorize_chat_indexes(_, <<"none">>) -> {ok, none};
authorize_chat_indexes(Owner, <<"all">>) -> ecai_knowledge:authorize_indexes(Owner, all);
authorize_chat_indexes(Owner, IDs) when is_list(IDs) -> ecai_knowledge:authorize_indexes(Owner, IDs);
authorize_chat_indexes(_, _) -> {error, invalid_index_selection}.

authenticated_owner(State) ->
    try damage_auth:authenticated_account(State) of
        {ok, Owner} when is_binary(Owner), byte_size(Owner) > 0 -> Owner;
        _ -> undefined
    catch _:_ -> undefined end.

chat_status(#{status := <<"ok">>}) -> 200;
chat_status(#{error := <<"insufficient_damage">>}) -> 402;
chat_status(#{error := <<"authenticated_account_required">>}) -> 401;
chat_status(#{error := Why}) when Why =:= <<"idempotency_conflict">>;
        Why =:= <<"compute_reconciliation_required">>; Why =:= <<"compute_request_in_progress">>;
        Why =:= <<"account_compute_busy">> -> 409;
chat_status(#{error := Why}) when Why =:= <<"damage_payment_reverted">>;
        Why =:= <<"damage_payment_rejected">> -> 402;
chat_status(#{error := <<"invalid_idempotency_key">>}) -> 400;
chat_status(#{error := Why}) when Why =:= <<"compute_failed">>;
        Why =:= <<"account_provider_failed">> -> 502;
chat_status(_) -> 503.

ask_ecai(SessionID, UserID, Message, Indexes, Key) ->
    case ecai_otp_compat:catch_value(fun() -> ecai_chat:get_reply(SessionID, UserID,
        Message, #{indexes => Indexes, include_retrieval_meta => true,
                   compute_owner => UserID, idempotency_key => Key,
                   self_store => false}) end) of
        {ok, Reply, SearchMeta} when is_map(SearchMeta) ->
            #{status => <<"ok">>, reply => to_bin(Reply), session_id => SessionID,
              user_id => UserID, retrieval => SearchMeta,
              selection => maps:get(selection, SearchMeta, #{})};
        {ok, _} when Indexes =:= none ->
            #{status => <<"error">>, error => <<"compute_unavailable">>};
        {ok, Reply} when is_binary(Reply) ->
            #{
                status => <<"ok">>,
                reply => Reply,
                session_id => SessionID,
                user_id => UserID
            };
        {ok, Reply} ->
            #{
                status => <<"ok">>,
                reply => format_bin("~p", [Reply]),
                session_id => SessionID,
                user_id => UserID
            };
        {error, {compute_failed, _, Billing}} when is_map(Billing) ->
            #{status => <<"error">>, error => <<"compute_failed">>,
              billing => maps:with([receipt_id, price_units, decimals, currency,
                                   unit, replayed], Billing)};
        {error, Reason} ->
            #{
                status => <<"error">>,
                error => public_compute_error(Reason),
                session_id => SessionID,
                user_id => UserID
            };
        {'EXIT', _Reason} ->
            #{
                status => <<"error">>,
                error => <<"compute_unavailable">>,
                session_id => SessionID,
                user_id => UserID
            };
        _Other ->
            #{
                status => <<"error">>,
                error => <<"compute_unavailable">>,
                session_id => SessionID,
                user_id => UserID
            }
    end.

public_compute_error(Why) when Why =:= insufficient_damage;
        Why =:= knowledge_unavailable; Why =:= funded_indexes_unavailable;
        Why =:= authenticated_account_required; Why =:= idempotency_conflict;
        Why =:= billing_unavailable; Why =:= compute_unavailable;
        Why =:= node_compute_unavailable; Why =:= account_provider_failed;
        Why =:= compute_reconciliation_required; Why =:= compute_request_in_progress;
        Why =:= account_compute_busy; Why =:= damage_payment_unavailable;
        Why =:= damage_payment_reverted; Why =:= damage_payment_rejected;
        Why =:= payment_not_submitted; Why =:= invalid_idempotency_key -> atom_to_binary(Why, utf8);
public_compute_error(_) -> <<"compute_unavailable">>.

reply_json(Status, Map, Req0, State) ->
    Req1 =
        cowboy_req:reply(
            Status,
            #{<<"content-type">> => <<"application/json">>,
              <<"cache-control">> => <<"no-store, private">>},
            jsx:encode(Map),
            Req0
        ),
    {stop, Req1, State}.

read_full_body(Req0, Acc, MaxBody) ->
    case cowboy_req:read_body(Req0, #{length => MaxBody, period => 15000}) of
        {ok, Data, Req1} ->
            Body = <<Acc/binary, Data/binary>>,
            case byte_size(Body) =< MaxBody of
                true -> {ok, Body, Req1};
                false -> {error, too_large, Req1}
            end;
        {more, Data, Req1} ->
            Acc1 = <<Acc/binary, Data/binary>>,
            case byte_size(Acc1) =< MaxBody of
                true -> read_full_body(Req1, Acc1, MaxBody);
                false -> {error, too_large, Req1}
            end
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(Other) -> format_bin("~p", [Other]).

format_bin(Fmt, Args) ->
    iolist_to_binary(io_lib:format(Fmt, Args)).
