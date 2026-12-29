%% One port per comparison. Keep GTKGS, ordinary launch and offscreen polling
%% independent of the time it takes Steam to acknowledge a launch.
-module(erm_games_benchmark).
-export([start/1, snapshot_command/1, fps/2]).

-ifdef(TEST).
script() -> application:get_env(erm, games_benchmark_fixture, undefined).
-else.
script() ->
    case code:priv_dir(erm) of
        {error, _} -> undefined;
        Dir -> filename:absname(filename:join(Dir, "erm-doom-bench.py"))
    end.
-endif.

snapshot_command(Helper) ->
    case script() of
        undefined -> {Helper, ["status"]};
        Path ->
            case filelib:is_regular(Path) andalso filelib:is_regular(Helper) of
                true -> {"/usr/bin/python3", ["-IB", Path, "--snapshot"]};
                false -> {Helper, ["status"]}
            end
    end.

%% Counter keys bind Steam launch, process lifetime, queue and physical device.
%% ECAI also supplies geometry deltas. No reused or cross-launch FPS values.
fps([K, A, [P|_] = X], [K, B, [Q|_] = Y])
  when is_binary(K), byte_size(K) =:= 64, is_integer(A), is_integer(B),
       B > A, B-A =< 5000000000, length(X) =:= length(Y),
       (length(X) =:= 1 orelse length(X) =:= 6) ->
    case lists:all(fun({L,R}) -> is_integer(L) andalso L>=0 andalso is_integer(R)
                                  andalso R>L end, lists:zip(X,Y)) of
        true -> iolist_to_binary(io_lib:format("~.1f FPS",[(Q-P)*1000000000/(B-A)]));
        false -> <<>>
    end;
fps(_, _) -> <<>>.

start(Option) ->
    Owner = self(),
    {Pid, Monitor} = spawn_monitor(fun() ->
        process_flag(trap_exit, true),
        Parent = monitor(process, Owner),
        Result = try execute(Owner, Parent, Option)
                 catch _:_ -> failure(<<"Controller unavailable. Check the ERM package, Python and observer.">>) end,
        Owner ! {doom_done, self(), Result}
    end),
    #{pid => Pid, monitor => Monitor, ack => 0, cancelling => false}.

execute(Owner, Parent, Option) ->
    Path = script(),
    true = is_list(Path) andalso filelib:is_regular(Path),
    Port = open_port({spawn_executable, "/usr/bin/python3"},
        [binary, use_stdio, exit_status, {line, 16384},
         {args, ["-IB", Path, "--ui", "--option", unicode:characters_to_list(Option)]}]),
    try loop(Owner, Parent, Port, undefined, false)
    after
        try erlang:port_close(Port) catch error:badarg -> ok end
    end.

loop(Owner, Parent, Port, Last, Stopping) ->
    receive
        {'DOWN', Parent, process, Owner, _} ->
            send_stop(Port), cancelled();
        {Owner, cancel} ->
            send_stop(Port), loop(Owner, Parent, Port, Last, true);
        {Owner, ready, N} when not Stopping, is_integer(N), N>0 ->
            case Last of
                #{<<"prompt">> := N} ->
                    erlang:port_command(Port, ["ready ", integer_to_list(N), "\n"]);
                _ -> ok
            end,
            loop(Owner, Parent, Port, Last, Stopping);
        {Port, {data, {eol, Line}}} ->
            View = decode(Line),
            case terminal(View) orelse Stopping of
                true -> ok;
                false -> Owner ! {doom_view, self(), View}
            end,
            loop(Owner, Parent, Port, View, Stopping);
        {Port, {data, {noeol, _}}} ->
            failure(<<"Controller message too large. Comparison stopped.">>);
        {Port, {exit_status, Code}} ->
            case Last of
                #{<<"phase">> := <<"done">>} when Code =:= 0 -> Last;
                #{<<"phase">> := <<"failed">>} -> Last;
                #{<<"phase">> := <<"cancelled">>} -> Last;
                _ when Stopping -> cancelled();
                _ -> failure(<<"Controller exited without verified results.">>)
            end;
        {'EXIT', Port, normal} -> loop(Owner, Parent, Port, Last, Stopping);
        {'EXIT', Port, _} -> failure(<<"Controller disconnected.">>)
    after 9000 ->
        send_stop(Port), failure(<<"Controller stopped responding. No new results.">>)
    end.

send_stop(Port) ->
    try erlang:port_command(Port, <<"cancel\n">>) catch error:badarg -> ok end.

failure(Msg) -> #{<<"phase">> => <<"failed">>, <<"status">> => Msg}.
cancelled() -> #{<<"phase">> => <<"cancelled">>, <<"status">> => <<"Comparison cancelled.">>}.
terminal(#{<<"phase">> := P}) -> lists:member(P,[<<"done">>,<<"cancelled">>,<<"failed">>]).

decode(Line) ->
    #{<<"phase">> := Phase, <<"prompt">> := Prompt, <<"verified">> := Verified,
      <<"fps">> := Fps, <<"comparison">> := Summary, <<"report">> := Report} =
        View = jsx:decode(Line, [return_maps]),
    true = lists:member(Phase,[<<"setup">>,<<"launching">>,<<"checking">>,<<"ready">>,
        <<"countdown">>,<<"recording">>,<<"switch">>,<<"done">>,<<"failed">>,<<"cancelled">>]),
    true = is_integer(Prompt) andalso Prompt >= 0 andalso is_boolean(Verified),
    true = lists:all(fun({K,Limit}) ->
        V = maps:get(K,View),
        is_binary(V) andalso byte_size(V) =< Limit andalso binary:match(V,<<0>>) =:= nomatch
    end,[{<<"action">>,80},{<<"renderer">>,512},{<<"fps">>,32},{<<"status">>,3072},
         {<<"comparison">>,512},{<<"report">>,4096}]),
    true = Verified orelse Fps =:= <<>>,
    true = Phase =/= <<"done">> orelse (Summary =/= <<>> andalso Report =/= <<>>),
    View.
