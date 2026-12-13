-module(ecai_vuln_timeout_tests).
-include_lib("eunit/include/eunit.hrl").

%% Regression: a monitor started with a three-minute timeout used to keep
%% overriding the operator's newer ten-minute managed-connection timeout.
managed_audit_uses_connection_timeouts_test() ->
    CachedMonitorOpts = #{timeout => 180000, connect_timeout => 5000,
                          model => <<"legacy-model">>},
    AuditOpts = ecai_vuln_monitor:audit_options(CachedMonitorOpts,
        {ok, [#{id => <<"ollama_pro">>, timeout => 600000,
                connect_timeout => 12000}]}),
    ?assertEqual(false, maps:is_key(timeout, AuditOpts)),
    ?assertEqual(false, maps:is_key(connect_timeout, AuditOpts)),
    ?assertEqual(false, maps:is_key(model, AuditOpts)).

inherited_audit_keeps_monitor_limits_and_pin_test() ->
    Opts = #{timeout => 180000, connect_timeout => 5000,
             model => <<"legacy-model">>},
    ?assertEqual(Opts, ecai_vuln_monitor:audit_options(Opts, inherited)).

empty_managed_registry_does_not_restore_legacy_options_test() ->
    ?assertEqual(#{}, ecai_vuln_monitor:audit_options(
        #{timeout => 180000, connect_timeout => 5000,
          provider => ollama, model => <<"legacy-model">>}, {ok, []})).

timeout_fix_preserves_generation_options_and_receipt_identity_test() ->
    %% A timeout change must not evade an existing sent/uncertain receipt.
    %% Use the pool's actual fingerprint function, with the same selected
    %% model and prompt, to check this cross-module compatibility contract.
    OldOpts = #{timeout => 180000, connect_timeout => 5000,
                model => <<"legacy-model">>, temperature => 0.2,
                max_output_tokens => 512, format => <<"json">>},
    NewOpts = ecai_vuln_monitor:audit_options(OldOpts, {ok, []}),
    ?assertEqual(maps:with([temperature, max_output_tokens, format], OldOpts), NewOpts),
    Lease = #{provider => ollama, host => "ollama.com", port => 443,
              model => <<"selected-model">>,
              client_opts => #{timeout => 600000, connect_timeout => 12000}},
    Prompt = <<"Audit this fixture module.">>,
    ?assertEqual(
        ecai_ollama_pool:inference_request_id(json, audit, Prompt, Lease, OldOpts),
        ecai_ollama_pool:inference_request_id(json, audit, Prompt, Lease, NewOpts)
    ).
