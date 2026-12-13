-module(ecai_autonomy_supervision_tests).
-behaviour(supervisor).
-include_lib("eunit/include/eunit.hrl").
-export([init/1, start_marker/0]).

missing_security_supervisor_is_reported_test() ->
    ?assertEqual(undefined,whereis(ecai_code_security_sup)),
    with_env(#{autonomy_enabled=>false,autonomy_recovery_enabled=>true},fun()->
        ?assertEqual({error,code_security_supervisor_not_running},
                     ecai_code_security_sup:sync_autonomy())
    end).

recovery_start_is_supervised_idempotent_and_preserves_existing_work_test() ->
    fixture(fun(Sup,_Root)->
        [{existing_work,Existing,_,_}]=supervisor:which_children(Sup),
        ?assertEqual(ok,ecai_code_security_sup:sync_autonomy()),
        Expected=[ecai_workflow_journal,ecai_autonomy_policy,ecai_release_nft,ecai_autonomy_controller],
        Pids=[{M,whereis(M)}||M<-Expected],
        ?assert(lists:all(fun({_,P})->is_pid(P) end,Pids)),
        ?assertEqual(undefined,whereis(ecai_code_review_queue)),
        ?assertEqual(false,application:get_env(ecai,autonomy_enabled,false)),
        ?assertEqual(ok,ecai_code_security_sup:sync_autonomy()),
        ?assertEqual(Pids,[{M,whereis(M)}||M<-Expected]),
        ?assert(is_process_alive(Existing)),
        ?assertMatch({existing_work,Existing,worker,_},
                     lists:keyfind(existing_work,1,supervisor:which_children(Sup)))
    end).

terminated_child_restarts_without_replacing_running_authority_test() ->
    fixture(fun(Sup,_Root)->
        ok=ecai_code_security_sup:sync_autonomy(),
        Journal=whereis(ecai_workflow_journal),Controller=whereis(ecai_autonomy_controller),
        Policy=whereis(ecai_autonomy_policy),
        ok=supervisor:terminate_child(Sup,ecai_autonomy_policy),
        ?assertEqual(undefined,whereis(ecai_autonomy_policy)),
        ok=ecai_code_security_sup:sync_autonomy(),
        ?assert(is_pid(whereis(ecai_autonomy_policy))),
        ?assertNotEqual(Policy,whereis(ecai_autonomy_policy)),
        ?assertEqual(Journal,whereis(ecai_workflow_journal)),
        ?assertEqual(Controller,whereis(ecai_autonomy_controller))
    end).

unrelated_registered_authority_is_not_adopted_test() ->
    fixture(fun(_Sup,_Root)->
        External=spawn(fun()->receive stop->ok end end),
        true=register(ecai_workflow_journal,External),
        try
            ?assertEqual({error,{autonomy_child_not_supervised,ecai_workflow_journal}},
                         ecai_code_security_sup:sync_autonomy()),
            ?assertEqual(External,whereis(ecai_workflow_journal)),
            ?assertEqual(undefined,whereis(ecai_autonomy_policy))
        after exit(External,kill),await_down(External) end
    end).

recovery_only_grant_does_not_touch_missing_review_queue_test() ->
    fixture(fun(_Sup,_Root)->
        ok=ecai_code_security_sup:sync_autonomy(),
        {ok,_}=ecai_autonomy_policy:install(#{id=><<"recovery-only">>,owner=><<"local-owner">>,
            enabled=>true,scope=>#{node=>atom_to_binary(node(),utf8)},actions=>#{}},<<7:256>>),
        ?assertEqual(undefined,whereis(ecai_code_review_queue)),
        ecai_autonomy_controller:run_now(),
        S=settled(100),
        ?assertEqual(undefined,maps:get(last_error,S)),
        ?assertEqual(#{},maps:get(jobs,S)),
        ?assertEqual(false,maps:get(release_busy,S)),
        ?assertEqual(undefined,whereis(ecai_code_review_queue))
    end).

init([]) ->
    {ok,{{rest_for_one,10,10},[#{id=>existing_work,start=>{?MODULE,start_marker,[]},
        restart=>permanent,shutdown=>1000,type=>worker,modules=>[?MODULE]}]}}.
start_marker()->{ok,spawn_link(fun()->receive stop->ok end end)}.

fixture(Fun) ->
    Root=filename:join("/tmp","ecai-autonomy-supervision-"++
        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    Env=#{autonomy_enabled=>false,autonomy_recovery_enabled=>true,code_admin_enabled=>false,
          autonomy_state_root=>Root,autonomy_owner_token=><<7:256>>,
          autonomy_owner_token_file=>undefined,autonomy_delivery=>#{enabled=>false},
          autonomy_journal_signing_key=>undefined,autonomy_journal_signing_key_file=>undefined,
          autonomy_journal_key_id=>undefined,release_nft=>#{enabled=>false},
          autonomy_interval_ms=>60000},
    with_env(Env,fun()->
        {ok,Sup}=supervisor:start_link({local,ecai_code_security_sup},?MODULE,[]),
        unlink(Sup),
        try Fun(Sup,Root)
        after exit(Sup,shutdown),await_down(Sup),file:del_dir_r(Root) end
    end).

with_env(Values,Fun)->
    Old=[{K,application:get_env(ecai,K)}||K<-maps:keys(Values)],
    maps:foreach(fun(K,V)->application:set_env(ecai,K,V) end,Values),
    try Fun() after lists:foreach(fun
        ({K,{ok,V}})->application:set_env(ecai,K,V);
        ({K,undefined})->application:unset_env(ecai,K)
    end,Old) end.

await_down(Pid)->
    Ref=monitor(process,Pid),
    receive {'DOWN',Ref,process,Pid,_}->ok after 5000->error(process_did_not_stop) end.
settled(0)->error(controller_not_settled);
settled(N)->
    S=ecai_autonomy_controller:status(),
    case maps:get(recovery_busy,S) orelse maps:get(anchor_reconciliation_busy,S) of
        true->timer:sleep(10),settled(N-1);
        false->S
    end.
