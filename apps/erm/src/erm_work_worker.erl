%% Private control files beside the ledger. Each observer has its own
%% event cursor. No network listener, process signalling or terminal owner.
-module(erm_work_worker).
-include_lib("kernel/include/file.hrl").
-export([watch/2,command/3,home/1,owns_queue/1,path/2,owner/1,read/1,publish/2,stopping/2,
         once/2,status/1,public/1,can_claim/2]).
-import(erm_work_os,[require/2]).
-define(MAX_STATUS, (8 bsl 20)).

home(Repo) ->
    Home = filename:join(erm_work_trust:observe(Repo),<<"erm-work">>),
    ok = erm_work_os:mkdir(Home),
    Home.

path(Home,Name) -> filename:join(Home,<<"worker.",Name/binary>>).

command(Repo,Action,Profile) when Action =:= <<"start">>;
                                 Action =:= <<"stop">>, Profile =:= undefined ->
    erm_work_control:request(Repo,Action,Profile);
command(Repo,<<"status">>,undefined) ->
    Home = home(Repo),
    S = public(status(Home)),
    %% Always include durable queued work, even when the VM has exited.
    Q = erm_work_store:with(Repo,true,fun erm_work_auto:queue/1),
    S#{<<"verification">>:=Q,<<"policy_enabled">>=>erm_work_control:enabled(Home),
       <<"pool">>=>erm_work_pool:status(Home,S)};
command(_,_,_) ->
    throw({work_error,<<"Use worker start [--profile eunit|compile|check], worker status or worker stop">>}).

public(S) -> maps:without([<<"frames">>,<<"instance">>,<<"batch">>,<<"reply">>],S).

owner(Home) ->
    case file:read_link(path(Home,<<"lock">>)) of
        {ok,Token} -> {ok,unicode:characters_to_binary(Token)};
        Other -> Other
    end.

owns_queue(Home) ->
    case owner(Home) of
        {ok,Owner} -> live(Owner);
        _ -> false
    end.

live(Owner) ->
    case binary:split(Owner,<<"-">>) of
        [Pid,Key] when byte_size(Key) =:= 32 -> erm_work_os:alive(Pid);
        _ -> false
    end.

status(Home) ->
    S = read(Home),
    case {owner(Home),S} of
        {{ok,Owner},#{<<"instance">>:=Owner,<<"state">>:=Phase}} when Phase =/= <<"stopped">> ->
            case live(Owner) of
                true ->
                    case stopping(Home,Owner) of
                        true -> S#{<<"state">>=> <<"stopping">>};
                        false -> S
                    end;
                false -> stopped(S)
            end;
        _ -> stopped(S)
    end.

stopped(S) ->
    (maps:with([<<"repository">>,<<"last_results">>],S))#{
        <<"state">>=> <<"stopped">>,<<"verification">>=>[],<<"pid">>=>null}.

stopping(Home,Owner) ->
    Path = path(Home,<<"stop">>),
    case file:read_link_info(Path) of
        {ok,#file_info{type=regular,mode=M,uid=U,size=N}}
          when M band 8#077 =:= 0, N =:= byte_size(Owner) ->
            U =:= erm_work_os:uid() andalso file:read_file(Path) =:= {ok,Owner};
        _ -> false
    end.

read(Home) ->
    Path = path(Home,<<"json">>),
    case file:read_link_info(Path) of
        {error,enoent} -> #{};
        {ok,#file_info{type=regular,mode=M,uid=U,size=N}} when M band 8#077 =:= 0 ->
            require(U =:= erm_work_os:uid(),"Wrong worker status owner"),
            require(N =< ?MAX_STATUS,"Worker status exceeds 8 MiB"),
            read_status(Path,U);
        _ -> throw({work_error,<<"Unsafe worker status file">>})
    end.

%% Publication is by atomic rename. Recheck the descriptor in case it
%% belongs to a newer generation than the initial directory entry.
read_status(Path,Uid) ->
    {ok,F} = file:open(Path,[raw,read,binary]),
    try
        {ok,#file_info{type=regular,mode=M,uid=Uid,size=N}} = file:read_file_info(F),
        true = M band 8#077 =:= 0 andalso N =< ?MAX_STATUS,
        {ok,B} = file:read(F,N+1),
        true = byte_size(B) =:= N,
        S = json:decode(B),
        true = is_map(S),
        S
    catch error:_ -> throw({work_error,<<"Invalid worker status file">>})
    after file:close(F) end.

publish(Home,Status) ->
    erm_work_os:atomic_write(path(Home,<<"json">>),bounded_status(Status)).

%% A large download can produce a long list of changed paths. Evict
%% replay frames before truncating the live queue. The ledger is intact.
bounded_status(S) ->
    Data = json:encode(S),
    case iolist_size(Data) =< ?MAX_STATUS of
        true -> Data;
        false ->
            case maps:get(<<"frames">>,S,[]) of
                [_|Rest] -> bounded_status(S#{<<"frames">>:=lists:nthtail(length(Rest) div 2,Rest)});
                [] ->
                    Short = S#{<<"verification">>=>lists:sublist(maps:get(<<"verification">>,S,[]),100),
                               <<"last_results">>=>lists:sublist(maps:get(<<"last_results">>,S,[]),100),
                               <<"truncated">>=>true},
                    Out = json:encode(Short),
                    require(iolist_size(Out) =< ?MAX_STATUS,"Worker status exceeds 8 MiB"),
                    Out
            end
    end.

%% A stale child from a previous repository supervisor in the same VM
%% has the same OS PID. Require its exact generation before claiming work.
can_claim(Home,Owner) when is_binary(Owner) ->
    [Pid|_] = binary:split(Owner,<<"-">>),
    Pid =:= list_to_binary(os:getpid()) andalso owner(Home) =:= {ok,Owner}
        andalso not stopping(Home,Owner) andalso erm_work_control:enabled(Home).

%% Both watch modes read the publisher's snapshot. Do not call home/1,
%% the ledger or the control plane here, even when the service is offline.
once(Repo,Requested) ->
    {_,Info} = attach(Repo,Requested),
    snapshot(Info).

watch(Repo,Requested) ->
    {Home,Info} = attach(Repo,Requested),
    emit(snapshot(Info)),
    #{<<"instance">>:=Owner,<<"seq">>:=Seq,<<"poll_ms">>:=Ms} = Info,
    follow(Home,Owner,Seq,min(500,Ms),undefined).

snapshot(Info) ->
    (public(Info))#{<<"observer">>=>true,<<"watching">>=>maps:get(<<"downloads">>,Info)}.

attach(Repo,Requested) ->
    Home = filename:join(erm_work_trust:observe(Repo),<<"erm-work">>),
    Uid = erm_work_os:uid(),
    case file:read_link_info(Home) of
        {ok,#file_info{type=directory,mode=M,uid=Uid}} when M band 8#077 =:= 0 -> ok;
        {error,enoent} -> offline();
        _ -> throw({work_error,<<"Expected a private, user-owned Workbench directory">>})
    end,
    case status(Home) of
        #{<<"state">>:=Phase,<<"profile">>:=Actual,<<"seq">>:=_}=Info
          when Phase =:= <<"running">>; Phase =:= <<"stopping">> ->
            require(Requested =:= undefined orelse Requested =:= Actual,
                [<<"Worker uses ">>,Actual,<<". Omit --profile to observe it.">>]),
            {Home,Info};
        _ -> offline()
    end.

offline() ->
    throw({work_error,<<"No active verification worker. Check the ERM user node and run erm work worker status.">>}).

%% Never hold a lock while waiting or doing terminal I/O. The ledger
%% remains the permanent record even after a slow client misses a frame.
follow(Home,Owner,Cursor,Ms,Prev) ->
    Alive = owner(Home) =:= {ok,Owner} andalso live(Owner),
    Stamp = file:read_link_info(path(Home,<<"json">>),[{time,posix}]),
    {N,State} = case Alive andalso Stamp =:= Prev of
        true -> {Cursor,same};
        false ->
            case read(Home) of
                #{<<"instance">>:=Owner,<<"state">>:=Phase}=Info ->
                    {replay(Info,Cursor),Phase};
                _ -> {Cursor,other}
            end
    end,
    case State of
        <<"stopped">> -> #{<<"state">>=><<"stopped">>};
        other -> #{<<"state">>=><<"detached">>};
        _ ->
            require(Alive,
                <<"Worker exited. Check the ERM user node and run erm work worker status.">>),
            timer:sleep(Ms),
            follow(Home,Owner,N,Ms,Stamp)
    end.

replay(#{<<"seq">>:=Seq,<<"frames">>:=Frames},Cursor) ->
    case Frames of
        [] when Seq > Cursor ->
            emit(#{<<"missed">>=>Seq-Cursor,<<"message">>=><<"See erm work history for earlier events">>});
        [#{<<"seq">>:=First}|_] when First > Cursor+1 ->
            emit(#{<<"missed">>=>First-Cursor-1,<<"message">>=><<"See erm work history for earlier events">>});
        _ -> ok
    end,
    [emit(R) || #{<<"seq">>:=N}=R <- Frames,N > Cursor],
    Seq.

emit(Map) -> io:put_chars([json:encode(Map),"\n"]).
