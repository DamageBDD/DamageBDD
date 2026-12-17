%%%-------------------------------------------------------------------
%% @doc damage public API
%% @end
%%%-------------------------------------------------------------------

-module(damage_metrics).

-author("Steven Joseph <steven@stevenjoseph.in>").

-copyright("Steven Joseph <steven@stevenjoseph.in>").

-license("Apache-2.0").

-include_lib("kernel/include/logger.hrl").

-export([init/0, update/2, observe_http/1, observe_step/3, observe_feature/2]).
-export([l402_challenged/0, l402_challenged/1, l402_paid/1, l402_redeemed/0]).
-export([operations_snapshot/0]).
-export([fetch_metrics/1]).

-ifdef(TEST).
-export([http_finished/1]).
-endif.

-define(DEFAULT_HTTP_TIMEOUT, 60000).
-define(ROUTES, [execute_feature, nwc_mint, metrics, other]).

init() ->
    %% Keep the existing account-scoped step gauges for dashboards. Adding
    %% zero materializes the global samples without resetting a live registry.
    lists:foreach(fun({Name, Help}) ->
        prometheus_gauge:declare([{name, Name}, {help, Help}, {labels, ["ae_account"]}]),
        prometheus_gauge:inc(Name, ["all"], 0)
    end, [
        {success, "Successful executed Gherkin steps (dry runs excluded)."},
        {fail, "Failed executed Gherkin steps (dry runs excluded)."},
        {error, "Executed Gherkin steps that raised an uncaught exception."},
        {notfound, "Executed Gherkin steps with no matching definition."}
    ]),
    prometheus_gauge:declare([{name, schedule_execution}, {help, "Number of schedule executions."},
        {labels, ["ae_account", "hash"]}]),
    declare_counter(damage_http_requests_total, [route, status],
        "Completed HTTP request streams by route group and wire status."),
    declare_counter(damage_l402_challenges_by_route_total, [route],
        "Issued L402 invoice challenges grouped by the HTTP request route."),
    lists:foreach(fun(Route) ->
        prometheus_counter:inc(damage_l402_challenges_by_route_total, [Route], 0),
        lists:foreach(fun(Status) ->
            prometheus_counter:inc(damage_http_requests_total, [Route, Status], 0)
        end, ["200", "400", "402", "404", "500", "503"])
    end, ?ROUTES),
    declare_counter(damage_feature_executions_total, [outcome],
        "Completed feature runner invocations through the HTTP execution API (dry runs excluded)."),
    lists:foreach(fun(Outcome) ->
        prometheus_counter:inc(damage_feature_executions_total, [Outcome], 0)
    end, [ok, notok, error]),
    lists:foreach(fun({Name, Help}) ->
        declare_counter(Name, [], Help),
        prometheus_counter:inc(Name, [], 0)
    end, [
        {damage_l402_challenges_total, "L402 invoice challenges issued."},
        {damage_l402_payments_total, "First paid notifications processed for issued L402 invoices."},
        {damage_l402_received_msat_total, "Millisatoshis received for recognized L402 invoices."},
        {damage_l402_redemptions_total, "Accepted L402 proof redemptions."}
    ]).

declare_counter(Name, Labels, Help) ->
    prometheus_counter:declare([{name, Name}, {labels, Labels}, {help, Help}]).

update(schedule_execution, {AeAccount, Hash}) ->
    prometheus_gauge:inc(schedule_execution, ["all", "all"]),
    prometheus_gauge:inc(schedule_execution, [AeAccount, "all"]),
    prometheus_gauge:inc(schedule_execution, [AeAccount, Hash]);
update(Event, AeAccount) ->
    prometheus_gauge:inc(Event, ["all"]),
    case AeAccount of
        undefined -> ok;
        "all" -> ok;
        <<"all">> -> ok;
        _ -> prometheus_gauge:inc(Event, [AeAccount])
    end.

%% Cowboy calls the metrics callback once per terminating stream. Keep the
%% existing instrumenter and avoid raw URLs, wallet IDs or CIDs in new labels.
observe_http(Metrics) ->
    record(fun() -> http_finished(Metrics) end),
    prometheus_cowboy2_instrumenter:observe(Metrics).

http_finished(Metrics) ->
    Req = maps:get(req, Metrics, maps:get(partial_req, Metrics, #{})),
    Route = route(maps:get(path, Req, undefined)),
    Status = status_label(maps:get(resp_status, Metrics, undefined)),
    prometheus_counter:inc(damage_http_requests_total, [Route, Status]).

route(Path) when is_binary(Path), byte_size(Path) > 1 ->
    case binary:last(Path) of
        $/ -> route_group(binary:part(Path, 0, byte_size(Path) - 1));
        _ -> route_group(Path)
    end;
route(_) -> other.

route_group(<<"/execute_feature">>) -> execute_feature;
route_group(<<"/execute_feature_from_ipfs">>) -> execute_feature;
route_group(<<"/execute_feature_ipfs">>) -> execute_feature;
route_group(<<"/api/nwc/mint">>) -> nwc_mint;
route_group(<<"/metrics">>) -> metrics;
route_group(<<"/metrics/", _/binary>>) -> metrics;
route_group(_) -> other.

status_label(N) when is_integer(N), N >= 100, N =< 599 -> integer_to_list(N);
status_label(<<Code:3/binary, _/binary>>) ->
    try status_label(binary_to_integer(Code)) catch error:badarg -> "no_response" end;
status_label(_) -> "no_response".

observe_feature(Config, Run) ->
    observe_real(Config, Run, fun(Result) ->
        Outcome = feature_outcome(Result),
        prometheus_counter:inc(damage_feature_executions_total, [Outcome])
    end).

feature_outcome({Code, #{status := <<"ok">>}}) when Code >= 200, Code < 300 -> ok;
feature_outcome({Code, #{status := <<"notok">>}}) when Code < 500 -> notok;
feature_outcome(_) -> error.

observe_step(Config, Account, Run) ->
    observe_real(Config, Run, fun(Result) -> update(step_outcome(Result), Account) end).

step_outcome(#{fail := {step_not_found, _, _}}) -> notfound;
step_outcome(#{fail := _}) -> fail;
step_outcome(#{failing_step := _}) -> fail;
step_outcome(Result) when is_map(Result) -> success;
step_outcome(_) -> error.

observe_real(Config, Run, Observe) ->
    case proplists:get_value(dry_run, Config, false) of
        true ->
            Run();
        _ ->
            try Run() of
                Result ->
                    record(fun() -> Observe(Result) end),
                    Result
            catch Class:Reason:Stack ->
                record(fun() -> Observe(exception) end),
                erlang:raise(Class, Reason, Stack)
            end
    end.

l402_challenged() ->
    l402_challenged(undefined).

l402_challenged(Path) ->
    record(fun() -> prometheus_counter:inc(damage_l402_challenges_total) end),
    record(fun() -> prometheus_counter:inc(damage_l402_challenges_by_route_total, [route(Path)]) end).

l402_paid(Msat) ->
    record(fun() ->
        prometheus_counter:inc(damage_l402_payments_total),
        prometheus_counter:inc(damage_l402_received_msat_total, [], Msat)
    end).

l402_redeemed() ->
    record(fun() -> prometheus_counter:inc(damage_l402_redemptions_total) end).

%% Local reads only. Issuance and HTTP stream completion are distinct events.
%% A sample during a request can differ even when both events are accounted for.
operations_snapshot() ->
    Counts = #{
        challenges => counter(damage_l402_challenges_total, []),
        payments => counter(damage_l402_payments_total, []),
        received_msat => counter(damage_l402_received_msat_total, []),
        redemptions => counter(damage_l402_redemptions_total, []),
        routes => maps:from_list([{Route, route_counts(Route)} || Route <- ?ROUTES]),
        runs => maps:from_list([{Outcome, counter(damage_feature_executions_total, [Outcome])}
            || Outcome <- [ok, notok, error]]),
        steps => maps:from_list([{Step, sample(prometheus_gauge, Step, ["all"])}
            || Step <- [success, fail, error, notfound]])
    },
    Counts#{available => complete(Counts)}.

route_counts(Route) ->
    #{
        challenges => counter(damage_l402_challenges_by_route_total, [Route]),
        http_200 => counter(damage_http_requests_total, [Route, "200"]),
        http_400 => counter(damage_http_requests_total, [Route, "400"]),
        http_402 => counter(damage_http_requests_total, [Route, "402"]),
        http_503 => counter(damage_http_requests_total, [Route, "503"])
    }.

counter(Name, Labels) -> sample(prometheus_counter, Name, Labels).

sample(Module, Name, Labels) ->
    try Module:value(Name, Labels) of
        N when is_number(N), N >= 0, N == trunc(N) -> trunc(N);
        _ -> null
    catch _:_ -> null
    end.

complete(Values) when is_map(Values) -> lists:all(fun complete/1, maps:values(Values));
complete(N) -> is_integer(N).

%% Observability failures must not turn a settled payment or a completed run
%% into a retryable operation. Startup declaration failures still surface.
record(Write) ->
    try Write() catch Class:Reason ->
        ?LOG_ERROR("Failed to record Damage metric: ~p:~p", [Class, Reason]),
        ok
    end.

%curl -g 'http://localhost:9090/api/v1/series?' --data-urlencode 'match[]={ae_account=~".+"}'|jq
fetch_metrics(AeAccount) when is_binary(AeAccount) ->
    fetch_metrics(binary_to_list(AeAccount));
fetch_metrics(AeAccount) ->
    Host = "localhost",
    Port = 9090,
    Headers = #{"Content-Type" => "application/x-www-form-urlencoded"},
    Query =
        "/api/v1/query?query=sum(success{ae_account=\"" ++ AeAccount ++ "\"})",
    {ok, ConnPid} = gun:open(Host, Port, #{}),
    %% Construct the request body
    %% Send the HTTP POST request
    StreamRef = gun:get(ConnPid, Query, Headers),
    Response0 =
        case gun:await(ConnPid, StreamRef) of
            {response, fin, _Status, _Headers0} ->
                no_data;
            {response, nofin, _Status, _Headers0} ->
                {ok, Body} = gun:await_body(ConnPid, StreamRef),
                Body
        end,
    %% Parse the response JSON
    ?LOG_DEBUG("Got prometheus_data ~p for query ~p ", [Response0, Query]),
    %% Parse the response JSON
    Response = jsx:decode(Response0),
    gun:cancel(ConnPid, StreamRef),
    gun:close(ConnPid),
    Response.

%%setup_prometheus_metrics()->
%%
%%  prometheus_counter:declare([{name, cowboy_early_errors_total},
%%                              {registry, registry()},
%%                              {labels, early_error_labels()},
%%                              {help, "Total number of Cowboy early errors."}]),
%%  prometheus_histogram:declare([{name, cowboy_receive_body_duration_seconds},
%%                                {registry, registry()},
%%                                {labels, request_labels()},
%%                                {buckets, duration_buckets()},
%%                                {help, "Request body receiving duration."}]),
%%  prometheus_gauge:declare([{name, my_pool_size},
%%                            {help, "Pool size."}]),
%%  prometheus_gauge:declare([{name, my_pool_checked_out},
%%                             {help, "Number of checked out sockets"}]).
%%
%% set_size(Size) ->
%%   prometheus_gauge:set(my_pool_size, Size)
%%
%% track_checked_out_sockets(CheckoutFun) ->
%%   prometheus_gauge:track_inprogress(my_pool_checked_out, CheckoutFun)..
