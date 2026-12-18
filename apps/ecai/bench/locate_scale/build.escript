#!/usr/bin/env escript
%%! +S 2:2
%% SPDX-License-Identifier: Apache-2.0
-mode(compile).
main([]) ->
    Dir=filename:dirname(filename:absname(escript:script_name())),
    ok=file:set_cwd(Dir),
    CC=os:find_executable(os:getenv("CC","cc")),
    true=is_list(CC),
    lists:foreach(fun({Dest,Source,Flags}) ->
        Args=["-O3","-Wall","-Wextra","-Werror",Source,"-o",Dest|Flags],
        Port=open_port({spawn_executable,CC},[exit_status,{args,Args}]),
        receive {Port,{exit_status,0}}->io:format("Built ~s~n",[Dest]);
                {Port,{exit_status,_}}->halt(1) end
    end,[{"fixture","fixture.c",[]},{"measure","measure.c",[]},
         {"entries.so","entries.c",["-fPIC","-shared","-ldl"]},
         {"audit","audit.c",["-std=c11","-lzstd","-lsqlite3","-pthread","-ldl"]}]).
