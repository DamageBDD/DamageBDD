%% Rebar discovers nested *_tests modules without staging their fixtures.
%% Use the same runners as standalone checks so replacement modules never
%% enter the umbrella VM and a failed assertion fails the parent test.
-module(erm_isolated_runner).
-export([suite/3, suite/4]).
-define(LIMIT, 16384).

suite(Source, Module, Script) ->
    suite(Source, Module, Script, 180).

suite(Source, Module, Script, Timeout) ->
    Dir = filename:dirname(filename:absname(Source)),
    Path = filename:join(Dir, Script),
    {atom_to_list(Module) ++ " via " ++ Script,
     {timeout, Timeout, fun() -> run(Path, Module) end}}.

run(Path, Module) ->
    true = filelib:is_regular(Path),
    Program = case filename:extension(Path) of
        ".sh" -> "sh";
        ".escript" -> "escript"
    end,
    Env = [{"ERL_FLAGS", "+S 4:4"}, {"ERL_AFLAGS", false}, {"ERL_ZFLAGS", false},
           {"ERL_LIBS", false}, {"ERL_COMPILER_OPTIONS", false}, {"EUNIT", false},
           {"ERM_ISOLATED_MODULE", atom_to_list(Module)}],
    Extra = case code:which(jsx) of
        Beam when is_list(Beam) -> [{"JSX_EBIN", filename:dirname(filename:absname(Beam))}];
        _ -> []
    end,
    Port = open_port({spawn_executable, os:find_executable(Program)},
                     [binary, use_stdio, stderr_to_stdout, exit_status,
                      {args, [Path]}, {env, Env ++ Extra}]),
    try collect(Port, Module, {tail, <<>>})
    after
        %% A port may already have closed by the time exit_status arrives.
        try port_close(Port) catch error:badarg -> ok end
    end.

collect(Port, Module, Saved) ->
    receive
        {Port, {data, Bytes}} ->
            collect(Port, Module, capture(Saved, Bytes));
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, Status}} ->
            %% The parent fail-fast listener halts before EUnit can print
            %% captured group-leader output. Finish this write before raising.
            try
                Text = clean(diagnostic(Saved)),
                io:format(standard_error, "~nERM ISOLATED FAILURE: ~p (exit ~B)~n~ts~n",
                          [Module, Status, Text])
            after
                error({isolated_suite_failed, Status})
            end
    end.

%% Keep the first failing test and its assertion even if thousands of
%% passing tests follow. Without a marker, retain the final compiler or
%% startup diagnostic. Search across port reads, including split markers.
capture({failure, First}=Saved, _) when byte_size(First) =:= ?LIMIT -> Saved;
capture({failure, First}, Bytes) ->
    N = min(?LIMIT - byte_size(First), byte_size(Bytes)),
    {failure, <<First/binary, (binary:part(Bytes, 0, N))/binary>>};
capture({tail, Tail}, Bytes) ->
    Output = <<Tail/binary, Bytes/binary>>,
    case binary:match(Output, [<<"*failed*">>, <<"*timed out*">>, <<"**error:">>,
                               <<"**exit:">>, <<"**throw:">>, <<"context setup failed">>]) of
        nomatch ->
            {tail, binary:copy(suffix(Output, ?LIMIT))};
        {Pos, _} ->
            Prefix = suffix(binary:part(Output, 0, Pos), 512),
            Name = lists:last(binary:split(Prefix, <<"\n">>, [global])),
            Offset = Pos - byte_size(Name),
            capture({failure, <<>>}, binary:part(Output, Offset, byte_size(Output)-Offset))
    end.

suffix(Bytes, Max) ->
    Size = min(Max, byte_size(Bytes)),
    binary:part(Bytes, byte_size(Bytes)-Size, Size).

diagnostic({tail, Tail}) -> Tail;
diagnostic({failure, First}) ->
    hd(binary:split(First, <<"\n  output:<<">>)).

clean(Raw) ->
    %% Invalid bytes expand to three-byte replacement characters. Keep
    %% the original limit even on malformed output or a split UTF-8 tail.
    try erm_work_info:clean_log(Raw) of
        Clean when byte_size(Clean) =< ?LIMIT -> Clean;
        Clean -> binary:replace(Clean, <<16#fffd/utf8>>, <<"?">>, [global])
    catch error:undef ->
        %% Standalone callers may have only the test helper on their path.
        re:replace(Raw, <<"[^\\x20-\\x7e\\n\\t]">>, <<"?">>, [global,{return,binary}])
    end.
