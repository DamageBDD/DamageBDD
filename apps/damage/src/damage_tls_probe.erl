%% TLS-only OTP transport. No HTTP, subprocess, custom NIF, session reuse or AIA.
-module(damage_tls_probe).
-license("Apache-2.0").
-export([capabilities/0, load_trust/1, observe/6, options/5, verify/3,
         hybrid_groups/2, group_name/1, outcome/2]).

-spec capabilities() -> map().
capabilities() ->
    Groups = safe_list(fun ssl:groups/0),
    KEMs = safe_list(fun() -> crypto:supports(kems) end),
    Versions = proplists:get_value(available, ssl:versions(), []),
    Hybrids = hybrid_groups(Groups, KEMs),
    %% Restrict baseline offers to known named groups, not experimental groups.
    Classical = [G || G <- [x25519, secp256r1, secp384r1, x448, secp521r1],
                       lists:member(G, Groups)],
    #{groups => Hybrids ++ Classical, hybrids => Hybrids, versions => Versions,
      report => #{<<"collector">> => <<"erlang_otp_native">>,
        <<"otp_release">> => list_to_binary(erlang:system_info(otp_release)),
        <<"ssl_version">> => app_version(ssl), <<"public_key_version">> => app_version(public_key),
        <<"crypto_library">> => [#{<<"name">> => Name, <<"version">> => Version}
                                 || {Name, _Number, Version} <- crypto:info_lib()],
        <<"hybrid_groups_available">> => [group_name(G) || G <- Hybrids],
        <<"group_enumeration_available">> => Groups =/= [],
        <<"scanner_patch_status">> => <<"not_tested">>}}.

hybrid_groups(Groups, KEMs) ->
    [G || {G, K} <- [{x25519mlkem768, mlkem768}, {secp256r1mlkem768, mlkem768},
                     {secp384r1mlkem1024, mlkem1024}],
          lists:member(G, Groups), lists:member(K, KEMs)].
group_name(x25519mlkem768) -> <<"X25519MLKEM768">>;
group_name(secp256r1mlkem768) -> <<"SecP256r1MLKEM768">>;
group_name(secp384r1mlkem1024) -> <<"SecP384r1MLKEM1024">>;
group_name(G) when is_atom(G) -> atom_to_binary(G, utf8).
safe_list(Fun) -> try Fun() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.
app_version(App) -> case application:get_key(App, vsn) of
    {ok, V} -> unicode:characters_to_binary(V); _ -> <<"unknown">> end.

-spec load_trust(proplists:proplist()) -> {ok, list(), binary()} | {error, atom()}.
load_trust(Settings) ->
    case proplists:lookup(ca_file, Settings) of
        {ca_file, Path} -> load_ca_file(Path);
        none -> load_system_trust()
    end.

load_ca_file(Path0) ->
    try
        Path = unicode:characters_to_list(Path0),
        %% Bounded read; do not load unbounded input into a runner.
        {ok, Fd} = file:open(Path, [read, raw, binary]),
        Pem = try
            {ok, B} = file:read(Fd, 2097153), true = byte_size(B) =< 2097152, B
        after file:close(Fd) end,
        CAs = [DER || {'Certificate', DER, not_encrypted} <- public_key:pem_decode(Pem)],
        true = CAs =/= [] andalso length(CAs) =< 1000,
        {ok, [{cacerts, CAs}], <<"operator_ca_file">>}
    catch _:_ -> {error, tls_ca_file_unavailable} end.

load_system_trust() ->
    try
        CAs = public_key:cacerts_get(), true = CAs =/= [],
        {ok, [{cacerts, CAs}], <<"OTP_system_ca_store">>}
    catch _:_ -> {error, tls_system_ca_store_unavailable} end.

%% Internal transport API, not a replacement for damage_tls_posture:scan/1.
%% Tests exercise it on loopback without adding a production private-IP bypass.
-spec observe(map(), inet:ip_address(), proplists:proplist(), atom(), map(), list()) -> map().
observe(Target, IP, Settings, Kind, Capabilities, Trust) ->
    Table = ets:new(?MODULE, [set, public]),
    try
        case options(Target, Settings, Kind, Capabilities, Table) of
            {error, Why} -> empty(Kind, Why, false);
            {ok, Opts, Offer} ->
                Timeout = proplists:get_value(handshake_timeout_seconds, Settings) * 1000,
                AF = case tuple_size(IP) of 8 -> [inet6]; 4 -> [inet] end,
                try ssl:connect(IP, maps:get(port, Target), AF ++ Trust ++ Opts, Timeout) of
                    {ok, Socket} ->
                        try successful(Socket, Target, Settings, Kind, Offer, Table)
                        after
                            try ssl:close(Socket, 1000) catch _:_ -> ok end
                        end;
                    {error, Reason} -> failed(Kind, Reason, Table)
                catch
                    error:badarg -> empty(Kind, local_capability_error, false);
                    error:{badarg, _} -> empty(Kind, local_capability_error, false);
                    _:_ -> (empty(Kind, local_tls_error, true))#{certificates => evidence(Table)}
                end
        end
    after ets:delete(Table) end.

-spec options(map(), proplists:proplist(), atom(), map(), ets:tid()) -> {ok, list(), list()} | {error, atom()}.
options(Target, Settings, Kind, Caps, Table) ->
    Available = maps:get(versions, Caps),
    Requested = case Kind of baseline -> ['tlsv1.3', 'tlsv1.2'];
        hybrid_only -> ['tlsv1.3']; tls10 -> [tlsv1]; tls11 -> ['tlsv1.1'] end,
    Versions = [V || V <- Requested, lists:member(V, Available)],
    Offer = case Kind of hybrid_only -> maps:get(hybrids, Caps); _ -> maps:get(groups, Caps) end,
    case Versions =:= [] orelse (Kind =:= hybrid_only andalso Offer =:= []) of
        true -> {error, local_capability_unavailable};
        false ->
            SNI = case maps:get(ip, Target) of
                undefined -> binary_to_list(maps:get(host, Target)); _ -> disable end,
            VerifyState = #{table => Table, target => Target, count => 0},
            Base = [{verify, verify_peer}, {active, false}, {mode, binary},
                {depth, 8}, {max_handshake_size, 262144}, {keep_secrets, false},
                {log_level, none}, {crl_check, false},
                {server_name_indication, SNI},
                {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]},
                {verify_fun, {fun ?MODULE:verify/3, VerifyState}},
                {versions, Versions},
                {receiver_spawn_opts, [{max_heap_size, #{size => 4194304, kill => true, error_logger => false}}]},
                {sender_spawn_opts, [{max_heap_size, #{size => 1048576, kill => true, error_logger => false}}]}],
            TLS13 = case lists:member('tlsv1.3', Versions) of
                true -> [{session_tickets, disabled}] ++
                    case Offer of [] -> []; _ -> [{supported_groups, Offer}] end;
                false -> [] end,
            Pre13 = case lists:any(fun(V) -> V =/= 'tlsv1.3' end, Versions) of
                true -> [{reuse_sessions, false}]; false -> [] end,
            Stapling = case proplists:get_value(require_ocsp_staple, Settings, false) of
                true -> [{stapling, staple}]; false -> [{stapling, no_staple}] end,
            {ok, Base ++ TLS13 ++ Pre13 ++ Stapling, Offer}
    end.

%% Never accept a bad certificate. Capture only bounded public certificate data.
verify(Cert, Event, #{count := Count} = State) when Count < 128 ->
    try
        S = State#{count := Count + 1},
        Table = maps:get(table, S),
        case Event of
            {bad_cert, Reason} = Bad ->
                capture(Cert, rejected, Table),
                ets:insert(Table, {failure, reason_code(Reason)}),
                {fail, Bad};
            {extension, _} -> {unknown, S};
            valid -> capture(Cert, path, Table), {valid, S};
            valid_peer ->
                capture(Cert, leaf, Table),
                case damage_tls_certificate:san_identity(Cert, maps:get(target, S)) of
                    true -> {valid, S};
                    false ->
                        ets:insert(Table, {failure, <<"hostname_check_failed">>}),
                        {fail, {bad_cert, hostname_check_failed}}
                end
        end
    catch _:_ -> {fail, {bad_cert, certificate_collection_limit}} end;
verify(_, _, _) -> {fail, {bad_cert, certificate_collection_limit}}.

capture(Cert, Role, Table) ->
    Der = public_key:pkix_encode('OTPCertificate', Cert, otp),
    true = byte_size(Der) =< 65536,
    Hash = crypto:hash(sha256, Der),
    case ets:member(Table, {cert, Hash}) of
        true -> ok;
        false -> true = length(evidence(Table)) < 10
    end,
    ets:insert(Table, {{cert, Hash}, #{der => Der, role => Role}}),
    case Role of leaf -> ets:insert(Table, {leaf, Der}); _ -> ok end,
    ok.
evidence(Table) -> [V || {{cert, _}, V} <- ets:tab2list(Table)].
lookup(Table, Key, Default) -> case ets:lookup(Table, Key) of [{Key, V}] -> V; [] -> Default end.

successful(Socket, Target, Settings, Kind, Offer, Table) ->
    {ok, Info} = ssl:connection_information(Socket,
        [protocol, selected_cipher_suite, session_resumption, ecc]),
    {ok, Der} = ssl:peercert(Socket),
    true = byte_size(Der) =< 65536,
    Identity = damage_tls_certificate:san_identity(Der, Target),
    Fresh = proplists:get_value(session_resumption, Info, false) =:= false,
    Auth = Identity andalso Fresh,
    Protocol = proplists:get_value(protocol, Info),
    Cipher = proplists:get_value(selected_cipher_suite, Info, #{}),
    HybridProof = Auth andalso Protocol =:= 'tlsv1.3' andalso Kind =:= hybrid_only
        andalso Offer =/= [] andalso
        lists:all(fun(G) -> lists:member(G, [x25519mlkem768, secp256r1mlkem768, secp384r1mlkem1024]) end, Offer),
    Selected = case {HybridProof, Offer, proplists:get_value(ecc, Info)} of
        {true, [Only], _} -> group_name(Only);
        {_, _, {named_curve, G}} when Protocol =/= 'tlsv1.3' -> group_name(G);
        _ -> null
    end,
    (empty(Kind, case Auth of true -> negotiated; false -> certificate_rejected end, true))#{
        authenticated => Auth, protocol => Protocol, cipher => Cipher,
        selected_group => Selected, offered_groups => [group_name(G) || G <- Offer],
        hybrid_demonstrated => HybridProof,
        group_evidence => case HybridProof of true -> restricted_offer_full_authenticated_handshake;
            false -> public_connection_metadata end,
        compression => case Protocol of 'tlsv1.3' -> <<"NONE">>; _ -> null end,
        compression_evidence => case Protocol of 'tlsv1.3' -> tls13_protocol_invariant;
            _ -> not_exposed_by_public_otp_api end,
        ocsp_validated => Auth andalso proplists:get_value(require_ocsp_staple, Settings, false),
        leaf => Der, certificates => evidence(Table),
        verification_error => case Identity of true -> null; false -> <<"hostname_check_failed">> end}.

failed(Kind, Reason, Table) ->
    Failure = lookup(Table, failure, null),
    (empty(Kind, outcome(Reason, Failure), not is_local_option_error(Reason)))#{
        verification_error => Failure, certificates => evidence(Table),
        leaf => lookup(Table, leaf, undefined)}.

%% Only a structured peer protocol_version alert counts as rejection evidence.
%% OTP's message includes 'received'/'generated'; generated local alerts cannot
%% demonstrate a server's rejection. Unknown formats remain inconclusive.
outcome(_Reason, Failure) when Failure =/= null -> certificate_rejected;
outcome({tls_alert, {protocol_version, Description}}, null) ->
    case re:run(unicode:characters_to_binary(Description),
                <<"received (?:SERVER )?ALERT|received.*[Pp]rotocol [Vv]ersion">>,
                [{capture, none}]) of
        match -> protocol_version_alert;
        _ -> inconclusive
    end;
outcome(timeout, null) -> timeout;
outcome({options, _}, null) -> local_capability_error;
outcome({options, _, _}, null) -> local_capability_error;
outcome({tls_alert, {Alert, _}}, null) when Alert =:= unknown_ca; Alert =:= bad_certificate;
       Alert =:= certificate_expired; Alert =:= certificate_revoked -> inconclusive;
outcome(_, null) -> inconclusive.
is_local_option_error({options, _}) -> true;
is_local_option_error({options, _, _}) -> true;
is_local_option_error(_) -> false.

empty(Kind, Outcome, Attempted) ->
    #{kind => Kind, outcome => Outcome, socket_attempted => Attempted,
      authenticated => false, protocol => undefined, cipher => #{}, selected_group => null,
      offered_groups => [], hybrid_demonstrated => false, group_evidence => unavailable,
      compression => null, compression_evidence => unavailable,
      verification_error => null, ocsp_validated => false,
      leaf => undefined, certificates => []}.
reason_code({revoked, _}) -> <<"revoked">>;
reason_code({invalid_ext_keyusage, _}) -> <<"invalid_ext_keyusage">>;
reason_code({ca_invalid_ext_keyusage, _}) -> <<"ca_invalid_ext_keyusage">>;
reason_code(Reason) when is_atom(Reason) -> atom_to_binary(Reason, utf8);
reason_code(_) -> <<"certificate_validation_failed">>.
