-module(steps_journald).

-author("Steven Joseph <steven@stevenjoseph.in>").

-copyright("Steven Joseph <steven@stevenjoseph.in>").

-license("Apache-2.0").

-behaviour(gen_server).

-damage_roles([node_admin]).

-export([matches_step/1, step/6, step_dry/6]).
-export([test/0]).
-export(
    [
        init/1,
        start_link/2,
        handle_call/3,
        handle_cast/2,
        handle_info/2,
        terminate/2,
        code_change/3
    ]
).
-export([get_journal_proc/2]).

-include_lib("kernel/include/logger.hrl").

-define(MAX_ENTRY_BYTES, 1048576).

matches_step(["I am monitoring", _, "journal"]) -> true;
matches_step(_) -> false.

step_dry(Config, Context, Keyword, N, ["I am monitoring", _, "journal"] = Parts, Args) ->
    steps_utils:ensure_admin(Context),
    steps_utils:step_dry(Config, Context, Keyword, N, Parts, Args).

step(
    _Config,
    #{public_key := AeAccount} = Context,
    _,
    _N,
    ["I am monitoring", Service, "journal"],
    _
) ->
    case steps_utils:is_admin(AeAccount) of
        true ->
            % initialize journald hooks ...
            Proc = get_journal_proc(Service, Context),
            ?LOG_DEBUG("Started journald monitor ~p : ~p", [Service, Proc]),
            Context#{fail2ban_service => Service};
        false ->
            Message = damage_utils:strf("Account not an admin. ~p", [AeAccount]),
            maps:put(fail, Message, Context)
    end.

start_link(Service, _Context) ->
    Name = {via, gproc, {n, l, {?MODULE, Service ++ "_journal"}}},
    gen_server:start_link(Name, ?MODULE, [Service], []).

init([Service]) ->
    process_flag(trap_exit, true),
    State = #{service => Service, journald_hooks => [], pending => <<>>},
    case start_reader(State) of
        {ok, Updated} -> {ok, Updated};
        {error, Reason} -> {stop, Reason}
    end.

start_reader(#{service := Service} = State) ->
    %% JSON keeps embedded newlines inside a single journal entry. Start at the
    %% tail so reconnecting cannot count old access records as new requests.
    case os:find_executable("journalctl") of
        false -> {error, journalctl_not_found};
        Journalctl ->
            Cmd = [
                Journalctl, "--all", "-n", "0", "-f", "-o", "json",
                "--output-fields=MESSAGE", "-u", Service
            ],
            case exec:run_link(Cmd, [{stdout, self()}]) of
                {ok, Pid, OsPid} ->
                    {ok, State#{reader => Pid, reader_os_pid => OsPid, pending => <<>>}};
                {error, Reason} -> {error, Reason}
            end
    end.

handle_call({add_hook, Id, Fun}, _From, #{journald_hooks := Hooks} = State) when
    is_function(Fun, 1)
->
    {reply, ok, State#{journald_hooks := proplists:delete(Id, Hooks) ++ [{Id, Fun}]}};
handle_call(Event, _From, State) ->
    ?LOG_DEBUG("Unknown journal call ~p", [Event]),
    {reply, ok, State}.

handle_cast(_Event, State) ->
    {noreply, State}.

handle_info(
    {stdout, OsPid, Data},
    #{reader_os_pid := OsPid, pending := Pending, journald_hooks := Hooks} = State
) ->
    {noreply, State#{pending := dispatch_records(Data, Pending, Hooks)}};
handle_info({'EXIT', Pid, Reason}, #{reader := Pid} = State) ->
    ?LOG_WARNING("journalctl for ~p exited: ~p", [maps:get(service, State), Reason]),
    erlang:send_after(1000, self(), restart_reader),
    {noreply, maps:without([reader, reader_os_pid], State)};
handle_info(restart_reader, State) ->
    case start_reader(State) of
        {ok, Updated} -> {noreply, Updated};
        {error, Reason} ->
            ?LOG_WARNING("Restarting journalctl for ~p failed: ~p", [
                maps:get(service, State), Reason
            ]),
            erlang:send_after(1000, self(), restart_reader),
            {noreply, State}
    end;
handle_info(_Info, State) ->
    {noreply, State}.

dispatch_records(Data, Pending, Hooks) ->
    case binary:split(Data, <<"\n">>) of
        [Fragment] -> append_fragment(Pending, Fragment);
        [Fragment, Rest] ->
            dispatch_entry(append_fragment(Pending, Fragment), Hooks),
            dispatch_records(Rest, <<>>, Hooks)
    end.

append_fragment(discard, _) -> discard;
append_fragment(Pending, Fragment) when
    byte_size(Pending) + byte_size(Fragment) =< ?MAX_ENTRY_BYTES
->
    <<Pending/binary, Fragment/binary>>;
append_fragment(_, _) -> discard.

dispatch_entry(discard, _) -> ok;
dispatch_entry(Entry, Hooks) ->
    %% journalctl uses an array for binary MESSAGE fields. Access-log
    %% consumers expect text.
    try jsx:decode(Entry, [return_maps]) of
        #{<<"MESSAGE">> := Message} when is_binary(Message) ->
            lists:foreach(fun({_Id, Hook}) -> hook_wrapper(Hook, Message) end, Hooks);
        _ -> ok
    catch
        error:badarg -> ok
    end.

terminate(_Reason, State) ->
    case maps:find(reader, State) of
        {ok, Pid} -> exec:stop(Pid);
        error -> ok
    end.

code_change(_OldVsn, State, _Extra) -> {ok, State}.

get_journal_proc(Service, _Context) ->
    Id = Service ++ "_journal",
    case gproc:lookup_local_name({?MODULE, Id}) of
        undefined ->
            %% Keep the request's wallet and authentication context out of the
            %% supervisor child spec and out of the long-lived journal reader.
            Spec = #{
                id => Id, start => {?MODULE, start_link, [Service, #{}]}, modules => [?MODULE]
            },
            case supervisor:start_child(damage_sup, Spec) of
                {ok, Pid} -> Pid;
                {error, {already_started, Pid}} -> Pid
            end;
        Pid -> Pid
    end.

hook_wrapper(Hook, Data) ->
    try Hook(Data)
    catch
        Class:Reason -> ?LOG_ERROR("Journal hook failed: ~p:~p", [Class, Reason])
    end.

test() -> ok.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

journal_hook_delivery_test() ->
    Me = self(),
    Hook = fun(Data) -> Me ! {journal_entry, Data} end,
    Initial = #{journald_hooks => []},
    {reply, ok, Once} = handle_call({add_hook, test_hook, Hook}, Me, Initial),
    {reply, ok, Twice} = handle_call({add_hook, test_hook, Hook}, Me, Once),
    Hooks = maps:get(journald_hooks, Twice),
    ?assertEqual(1, length(Hooks)),
    Partial = dispatch_records(<<"{\"MESSAGE\":\"first">>, <<>>, Hooks),
    ?assertEqual(<<"{\"MESSAGE\":\"first">>, Partial),
    ?assertEqual(<<>>, dispatch_records(<<"\"}\n{\"MESSAGE\":\"second\\nline\"}\n">>, Partial, Hooks)),
    ?assertEqual(<<"first">>, receive {journal_entry, A} -> A after 0 -> missing end),
    ?assertEqual(<<"second\nline">>, receive {journal_entry, B} -> B after 0 -> missing end),
    ?assertEqual(empty, receive {journal_entry, C} -> C after 0 -> empty end).

oversized_journal_entry_test() ->
    Pending = binary:copy(<<"x">>, ?MAX_ENTRY_BYTES),
    ?assertEqual(discard, dispatch_records(<<"extra">>, Pending, [])),
    ?assertEqual(<<"next">>, dispatch_records(<<"end\nnext">>, discard, [])).

-endif.
