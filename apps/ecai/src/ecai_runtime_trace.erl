%% OTP 27+. Opt-in tracing for trusted tests in a disposable local VM.
%% A new session and isolated collector per probe keep the caller's mailbox
%% and other tracing sessions untouched. Only module/function names, arity,
%% root/descendant origin and counts enter the evidence. Fun's ordinary
%% result travels separately. The owner must join spawned work before Fun
%% returns. This is a measurement boundary, not process isolation.
-module(ecai_runtime_trace).
-export([capture/3]).

-type trace_map() :: #{complete := boolean(), events := non_neg_integer(),
                       edges := [[binary() | non_neg_integer()]]}.
-type reason() :: badarg | unloaded_module | timeout | worker_down |
                  collector_down | trace_unavailable | {callback_failed,atom()}.

-spec capture([module()],fun(() -> term()),map()) ->
    {ok,term(),trace_map()} | {error,reason()}.
capture(Modules,Fun,Opts) when is_list(Modules),Modules=/=[],
                               is_function(Fun,0),is_map(Opts) ->
    Max=maps:get(max_events,Opts,50000),
    Ms=maps:get(timeout_ms,Opts,5000),
    case is_integer(Max) andalso Max>0 andalso
         is_integer(Ms) andalso Ms>0 andalso Ms=<16#FFFFFFFF andalso
         map_size(maps:without([max_events,timeout_ms],Opts))=:=0 andalso
         lists:all(fun(M)-> is_atom(M) andalso M=/='_' end,Modules) of
        false->{error,badarg};
        true->
            Unique=lists:usort(Modules),
            case lists:all(fun(M)->code:is_loaded(M)=/=false end,Unique) of
                false->{error,unloaded_module};
                true->capture_loaded(Unique,Fun,Max,Ms)
            end
    end;
capture(_,_,_)->{error,badarg}.

capture_loaded(Modules,Fun,Max,Ms)->
    Owner=self(),Ref=make_ref(),
    {Collector,MRef}=spawn_monitor(fun()->
        process_flag(message_queue_data,off_heap),
        Monitor=monitor(process,Owner),
        Reply=try session(Modules,Fun,Max,Ms,Monitor)
              catch _:_->{error,trace_unavailable} end,
        Owner!{Ref,Reply}
    end),
    receive
        {Ref,Result}->demonitor(MRef,[flush]),Result;
        {'DOWN',MRef,process,Collector,_}->{error,collector_down}
    end.

session(Modules,Fun,Max,Ms,OwnerMon)->
    S=trace:session_create(?MODULE,self(),[]),
    try
        Pattern=[{'_',[],[{message,{caller}}]}],
        lists:foreach(fun(M)->
            Matches=trace:function(S,{M,'_','_'},Pattern,[local]),
            true=Matches>0
        end,Modules),
        Parent=self(), Start=make_ref(),
        {Root,Mon}=spawn_monitor(fun()->
            Watch=monitor(process,Parent),
            receive
                Start->
                    demonitor(Watch,[flush]),
                    Answer=try {ok,Fun()} catch C:_->{error,{callback_failed,C}} end,
                    Parent!{Start,Answer};
                {'DOWN',Watch,process,Parent,_}->ok
            end
        end),
        try
            1=trace:process(S,Root,true,[call,arity,set_on_spawn]),
            Deadline=erlang:monotonic_time(millisecond)+Ms,
            Root!Start,
            loop(S,Root,Mon,OwnerMon,Start,Deadline,Max,0,#{},running)
        after
            %% Always remove the trace scope even if the callback times out.
            exit(Root,kill),demonitor(Mon,[flush])
        end
    after
        trace:session_destroy(S)
    end.

%% Only the root and its local descendants can be tracees in S. Disable
%% flags in that private session before taking its delivery barrier.
loop(S,Root,Mon,OwnerMon,Start,End,Max,N,Counts,Phase)->
    Now=erlang:monotonic_time(millisecond),
    case End-Now of
        Left when Left=<0->{error,timeout};
        Left->
            receive
                {'DOWN',OwnerMon,process,_,_}->{error,worker_down};
                {Start,{error,Reason}}->{error,Reason};
                {Start,{ok,Value}}->
                    loop(S,Root,Mon,OwnerMon,Start,End,Max,N,Counts,{done,Value});
                {'DOWN',Mon,process,Root,normal} when element(1,Phase)=:=done->
                    case N>Max of
                        true->finish(element(2,Phase),Max,Counts,false);
                        false->
                            _=trace:process(S,all,false,[all]),
                            Barrier=trace:delivered(S,all),
                            loop(S,Root,Mon,OwnerMon,Start,End,Max,N,Counts,
                                 {drain,element(2,Phase),Barrier})
                    end;
                {'DOWN',Mon,process,Root,_}->{error,worker_down};
                {trace_delivered,all,B} when element(3,Phase)=:=B->
                    finish(element(2,Phase),min(N,Max),Counts,N=<Max);
                {trace,_,call,_,_} when N>=Max->
                    %% Keep only the bounded prefix. Unsubscribe once, then
                    %% await the callback without reading further trace events.
                    _=trace:process(S,all,false,[all]),
                    limited(Root,Mon,OwnerMon,Start,End,Max,Counts,Phase);
                {trace,Pid,call,{TM,TF,TA},Caller}->
                    Origin=case Pid=:=Root of true->root;false->descendant end,
                    Source=case Caller of
                        {SM,SF,SA} when is_atom(SM),is_atom(SF),is_integer(SA)->Caller;
                        _->{'?','?',0}
                    end,
                    Key={Source,TM,TF,TA,Origin},
                    New=maps:update_with(Key,fun(V)->V+1 end,1,Counts),
                    loop(S,Root,Mon,OwnerMon,Start,End,Max,N+1,New,Phase)
            after Left->{error,timeout}
            end
    end.

limited(_,_,_,_,_,Max,Counts,{drain,Value,_})->finish(Value,Max,Counts,false);
limited(Root,Mon,OwnerMon,Start,End,Max,Counts,Phase)->
    receive
        {'DOWN',OwnerMon,process,_,_}->{error,worker_down};
        {Start,{error,Reason}}->{error,Reason};
        {Start,{ok,V}}->limited(Root,Mon,OwnerMon,Start,End,Max,Counts,{done,V});
        {'DOWN',Mon,process,Root,normal} when element(1,Phase)=:=done->
            finish(element(2,Phase),Max,Counts,false);
        {'DOWN',Mon,process,Root,_}->{error,worker_down}
    after max(0,End-erlang:monotonic_time(millisecond))->{error,timeout}
    end.

finish(Value,N,Counts,Complete)->
    Edges=[[atom_to_binary(M),atom_to_binary(F),A,atom_to_binary(TM),
            atom_to_binary(TF),TA,atom_to_binary(Origin),Count]
           || {{{M,F,A},TM,TF,TA,Origin},Count}<-maps:to_list(Counts)],
    {ok,Value,#{complete=>Complete,events=>N,edges=>lists:sort(Edges)}}.
