%% Rebar discovers nested *_tests modules without staging their fixtures.
%% Use the same runners as standalone checks so replacement modules never
%% enter the umbrella VM and a failed assertion fails the parent test.
-module(erm_isolated_runner).
-export([suite/3, suite/4]).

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
           {"ERL_LIBS", false}, {"ERL_COMPILER_OPTIONS", false},
           {"ERM_ISOLATED_MODULE", atom_to_list(Module)}],
    Extra = case code:which(jsx) of
        Beam when is_list(Beam) -> [{"JSX_EBIN", filename:dirname(filename:absname(Beam))}];
        _ -> []
    end,
    Port = open_port({spawn_executable, os:find_executable(Program)},
                     [binary, use_stdio, stderr_to_stdout, exit_status,
                      {args, [Path]}, {env, Env ++ Extra}]),
    try collect(Port, <<>>)
    after catch port_close(Port) end.

collect(Port, Tail) ->
    receive
        {Port, {data, Bytes}} ->
            Output = <<Tail/binary, Bytes/binary>>,
            Size = min(16384, byte_size(Output)),
            collect(Port, binary:part(Output, byte_size(Output)-Size, Size));
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, Status}} ->
            io:put_chars(Tail),
            error({isolated_suite_failed, Status})
    end.
