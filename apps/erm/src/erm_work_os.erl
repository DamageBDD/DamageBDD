%% Workbench runs in both the desktop VM and a short lived command VM.
%% Never change the caller's cwd, environment or process-wide permissions.
-module(erm_work_os).
-include_lib("kernel/include/file.hrl").
-export([key/0, digest/1, require/2, uid/0, state/0, realpath/1, mkdir/1,
         atomic_write/2, lock/2, lock/3, try_lock/2, alive/1, run/3, with_cancel/2, checkpoint/0,
         with_progress/2, progress/1]).

%% Cancellation is scoped to the current worker. The caller chooses safe
%% boundaries so lock release, atomic writes and Git updates can finish.
with_cancel(Stop, Run) when is_function(Stop, 0), is_function(Run, 0) ->
    Previous = put({?MODULE, cancel}, Stop),
    try Run()
    after
        case Previous of
            undefined -> erase({?MODULE, cancel});
            _ -> put({?MODULE, cancel}, Previous)
        end
    end.

%% A worker may publish bounded phase notifications without depending on a UI.
%% Progress is informational only: a dead observer must not stop a Git transaction.
with_progress(Notify, Run) when is_function(Notify, 1), is_function(Run, 0) ->
    Previous = put({?MODULE, progress}, Notify),
    try Run()
    after
        case Previous of
            undefined -> erase({?MODULE, progress});
            _ -> put({?MODULE, progress}, Previous)
        end
    end.

progress(Phase) ->
    case get({?MODULE, progress}) of
        undefined -> ok;
        Notify -> try Notify(Phase), ok catch _:_ -> ok end
    end.

checkpoint() ->
    case get({?MODULE, cancel}) of
        undefined -> ok;
        Stop ->
            case Stop() of
                true -> throw({work_cancelled, <<"Operation aborted">>});
                false -> ok
            end
    end.

key() -> binary:encode_hex(crypto:strong_rand_bytes(16), lowercase).
digest(Data) -> binary:encode_hex(crypto:hash(sha256, Data), lowercase).
require(true, _) -> ok;
require(false, Msg) -> throw({work_error, iolist_to_binary(Msg)}).

uid() ->
    {ok, #file_info{uid = Id}} = file:read_file_info("/proc/self"),
    Id.

state() ->
    Dir = case os:getenv("XDG_STATE_HOME", "") of
        "" -> filename:join(os:getenv("HOME"), ".local/state");
        Path -> Path
    end,
    require(filename:pathtype(Dir) =:= absolute, "XDG_STATE_HOME must be absolute"),
    unicode:characters_to_binary(Dir).

realpath(Path) ->
    Abs = filename:absname(unicode:characters_to_binary(Path)),
    resolve(<<"/">>, tl(filename:split(Abs)), 0).

resolve(_, _, N) when N > 40 -> require(false, "Too many symbolic links");
resolve(Dir, [], _) -> Dir;
resolve(Dir, [<<"..">> | Rest], N) -> resolve(filename:dirname(Dir), Rest, N);
resolve(Dir, [<<".">> | Rest], N) -> resolve(Dir, Rest, N);
resolve(Dir, [Part | Rest], N) ->
    P = filename:join(Dir, Part),
    case file:read_link_info(P) of
        {ok, #file_info{type = symlink}} ->
            {ok, Target} = file:read_link_all(P),
            Parts = filename:split(unicode:characters_to_binary(Target)),
            case Parts of
                [<<"/">> | More] -> resolve(<<"/">>, More ++ Rest, N+1);
                _ -> resolve(Dir, Parts ++ Rest, N+1)
            end;
        {ok, #file_info{type = directory}} -> resolve(P, Rest, N);
        {ok, _} when Rest =:= [] -> P;
        _ -> require(false, ["Missing or invalid path ", P])
    end.

mkdir(Path) ->
    ok = filelib:ensure_dir(Path),
    case file:make_dir(Path) of
        ok -> ok = file:change_mode(Path, 8#700);
        {error, eexist} -> ok;
        {error, Reason} -> require(false, ["Cannot create ", Path, " (", file:format_error(Reason), ")"])
    end,
    Id = uid(),
    case file:read_link_info(Path) of
        {ok, #file_info{type=directory,uid=Id,mode=M}} when M band 8#077 =:= 0 -> ok;
        _ -> require(false, ["Expected a private, user-owned directory at ", Path])
    end.

atomic_write(Path, Data) ->
    Dir = filename:dirname(Path),
    Tmp = filename:join(Dir, <<".pending-", (key())/binary>>),
    {ok, F} = file:open(Tmp, [raw,binary,write,exclusive]),
    try
        try
            ok = file:change_mode(Tmp, 8#600),
            ok = file:write(F, Data),
            ok = file:sync(F)
        after file:close(F) end,
        ok = file:rename(Tmp, Path),
        {ok, D} = file:open(Dir, [raw,read,directory]),
        try ok = file:sync(D) after file:close(D) end
    after file:delete(Tmp) end.

%% A unique, atomic owner record works across independent BEAM instances.
%% Only reclaim a dead OS process. Serialize competing reclaimers per token
%% and recheck the owner before deleting it.
lock(Path, Fun) -> lock(Path, 2000, Fun).

%% The deadline is monotonic and covers waiting, not the protected operation.
%% Jitter avoids synchronized BEAM clients hammering the same ledger.
lock(Path, Timeout, Fun) when is_integer(Timeout), Timeout >= 0 ->
    Owner = list_to_binary(os:getpid() ++ "-" ++ binary_to_list(key())),
    Start = erlang:monotonic_time(millisecond),
    acquire(Path, Owner, Fun, Start + Timeout, Start, 25).

acquire(Path, Owner, Fun, Deadline, Start, Delay) ->
    checkpoint(),
    case file:make_symlink(Owner, Path) of
        ok -> held(Path,Owner,Fun);
        {error,eexist} ->
            reclaim(Path),
            Now = erlang:monotonic_time(millisecond),
            case Deadline - Now of
                Left when Left > 0 ->
                    Wait = min(Left, Delay div 2 + rand:uniform(max(1,Delay div 2))),
                    timer:sleep(Wait),
                    acquire(Path,Owner,Fun,Deadline,Start,min(1000,Delay*2));
                _ ->
                    %% Reclaim may just have removed a dead owner. Try once
                    %% more without extending the deadline.
                    case file:make_symlink(Owner,Path) of
                        ok -> held(Path,Owner,Fun);
                        {error,eexist} -> busy_error(Path,Now-Start);
                        {error,Why} -> lock_error(Path,Why)
                    end
            end;
        {error,Why} -> lock_error(Path,Why)
    end.

busy_error(Path,Waited) ->
    Owner = case file:read_link(Path) of
        {ok,Token} ->
            case re:run(Token, "^[0-9]+-[0-9a-f]{32}$", [{capture,none}]) of
                match -> Token;
                _ -> <<"unrecognized owner">>
            end;
        _ -> <<"released or unavailable">>
    end,
    require(false,["Workbench is busy. Check the lock at ",Path,
                   " (waited ",integer_to_binary(Waited)," ms; owner ",Owner,")"]).

lock_error(Path,Why) ->
    require(false,["Cannot lock ",Path," (",file:format_error(Why),")"]).

%% Nonblocking acquisition is used while holding the short ledger lock.
%% The callback is never run if an actual holder still owns the path.
try_lock(Path,Fun) ->
    Owner = list_to_binary(os:getpid() ++ "-" ++ binary_to_list(key())),
    reclaim(Path),
    case file:make_symlink(Owner,Path) of
        ok -> {ok,held(Path,Owner,Fun)};
        {error,eexist} -> busy;
        {error,Why} -> require(false,["Cannot lock ",Path," (",file:format_error(Why),")"])
    end.

held(Path,Owner,Fun) ->
    %% An untrappable exit(kill) bypasses after, even though the
    %% owning BEAM can keep running. A separate process watches
    %% this one holder and may only remove its exact nonce.
    Holder = self(),
    Guard = spawn(fun() -> guard(Holder,Path,Owner) end),
    try Fun() after file:delete(Path), Guard ! released end.

guard(Holder,Path,Owner) ->
    Ref = erlang:monitor(process,Holder),
    receive
        released -> ok;
        {'DOWN',Ref,process,Holder,_} ->
            case file:read_link(Path) of
                {ok,Token} ->
                    case unicode:characters_to_binary(Token) =:= Owner of
                        true -> file:delete(Path);
                        false -> ok
                    end;
                _ -> ok
            end
    end.

%% A detached VM can be a zombie until its parent reaps it. Such an
%% owner cannot publish any more ledger changes. Fail closed on I/O errors.
alive(Pid) ->
    case re:run(Pid,<<"^[0-9]+$">>,[{capture,none}]) of
        match ->
            case file:read_file(<<"/proc/",Pid/binary,"/stat">>) of
                {error,enoent} -> false;
                {ok,Stat} -> re:run(Stat,<<"^.*[)] [ZX] ">>,[dotall,{capture,none}]) =:= nomatch;
                _ -> true
            end;
        _ -> false
    end.

reclaim(Path) ->
    case file:read_link(Path) of
        {ok, Old} ->
            case re:run(Old, "^([0-9]+)-([0-9a-f]{32})$", [{capture,all_but_first,binary}]) of
                {match,[Pid,Nonce]} ->
                    Fence = <<Path/binary,".",Nonce/binary>>,
                    case alive(Pid) of
                        false ->
                            case file:make_dir(Fence) of
                                ok ->
                                    try
                                        case file:read_link(Path) of
                                            {ok, Old} -> file:delete(Path);
                                            _ -> ok
                                        end
                                    after file:del_dir(Fence) end;
                                _ -> ok
                            end;
                        _ -> ok
                    end;
                _ -> ok
            end;
        _ -> ok
    end.

%% Arguments are never interpreted as commands. Set the child's working
%% directory and environment on its port, not in the caller's VM.
run(Exe, Args, Opts) ->
    require(filename:pathtype(Exe) =:= absolute, "Expected an absolute executable path"),
    Env = [{chars(K), case V of false -> false; _ -> chars(V) end}
           || {K,V} <- maps:get(env, Opts, [])],
    Options = [binary,exit_status,hide,{env,Env},{args,[chars(A) || A <- Args]}]
        ++ case maps:find(cwd, Opts) of {ok,P} -> [{cd,chars(P)}]; error -> [] end
        ++ case maps:get(stderr,Opts,merge) of merge -> [stderr_to_stdout]; inherit -> [] end,
    %% A streaming consumer receives each chunk and its byte offset. The
    %% same timeout and output ceiling apply without retaining a second copy.
    Acc = case maps:get(on_data,Opts,undefined) of
        undefined -> [];
        Write when is_function(Write,2) -> {stream,Write,0}
    end,
    %% Only the private verifier launcher accepts an interrupt on stdin.
    %% In particular, never interrupt a Git transaction in the middle.
    Interrupt = maps:get(interrupt,Opts,none),
    Next = case Interrupt of
        none -> infinity;
        stdin -> checkpoint(), erlang:monotonic_time(millisecond) + 100
    end,
    Port = try open_port({spawn_executable,chars(Exe)}, Options)
           catch error:Reason -> require(false, ["Cannot run ",Exe," (",atom_to_binary(Reason),")"]) end,
    Deadline = erlang:monotonic_time(millisecond) + maps:get(timeout,Opts,120000),
    try collect(Port, Acc, maps:get(max,Opts,64 bsl 20), Deadline, Next)
    catch Class:Why:Stack when Interrupt =:= stdin ->
        %% The same shutdown path handles aborts, log limits and timeouts.
        stop_launcher(Port),
        erlang:raise(Class, Why, Stack)
    after
        try port_close(Port) catch error:badarg -> ok end
    end.

chars(S) -> unicode:characters_to_list(S).

collect(Port, Acc, Left, Deadline, Check) ->
    Now = erlang:monotonic_time(millisecond),
    Next = if
        Now >= Deadline -> require(false,"Workbench command timed out");
        Now >= Check -> checkpoint(), Now + 100;
        true -> Check
    end,
    receive
        {Port,{data,B}} when byte_size(B) =< Left ->
            collect(Port,append_output(B,Acc),Left-byte_size(B),Deadline,Next);
        {Port,{data,_}} -> require(false,"Command output exceeds the Workbench limit");
        {Port,{exit_status,Code}} -> {Code,output(Acc)}
    after min(Deadline, Next) - Now -> collect(Port, Acc, Left, Deadline, Next)
    end.

%% The private pipe is the capability. Never signal a numeric PID, process
%% group or user scope that could have been reused. Closing also sends EOF.
stop_launcher(Port) ->
    try port_command(Port, <<"abort\n">>, [nosuspend]) of
        true -> receive {Port,{exit_status,_}} -> ok after 2000 -> ok end;
        false -> ok
    catch error:badarg -> ok end.

append_output(B,{stream,Write,Offset}) ->
    ok = Write(B,Offset),
    {stream,Write,Offset+byte_size(B)};
append_output(B,Acc) -> [B|Acc].

output({stream,_,_}) -> <<>>;
output(Acc) -> iolist_to_binary(lists:reverse(Acc)).
