%% Run in a test node, never on a running production node.
-module(ecai_external_services_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").
-define(VAULT,ecai_external_services_test_vault).
-define(ACTOR,<<"test-node-administrator">>).

with_registry(Fun)->
    ?assertEqual(undefined,whereis(ecai_external_services)),
    ?assertEqual(undefined,whereis(ecai_flight_traffic)),
    Dir=filename:join("/tmp","ecai-external-test-"++integer_to_list(erlang:unique_integer([positive]))),
    File=filename:join(Dir,"settings.json"),Old=application:get_env(ecai,external_services),
    application:set_env(ecai,external_services,#{}),?VAULT:reset(),
    {ok,Pid}=ecai_external_services:start_link(#{file=>File,vault=>?VAULT}),unlink(Pid),
    try Fun(File)
    after
        stop(ecai_flight_traffic),stop(ecai_external_services),
        restore(ecai,external_services,Old),file:del_dir_r(Dir)
    end.
stop(Name)->case whereis(Name) of undefined->ok;P->gen_server:stop(P) end.
restore(App,K,undefined)->application:unset_env(App,K);
restore(App,K,{ok,V})->application:set_env(App,K,V).
body()->{ok,S}=ecai_external_services:status(),#{<<"revision">>=>maps:get(revision,S),
    <<"config">>=>maps:get(config,S),<<"secret_action">>=><<"keep">>}.
change(B,Updates)->C=maps:get(<<"config">>,B),O=maps:get(<<"opensky">>,C),
    B#{<<"config">>=>C#{<<"opensky">>=>maps:merge(O,Updates)}}.
connected()->(change(body(),#{<<"enabled">>=>true,<<"license_confirmed">>=>true,
    <<"client_id">>=><<"test-client">>}))#{<<"secret_action">>=><<"replace">>,
    <<"client_secret">>=><<"test-secret-never-serialize-this">>}.
save(B)->ecai_external_services:update(B,?ACTOR).

defaults_are_disabled_test()->with_registry(fun(_)->
    ?assertEqual(disabled,maps:get(gate,ecai_external_services:flight_config())),
    {ok,S}=ecai_external_services:status(),?assertNot(maps:get(credential_configured,S)),
    ?assertEqual(0,maps:get(revision,S)) end).
vault_redaction_and_file_permissions_test()->with_registry(fun(File)->
    {ok,S}=save(connected()),?assert(maps:get(credential_configured,S)),
    {ok,Bytes}=file:read_file(File),Public=jsx:encode(S),
    ?assertEqual(nomatch,binary:match(Bytes,<<"test-secret-never-serialize-this">>)),
    ?assertEqual(nomatch,binary:match(Public,<<"test-secret-never-serialize-this">>)),
    ?assertEqual(nomatch,binary:match(Public,<<"credential_ref">>)),
    ?assertEqual({ok,{oauth2,<<"test-client">>,<<"test-secret-never-serialize-this">>}},
                 ecai_external_services:credentials(ecai_external_services:flight_config())),
    {ok,Info}=file:read_file_info(File),?assertEqual(8#600,Info#file_info.mode band 8#777)
    end).
blank_keep_preserves_reference_test()->with_registry(fun(_)->
    {ok,_}=save(connected()),Before=ecai_external_services:flight_config(),
    {ok,_}=save((body())#{<<"client_secret">>=><<>>}),After=ecai_external_services:flight_config(),
    ?assertEqual(maps:get(opensky,Before),maps:get(opensky,After)),
    ?assertNotEqual(maps:get(epoch,Before),maps:get(epoch,After)) end).
revision_conflict_has_no_side_effects_test()->with_registry(fun(_)->
    B=connected(),{ok,_}=save(B),Entries=?VAULT:entries(),
    ?assertEqual({error,stale_revision},save(B)),?assertEqual(Entries,?VAULT:entries()) end).
credential_identity_change_requires_replacement_test()->with_registry(fun(_)->
    {ok,_}=save(connected()),
    ?assertEqual({error,credential_identity_changed},save(change(body(),#{<<"client_id">>=><<"another-client">>}))) end).
unknown_url_and_reference_fields_rejected_test()->with_registry(fun(_)->
    ?assertEqual({error,unexpected_fields},save(change(body(),#{<<"url">>=><<"http://127.0.0.1/">>}))),
    ?assertEqual({error,unexpected_fields},save(change(body(),#{<<"credential_ref">>=><<"other-service/secret">>}))) end).
invalid_interval_rejected_test()->with_registry(fun(_)->
    ?assertEqual({error,invalid_poll_interval},save(change(body(),#{<<"poll_seconds">>=>1}))),
    ?assertEqual({error,invalid_poll_interval},save(change(body(),#{<<"poll_seconds">>=>true}))) end).
invalid_origin_rejected_test()->with_registry(fun(_)->
    B=body(),C=maps:get(<<"config">>,B),
    Bad=B#{<<"config">>=>C#{<<"flight_demo">>=>#{<<"public_origin">>=><<"https://dashboard.example/path">>}}},
    ?assertEqual({error,invalid_public_origin},save(Bad)) end).
vault_failure_keeps_current_revision_test()->with_registry(fun(File)->
    ?VAULT:fail(true),?assertEqual({error,credential_store_unavailable},save(connected())),
    {ok,S}=ecai_external_services:status(),?assertEqual(0,maps:get(revision,S)),
    ?assertEqual({error,enoent},file:read_file(File)) end).
persistence_failure_cleans_new_vault_reference_test()->with_registry(fun(File)->
    ok=filelib:ensure_dir(File),ok=file:make_dir(File),
    ?assertEqual({error,persistence_failed},save(connected())),
    ?assertEqual(#{},?VAULT:entries()),
    {ok,S}=ecai_external_services:status(),?assertEqual(0,maps:get(revision,S)) end).
permission_revocation_invalidates_credentials_test()->with_registry(fun(_)->
    {ok,_}=save(connected()),Old=ecai_external_services:flight_config(),
    {ok,_}=save(change(body(),#{<<"license_confirmed">>=>false})),
    ?assertEqual(license_required,maps:get(gate,ecai_external_services:flight_config())),
    ?assertEqual({error,configuration_changed},ecai_external_services:credentials(Old)) end).
explicit_clear_requires_disabled_oauth_test()->with_registry(fun(_)->
    {ok,_}=save(connected()),B=(body())#{<<"secret_action">>=><<"clear">>},
    ?assertEqual({error,credentials_required},save(B)),
    {ok,S}=save(change(B,#{<<"enabled">>=>false})),?assertNot(maps:get(credential_configured,S)),
    ?assertEqual(1,map_size(?VAULT:entries())) end).
restart_restores_revision_with_new_epoch_test()->with_registry(fun(File)->
    {ok,_}=save(connected()),Before=ecai_external_services:flight_config(),
    stop(ecai_external_services),
    ?assertEqual(configuration_unavailable,maps:get(gate,ecai_external_services:flight_config())),
    {ok,P}=ecai_external_services:start_link(#{file=>File,vault=>?VAULT}),unlink(P),
    After=ecai_external_services:flight_config(),?assertEqual(1,maps:get(revision,After)),
    ?assertNotEqual(maps:get(epoch,Before),maps:get(epoch,After)),
    ?assertEqual(enabled,maps:get(gate,After)) end).
anonymous_requires_explicit_mode_and_no_credential_test()->with_registry(fun(_)->
    B=change(body(),#{<<"enabled">>=>true,<<"license_confirmed">>=>true,
        <<"auth_mode">>=><<"anonymous">>,<<"poll_seconds">>=>900}),
    {ok,_}=save(B),?assertEqual({ok,anonymous},ecai_external_services:credentials(ecai_external_services:flight_config())) end).
status_format_redacts_messages_test()->
    S=ecai_external_services:format_status(#{state=>#{secret=><<"x">>},message=>{update,<<"secret">>},reason=>secret,log=>[secret]}),
    ?assertEqual(#{state=>redacted,message=>redacted,reason=>redacted,log=>[]},S).

%% Controlled worker exercises generation invalidation without ANY network.
reconfiguration_kills_worker_and_rejects_late_result_test()->with_registry(fun(_)->
    {ok,_}=save(connected()),Parent=self(),
    Fetch=fun(_Token,_Interval,_C)->Parent!{test_fetch,self()},receive finish->{ok,snapshot(),#{access=><<"old-token">>}} end end,
    {ok,P}=ecai_flight_traffic:start_link(#{fetch_fun=>Fetch}),unlink(P),
    Worker=receive {test_fetch,W}->W after 2000->error(no_worker) end,
    State=sys:get_state(ecai_flight_traffic),Ref=maps:get(ref,maps:get(worker,State)),Mon=monitor(process,Worker),
    {ok,_}=save(change(body(),#{<<"license_confirmed">>=>false})),
    receive {'DOWN',Mon,process,Worker,_}->ok after 2000->error(worker_not_cancelled) end,
    whereis(ecai_flight_traffic)!{traffic_result,Ref,{ok,snapshot(),#{access=><<"old-token">>}}},
    {ok,Public}=ecai_flight_traffic:snapshot(),?assertEqual(null,maps:get(<<"snapshot">>,Public)),
    ?assertEqual(<<"license_required">>,maps:get(<<"status">>,Public)),
    ?assertEqual(#{},maps:get(token,sys:get_state(ecai_flight_traffic))) end).
settings_saves_do_not_bypass_poll_cooldown_test()->with_registry(fun(_)->
    {ok,_}=save(connected()),Parent=self(),
    Fetch=fun(_,_,_)->Parent!test_fetch,{ok,snapshot(),#{}} end,
    {ok,P}=ecai_flight_traffic:start_link(#{fetch_fun=>Fetch}),unlink(P),
    receive test_fetch->ok after 2000->error(no_worker) end,
    Before=maps:get(not_before,sys:get_state(ecai_flight_traffic)),
    {ok,_}=save(body()),await_revision(2,100),
    After=maps:get(not_before,sys:get_state(ecai_flight_traffic)),?assert(After>=Before),
    receive test_fetch->error(cooldown_bypassed) after 60->ok end end).
snapshot()->Now=erlang:system_time(second),{ok,S}=ecai_flight_traffic_data:normalize(#{<<"time">>=>Now,<<"states">>=>[]},Now),S.
await_revision(_R,0)->error(reconfigure_timeout);
await_revision(R,N)->case ecai_flight_traffic:status() of
    {ok,#{applied_revision:=R,configuration_applied:=true}}->ok;
    _->timer:sleep(10),await_revision(R,N-1) end.
