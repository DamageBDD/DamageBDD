%% DamageBDD step/6 + step_dry/6 extension; no catch-all that claims other steps.
-module(steps_tls_posture).
-license("Apache-2.0").
-export([step/6, step_dry/6]).

-define(TARGET, ["the TLS assessment target is", Target]).
-define(COLLECT, ["I collect the low impact TLS assessment"]).
-define(PRINT, ["I print the TLS assessment"]).
-define(POLICY, ["the TLS assessment must satisfy", Policy]).
-define(CHECK, ["the TLS check", Check, "must pass"]).

%% Dry-run does zero I/O, including no DNS, tool discovery, processes or files.
%% Exact patterns are deliberate: this module must not swallow unrelated steps.
step_dry(_Config, Context, _Keyword, _N, ?TARGET, _Args) ->
    Context#{tls_assessment_target => Target};
step_dry(_Config, Context, _Keyword, _N, ?COLLECT, _Args) -> Context;
step_dry(_Config, Context, _Keyword, _N, ?PRINT, _Args) -> Context;
step_dry(_Config, Context, _Keyword, _N, ?POLICY, _Args) ->
    _ = Policy, Context;
step_dry(_Config, Context, _Keyword, _N, ?CHECK, _Args) ->
    _ = Check, Context.

step(_Config, _Context, documentation, _N, ?TARGET, _Args) ->
    _ = Target, "Set one HTTPS origin; network authorization is operator-owned";
step(_Config, _Context, documentation, _N, ?COLLECT, _Args) ->
    "Collect bounded authenticated TLS observations; never an exploit scan";
step(_Config, _Context, documentation, _N, ?PRINT, _Args) ->
    "Print the redacted JSON TLS report";
step(_Config, _Context, documentation, _N, ?POLICY, _Args) ->
    _ = Policy, "Require an explicit TLS policy; unknown/not_tested never pass";
step(_Config, _Context, documentation, _N, ?CHECK, _Args) ->
    _ = Check, "Require a named TLS check to have a pass result";
step(_Config, Context, _Keyword, _N, ?TARGET, _Args) ->
    %% Changing targets invalidates evidence from an earlier target.
    maps:remove(tls_assessment, Context#{tls_assessment_target => Target});
step(Config, Context, _Keyword, _N, ?COLLECT, _Args) ->
    case {proplists:get_value(dry_run, Config, false),
          proplists:get_value(concurrency, Config, 1)} of
        {true, _} -> Context;
        {false, 1} -> collect(Config, Context);
        _ -> fail(Context, <<"TLS assessments require concurrency = 1">>)
    end;
step(Config, Context, Keyword, N, ?PRINT, _Args) ->
    with_report(Context, fun(Report) ->
        formatter:format(Config, print,
            {Keyword, N, ["TLS assessment:"], jsx:encode(Report), Context, success}),
        Context
    end);
step(_Config, Context, _Keyword, _N, ?POLICY, _Args) ->
    with_report(Context, fun(Report) ->
        assertion(Context, damage_tls_posture:policy_result(Report, Policy))
    end);
step(_Config, Context, _Keyword, _N, ?CHECK, _Args) ->
    with_report(Context, fun(Report) ->
        assertion(Context, damage_tls_posture:check_result(Report, Check))
    end).

collect(Config, Context0) ->
    Context = maps:remove(tls_assessment, Context0),
    case maps:get(tls_assessment_target, Context, undefined) of
        undefined -> fail(Context, <<"TLS assessment target is not set">>);
        Target ->
            case damage_tls_posture:scan(Target) of
                {ok, Report} ->
                    %% Persist before assertions so failed gates retain evidence.
                    case save_report(Config, Report) of
                        ok -> Context#{tls_assessment => Report};
                        {error, _} -> fail(Context#{tls_assessment => Report},
                            <<"Cannot write TLS assessment report to run_dir">>)
                    end;
                {error, Why} -> fail(Context, fmt({tls_assessment_failed, Why}))
            end
    end.

save_report(Config, Report) ->
    case proplists:get_value(run_dir, Config) of
        undefined -> {error, missing_run_dir};
        RunDir ->
            %% Fixed leaf name; no feature-supplied output path or shell.
            file:write_file(filename:join(RunDir, "tls-posture.json"),
                            [jsx:encode(Report), $\n], [exclusive])
    end.

with_report(Context, Fun) ->
    case maps:get(tls_assessment, Context, undefined) of
        Report when is_map(Report) -> Fun(Report);
        _ -> fail(Context, <<"Collect the TLS assessment before asserting or printing it">>)
    end.

assertion(Context, ok) -> Context;
assertion(Context, {error, Why}) -> fail(Context, fmt(Why)).
fail(Context, Reason) -> Context#{fail => Reason}.
fmt(Term) -> iolist_to_binary(io_lib:format("~p", [Term])).
