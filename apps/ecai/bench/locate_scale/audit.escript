#!/usr/bin/env escript
%%! +S 2:2
%% SPDX-License-Identifier: Apache-2.0
-mode(compile).
main(Dirs) ->
    Bin=filename:join(filename:dirname(filename:absname(escript:script_name())),"audit"),
    os:putenv("LC_ALL","C"),os:unsetenv("LOCATE_PATH"),os:unsetenv("LD_PRELOAD"),
    lists:foreach(fun(B)->
        {ok,Data}=file:read_file(filename:join(B,"meta.json")),
        #{<<"root">>:=Root,<<"paths">>:=Paths}=json:decode(Data),
        lists:foreach(fun({Engine,Db})->
            File=filename:join(B,Engine++".audit"),
            case file:read_file(File) of
                {ok,Old}->#{<<"verified">>:=Paths}=json:decode(Old);
                {error,enoent}->
                    Args=[Engine,filename:absname(filename:join(B,Db)),binary_to_list(Root),
                          integer_to_list(Paths div 10000)],
                    P=open_port({spawn_executable,Bin},[exit_status,binary,use_stdio,{args,Args}]),
                    Output=collect(P,[]),
                    #{<<"verified">>:=Paths}=json:decode(Output),
                    ok=file:write_file(File,Output,[exclusive])
            end,
            io:format("~s checked ~B paths~n",[Engine,Paths])
        end,[{"elocate","ep"},{"mlocate","mlocate.db"},{"plocate","plocate.db"}])
    end,Dirs).
collect(P,A)->receive
    {P,{data,D}}->collect(P,[D|A]);
    {P,{exit_status,0}}->iolist_to_binary(lists:reverse(A));
    {P,{exit_status,S}}->error({audit_failed,S})
end.
