-module(damage_ntfy_admin_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

%% These are real settings/broker/supervisor tests, not a model of persistence.
with_admin(Fun) ->
    [undefined = whereis(N) || N <- [damage_settings,damage_ntfy_sup,damage_ntfy_admin,damage_ntfy]],
    {ok,_} = application:ensure_all_started(crypto),
    Dir = filename:join("/tmp","damage-ntfy-admin-"++integer_to_list(erlang:unique_integer([positive,monotonic]))),
    ok = file:make_dir(Dir),
    Base = filename:join(Dir,"sys.config"), Overlay = filename:join(Dir,"damage.config"),
    Cache = filename:join(Dir,"messages.dets"),
    Props = [{enabled,false},{cache_file,Cache},{watched_processes,[]},
        {health_probes,[]},{supervisor_notifications,false}],
    Original = [{A,K,application:get_env(A,K)} || A <- damage_settings_schema:apps(),
        K <- lists:usort([maps:get(key,F) || F <- damage_settings_schema:fields(A)] ++
          case A of damage -> [settings_config_path,settings_overlay_path,settings_poll_interval_ms]; _ -> [] end)],
    Active = persistent_term:get({damage_ntfy_config,active},undefined),
    Os = [{N,os:getenv(N)} || N <- ["DAMAGE_CONFIG_FILE","DAMAGE_SETTINGS_OVERLAY"]],
    try
        [os:unsetenv(N) || {N,_} <- Os],
        ok = file:write_file(Base,io_lib:format("~tp.~n",[[{damage,[{ntfy,Props},{ae_fee_multiplier,3}]}]])),
        application:set_env(damage,settings_config_path,Base),
        application:set_env(damage,settings_overlay_path,Overlay),
        application:set_env(damage,settings_poll_interval_ms,60000),
        {ok,Settings} = damage_settings:start_link(), unlink(Settings),
        {ok,Sup} = damage_ntfy_sup:start_link(), unlink(Sup),
        Fun(Dir,Base,Overlay)
    after
        stop(damage_ntfy_sup), stop(damage_settings),
        case Active of
            undefined -> persistent_term:erase({damage_ntfy_config,active});
            _ -> persistent_term:put({damage_ntfy_config,active},Active)
        end,
        [restore(A,K,V) || {A,K,V} <- Original],
        [case V of false -> os:unsetenv(N); _ -> os:putenv(N,V) end || {N,V} <- Os],
        _ = file:del_dir_r(Dir)
    end.
stop(N) -> case whereis(N) of undefined -> ok; P -> gen_server:stop(P,normal,30000) end.
restore(A,K,undefined) -> application:unset_env(A,K);
restore(A,K,{ok,V}) -> application:set_env(A,K,V).
view() -> {ok,V} = damage_ntfy_admin:view(), V.
action(A) -> damage_ntfy_admin:action(A,maps:get(version,view())).
save(M) -> action(#{<<"action">> => <<"save">>,<<"changes">> => M}).
create() -> action(#{<<"action">> => <<"create_device">>,<<"subject">> => <<"phone">>,
    <<"read">> => [<<"damage-system">>],<<"write">> => [],<<"expires">> => 0}).
revoke(ID) -> action(#{<<"action">> => <<"revoke_device">>,<<"id">> => ID}).

configure_from_disabled_test() -> with_admin(fun(_,_,_) ->
    ?assertEqual(undefined,whereis(damage_ntfy)),
    ?assertEqual(false,maps:get(enabled,maps:get(runtime,view()))),
    ?assertMatch({ok,#{saved := true,applied := true}},save(#{<<"enabled">> => true,
        <<"public_url">> => <<"https://example.invalid/ntfy">>})),
    ?assertMatch(#{ready := true},damage_ntfy:status()),
    ?assertEqual(false,maps:get(pending_apply,view())),
    {ok,S} = damage_settings:status(),
    ?assertNot(lists:member(<<"damage.ntfy">>,maps:get(pending_restart,S))),
    ?assertEqual({ok,3},application:get_env(damage,ae_fee_multiplier))
end).

credential_persistence_and_revoke_test() -> with_admin(fun(_,Base,Overlay) ->
    {ok,OriginalBase} = file:read_file(Base), {ok,_} = save(#{<<"enabled">> => true}),
    {ok,#{device_token := T,device_id := ID,applied := true}} = create(),
    ?assertMatch({ok,_},damage_ntfy_auth:device(T,damage_ntfy_config:get())),
    ?assertEqual(nomatch,binary:match(jsx:encode(view()),T)),
    {ok,Raw} = file:read_file(Overlay),
    ?assertEqual(nomatch,binary:match(Raw,T)), ?assertEqual(nomatch,binary:match(Raw,<<"#{">>)),
    {ok,[Apps]} = file:consult(Overlay),
    P = proplists:get_value(ntfy,proplists:get_value(damage,Apps)),
    ?assert(is_list(P)), [D] = proplists:get_value(tokens,P), ?assert(is_list(D)),
    {ok,#file_info{mode=Mode}} = file:read_file_info(Overlay), ?assertEqual(8#600,Mode band 8#777),
    ?assertEqual({ok,OriginalBase},file:read_file(Base)),
    {ok,_,_,Broker} = damage_ntfy:subscribe([<<"damage-system">>],
        #{poll => false,since => none,filter => #{}},<<"phone">>),
    Mon = erlang:monitor(process,Broker),
    ?assertMatch({ok,#{applied := true}},revoke(ID)),
    receive {'DOWN',Mon,process,Broker,_} -> ok after 2000 -> error(old_broker_not_closed) end,
    ?assertEqual({error,unauthorized},damage_ntfy_auth:device(T,damage_ntfy_config:get()))
end).

retained_replay_and_new_process_test() -> with_admin(fun(_,_,_) ->
    {ok,_} = save(#{<<"enabled">> => true}),
    {ok,E} = damage_ntfy:publish(<<"test">>,#{message => <<"retained">>}),
    Old = whereis(damage_ntfy), {ok,_} = create(),
    ?assertNotEqual(Old,whereis(damage_ntfy)),
    {ok,undefined,Messages,_} = damage_ntfy:subscribe([<<"test">>],
        damage_ntfy_tests:options(all),<<"tester">>),
    ?assertEqual([E],Messages)
end).

version_conflict_is_non_mutating_test() -> with_admin(fun(_,_,Overlay) ->
    V = maps:get(version,view()), {ok,_} = create(), {ok,Raw} = file:read_file(Overlay),
    ?assertMatch({error,{conflict,_}},damage_ntfy_admin:action(
        #{<<"action">> => <<"save">>,<<"changes">> => #{<<"enabled">> => true}},V)),
    ?assertEqual({ok,Raw},file:read_file(Overlay))
end).

manual_settings_stay_pending_test() -> with_admin(fun(_,_,_) ->
    V = maps:get(version,view()),
    {ok,_} = damage_settings:ntfy_save(#{<<"action">> => <<"save">>,
        <<"changes">> => #{<<"enabled">> => true}},V),
    ?assertNot(damage_ntfy_config:enabled()), ?assertEqual(undefined,whereis(damage_ntfy)),
    ?assert(maps:get(pending_apply,view())),
    ?assertMatch({ok,#{applied := true}},action(#{<<"action">> => <<"apply">>})),
    ?assertMatch(#{ready := true},damage_ntfy:status())
end).

failed_activation_stays_closed_test() -> with_admin(fun(Dir,_,_) ->
    {ok,_} = save(#{<<"enabled">> => true}),
    {ok,#{device_id := ID}} = create(),
    %% A directory cannot be opened as a DETS file. Persistence still succeeds.
    ?assertMatch({ok,#{saved := true,applied := false}},
        save(#{<<"cache_file">> => list_to_binary(Dir)})),
    ?assertNot(damage_ntfy_config:enabled()),
    ?assertEqual(undefined,whereis(damage_ntfy)),
    ?assertMatch({ok,#{saved := true,applied := false}},revoke(ID)),
    ?assertEqual([],maps:get(tokens,damage_ntfy_config:desired())),
    ?assertMatch({ok,#{applied := true}},
        save(#{<<"cache_file">> => list_to_binary(filename:join(Dir,"messages.dets"))}))
end).

invalid_save_preserves_file_test() -> with_admin(fun(_,_,Overlay) ->
    {ok,_} = create(), {ok,Before} = file:read_file(Overlay),
    ?assertMatch({error,_},save(#{<<"max_messages">> => 0})),
    ?assertMatch({error,_},save(#{<<"health_probes">> => []})),
    ?assertEqual({ok,Before},file:read_file(Overlay))
end).

restart_loads_saved_proplists_test() -> with_admin(fun(_,_,_) ->
    {ok,_} = save(#{<<"enabled">> => true}),
    {ok,#{device_token := T}} = create(),
    stop(damage_ntfy_sup), stop(damage_settings),
    {ok,S} = damage_settings:start_link(), unlink(S),
    {ok,P} = damage_ntfy_sup:start_link(), unlink(P),
    ?assertMatch(#{ready := true},damage_ntfy:status()),
    ?assertMatch({ok,_},damage_ntfy_auth:device(T,damage_ntfy_config:get()))
end).

test_notification_scope_test() -> with_admin(fun(_,_,_) ->
    {ok,_} = save(#{<<"enabled">> => true}),
    ?assertMatch({ok,#{published := true}},action(#{<<"action">> => <<"test">>,<<"topic">> => <<"damage-system">>})),
    ?assertEqual({error,unknown_notification_topic},action(#{<<"action">> => <<"test">>,<<"topic">> => <<"unconfigured">>}))
end).

stale_http_authority_cannot_cross_apply_test() -> with_admin(fun(_,_,_) ->
    {ok,_} = save(#{<<"enabled">> => true}), Old = whereis(damage_ntfy),
    {ok,_} = create(), New = whereis(damage_ntfy),
    ?assertNotEqual(Old,New),
    ?assertEqual({error,unavailable},damage_ntfy:publish(<<"test">>,#{message => <<"old">>},Old)),
    ?assertEqual({error,unavailable},damage_ntfy:subscribe([<<"test">>],
        damage_ntfy_tests:options(all),<<"old-reader">>,Old)),
    ?assertMatch({ok,_},damage_ntfy:publish(<<"test">>,#{message => <<"new">>},New)),
    %% An upgrade delayed across a credential change must close, not replay.
    St = #{topics => [<<"test">>], options => damage_ntfy_tests:options(all),
        subject => <<"old-reader">>,broker_pid => Old},
    ?assertMatch({reply,{close,1011,_},_},damage_ntfy_http:websocket_init(St))
end).

disable_keeps_administration_available_test() -> with_admin(fun(_,_,_) ->
    {ok,_} = save(#{<<"enabled">> => true}),
    ?assertMatch({ok,#{applied := true}},save(#{<<"enabled">> => false})),
    ?assertEqual(undefined,whereis(damage_ntfy)),
    ?assert(is_pid(whereis(damage_ntfy_admin))),
    ?assertMatch({error,disabled},damage_ntfy:publish(<<"test">>,#{message => <<"no">>})),
    ?assertEqual(false,maps:get(enabled,maps:get(runtime,view())))
end).


unicode_label_round_trip_test() -> with_admin(fun(_,_,Overlay) ->
    Label = unicode:characters_to_binary([16#1F4F1,32,16#65E5,16#672C]),
    ?assertMatch({ok,#{saved := true}},action(#{<<"action">> => <<"create_device">>,
        <<"subject">> => Label,<<"read">> => [<<"damage-system">>]})),
    [Device] = maps:get(devices,view()), ?assertEqual(Label,maps:get(subject,Device)),
    {ok,[Apps]} = file:consult(Overlay),
    [Saved] = proplists:get_value(tokens,proplists:get_value(ntfy,proplists:get_value(damage,Apps))),
    ?assertEqual(Label,proplists:get_value(subject,Saved))
end).
