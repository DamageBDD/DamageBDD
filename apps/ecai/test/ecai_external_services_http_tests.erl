-module(ecai_external_services_http_tests).
-include_lib("eunit/include/eunit.hrl").
%% Tests the resolved-principal boundary. Actual Cowboy/OAuth integration needs
%% the complete application; no stub replaces authentication in production.
node_admin_policy_test()->
    Keys=[{damage,node_admins},{ecai,external_services_admin_accounts},{ecai,external_services_admin_enabled}],
    Old=[{A,K,application:get_env(A,K)}||{A,K}<-Keys],
    Admin = <<"test-node-admin">>,
    Auth=#{authenticated=>true,node_admin=>true,public_key=>Admin,auth_mode=>custodial},
    try
        application:set_env(damage,node_admins,[Admin]),
        application:set_env(ecai,external_services_admin_accounts,[]),
        application:set_env(ecai,external_services_admin_enabled,true),
        ?assertEqual({ok,Admin},ecai_external_services_http:authorize(Auth)),
        ?assertMatch({error,403,_},ecai_external_services_http:authorize(Auth#{auth_mode=>wallet})),
        ?assertMatch({error,403,_},ecai_external_services_http:authorize(Auth#{public_key=><<"other">>})),
        ?assertMatch({error,403,_},ecai_external_services_http:authorize(Auth#{node_admin=>false})),
        application:set_env(ecai,external_services_admin_accounts,[<<"other">>]),
        ?assertMatch({error,403,_},ecai_external_services_http:authorize(Auth)),
        application:set_env(ecai,external_services_admin_enabled,false),
        ?assertEqual({error,403,external_services_admin_disabled},ecai_external_services_http:authorize(Auth))
    after [case V of undefined->application:unset_env(A,K);{ok,X}->application:set_env(A,K,X) end||{A,K,V}<-Old] end.
