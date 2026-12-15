-module(damage_http_listener_tests).

-behaviour(supervisor).

-include_lib("eunit/include/eunit.hrl").

-export([init/1, mark_started/1]).

listener_is_first_child_test() ->
    {ok, {_Flags, [First | _]}} = damage_sup:init([]),
    ?assertEqual(damage_http_listener:child_spec(), First).

occupied_port_and_retry_test() ->
    {ok, _} = application:ensure_all_started(cowboy),
    Ip = {127, 0, 0, 1},
    TcpOpts = [{ip, Ip}, {active, false}, {reuseaddr, true}],
    {ok, Held} = gen_tcp:listen(0, TcpOpts),
    {ok, {Ip, Port}} = inet:sockname(Held),
    Ref = make_ref(),
    Started = atomics:new(1, []),
    Children = [
        damage_http_listener:child_spec(Ref, Ip, Port),
        #{id => marker, start => {?MODULE, mark_started, [Started]}}
    ],
    Trapped = process_flag(trap_exit, true),
    try
        ?assertMatch({error, {shutdown, {failed_to_start_child, {ranch_embedded_sup, Ref}, _}}},
            supervisor:start_link(?MODULE, Children)),
        ?assertEqual(0, atomics:get(Started, 1)),
        ?assertEqual({ok, {Ip, Port}}, inet:sockname(Held)),
        ok = gen_tcp:close(Held),
        {ok, Sup} = supervisor:start_link(?MODULE, Children),
        try
            ?assertEqual(1, atomics:get(Started, 1)),
            ?assertEqual({error, eaddrinuse}, gen_tcp:listen(Port, TcpOpts))
        after
            gen_server:stop(Sup)
        end,
        {ok, Rebound} = gen_tcp:listen(Port, TcpOpts),
        gen_tcp:close(Rebound)
    after
        gen_tcp:close(Held),
        process_flag(trap_exit, Trapped)
    end.

init(Children) ->
    {ok, {#{}, Children}}.

mark_started(Started) ->
    atomics:add(Started, 1, 1),
    ignore.
