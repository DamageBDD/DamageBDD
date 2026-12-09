%% OTP-native collector. Authority is ONLY application-owned operator settings.
-module(damage_tls_posture).
-license("Apache-2.0").
-export([scan/1, capabilities/0, collect/3, policy_result/2, check_result/2]).

-spec scan(binary() | string()) -> {ok, map()} | {error, term()}.
scan(TargetValue) ->
    Settings = application:get_env(damage, tls_posture, []),
    case damage_tls_scope:validate_settings(Settings) of
        ok ->
            case proplists:get_value(enabled, Settings, false) of
                true ->
                    case damage_tls_scope:prepare(TargetValue, Settings) of
                        {ok, Target, SafeSettings} -> start_and_run(Target, SafeSettings);
                        {error, _} = Error -> Error
                    end;
                false -> {error, tls_posture_disabled}
            end;
        {error, _} = Error -> Error
    end.

start_and_run(Target, Settings) ->
    case application:ensure_all_started(ssl) of
        {ok, _} ->
            case damage_tls_sup:ensure_started() of
                ok ->
                    try damage_tls_guard:run(Target, Settings)
                    catch exit:_ -> {error, tls_guard_unavailable} end;
                {error, _} = Error -> Error
            end;
        _ -> {error, otp_ssl_unavailable}
    end.

%% Local-only diagnostics, no DNS, targets, processes outside OTP or network I/O.
capabilities() ->
    case application:ensure_all_started(ssl) of
        {ok, _} -> {ok, maps:get(report, damage_tls_probe:capabilities())};
        _ -> {error, otp_ssl_unavailable}
    end.

%% Internal, called only by supervised guard after it owns the filesystem lease.
collect(Target, Settings, Lease) ->
    Caps = damage_tls_probe:capabilities(),
    case damage_tls_probe:load_trust(Settings) of
        {error, _} = Error -> Error;
        {ok, Trust, TrustStore} ->
            case damage_tls_scope:resolve(Target) of
                {error, _} = Error -> Error;
                {ok, IP, Addresses} ->
                    case damage_tls_budget:reserve(Lease, Target, IP, Settings) of
                        {error, _} = Error -> Error;
                        ok ->
                            S = [{trust_store, TrustStore} | Settings],
                            Base = damage_tls_probe:observe(Target, IP, S, baseline, Caps, Trust),
                            Attempts = further_attempts([Base], Target, IP, S, Caps, Trust),
                            true = length(Attempts) =< 4,
                            Report = damage_tls_report:build(Attempts, Target, S, Caps, IP, Addresses,
                                                             erlang:system_time(second)),
                            %% Bounded even before formatting. No raw certificates
                            %% or connection secret state is part of this report.
                            case byte_size(jsx:encode(Report)) =< 262144 of
                                true -> {ok, Report};
                                false -> {error, tls_collector_report_limit}
                            end
                    end
            end
    end.

further_attempts([#{authenticated := false}] = Attempts, _, _, _, _, _) -> Attempts;
further_attempts(Attempts0, Target, IP, Settings, Caps, Trust) ->
    Kinds0 = case proplists:get_value(probe_hybrid, Settings) andalso maps:get(hybrids, Caps) =/= [] of
        true -> [hybrid_only]; false -> [] end,
    Kinds = Kinds0 ++ case proplists:get_value(check_legacy, Settings) of
        true -> [tls10, tls11]; false -> [] end,
    lists:foldl(fun(Kind, Acc) ->
        receive after 1000 -> ok end,
        Acc ++ [damage_tls_probe:observe(Target, IP, Settings, Kind, Caps, Trust)]
    end, Attempts0, Kinds).

-spec policy_result(map(), binary() | string()) -> ok | {error, term()}.
policy_result(Report, Name0) ->
    Name = to_binary(Name0),
    case maps:get(Name, maps:get(<<"policies">>, Report, #{}), undefined) of
        #{<<"status">> := <<"pass">>, <<"unsatisfied">> := []} -> ok;
        #{<<"unsatisfied">> := Checks} -> {error, {policy_unsatisfied, Name, Checks}};
        _ -> {error, {unknown_policy, Name}}
    end.
-spec check_result(map(), binary() | string()) -> ok | {error, term()}.
check_result(Report, Name0) ->
    Name = to_binary(Name0),
    case maps:get(Name, maps:get(<<"checks">>, Report, #{}), undefined) of
        #{<<"status">> := <<"pass">>} -> ok;
        #{<<"status">> := Status} -> {error, {check_not_passed, Name, Status}};
        _ -> {error, {unknown_check, Name}}
    end.
to_binary(B) when is_binary(B) -> B;
to_binary(L) when is_list(L) -> unicode:characters_to_binary(L).
