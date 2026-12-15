-module(damage_tls_native_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

invalid_origin_test_() ->
    [?_assertMatch({error, _}, damage_tls_scope:parse_target(U)) || U <- [
        <<>>, <<"http://example.com">>, <<"https://example.com/path">>,
        <<"https://user:password@example.com">>, <<"https://example.com?">>,
        <<"https://example.com#">>, <<"https://example.com:0">>,
        <<"https://example.com:65536">>, <<"https://example.com.">>,
        <<"https://example.com\\evil">>, <<"https://example.com\n">>,
        <<"https://127.1">>, <<"https://2130706433">>, <<"https://0x7f000001">>,
        <<"https://0177.0.0.1">>, <<"https://[fe80::1%25eth0]">>,
        <<"https://*.example.com">>, <<"https://-bad.example">>,
        <<"https://example..com">>, <<"https://">>]].

canonical_origin_test() ->
    {ok, T} = damage_tls_scope:parse_target(<<"HTTPS://EXAMPLE.COM:443/">>),
    ?assertEqual(<<"https://example.com">>, maps:get(origin, T)).
non_default_port_test() ->
    {ok, T} = damage_tls_scope:parse_target(<<"https://example.com:8443/">>),
    ?assertEqual(<<"https://example.com:8443">>, maps:get(origin, T)).
canonical_ipv6_test() ->
    {ok, T} = damage_tls_scope:parse_target(<<"https://[2001:4860:4860:0:0:0:0:8888]">>),
    ?assertEqual(<<"https://[2001:4860:4860::8888]">>, maps:get(origin, T)).

non_public_addresses_test_() ->
    [?_assertNot(damage_tls_scope:public_address(parse_ip(S))) || S <- [
        "0.0.0.0", "10.1.2.3", "100.64.0.1", "127.0.0.1", "169.254.169.254",
        "172.16.0.1", "172.31.255.255", "192.0.0.1", "192.0.2.1", "192.88.99.1",
        "192.168.1.1", "198.18.0.1", "198.19.255.255", "198.51.100.1", "203.0.113.1",
        "224.0.0.1", "240.0.0.1", "255.255.255.255", "::", "::1", "::ffff:8.8.8.8",
        "64:ff9b::808:808", "2001::1", "2001:db8::1", "2002:0808:0808::1",
        "3fff::1", "fc00::1", "fe80::1", "ff02::1"]].
public_addresses_test_() ->
    [?_assert(damage_tls_scope:public_address(parse_ip(S))) || S <-
        ["8.8.8.8", "1.1.1.1", "172.32.0.1", "2001:4860:4860::8888", "2606:4700:4700::1111"]].
invalid_ip_tuple_test_() ->
    [?_assertNot(damage_tls_scope:public_address(IP)) || IP <-
        [{256,1,1,1}, {-1,0,0,0}, {1,2,3}, {0,0,0,0,0,0,0,65536}, <<"8.8.8.8">>]].
mixed_dns_answer_rejected_test() ->
    ?assertEqual({error, non_public_or_excessive_dns_answers},
        damage_tls_scope:validate_addresses([{8,8,8,8},{127,0,0,1}])).
dns_pin_prefers_v4_test() ->
    A = {8,8,8,8}, B = parse_ip("2606:4700:4700::1111"),
    ?assertEqual({ok, A, [A,B]}, damage_tls_scope:validate_addresses([B,A,A])).
dns_count_limit_test() ->
    ?assertMatch({error, _}, damage_tls_scope:validate_addresses([{8,8,8,N} || N <- lists:seq(1,33)])).
private_literal_rejected_without_dns_test() ->
    {ok, T} = damage_tls_scope:parse_target("https://127.0.0.1"),
    ?assertMatch({error, _}, damage_tls_scope:resolve(T)).

allowlist_is_exact_test() ->
    with_env(proxy, none, fun() ->
        S = operator_settings(),
        ?assertMatch({ok, _, _}, damage_tls_scope:prepare("https://fixture.example", S)),
        ?assertEqual({error, origin_not_authorized}, damage_tls_scope:prepare("https://fixture.example.evil.test", S)),
        ?assertEqual({error, origin_not_authorized}, damage_tls_scope:prepare("https://fixture.example:8443", S))
    end).
authorization_reference_required_test() ->
    ?assertMatch({error, authorization_reference_required},
        damage_tls_scope:prepare("https://fixture.example", set_setting(authorization_ref, <<" ">>, operator_settings()))).
proxy_config_fails_before_collection_test() ->
    with_env(proxy, {socks5, "127.0.0.1", 9050}, fun() ->
        ?assertEqual({error, tls_proxy_transport_not_supported},
            damage_tls_scope:prepare("https://fixture.example", operator_settings()))
    end).
unsafe_limits_test_() ->
    [?_assertMatch({error, _}, damage_tls_scope:prepare("https://fixture.example",
        set_setting(K, V, operator_settings()))) || {K,V} <-
        [{cooldown_seconds,0}, {cooldown_seconds,299}, {handshake_timeout_seconds,11},
         {expiry_warning_days,91}, {probe_hybrid,1}, {lock_dir,"relative"}]].
feature_cannot_inject_transport_test() ->
    with_env(proxy, none, fun() ->
        {ok, _, S} = damage_tls_scope:prepare("https://fixture.example",
            [{ssl_opts, [{verify, verify_none}]},
             {resolver, fun() -> [{127,0,0,1}] end}, {allow_private, true} | operator_settings()]),
        ?assertNot(proplists:is_defined(ssl_opts, S)),
        ?assertNot(proplists:is_defined(resolver, S)), ?assertNot(proplists:is_defined(allow_private, S))
    end).


%% Configuration is proplist-only, including internal sanitized settings.
configuration_proplist_test() ->
    with_env(proxy, none, fun() ->
        {ok, _, S} = damage_tls_scope:prepare("https://fixture.example", operator_settings()),
        ?assert(is_list(S)),
        ?assertEqual(ok, damage_tls_scope:validate_settings(S)),
        ?assertEqual(600, proplists:get_value(cooldown_seconds, S)),
        ?assertEqual(3, proplists:get_value(handshake_timeout_seconds, S)),
        ?assertEqual(<<"local-fixtures-only">>, proplists:get_value(authorization_ref, S))
    end).

configuration_defaults_test() ->
    with_env(proxy, none, fun() ->
        Minimal = [{K,V} || {K,V} <- operator_settings(),
            lists:member(K, [enabled, allowed_origins, authorization_ref, lock_dir])],
        {ok, _, S} = damage_tls_scope:prepare("https://fixture.example", Minimal),
        ?assertEqual(8, proplists:get_value(handshake_timeout_seconds, S)),
        ?assertEqual(600, proplists:get_value(cooldown_seconds, S)),
        ?assertEqual(14, proplists:get_value(expiry_warning_days, S)),
        ?assertEqual(true, proplists:get_value(probe_hybrid, S)),
        ?assertEqual(false, proplists:get_value(check_legacy, S)),
        ?assertEqual(false, proplists:get_value(require_ocsp_staple, S))
    end).

configuration_map_rejected_test() ->
    ?assertEqual({error, tls_posture_configuration_must_be_proplist},
        damage_tls_scope:prepare("https://fixture.example", maps:from_list(operator_settings()))).

configuration_malformed_rejected_test_() ->
    [?_assertEqual({error, tls_posture_configuration_must_be_proplist},
        damage_tls_scope:validate_settings(S)) || S <- [
        #{}, undefined, true, [enabled], [{enabled}], [{enabled,true,extra}],
        [{<<"enabled">>,true}], [{enabled,true}|bad_tail], "enabled"]].

configuration_duplicates_rejected_test_() ->
    [?_assertEqual({error, {duplicate_tls_posture_setting, enabled}},
        damage_tls_scope:validate_settings(S)) || S <- [
        [{enabled,false},{enabled,true}], [{enabled,true},{enabled,false}],
        [{enabled,true},{enabled,true}]]].

configuration_nested_maps_rejected_test_() ->
    [?_assertEqual({error, {tls_posture_configuration_contains_map, extra}},
        damage_tls_scope:validate_settings([{extra,V}])) || V <- [
        #{}, [#{}], {nested,#{}}, [{nested,[#{flag=>true}]}]]].

configuration_enabled_must_be_boolean_test() ->
    ?assertEqual({error, {invalid_switch, enabled}},
        damage_tls_scope:validate_settings([{enabled,1}])).

scan_reads_proplist_before_scope_test() ->
    with_env(tls_posture, operator_settings(), fun() ->
        ?assertEqual({error, origin_not_authorized},
            damage_tls_posture:scan("https://not-authorized.example"))
    end).

scan_disabled_configuration_test_() ->
    [?_test(with_env(tls_posture, S, fun() ->
        ?assertEqual({error, tls_posture_disabled},
            damage_tls_posture:scan("https://fixture.example"))
    end)) || S <- [[], [{enabled,false}]]].

scan_rejects_map_not_silently_disabled_test() ->
    with_env(tls_posture, maps:from_list(operator_settings()), fun() ->
        ?assertEqual({error, tls_posture_configuration_must_be_proplist},
            damage_tls_posture:scan("https://fixture.example"))
    end).

scan_rejects_duplicate_before_io_test() ->
    with_env(tls_posture, [{enabled,false}|operator_settings()], fun() ->
        ?assertEqual({error, {duplicate_tls_posture_setting, enabled}},
            damage_tls_posture:scan("https://fixture.example"))
    end).

proplist_ca_bundle_test() ->
    ?assertEqual({ok, trusted(), <<"operator_ca_file">>},
        damage_tls_probe:load_trust([{ca_file,fixture("ca.pem")}])).

proplist_missing_ca_does_not_fall_back_test() ->
    ?assertEqual({error, tls_ca_file_unavailable},
        damage_tls_probe:load_trust([{ca_file,fixture("no-such-ca.pem")}])).

configuration_example_is_proplist_test() ->
    Example = filename:join([filename:dirname(?FILE), "..", "..", "..",
                             "config", "tls_posture.config.example"]),
    {ok, [{tls_posture, Settings}]} = file:consult(Example),
    ?assertEqual(ok, damage_tls_scope:validate_settings(Settings)),
    ?assertEqual(false, proplists:get_value(enabled, Settings)).

wildcard_rules_test_() ->
    [?_assertEqual(Wanted, damage_tls_certificate:dns_matches(H,P)) || {H,P,Wanted} <- [
        {"www.fixture.example","*.fixture.example",true},
        {"WWW.FIXTURE.EXAMPLE","*.fixture.example",true},
        {"a.b.fixture.example","*.fixture.example",false},
        {"fixture.example","*.fixture.example",false},
        {"www.com","*.com",false},
        {"www.fixture.example","w*.fixture.example",false},
        {"xn--abc.fixture.example","*.fixture.example",false},
        {"www.fixture.example","www.fixture.example",true}]].
valid_certificate_inventory_test() ->
    {ok,I,C} = inventory("valid"),
    ?assertEqual(2048, maps:get(<<"bits">>, maps:get(<<"public_key">>, I))),
    lists:foreach(fun(K) -> ?assertEqual(<<"pass">>, status(C,K)) end,
        [<<"certificate_san_identity">>, <<"certificate_valid_now">>,
         <<"certificate_public_key_strength">>, <<"certificate_signature_strength">>, <<"certificate_not_ca">>]),
    ?assertEqual(<<"fail">>, status(C,<<"certificate_key_pq_inventory">>)).
certificate_policy_cases_test_() ->
    [?_test(begin {ok,_,C} = inventory(Name), ?assertEqual(Want,status(C,Key)) end)
     || {Name,Key,Want} <- [
       {"expired",<<"certificate_valid_now">>,<<"fail">>},
       {"future",<<"certificate_valid_now">>,<<"fail">>},
       {"cn_only",<<"certificate_san_identity">>,<<"fail">>},
       {"ca_leaf",<<"certificate_not_ca">>,<<"fail">>},
       {"weak",<<"certificate_public_key_strength">>,<<"fail">>},
       {"ecdsa",<<"certificate_public_key_strength">>,<<"pass">>},
       {"ed25519",<<"certificate_public_key_strength">>,<<"pass">>}]].
expiry_margin_boundary_test() ->
    End = damage_tls_certificate:timestamp({generalTime,"20500101000000Z"}),
    {ok,_,C0} = damage_tls_certificate:inventory(der("valid"),target(),End-14*86400,14),
    {ok,_,C1} = damage_tls_certificate:inventory(der("valid"),target(),End-14*86400+1,14),
    ?assertEqual(<<"pass">>,status(C0,<<"certificate_expiry_margin">>)),
    ?assertEqual(<<"fail">>,status(C1,<<"certificate_expiry_margin">>)).
raw_ip_identity_test() ->
    {ok,T} = damage_tls_scope:parse_target("https://127.0.0.1"),
    ?assert(damage_tls_certificate:san_identity(der("valid"),T)),
    ?assertNot(damage_tls_certificate:san_identity(der("cn_only"),T)).
must_staple_inventory_test() ->
    {ok,I,_} = inventory("must_staple"), ?assertEqual(true,maps:get(<<"must_staple">>,I)).
unsupported_mandatory_tls_feature_not_pass_test() ->
    Cert0=public_key:pkix_decode_cert(der("valid"),otp),
    TBS0=Cert0#'OTPCertificate'.tbsCertificate,
    Features=#'Extension'{extnID={1,3,6,1,5,5,7,1,24},critical=false,
                          extnValue= <<16#30,3,2,1,17>>},
    TBS=TBS0#'OTPTBSCertificate'{extensions=[Features|TBS0#'OTPTBSCertificate'.extensions]},
    %% Inventory-only mutation: not a signed certificate or handshake fixture.
    DER=public_key:pkix_encode('OTPCertificate',Cert0#'OTPCertificate'{tbsCertificate=TBS},otp),
    {ok,I,C}=damage_tls_certificate:inventory(DER,target(),now_fixed(),14),
    ?assertEqual(true,maps:get(<<"must_staple">>,I)),
    ?assertEqual(<<"unknown">>,status(C,<<"certificate_tls_feature_policy">>)).
sct_count_is_inventory_not_ct_pass_test() ->
    {ok,I,_}=inventory("scts"),
    ?assertEqual(2,maps:get(<<"embedded_sct_count">>,I)),
    R=report([attempt("scts")]),
    ?assertEqual(<<"not_tested">>,status(maps:get(<<"checks">>,R),<<"certificate_transparency_policy">>)).
malformed_der_test() ->
    ?assertMatch({error,_},damage_tls_certificate:inventory(<<1,2,3>>,target(),now_fixed(),14)).
certificate_limit_test() ->
    ?assertEqual({error,certificate_size_limit},
        damage_tls_certificate:inventory(binary:copy(<<0>>,65537),target(),now_fixed(),14)).
sha1_is_not_strong_test() ->
    ?assertEqual({fail,<<"sha1">>},damage_tls_certificate:signature_strength(
        #'SignatureAlgorithm'{algorithm={1,2,840,113549,1,1,5},parameters='NULL'})).
pss_unknown_parameters_not_pass_test() ->
    ?assertEqual({unknown,null},damage_tls_certificate:signature_strength(
        #'SignatureAlgorithm'{algorithm={1,2,840,113549,1,1,10},parameters=unsupported})).
pq_oid_inventory_only_test() ->
    ?assert(damage_tls_certificate:pq_oid({2,16,840,1,101,3,4,3,17})),
    ?assertNot(damage_tls_certificate:pq_oid({1,2,840,113549,1,1,1})).
time_boundary_test() ->
    ?assertEqual(damage_tls_certificate:timestamp({generalTime,"20491231235959Z"}),
                 damage_tls_certificate:timestamp({utcTime,"491231235959Z"})),
    ?assertEqual(damage_tls_certificate:timestamp({generalTime,"19500101000000Z"}),
                 damage_tls_certificate:timestamp({utcTime,"500101000000Z"})).

hybrid_requires_runtime_kem_test() ->
    ?assertEqual([], damage_tls_probe:hybrid_groups([x25519mlkem768], [])),
    ?assertEqual([], damage_tls_probe:hybrid_groups([x25519], [mlkem768])),
    ?assertEqual([x25519mlkem768],damage_tls_probe:hybrid_groups([x25519mlkem768],[mlkem768])).
strict_options_test() ->
    Table=ets:new(options_test,[public]),
    try
        {ok,Opts,_} = damage_tls_probe:options(target(),settings(),baseline,caps(),Table),
        ?assertEqual(verify_peer,proplists:get_value(verify,Opts)),
        ?assertEqual(false,proplists:get_value(active,Opts)),
        ?assertEqual(false,proplists:get_value(keep_secrets,Opts)),
        ?assertEqual(disabled,proplists:get_value(session_tickets,Opts)),
        ?assertEqual(false,proplists:get_value(reuse_sessions,Opts)),
        ?assertEqual(false,proplists:get_value(crl_check,Opts)),
        ?assertEqual("fixture.example",proplists:get_value(server_name_indication,Opts))
    after ets:delete(Table) end.
no_capability_no_socket_test() ->
    A=damage_tls_probe:observe(target(),{127,0,0,1},settings(),hybrid_only,
                              (caps())#{hybrids=>[]},[]),
    ?assertEqual(false,maps:get(socket_attempted,A)),
    ?assertEqual(local_capability_unavailable,maps:get(outcome,A)).
verify_callback_never_overrides_bad_cert_test() ->
    Table=ets:new(verify_test,[public]),
    try
        Cert=public_key:pkix_decode_cert(der("valid"),otp),
        ?assertMatch({fail,_},damage_tls_probe:verify(Cert,{bad_cert,unknown_ca},
            #{table=>Table,target=>target(),count=>0}))
    after ets:delete(Table) end.
verify_callback_checks_ip_sans_test() ->
    Table=ets:new(verify_ip_test,[public]),
    try
        Cert=public_key:pkix_decode_cert(der("cn_only"),otp),
        {ok,T}=damage_tls_scope:parse_target("https://127.0.0.1"),
        ?assertMatch({fail,_},damage_tls_probe:verify(Cert,valid_peer,
            #{table=>Table,target=>T,count=>0}))
    after ets:delete(Table) end.
local_alert_not_server_rejection_test() ->
    ?assertEqual(inconclusive,damage_tls_probe:outcome(
        {tls_alert,{protocol_version,"TLS client: generated CLIENT ALERT: Fatal - Protocol Version"}},null)).
received_alert_is_rejection_observation_test() ->
    ?assertEqual(protocol_version_alert,damage_tls_probe:outcome(
        {tls_alert,{protocol_version,"TLS client: received SERVER ALERT: Fatal - Protocol Version"}},null)).
timeout_never_secure_test() -> ?assertEqual(timeout,damage_tls_probe:outcome(timeout,null)).

advertised_group_not_a_pq_pass_test() ->
    R=report([attempt("valid")]),
    ?assertEqual(<<"unknown">>,status(maps:get(<<"checks">>,R),<<"hybrid_mlkem_key_exchange">>)).
hybrid_evidence_pass_test() ->
    R=report([attempt("valid"),hybrid_attempt("valid")]),
    ?assertEqual(ok,damage_tls_posture:check_result(R,<<"hybrid_mlkem_key_exchange">>)).
unknown_quantum_group_not_pass_test() ->
    A=(hybrid_attempt("valid"))#{offered_groups=>[<<"ExperimentalKyber768">>]},
    ?assertMatch({error,_},damage_tls_posture:check_result(report([attempt("valid"),A]),<<"hybrid_mlkem_key_exchange">>)).
second_handshake_bad_certificate_not_pass_test() ->
    R=report([attempt("valid"),hybrid_attempt("weak")]),
    ?assertMatch({error,_},damage_tls_posture:check_result(R,<<"hybrid_mlkem_key_exchange">>)).
second_handshake_cn_only_not_pass_test() ->
    R=report([attempt("valid"),hybrid_attempt("cn_only")]),
    ?assertMatch({error,_},damage_tls_posture:check_result(R,<<"hybrid_mlkem_key_exchange">>)).
unauthenticated_hybrid_not_pass_test() ->
    A=(hybrid_attempt("valid"))#{authenticated=>false},
    ?assertMatch({error,_},damage_tls_posture:check_result(report([attempt("valid"),A]),<<"hybrid_mlkem_key_exchange">>)).
tls12_compression_unknown_not_pass_test() ->
    A=(attempt("valid"))#{protocol=>'tlsv1.2',compression=>null},
    R=report([A]),
    ?assertEqual(<<"unknown">>,status(maps:get(<<"checks">>,R),<<"tls_compression_disabled">>)),
    ?assertMatch({error,_},damage_tls_posture:policy_result(R,<<"web_baseline">>)).
no_must_staple_false_assurance_test() ->
    R=report([attempt("must_staple")]),
    ?assertEqual(<<"unknown">>,status(maps:get(<<"checks">>,R),<<"must_staple">>)),
    ?assertMatch({error,_},damage_tls_posture:policy_result(R,<<"web_baseline">>)).
wire_chain_not_invented_test() ->
    I=maps:get(<<"inventory">>,report([attempt("valid")])),
    ?assertEqual([],maps:get(<<"presented_chain">>,I)),
    ?assertEqual(false,maps:get(<<"presented_chain_complete">>,I)).
public_attempt_excludes_secrets_test() ->
    A=(attempt("valid"))#{master_secret=><<"NEVER-EXPOSE">>,session_data=><<"TICKET">>},
    P=damage_tls_report:public_attempt(A),
    ?assertNot(maps:is_key(<<"master_secret">>,P)),
    ?assertNot(maps:is_key(<<"leaf">>,P)),
    ?assertNot(maps:is_key(<<"certificates">>,P)).
report_json_roundtrip_test() ->
    %% OTP 27+ built-in JSON exercises the schema without a standalone JSX dep.
    R=report([attempt("valid")]),
    ?assertEqual(R,json:decode(iolist_to_binary(json:encode(R)))) .

%% All integration traffic is loopback. No public target is contacted.
loopback_tls_test_() ->
    [{Name,{timeout,15,Fun}} || {Name,Fun} <- [
        {"TLS 1.3 verified; no application bytes", fun() -> loop_success('tlsv1.3') end},
        {"TLS 1.2 verified", fun() -> loop_success('tlsv1.2') end},
        {"IP SAN identity with SNI disabled", fun() ->
            {ok,T}=damage_tls_scope:parse_target("https://127.0.0.1"),
            with_server("valid",['tlsv1.3'],[],fun(Port) ->
                A=damage_tls_probe:observe(T#{port=>Port},{127,0,0,1},settings(),baseline,
                                          damage_tls_probe:capabilities(),trusted()),
                ?assertEqual(true,maps:get(authenticated,A))
            end)
        end},
        {"IP identity rejects CN-only certificate", fun() ->
            {ok,T}=damage_tls_scope:parse_target("https://127.0.0.1"),
            loop_failure("cn_only",T,trusted(),false)
        end},
        {"Hostname mismatch",fun() -> loop_failure("valid",wrong_target(),trusted(),false) end},
        {"No common-name fallback",fun() -> loop_failure("cn_only",target(),trusted(),false) end},
        {"Expired certificate",fun() -> loop_failure("expired",target(),trusted(),false) end},
        {"Untrusted certificate",fun() -> loop_failure("valid",target(),[{cacerts,[]}],false) end},
        {"Required missing OCSP staple",fun() -> loop_failure("valid",target(),trusted(),true) end}
    ]].

socket_owner_death_closes_stalled_handshake_test_() ->
    {timeout,12,fun() ->
        {ok,_}=application:ensure_all_started(ssl),
        {ok,L}=gen_tcp:listen(0,[binary,{active,false},{ip,{127,0,0,1}}]),
        {ok,{_,Port}}=inet:sockname(L),Parent=self(),Ref=make_ref(),
        {Server,SM}=spawn_monitor(fun() ->
            {ok,S}=gen_tcp:accept(L,3000),
            try
                %% TCP reads are not TLS record boundaries. Consume the whole
                %% initial ClientHello before killing its owner; otherwise a
                %% partial ClientHello can be mistaken for shutdown traffic.
                case recv_client_hello(S, deadline(3000)) of
                    ok ->
                        Parent!{Ref,accepted},
                        Parent!{Ref,await_socket_close(S,3000)};
                    Error -> Parent!{Ref,Error}
                end
            after gen_tcp:close(S) end
        end),
        {Worker,WM}=spawn_monitor(fun() ->
            damage_tls_probe:observe((target())#{port=>Port},{127,0,0,1},
                set_setting(handshake_timeout_seconds, 10, settings()),baseline,
                damage_tls_probe:capabilities(),trusted())
        end),
        try
            receive
                {Ref,accepted}->ok;
                {Ref,HelloError}->error({client_hello_failed,HelloError})
            after 4000->error(no_client_hello) end,
            exit(Worker,kill),
            receive {'DOWN',WM,process,Worker,killed}->ok after 1000->error(worker_not_dead) end,
            %% An alert is not closure. Only EOF after bounded, permitted TLS
            %% control records succeeds; timeout/application bytes still fail.
            receive {Ref,Result}->?assertEqual(ok,Result)
            after 4000->error(orphaned_tls_socket) end
        after
            gen_tcp:close(L),exit(Worker,kill),exit(Server,kill),
            erlang:demonitor(WM,[flush]),erlang:demonitor(SM,[flush])
        end
    end}.

%% Test-only raw TCP helpers; none of these weaken collector verification.
deadline(Timeout) -> erlang:monotonic_time(millisecond) + Timeout.

recv_client_hello(Socket, Deadline) ->
    case recv_exact(Socket, 5, Deadline, []) of
        {ok, <<22,3,Minor,Length:16>>} when Minor >= 1, Minor =< 3,
                                          Length >= 4, Length =< 16384 ->
            case recv_exact(Socket, Length, Deadline, []) of
                {ok, <<1,HelloLength:24,_Hello:HelloLength/binary>>} -> ok;
                {ok, _} -> {error, invalid_client_hello};
                Error -> Error
            end;
        {ok, _} -> {error, invalid_client_hello_record};
        Error -> Error
    end.

recv_exact(_Socket, 0, _Deadline, Acc) ->
    {ok, iolist_to_binary(lists:reverse(Acc))};
recv_exact(Socket, Need, Deadline, Acc) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Remaining when Remaining > 0 ->
            case gen_tcp:recv(Socket, Need, Remaining) of
                {ok, Data} when byte_size(Data) > 0, byte_size(Data) =< Need ->
                    recv_exact(Socket, Need-byte_size(Data), Deadline, [Data|Acc]);
                {ok, _} -> {error, invalid_tcp_read};
                Error -> Error
            end;
        _ -> {error, timeout}
    end.

await_socket_close(Socket, Timeout) ->
    await_socket_close(Socket, deadline(Timeout), 1024, []).

await_socket_close(Socket, Deadline, Budget, Acc) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Remaining when Remaining > 0 ->
            case gen_tcp:recv(Socket, 0, Remaining) of
                {ok, Data} when byte_size(Data) > 0, byte_size(Data) =< Budget ->
                    await_socket_close(Socket, Deadline, Budget-byte_size(Data), [Data|Acc]);
                {ok, _} -> {error, shutdown_byte_limit};
                {error, closed} ->
                    case valid_shutdown_records(iolist_to_binary(lists:reverse(Acc))) of
                        true -> ok;
                        false -> {error, unexpected_shutdown_data}
                    end;
                Error -> Error
            end;
        _ -> {error, timeout}
    end.

%% Allow only warning close_notify/user_canceled and the TLS 1.3 compatibility
%% CCS that may already be queued after ClientHello. Reject partial records,
%% application data, other alerts and arbitrary bytes, even when followed by EOF.
valid_shutdown_records(<<>>) -> true;
valid_shutdown_records(<<21,3,Minor,0,2,1,Description,Rest/binary>>) when
    Minor >= 1, Minor =< 3, (Description =:= 0 orelse Description =:= 90) ->
    valid_shutdown_records(Rest);
valid_shutdown_records(<<20,3,3,0,1,1,Rest/binary>>) ->
    valid_shutdown_records(Rest);
valid_shutdown_records(_) -> false.

shutdown_record_validation_test_() ->
    [?_assertEqual(Expected, valid_shutdown_records(Data)) || {Expected,Data} <- [
        {true,<<>>},
        {true,<<21,3,3,0,2,1,90>>},
        {true,<<21,3,3,0,2,1,0>>},
        {true,<<21,3,1,0,2,1,90>>},
        {true,<<20,3,3,0,1,1,21,3,3,0,2,1,90,21,3,3,0,2,1,0>>},
        {false,<<21,3,3,0,2,1>>},
        {false,<<21,3,3,0,2,1,90,0>>},
        {false,<<21,3,3,0,2,2,40>>},
        {false,<<23,3,3,0,1,0>>},
        {false,<<20,3,3,0,1,0>>},
        {false,<<"unexpected application bytes">>}]].

shutdown_eof_required_test() ->
    with_raw_pair(fun(Sender, Receiver) ->
        ok=gen_tcp:send(Sender, <<21,3,3,0,2,1,90>>),
        %% Receiving the exact reported alert must NOT make this test pass
        %% while the peer is still open.
        ?assertEqual({error,timeout}, await_socket_close(Receiver,100))
    end).

shutdown_alert_then_eof_test() ->
    with_raw_pair(fun(Sender, Receiver) ->
        ok=gen_tcp:send(Sender, <<21,3,3,0,2,1,90>>),
        ok=gen_tcp:close(Sender),
        ?assertEqual(ok, await_socket_close(Receiver,1000))
    end).

shutdown_immediate_eof_test() ->
    with_raw_pair(fun(Sender, Receiver) ->
        ok=gen_tcp:close(Sender),
        ?assertEqual(ok, await_socket_close(Receiver,1000))
    end).

shutdown_application_data_rejected_test() ->
    with_raw_pair(fun(Sender, Receiver) ->
        ok=gen_tcp:send(Sender, <<23,3,3,0,1,0>>),
        ok=gen_tcp:close(Sender),
        ?assertEqual({error,unexpected_shutdown_data}, await_socket_close(Receiver,1000))
    end).

shutdown_byte_limit_test() ->
    with_raw_pair(fun(Sender, Receiver) ->
        ok=gen_tcp:send(Sender, binary:copy(<<21,3,3,0,2,1,90>>,147)),
        ok=gen_tcp:close(Sender),
        ?assertEqual({error,shutdown_byte_limit}, await_socket_close(Receiver,1000))
    end).

with_raw_pair(Fun) ->
    {ok,Listen}=gen_tcp:listen(0,[binary,{active,false},{ip,{127,0,0,1}}]),
    try
        {ok,{_,Port}}=inet:sockname(Listen),
        {ok,Sender}=gen_tcp:connect({127,0,0,1},Port,[binary,{active,false}],1000),
        try
            {ok,Receiver}=gen_tcp:accept(Listen,1000),
            try Fun(Sender, Receiver)
            after gen_tcp:close(Receiver) end
        after gen_tcp:close(Sender) end
    after gen_tcp:close(Listen) end.

hybrid_loopback_test_() ->
    {ok,_}=application:ensure_all_started(ssl),
    Caps=damage_tls_probe:capabilities(),
    case maps:get(hybrids,Caps) of
        [] ->
            case os:getenv("DAMAGE_TLS_REQUIRE_PQ") of
                "1" -> [?_test(error({hybrid_capability_required, unavailable}))];
                _ -> io:format("~nPQ integration NOT RUN: local OTP/libcrypto lacks approved hybrids.~n",[]), []
            end;
        [G|_] -> [{"Authenticated restricted hybrid handshake",{timeout,15,fun() ->
            with_server("valid",['tlsv1.3'],[{supported_groups,[G]}],fun(Port) ->
                C=Caps#{hybrids=>[G]},
                A=damage_tls_probe:observe((target())#{port=>Port},{127,0,0,1},settings(),hybrid_only,C,trusted()),
                ?assertEqual(true,maps:get(authenticated,A)),
                ?assertEqual(true,maps:get(hybrid_demonstrated,A)),
                ?assertEqual(damage_tls_probe:group_name(G),maps:get(selected_group,A))
            end)
        end}}]
    end.

loop_success(Version) ->
    with_server("valid",[Version],[],fun(Port) ->
        A=damage_tls_probe:observe((target())#{port=>Port},{127,0,0,1},settings(),baseline,
                                  damage_tls_probe:capabilities(),trusted()),
        ?assertEqual(true,maps:get(authenticated,A)),
        ?assertEqual(Version,maps:get(protocol,A))
    end).
loop_failure(Cert,T,Trust,OCSP) ->
    with_server(Cert,['tlsv1.3'],[],fun(Port) ->
        A=damage_tls_probe:observe(T#{port=>Port},{127,0,0,1},set_setting(require_ocsp_staple, OCSP, settings()),
                                  baseline,damage_tls_probe:capabilities(),Trust),
        ?assertEqual(false,maps:get(authenticated,A))
    end).
with_server(Cert,Versions,Extra,Fun) ->
    {ok,_}=application:ensure_all_started(ssl),
    {ok,Listen}=ssl:listen(0,[{ip,{127,0,0,1}},{active,false},{mode,binary},
        {certfile,fixture(Cert++".pem")},{keyfile,fixture("server.key")},
        {versions,Versions},{log_level,none},{reuseaddr,true}]++Extra),
    {ok,{_,Port}}=ssl:sockname(Listen), Parent=self(), Ref=make_ref(),
    {Pid,Mon}=spawn_monitor(fun() ->
        Outcome=case ssl:transport_accept(Listen,5000) of
            {ok,Tcp} ->
                case ssl:handshake(Tcp,5000) of
                    {ok,S} -> R=ssl:recv(S,0,3000), ssl:close(S), R;
                    {error,_} -> ssl:close(Tcp), handshake_rejected
                end;
            {error,_} -> no_connection
        end,
        Parent!{Ref,Outcome}
    end),
    try
        Fun(Port),
        receive
            {Ref,{ok,Data}} -> ?assertEqual(<<>>,Data);
            {Ref,{error,closed}} -> ok;
            {Ref,handshake_rejected} -> ok;
            {Ref,no_connection} -> ok;
            {Ref,Other} -> ?assertEqual(no_application_data,Other)
        after 6500 -> error(loopback_server_timeout) end
    after
        ssl:close(Listen), exit(Pid,kill),
        receive {'DOWN',Mon,process,Pid,_}->ok after 1000->erlang:demonitor(Mon,[flush]) end
    end.

settings() ->
    [{handshake_timeout_seconds, 3}, {expiry_warning_days, 14},
     {require_ocsp_staple, false}, {probe_hybrid, true}, {check_legacy, false},
     {cooldown_seconds, 600}, {trust_store, <<"test_fixture_ca">>},
     {authorization_ref, <<"local-fixtures-only">>}].
operator_settings() ->
    [{enabled, true}, {backend, native},
     {lock_dir, "/var/lib/damage/tls-posture-locks"},
     {allowed_origins, [<<"https://fixture.example">>]} | settings()].
set_setting(Key, Value, Settings) ->
    lists:keystore(Key, 1, Settings, {Key, Value}).

target() -> {ok,T}=damage_tls_scope:parse_target("https://fixture.example"),T.
wrong_target() -> {ok,T}=damage_tls_scope:parse_target("https://wrong.example"),T.
parse_ip(S) -> {ok,IP}=inet:parse_strict_address(S),IP.
now_fixed() -> damage_tls_certificate:timestamp({generalTime,"20300101000000Z"}).
fixture(Name) ->
    Root=case os:getenv("TLS_NATIVE_FIXTURE_DIR") of
        false -> filename:join([filename:dirname(?FILE),"fixtures","tls_native"]);
        P -> P end,
    filename:join(Root,Name).
der(Name) -> {ok,Pem}=file:read_file(fixture(Name++".pem")),
    [{'Certificate',DER,not_encrypted}]=public_key:pem_decode(Pem),DER.
trusted() -> [{cacerts,[der("ca")]}].
inventory(Name) -> damage_tls_certificate:inventory(der(Name),target(),now_fixed(),14).
status(Checks,Key) -> maps:get(<<"status">>,maps:get(Key,Checks)).
caps() -> #{versions=>['tlsv1.3','tlsv1.2',tlsv1,'tlsv1.1'],
    groups=>[x25519mlkem768,x25519,secp256r1],hybrids=>[x25519mlkem768],
    report=>#{<<"collector">>=><<"test_fixture">>}}.
attempt(Name) ->
    D=der(Name), #{kind=>baseline,outcome=>negotiated,socket_attempted=>true,
        authenticated=>true,protocol=>'tlsv1.3',cipher=>#{cipher=>aes_256_gcm},
        selected_group=>null,offered_groups=>[<<"X25519MLKEM768">>,<<"x25519">>],
        hybrid_demonstrated=>false,group_evidence=>public_connection_metadata,
        compression=><<"NONE">>,compression_evidence=>tls13_protocol_invariant,
        ocsp_validated=>false,verification_error=>null,
        leaf=>D,certificates=>[#{der=>D,role=>leaf}]}.
hybrid_attempt(Name) -> (attempt(Name))#{kind=>hybrid_only,hybrid_demonstrated=>true,
    group_evidence=>restricted_offer_full_authenticated_handshake,
    offered_groups=>[<<"X25519MLKEM768">>],selected_group=><<"X25519MLKEM768">>}.
report(Attempts) -> damage_tls_report:build(Attempts,target(),settings(),caps(),{8,8,8,8},[{8,8,8,8}],now_fixed()).
with_env(Key,Val,Fun) ->
    Old=application:get_env(damage,Key), application:set_env(damage,Key,Val),
    try Fun() after case Old of undefined->application:unset_env(damage,Key);
        {ok,V}->application:set_env(damage,Key,V) end end.
