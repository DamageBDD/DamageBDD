-module(steps_fail2ban).
-author("Steven Joseph <steven@stevenjoseph.in>").
-copyright("Steven Joseph <steven@stevenjoseph.in>").
-license("Apache-2.0").

-behaviour(gen_server).
-damage_roles([node_admin]).
-include_lib("kernel/include/logger.hrl").

-export([step/6, step_dry/6, matches_step/1, hook/1, ban/2, unban/1, restart/1, test/0]).
-export([start_link/2, init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

matches_step(["I set the IP exclusion list to"]) -> true;
matches_step(["the IP has made more than", _, "requests with status", _, "in the last", _, "seconds"]) -> true;
matches_step(["the IP has made more than", _, "requests to path", _, "in the last", _, "seconds"]) -> true;
matches_step(["the IP has made more than", _, "failed SASL auth requests in the last", _, "seconds"]) -> true;
matches_step(["the IP must be banned for", _, "seconds"]) -> true;
matches_step(_) -> false.

step_dry(Config, Context, Keyword, N, Parts, Args) ->
    case matches_step(Parts) of
        true ->
            steps_utils:ensure_admin(Context),
            steps_utils:step_dry(Config, Context, Keyword, N, Parts, Args);
        false -> erlang:error(function_clause)
    end.

step(_Config, Context, _, _, ["I set the IP exclusion list to"], Body) ->
    steps_utils:ensure_admin(Context),
    case {maps:get(fail2ban_service, Context, undefined), exclusions(Body)} of
        {Service, {ok, Ips}} when Service =:= "nginx"; Service =:= "postfix" ->
            call_worker(Service, {set_exclusions, Ips}, Context);
        {_, {error, Reason}} -> Context#{fail => Reason};
        _ -> Context#{fail => "Monitor the nginx or postfix journal before setting exclusions"}
    end;
step(_, Context, _, _, ["the IP has made more than", N, "requests with status", Status,
                        "in the last", Seconds, "seconds"], _) ->
    steps_utils:ensure_admin(Context),
    case integer(Status) of
        Code when is_integer(Code), Code >= 100, Code =< 599 ->
            set_rule(Context, "nginx", {status, Code}, N, Seconds);
        _ -> Context#{fail => "Invalid HTTP status"}
    end;
step(_, Context, _, _, ["the IP has made more than", N, "requests to path", [$/ | _] = Path,
                        "in the last", Seconds, "seconds"], _) ->
    steps_utils:ensure_admin(Context),
    set_rule(Context, "nginx", {path, list_to_binary(Path)}, N, Seconds);
step(_, Context, _, _, ["the IP has made more than", N,
                        "failed SASL auth requests in the last", Seconds, "seconds"], _) ->
    steps_utils:ensure_admin(Context),
    set_rule(Context, "postfix", sasl, N, Seconds);
step(_, Context, <<"Then">>, _, ["the IP must be banned for", Time, "seconds"], _) ->
    steps_utils:ensure_admin(Context),
    case {maps:get(fail2ban_rule, Context, undefined), integer(Time)} of
        {{Service, Match, N, Window}, Duration}
          when is_integer(Duration), Duration > 0, Duration =< 4294967 ->
            case maps:get(fail2ban_service, Context, undefined) of
                Service -> call_worker(Service, {add_jail, Match, N, Window, Duration}, Context);
                _ -> Context#{fail => "Monitor the journal for the configured ban rule"}
            end;
        _ -> Context#{fail => "Set a ban rule and a positive ban duration first"}
    end.

integer(Value) ->
    try list_to_integer(Value)
    catch error:badarg -> invalid
    end.

set_rule(Context, Service, Match, N0, Window0) ->
    case {maps:get(fail2ban_service, Context, undefined), integer(N0), integer(Window0)} of
        {Service, N, Window} when is_integer(N), N >= 0, is_integer(Window), Window > 0 ->
            Context#{fail2ban_rule => {Service, Match, N, Window}};
        _ -> Context#{fail => "Check the monitored service, request count and time window"}
    end.

call_worker(Service, Request, Context) ->
    Pid = worker(Service),
    case gen_server:call(Pid, Request, 30000) of
        ok -> Context;
        {error, Reason} -> Context#{fail => Reason}
    end.

exclusions(Body) ->
    Tokens = string:tokens(unicode:characters_to_list(Body), ", \t\r\n"),
    lists:foldl(
        fun(Token, {ok, Acc}) ->
                case address(Token) of
                    {ok, Ip} -> {ok, [Ip | Acc]};
                    error -> {error, {invalid_exclusion, Token}}
                end;
           (_, Error) -> Error
        end, {ok, []}, Tokens).

address(Text) when is_list(Text); is_binary(Text) ->
    case inet:parse_strict_address(unicode:characters_to_list(Text)) of
        {ok, {0, 0, 0, 0, 0, 65535, Hi, Lo}} ->
            {ok, {Hi bsr 8, Hi band 255, Lo bsr 8, Lo band 255}};
        {ok, Ip} -> {ok, Ip};
        {error, _} -> error
    end;
address(_) -> error.

worker(Service) ->
    Name = "fail2ban_" ++ Service,
    case gproc:lookup_local_name({?MODULE, Name}) of
        undefined ->
            Spec = #{id => Name, start => {?MODULE, start_link, [Service, #{}]},
                     restart => permanent, shutdown => 5000, type => worker, modules => [?MODULE]},
            case supervisor:start_child(damage_sup, Spec) of
                {ok, Pid} -> Pid;
                {error, {already_started, Pid}} -> Pid
            end;
        Pid -> Pid
    end.

start_link(Service, _Context) ->
    gen_server:start_link(?MODULE, Service, []).

init(Service) ->
    process_flag(trap_exit, true),
    gproc:reg({n, l, {?MODULE, "fail2ban_" ++ Service}}),
    erlang:send_after(60000, self(), prune),
    {ok, #{service => Service, exclusions => [], rules => #{}, hits => #{}, bans => #{}}}.

%% The public legacy hook receives Nginx messages.
hook(Data) -> dispatch("nginx", Data).
dispatch(Service, Data) ->
    case gproc:lookup_local_name({?MODULE, "fail2ban_" ++ Service}) of
        undefined -> ok;
        Pid -> gen_server:cast(Pid, {record, Data, erlang:monotonic_time(millisecond)})
    end.

handle_call({set_exclusions, Ips}, _From, State) ->
    #{bans := Bans, hits := Hits} = State,
    KeptHits = maps:filter(fun({_Rule, Ip}, _) -> not lists:member(Ip, Ips) end, Hits),
    State1 = State#{exclusions => Ips, hits => KeptHits},
    {Result, State2} = lists:foldl(
        fun(Ip, {Previous, Acc}) ->
            case remove_ban(Ip, Acc) of
                {ok, Next} -> {Previous, Next};
                {Error, Next} -> {Error, Next}
            end
        end, {ok, State1}, [Ip || Ip <- maps:keys(Bans), lists:member(Ip, Ips)]),
    {reply, Result, State2};
handle_call({add_jail, Match, N, Window, Duration}, _From, #{service := Service, rules := Rules} = State) ->
    Journal = steps_journald:get_journal_proc(Service, #{}),
    ok = gen_server:call(Journal, {add_hook, "fail2ban", fun(Data) -> dispatch(Service, Data) end}),
    Rule = {N, Window, Duration},
    Hits = maps:get(hits, State),
    Kept = case maps:get(Match, Rules, undefined) of
        Rule -> Hits;
        _ -> maps:filter(fun({Key, _}, _) -> Key =/= Match end, Hits)
    end,
    {reply, ok, State#{rules => Rules#{Match => Rule}, hits => Kept}};
handle_call({manual_ban, Ip, Duration}, _From, State) ->
    {Result, Next} = install_ban(Ip, Duration, State),
    {reply, Result, Next};
handle_call({unban, Ip}, _From, State) ->
    {Result, Next} = remove_ban(Ip, State),
    {reply, Result, Next};
handle_call({check_ban, Data}, _From, State) ->
    {reply, ok, record(Data, erlang:monotonic_time(millisecond), State)};
handle_call(Request, _From, State) ->
    {reply, {error, {unknown_request, Request}}, State}.

handle_cast({record, Data, ReceivedAt}, State) -> {noreply, record(Data, ReceivedAt, State)};
handle_cast(_, State) -> {noreply, State}.

record(Data, ReceivedAt, #{service := Service} = State) ->
    case parse(Service, Data) of
        {ok, Ip, Event} ->
            {Duration, State1} = observe(Ip, Event, ReceivedAt, erlang:monotonic_time(millisecond), State),
            case Duration of
                0 -> State1;
                _ ->
                    {_Result, Next} = install_ban(Ip, Duration, State1),
                    Next
            end;
        skip -> State
    end.

%% Anchor at the log emitter's address field, never at an arbitrary substring
%% of a request, Referer or User-Agent. journalctl -o cat usually omits the prefix.
parse("nginx", Data) ->
    Rx = <<"^(?:(?:[A-Za-z0-9_.-]+\\s+)?nginx(?:\\[\\d+\\])?:\\s+)?"
           "([0-9A-Fa-f:.]+)\\s+\\S+\\s+\\S+\\s+\\[[^\\]\\r\\n]+\\]\\s+"
           "\"([^\"\\r\\n]*)\"\\s+([1-5][0-9]{2})(?:\\s|$)">>,
    case re:run(Data, Rx, [{capture, all_but_first, binary}]) of
        {match, [Remote, Request, Code]} ->
            event(Remote, {{status, binary_to_integer(Code)}, request_path(Request)});
        nomatch -> skip
    end;
parse("postfix", Data) ->
    Rx = <<"^(?:(?:[A-Za-z0-9_.-]+\\s+)?postfix/(?:[A-Za-z0-9_-]+/)?smtpd(?:\\[\\d+\\])?:\\s+)?"
           "warning: [^\\s\\[]+\\[([0-9A-Fa-f:.]+)\\]: SASL \\S+ authentication failed(?:[ :]|$)">>,
    case re:run(Data, Rx, [{capture, all_but_first, binary}]) of
        {match, [Remote]} -> event(Remote, {sasl, undefined});
        nomatch -> skip
    end.

request_path(Request) ->
    case binary:split(Request, <<" ">>, [global]) of
        [_, <<"/", _/binary>> = Target, <<"HTTP/", _/binary>>] ->
            [Path | _] = binary:split(Target, <<"?">>),
            {path, Path};
        _ -> undefined
    end.

event(Remote, Event) ->
    case address(Remote) of
        {ok, Ip} -> {ok, Ip, Event};
        error -> skip
    end.

observe(Ip, {First, Second}, ReceivedAt, Now, #{rules := Rules, hits := Hits, bans := Bans, exclusions := Ips} = State) ->
    case maps:is_key(Ip, Bans) orelse lists:member(Ip, Ips) of
        true -> {0, State};
        false ->
            {Duration, NewHits} = lists:foldl(
                fun(Key, {BanTime, Acc}) ->
                    case maps:find(Key, Rules) of
                        {ok, {Limit, Window, Seconds}} when ReceivedAt > Now - Window * 1000 ->
                            CacheKey = {Key, Ip},
                            Prior = maps:get(CacheKey, Acc, []),
                            Times = [ReceivedAt | recent(Prior, ReceivedAt, Window)],
                            case length(Times) > Limit of
                                true -> {max(BanTime, Seconds), maps:remove(CacheKey, Acc)};
                                false -> {BanTime, Acc#{CacheKey => Times}}
                            end;
                        _ -> {BanTime, Acc}
                    end
                end, {0, Hits}, [First, Second]),
            {Duration, State#{hits => NewHits}}
    end.

recent(Times, Now, Seconds) ->
    lists:takewhile(fun(T) -> T > Now - Seconds * 1000 end, Times).

handle_info(prune, #{hits := Hits, rules := Rules} = State) ->
    Now = erlang:monotonic_time(millisecond),
    Kept = maps:filtermap(fun({Key, _Ip}, Times) ->
        {_, Window, _} = maps:get(Key, Rules),
        case recent(Times, Now, Window) of
            [] -> false;
            Valid -> {true, Valid}
        end
    end, Hits),
    erlang:send_after(60000, self(), prune),
    {noreply, State#{hits => Kept}};
handle_info({timeout, Ref, {unban, Ip}}, #{bans := Bans} = State) ->
    case maps:find(Ip, Bans) of
        {ok, {Ref, _Args, _Deadline}} ->
            {_Result, Next} = remove_ban(Ip, State),
            {noreply, Next};
        _ -> {noreply, State}
    end;
handle_info(_, State) -> {noreply, State}.

install_ban(Ip, Duration, #{bans := Bans, service := Service} = State) ->
    case maps:is_key(Ip, Bans) of
        true -> {ok, State};
        false ->
            Args = rule_args(Service, Ip, Duration),
            case firewall(Ip, "-I", Args) of
                ok ->
                    Ref = erlang:start_timer(Duration * 1000, self(), {unban, Ip}),
                    Deadline = erlang:monotonic_time(millisecond) + Duration * 1000,
                    {ok, State#{bans => Bans#{Ip => {Ref, Args, Deadline}}}};
                Error ->
                    ?LOG_ERROR("Could not ban ~s on ~s: ~p", [inet:ntoa(Ip), Service, Error]),
                    {Error, State}
            end
    end.

remove_ban(Ip, #{bans := Bans} = State) ->
    case maps:take(Ip, Bans) of
        error -> {ok, State};
        {{Ref, Args, Deadline}, Rest} ->
            erlang:cancel_timer(Ref),
            case firewall(Ip, "-D", Args) of
                ok -> {ok, State#{bans => Rest}};
                Error ->
                    ?LOG_ERROR("Failed to remove firewall rule for ~s: ~p", [inet:ntoa(Ip), Error]),
                    Left = Deadline - erlang:monotonic_time(millisecond),
                    case Left > 0 of
                        true ->
                            Retry = erlang:start_timer(min(30000, Left), self(), {unban, Ip}),
                            {Error, State#{bans => Bans#{Ip => {Retry, Args, Deadline}}}};
                        false ->
                            %% A manually removed or expired rule must not suppress later bans.
                            {Error, State#{bans => Rest}}
                    end
            end
    end.

rule_args(Service, Ip, Duration) ->
    %% xt_time tests UTC in the kernel. An interrupted cleanup can leave an
    %% inert entry, but can never turn a temporary ban into a permanent DROP.
    Stop = erlang:system_time(second) + Duration,
    Stamp = calendar:system_time_to_rfc3339(Stop, [{unit, second}, {offset, "Z"}]),
    ["-s", inet:ntoa(Ip)] ++
        ["-m", "time", "--datestop", lists:droplast(Stamp),
         "-m", "comment", "--comment", "DamageBDD Fail2ban " ++ Service, "-j", "DROP"].

firewall(Ip, Op, Args) ->
    Name = case tuple_size(Ip) of 4 -> "iptables"; 8 -> "ip6tables" end,
    %% Arch and Debian-family packages install these tools in different locations.
    Bin = filename:join("/usr/bin", Name),
    Sbin = filename:join("/usr/sbin", Name),
    Tool = case filelib:is_regular(Sbin) andalso not filelib:is_regular(Bin) of
        true -> Sbin;
        false -> Bin
    end,
    case exec:run(["/usr/bin/sudo", "-n", "--", Tool, "-w", "2", Op, "INPUT" | Args], [sync, stderr, stdout]) of
        {ok, _} -> ok;
        {error, _} = Error -> Error
    end.

%% Legacy direct API. A worker owns the timer even when the caller exits.
ban(Text, Duration) when is_integer(Duration), Duration > 0, Duration =< 4294967 ->
    case address(Text) of
        {ok, Ip} ->
            case gen_server:call(worker("manual"), {manual_ban, Ip, Duration}) of
                ok -> {true, {ok, []}};
                {error, _} -> {true, error}
            end;
        error -> {true, error}
    end;
ban(_, _) -> {true, error}.

unban(Text) ->
    case address(Text) of
        {ok, Ip} ->
            Results = [gen_server:call(Pid, {unban, Ip}) || Service <- ["manual", "nginx", "postfix"],
                       Pid <- [gproc:lookup_local_name({?MODULE, "fail2ban_" ++ Service})], is_pid(Pid)],
            case [E || E <- Results, E =/= ok] of
                [] -> {true, {ok, []}};
                [Error | _] -> {true, Error}
            end;
        error -> {true, error}
    end.

restart(Service) ->
    case gproc:lookup_local_name({?MODULE, "fail2ban_" ++ Service}) of
        undefined -> ok;
        Pid -> gen_server:stop(Pid)
    end.

terminate(_Reason, #{bans := Bans}) ->
    maps:foreach(fun(Ip, {_Ref, Args, _Deadline}) -> firewall(Ip, "-D", Args) end, Bans),
    ok.
code_change(_From, State, _Extra) -> {ok, State}.

test() ->
    parse("nginx", <<"threadripper0 nginx: 192.168.1.1 - - [23/Oct/2024:11:29:03 +1100] "
                     "\"GET /security.txt HTTP/1.1\" 404 146 \"-\" \"curl/8.9.0\"">>).

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

parse_nginx_message_test() ->
    Ip = {192, 0, 2, 7},
    Log = <<"192.0.2.7 - - [23/Oct/2024:11:29:03 +1100] \"GET /.env?x=1 HTTP/1.1\" 404 146">>,
    Event = {ok, Ip, {{status, 404}, {path, <<"/.env">>}}},
    ?assertEqual(Event, parse("nginx", Log)),
    ?assertEqual(Event, parse("nginx", <<"threadripper0 nginx[123]: ", Log/binary>>)),
    ?assertEqual(skip, parse("nginx", <<"unrelated message ", Log/binary>>)),
    ?assertEqual(skip, parse("nginx", <<"999.9.9.9", (binary:part(Log, 9, byte_size(Log)-9))/binary>>)),
    ?assertEqual({ok, Ip}, address("::ffff:192.0.2.7")),
    ?assertException(error, function_clause, step_dry([], #{}, <<"When">>, 1, ["unrelated"], [])),
    ?assertEqual({ok, [Ip, {127,0,0,1}]}, exclusions(<<" 127.0.0.1,\n 192.0.2.7\n">>)),
    ?assertMatch({error, _}, exclusions(<<"192.0.2.7, invalid">>)).

sliding_window_test() ->
    Ip = {192,0,2,7},
    Path = {path, <<"/.env">>},
    Status = {status, 404},
    Event = {Status, Path},
    S0 = #{rules => #{Status => {5,60,90}, Path => {5,60,120}},
           bans => #{}, exclusions => [], hits => #{}},
    S5 = lists:foldl(fun(T, S) ->
        {0, Next} = observe(Ip, Event, T, T, S), Next
    end, S0, [0, 100, 200, 300, 400]),
    ?assertMatch({120, _}, observe(Ip, Event, 500, 500, S5)),
    ?assertMatch({0, _}, observe({192,0,2,8}, Event, 500, 500, S5)),
    ?assertMatch({0, _}, observe(Ip, Event, 60000, 60000, S5)),
    ?assertMatch({0, _}, observe(Ip, Event, 500, 61000, S5)),
    ?assertMatch({0, _}, observe(Ip, Event, 500, 500, S5#{exclusions => [Ip]})),
    ?assertMatch({0, _}, observe(Ip, {{status,200}, {path,<<"/.env.bak">>}}, 500, 500, S5)),
    ?assertMatch({90, _}, observe(Ip, {Status, {path,<<"/x">>}}, 500, 500, S5)),
    ?assertMatch({120, _}, observe(Ip, {{status,200}, Path}, 500, 500, S5)).

stale_timer_test() ->
    Ip = {192,0,2,7},
    State = #{bans => #{Ip => {make_ref(), [], 0}}},
    ?assertEqual({noreply, State}, handle_info({timeout, make_ref(), {unban, Ip}}, State)).
-endif.
