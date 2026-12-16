-module(damage_http_listener).

-behaviour(ranch_protocol).
-behaviour(cowboy_middleware).

-export([child_spec/0, activate/1, reset/0]).
-export([start_link/3, execute/2]).

-ifdef(TEST).
-export([child_spec/3, protocol_options/0]).
-endif.

-define(DISPATCH, {?MODULE, dispatch}).

child_spec() ->
    Ip = application:get_env(damage, ip, {127, 0, 0, 1}),
    Port = application:get_env(damage, port, 4888),
    child_spec(http, Ip, Port).

child_spec(Ref, Ip, Port) ->
    Family =
        case Ip of
            {_, _, _, _, _, _, _, _} -> [inet6];
            _ -> []
        end,
    %% Match cowboy:start_clear/3's connection type and dynamic buffer defaults.
    Transport = #{
        connection_type => supervisor,
        socket_opts => Family ++ [{ip, Ip}, {port, Port}, {buffer, 512}]
    },
    ranch:child_spec(Ref, ranch_tcp, Transport, ?MODULE, protocol_options()).

protocol_options() ->
    #{
        dynamic_buffer => {512, 131072},
        env => #{dispatch => {persistent_term, ?DISPATCH}},
        metrics_callback => fun damage_metrics:observe_http/1,
        %% cowboy_telemetry_h replaces metrics_callback for the remaining
        %% chain. Capture our callback first so both observers run once.
        stream_handlers => [cowboy_metrics_h, cowboy_telemetry_h, cowboy_stream_h],
        middlewares => [cowboy_router, throttling_middleware, cowboy_handler],
        idle_timeout => 90_000_000,
        request_timeout => 90_000_000
    }.

activate(Dispatch) ->
    persistent_term:put(?DISPATCH, Dispatch).

reset() ->
    _ = persistent_term:erase(?DISPATCH),
    ok.

%% Ranch owns the same socket throughout boot. Only expose the real routes and
%% instrumentation after the HTTP startup phase has initialized their providers.
start_link(Ref, Transport, Protocol) ->
    case persistent_term:get(?DISPATCH, undefined) of
        undefined ->
            Starting = #{protocols => [http], middlewares => [?MODULE]},
            cowboy_clear:start_link(Ref, Transport, Starting);
        _ -> cowboy_clear:start_link(Ref, Transport, Protocol)
    end.

execute(Req, _Env) ->
    Headers = #{<<"connection">> => <<"close">>, <<"retry-after">> => <<"1">>},
    {stop, cowboy_req:reply(503, Headers, <<>>, Req)}.
