%% Trusted reporter, loaded in the isolated Rebar VM only. It is not a
%% Workbench process and never signals a host PID or another verifier.
-module(erm_work_eunit_guard).
-behaviour(eunit_listener).
-export([start/1, init/1, handle_begin/3, handle_end/3, handle_cancel/3, terminate/2]).

start(Options) ->
    %% OTP appends EUNIT to the options for this top-level eunit:test/2.
    %% Do not inject it into nested EUnit calls or their child processes:
    %% tests may deliberately exercise failing test suites.
    true = os:unsetenv("EUNIT"),
    eunit_listener:start(?MODULE,Options).

init(_) ->
    receive {start,_} ->
        io:put_chars(standard_error,"ERM verifier: fail-fast EUnit reporter active.\n"), 0
    end.

handle_begin(_,_,Passed) -> Passed.

handle_end(test,Data,Passed) ->
    case proplists:get_value(status,Data) of
        ok -> Passed+1;
        Failure -> fail(test,Data,Failure,Passed)
    end;
handle_end(group,_,Passed) -> Passed.

%% A setup/cleanup failure, skipped test or a timeout cancels an EUnit
%% test/group and cannot be accepted as successful verification.
handle_cancel(Type,Data,Passed) ->
    fail(Type,Data,{cancelled,proplists:get_value(reason,Data)},Passed).

terminate({ok,_},_) -> ok;
terminate({error,Reason},Passed) -> fail(listener,[],Reason,Passed).

fail(Type,Data,Reason,Passed) ->
    %% Print the failing source, assertion/stack and number completed before
    %% terminating. The outer sandbox owns all of this VM's descendants.
    try
        io:format(standard_error,
            "~nERM FAIL FAST: ~p ~P (~P); ~B tests passed before failure.~nReason: ~P~n",
            [Type,proplists:get_value(source,Data,undefined),8,
             proplists:get_value(desc,Data,undefined),6,Passed,Reason,20])
    after
        erlang:halt(91,[{flush,true}])
    end.
