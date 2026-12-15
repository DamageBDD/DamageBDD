%% Version-1 report contract, with explicit native evidence/capability metadata.
-module(damage_tls_report).
-license("Apache-2.0").
-export([build/7, check/5, policies/1, baseline_checks/0, public_attempt/1]).

baseline_checks() ->
    [<<"certificate_path_and_identity">>, <<"certificate_san_identity">>,
     <<"certificate_valid_now">>, <<"certificate_public_key_strength">>,
     <<"certificate_signature_strength">>, <<"certificate_not_ca">>,
     <<"certificate_path_algorithm_strength">>, <<"certificate_tls_feature_policy">>, <<"modern_tls">>,
     <<"aead_cipher">>, <<"tls_compression_disabled">>].

-spec build(list(), map(), proplists:proplist(), map(), inet:ip_address(), list(), integer()) -> map().
build([Base | _] = Attempts, Target, Settings, Caps, IP, Addresses, Now) ->
    Auth = maps:get(authenticated, Base, false),
    Outcome = maps:get(outcome, Base),
    PathStatus = case {Auth, Outcome} of
        {true, _} -> pass; {false, certificate_rejected} -> fail; _ -> unknown end,
    Defaults = maps:from_list([{K, check(unknown, info, configuration,
        <<"Required evidence unavailable or unsupported">>, null)}
        || K <- baseline_checks() ++ [<<"certificate_expiry_margin">>,
            <<"certificate_key_pq_inventory">>, <<"certificate_signature_pq_inventory">>]]),
    {Leaf, LeafChecks} = leaf(Base, Target, Settings, Now),
    PathCerts = path_certificates(Base, Target, Settings, Now),
    Initial = maps:merge(Defaults, LeafChecks),
    TLSVersion = maps:get(protocol, Base, undefined),
    Cipher = maps:get(cipher, Base, #{}),
    CompStatus = case {Auth, maps:get(compression, Base, null)} of
        {true, <<"NONE">>} -> pass;
        {true, null} -> unknown;
        {true, _} -> fail;
        _ -> unknown end,
    Basic = Initial#{
        <<"certificate_path_and_identity">> => check(PathStatus, high, configuration,
            <<"OTP verify_peer path validation and explicit SAN-only DNS/IP identity; revocation and CT are separate">>,
            maps:get(verification_error, Base, null)),
        <<"certificate_path_algorithm_strength">> => check(path_strength(Auth, PathCerts), high,
            configuration, <<"Algorithm checks on certificates visited by OTP validation; not an exact wire chain or trust-anchor audit">>, null),
        <<"modern_tls">> => check(auth_bool(Auth, lists:member(TLSVersion, ['tlsv1.3', 'tlsv1.2'])), medium,
            configuration, <<"Selected modern protocol only; not proof that legacy versions are disabled">>, protocol(TLSVersion)),
        <<"aead_cipher">> => check(auth_bool(Auth, lists:member(maps:get(cipher, Cipher, undefined),
            [aes_128_gcm, aes_256_gcm, chacha20_poly1305, aes_128_ccm, aes_256_ccm,
             aes_128_ccm_8, aes_256_ccm_8])), medium, configuration,
            <<"Selected AEAD cipher only; no cipher-suite enumeration">>, json(Cipher)),
        <<"tls_compression_disabled">> => check(CompStatus, medium, configuration,
            <<"TLS 1.3 enforces null compression; public OTP metadata does not expose TLS 1.2 compression">>,
            text(maps:get(compression_evidence, Base, unavailable)))},
    PQEvidence = [pq_evidence(A) || A <- Attempts, acceptable_hybrid(A, Target, Settings, Now)],
    PQStatus = case PQEvidence of [] -> unknown; _ -> pass end,
    PQDetail = case maps:get(hybrids, Caps, []) of
        [] -> <<"Local OTP/libcrypto has no approved hybrid capability; no negative claim about target">>;
        _ -> <<"Pass requires a fresh authenticated TLS 1.3 handshake restricted to approved hybrid groups">>
    end,
    HNDL = case {Auth, TLSVersion, maps:get(hybrid_demonstrated, Base, false)} of
        {true, _, true} -> pass;
        {true, 'tlsv1.2', _} -> fail;
        _ -> unknown end,
    PQ = Basic#{
        <<"hybrid_mlkem_key_exchange">> => check(PQStatus, info, pqc_readiness, PQDetail, PQEvidence),
        <<"baseline_hndl_resistance">> => check(HNDL, info, pqc_readiness,
            <<"Baseline migration posture only; OTP TLS 1.3 does not expose its selected group via the public API used here">>,
            maps:get(selected_group, Base, null))},
    Legacy = lists:foldl(fun({Kind, Name}, Acc) -> Acc#{Name => legacy(Kind, Attempts)} end,
        PQ, [{tls10, <<"tls10_disabled">>}, {tls11, <<"tls11_disabled">>}]),
    Coverage = maps:merge(Legacy, coverage()),
    StrictOCSP = proplists:get_value(require_ocsp_staple, Settings, false),
    OCSP = ocsp_status(Base, StrictOCSP),
    MustStaple = maps:get(<<"must_staple">>, Leaf, false),
    MustStatus = case {MustStaple, maps:get(ocsp_validated, Base, false),
                       maps:get(verification_error, Base, null)} of
        {false, _, _} -> not_tested;
        {true, true, _} -> case lists:all(fun(F) -> F =:= 5 end,
                                     maps:get(<<"tls_features">>, Leaf, [])) of
            true -> pass; false -> unknown end;
        {true, _, <<"missing_ocsp_staple">>} -> fail;
        {true, _, <<"revoked">>} -> fail;
        _ -> unknown end,
    Checks = Coverage#{
        <<"certificate_revocation">> => check(OCSP, info, configuration,
            <<"Optional strict OTP OCSP-staple validation for the leaf only; no external queries or whole-path revocation assurance">>,
            #{<<"required">> => StrictOCSP, <<"leaf_staple_validated">> => maps:get(ocsp_validated, Base, false)}),
        <<"must_staple">> => check(MustStatus, medium, configuration,
            <<"Must-Staple never passes without validated stapling; disabled observation is unknown, not an absent-staple finding">>,
            #{<<"must_staple">> => MustStaple})},
    Policy = policies(#{checks => Checks, must_staple => MustStaple}),
    #{<<"schema_version">> => 1, <<"assessment_status">> => <<"completed">>,
      <<"collector_revision">> => <<"native-otp-2">>,
      <<"catalogue_reviewed_on">> => null,
      <<"observed_at">> => list_to_binary(calendar:system_time_to_rfc3339(Now, [{unit, second}, {offset, "Z"}])),
      <<"checks">> => Checks, <<"policies">> => Policy,
      <<"inventory">> => #{<<"leaf">> => Leaf, <<"metadata_authenticated">> => Auth,
          <<"presented_chain">> => [], <<"presented_chain_complete">> => false,
          <<"validation_path_certificates">> => [I || {I, _} <- PathCerts],
          <<"chain_evidence_scope">> => <<"OTP verification callbacks, re-encoded DER; not exact server-sent chain">>},
      <<"scope">> => #{<<"origin">> => maps:get(origin, Target), <<"host">> => maps:get(host, Target),
          <<"port">> => maps:get(port, Target), <<"pinned_ip">> => list_to_binary(inet:ntoa(IP)),
          <<"resolved_ip_count">> => length(Addresses),
          <<"authorization_ref_sha256">> => string:lowercase(binary:encode_hex(crypto:hash(sha256, proplists:get_value(authorization_ref, Settings)))),
          <<"trust_store">> => proplists:get_value(trust_store, Settings),
          <<"vantage">> => <<"One runner and pinned IP; not all CDN edges or backend origins">>},
      <<"safety">> => #{<<"handshake_attempts">> => length([ok || A <- Attempts, maps:get(socket_attempted, A, false)]),
          <<"maximum_handshake_attempts">> => 4, <<"minimum_spacing_seconds">> => 1,
          <<"cooldown_seconds">> => proplists:get_value(cooldown_seconds, Settings),
          <<"http_requests">> => 0, <<"retries">> => 0, <<"redirects">> => 0,
          <<"revocation_or_aia_fetches">> => 0, <<"early_data">> => false,
          <<"rate_limit_scope">> => <<"Cooperating native runners sharing a local lock directory; not fleet-wide">>},
      <<"tools">> => maps:get(report, Caps),
      <<"attempts">> => [public_attempt(A) || A <- Attempts]}.

leaf(#{leaf := DER}, Target, Settings, Now) when is_binary(DER) ->
    case damage_tls_certificate:inventory(DER, Target, Now, proplists:get_value(expiry_warning_days, Settings)) of
        {ok, Inventory, Checks} -> {Inventory, Checks};
        {error, _} -> {#{<<"parse_status">> => <<"unknown">>}, #{}}
    end;
leaf(_, _, _, _) -> {#{}, #{}}.
path_certificates(Attempt, Target, Settings, Now) ->
    [case damage_tls_certificate:inventory(DER, Target, Now, proplists:get_value(expiry_warning_days, Settings)) of
         {ok, I, C} -> {I#{<<"callback_role">> => text(Role)}, C};
         _ -> {#{<<"parse_status">> => <<"unknown">>}, #{}}
     end || #{der := DER, role := Role} <- maps:get(certificates, Attempt, [])].
path_strength(false, _) -> unknown;
path_strength(true, Certs) ->
    States = [maps:get(<<"status">>, maps:get(K, C, #{}), <<"unknown">>)
              || {_, C} <- Certs, K <- [<<"certificate_public_key_strength">>, <<"certificate_signature_strength">>]],
    case {lists:member(<<"fail">>, States), States =/= [] andalso
          lists:all(fun(S) -> S =:= <<"pass">> end, States)} of
        {true, _} -> fail; {false, true} -> pass; _ -> unknown end.

acceptable_hybrid(A, Target, Settings, Now) ->
    {I, C} = leaf(A, Target, Settings, Now),
    maps:get(authenticated, A, false) andalso maps:get(hybrid_demonstrated, A, false)
        andalso maps:get(protocol, A, undefined) =:= 'tlsv1.3'
        andalso maps:get(group_evidence, A, unavailable) =:= restricted_offer_full_authenticated_handshake
        andalso maps:get(offered_groups, A, []) =/= []
        andalso lists:all(fun(G) -> lists:member(G,
            [<<"X25519MLKEM768">>, <<"SecP256r1MLKEM768">>, <<"SecP384r1MLKEM1024">>]) end,
            maps:get(offered_groups, A, []))
        andalso lists:all(fun(K) -> maps:get(<<"status">>, maps:get(K, C, #{}), <<"unknown">>) =:= <<"pass">> end,
            [<<"certificate_san_identity">>, <<"certificate_valid_now">>, <<"certificate_public_key_strength">>,
             <<"certificate_signature_strength">>, <<"certificate_not_ca">>, <<"certificate_tls_feature_policy">>])
        andalso path_strength(true, path_certificates(A, Target, Settings, Now)) =:= pass
        andalso (not maps:get(<<"must_staple">>, I, false) orelse maps:get(ocsp_validated, A, false)).
pq_evidence(A) -> #{<<"kind">> => text(maps:get(kind, A)),
    <<"selected_group">> => maps:get(selected_group, A),
    <<"offered_groups">> => maps:get(offered_groups, A),
    <<"basis">> => text(maps:get(group_evidence, A))}.
legacy(Kind, Attempts) ->
    case [A || A <- Attempts, maps:get(kind, A) =:= Kind] of
        [] -> check(not_tested, medium, configuration, <<"Legacy observation disabled or stopped after baseline failure">>, null);
        [A] ->
            Status = case {maps:get(authenticated, A, false), maps:get(outcome, A)} of
                {true, _} -> fail; {false, protocol_version_alert} -> pass; _ -> unknown end,
            check(Status, medium, configuration,
                <<"One ordinary negotiation; pass means a received protocol-version rejection at this vantage, not authenticated global non-support">>,
                text(maps:get(outcome, A)))
    end.
ocsp_status(_, false) -> not_tested;
ocsp_status(#{authenticated := true, ocsp_validated := true}, true) -> pass;
ocsp_status(#{verification_error := <<"revoked">>}, true) -> fail;
ocsp_status(_, true) -> unknown.

policies(#{checks := Checks, must_staple := Must}) ->
    Baseline = baseline_checks() ++ case Must of true -> [<<"must_staple">>]; false -> [] end,
    Definitions = #{<<"web_baseline">> => Baseline,
        <<"pq_transport">> => Baseline ++ [<<"hybrid_mlkem_key_exchange">>],
        <<"legacy_disabled">> => [<<"tls10_disabled">>, <<"tls11_disabled">>],
        <<"renewal">> => [<<"certificate_expiry_margin">>]},
    maps:map(fun(_, Names) ->
        Unsatisfied = [N || N <- Names, maps:get(<<"status">>, maps:get(N, Checks, #{}), <<"unknown">>) =/= <<"pass">>],
        #{<<"status">> => case Unsatisfied of [] -> <<"pass">>; _ -> <<"fail">> end,
          <<"unsatisfied">> => Unsatisfied}
    end, Definitions).

coverage() -> maps:from_list([{K, check(not_tested, info, coverage, Detail, null)} || {K, Detail} <- [
    {<<"pq_authentication_end_to_end">>, <<"Hybrid KEX and leaf OIDs do not establish PQ CertificateVerify, full validated PKI path and trust anchors">>},
    {<<"certificate_transparency_policy">>, <<"Embedded SCT count only; no log signatures, inclusion proofs or browser policy validation">>},
    {<<"implementation_vulnerabilities">>, <<"No version fingerprint inference, exploits, fuzzing, memory disclosure, timing or key-recovery attempts">>},
    {<<"legacy_cipher_enumeration">>, <<"No exhaustive RC4/3DES/CBC/export/static-RSA enumeration">>},
    {<<"active_downgrade_resistance">>, <<"No active MITM/downgrade test">>},
    {<<"http_security_and_hsts">>, <<"No HTTP request; HSTS, HTTP compression, HTTP/2 and application flaws are outside scope">>},
    {<<"certificate_issuance_compliance">>, <<"Observed validity does not prove public-CA issuance compliance or private-PKI policy">>}]]).

public_attempt(A) ->
    %% Positive field allowlist: never expose DER, tickets, secrets or SSL state.
    #{<<"kind">> => text(maps:get(kind, A)), <<"outcome">> => text(maps:get(outcome, A)),
      <<"socket_attempted">> => maps:get(socket_attempted, A, false),
      <<"authenticated">> => maps:get(authenticated, A, false),
      <<"protocol">> => protocol(maps:get(protocol, A, undefined)),
      <<"cipher">> => json(maps:get(cipher, A, #{})),
      <<"selected_group">> => maps:get(selected_group, A, null),
      <<"offered_groups">> => maps:get(offered_groups, A, []),
      <<"hybrid_demonstrated">> => maps:get(hybrid_demonstrated, A, false),
      <<"group_evidence">> => text(maps:get(group_evidence, A, unavailable)),
      <<"compression">> => maps:get(compression, A, null),
      <<"compression_evidence">> => text(maps:get(compression_evidence, A, unavailable)),
      <<"verification_error">> => maps:get(verification_error, A, null),
      <<"verify_error_codes">> => [],
      <<"ocsp_staple_observed">> => case maps:get(ocsp_validated, A, false) of true -> true; false -> null end,
      <<"ocsp_staple_validated">> => maps:get(ocsp_validated, A, false),
      <<"early_data_sent">> => false}.

check(Status, Severity, Category, Detail, Evidence) ->
    #{<<"status">> => text(Status), <<"severity">> => text(Severity),
      <<"category">> => text(Category), <<"detail">> => Detail, <<"evidence">> => Evidence}.
auth_bool(false, _) -> unknown;
auth_bool(true, true) -> pass;
auth_bool(true, false) -> fail.
protocol('tlsv1.3') -> <<"TLSv1.3">>;
protocol('tlsv1.2') -> <<"TLSv1.2">>;
protocol('tlsv1.1') -> <<"TLSv1.1">>;
protocol(tlsv1) -> <<"TLSv1">>;
protocol(_) -> null.
text(B) when is_binary(B) -> B;
text(A) when is_atom(A) -> atom_to_binary(A, utf8).
json(M) when is_map(M) -> maps:from_list([{text(K), json(V)} || {K,V} <- maps:to_list(M)]);
json(true) -> true;
json(false) -> false;
json(null) -> null;
json(undefined) -> null;
json(A) when is_atom(A) -> text(A);
json(V) -> V.
