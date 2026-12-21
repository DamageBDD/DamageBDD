-module(ecai_runtime_trace_tests).
-include_lib("eunit/include/eunit.hrl").
-export([hit/1]).
-define(T,ecai_runtime_trace).

hit(X)->X+1.
indirect(M,F,X)->apply(M,F,[X])+1.

trace_test()->
    {ok,[3,4],#{events:=N,complete:=true,edges:=E}}=
        ?T:capture([?MODULE],fun()->[indirect(?MODULE,hit,1),indirect(?MODULE,hit,2)] end,#{}),
    true=lists:member([atom_to_binary(?MODULE),<<"indirect">>,3,
                        atom_to_binary(?MODULE),<<"hit">>,1,<<"root">>,2],E),
    ?assertEqual(N,lists:sum([lists:last(Row)||Row<-E])),
    ?assertEqual(E,lists:usort(E)).

child_test()->
    {ok,6,#{edges:=E}}=?T:capture([?MODULE],fun()->
        P=self(),
        Child=spawn(fun()->P!{self(),indirect(?MODULE,hit,4)} end),
        receive {Child,V}->V end
    end,#{}),
    true=lists:member([atom_to_binary(?MODULE),<<"indirect">>,3,
                        atom_to_binary(?MODULE),<<"hit">>,1,<<"descendant">>,1],E).

limits_test()->
    {ok,42,#{complete:=false,events:=4,edges:=E}}=
        ?T:capture([?MODULE],fun()->[indirect(?MODULE,hit,I)||I<-lists:seq(1,500)],42 end,
                   #{max_events=>4}),
    ?assertEqual(4,lists:sum([lists:last(Row)||Row<-E])),
    %% At the cap with no overflow a complete capture is still possible.
    Call=fun()->indirect(?MODULE,hit,2) end,
    {ok,4,#{complete:=true,events:=N}}=?T:capture([?MODULE],Call,#{}),
    {ok,4,#{complete:=true,events:=N}}=?T:capture([?MODULE],Call,#{max_events=>N}).

private_data_test()->
    Secret=crypto:strong_rand_bytes(32),
    {ok,Secret,T}=?T:capture([?MODULE],fun()->indirect(?MODULE,hit,byte_size(Secret)),Secret end,#{}),
    ?assertEqual(nomatch,binary:match(term_to_binary(T),Secret)),
    ?assertEqual({error,{callback_failed,error}},
                 ?T:capture([?MODULE],fun()->error(Secret) end,#{})).

isolation_test()->
    S=trace:session_create(other_session,self(),[]),
    try
        M={?MODULE,hit,1},
        1=trace:function(S,M,true,[local]),
        Before=trace:info(S,M,traced),
        Sessions=lists:sort(trace:session_info(M)),
        self()!{trace,decoy,call,M,unknown},
        [{ok,3,_}=?T:capture([?MODULE],fun()->indirect(?MODULE,hit,1) end,#{})
         || _<-lists:seq(1,8)],
        ?assertEqual({error,timeout},?T:capture([?MODULE],fun()->receive after 500->ok end end,
                                              #{timeout_ms=>20})),
        ?assertEqual({error,{callback_failed,throw}},
                      ?T:capture([?MODULE],fun()->throw(unknown) end,#{})),
        ?assertEqual(Before,trace:info(S,M,traced)),
        ?assertEqual(Sessions,lists:sort(trace:session_info(M))),
        receive {trace,decoy,call,M,unknown}->ok after 0->error(stole_message) end
    after trace:session_destroy(S) end.

validation_test()->
    F=fun()->ok end,
    [{error,badarg}=?T:capture(Modules,F,Opts) ||
       {Modules,Opts}<-[{[],#{}},{['_'],#{}},{[?MODULE],#{max_events=>0}},
                        {[?MODULE],#{timeout_ms=>0}},{[?MODULE],#{bad_option=>1}}]],
    ?assertEqual({error,unloaded_module},?T:capture([trace_capture_dummy_unloaded],F,#{})).
