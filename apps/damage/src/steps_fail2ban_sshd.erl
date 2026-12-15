-module(steps_fail2ban_sshd).
-damage_roles([node_admin]).
-export([matches_step/1, step/6, step_dry/6]).

-define(APPLY, "I activate the local SSH Fail2ban policy").
-define(VERIFY, "the SSH Fail2ban journal filter and ban policy must be active").
-define(FILTER(Filter), ["the SSH policy file must select filter", Filter]).
-define(JOURNAL(Unit, Process),
    ["the SSH jail must read the journal for unit", Unit, "or process", Process]).
-define(THRESHOLD(Count, Window, Duration),
    ["the SSH jail must ban after", Count, "matching failures from one IP within", Window,
           "seconds for", Duration, "seconds"]).
-define(ACTION(Action), ["the SSH jail must use the", Action, "ban action"]).
-define(COUNT(Name), ["the installed SSH filter must count", Name]).
-define(IGNORE(Name), ["the installed SSH filter must ignore", Name]).
-define(IP, "192.0.2.44").

matches_step([?APPLY]) -> true;
matches_step(Parts) -> assertion(Parts) =/= unknown.

step_dry(Config, Context, <<"When">>, N, [?APPLY] = Parts, Args) ->
    steps_utils:ensure_admin(Context),
    steps_utils:step_dry(Config, Context, <<"When">>, N, Parts, Args);
step_dry(Config, Context, Keyword, N, [_ | _] = Parts, Args)
        when Keyword =:= <<"Then">>; Keyword =:= <<"And">> ->
    case assertion(Parts) of
        unknown -> erlang:error(function_clause);
        _ ->
            steps_utils:ensure_admin(Context),
            steps_utils:step_dry(Config, Context, Keyword, N, Parts, Args)
    end.

step(_Config, Context, <<"When">>, _N, [?APPLY], _) ->
    steps_utils:ensure_admin(Context),
    finish(Context, helper("apply"));
step(_, Context, <<"Then">>, _, [?VERIFY], _) ->
    verify_assertion(Context, [?VERIFY]);
step(_, Context, <<"And">>, _, [?VERIFY], _) ->
    verify_assertion(Context, [?VERIFY]);
step(_, Context, <<"Then">>, _, ?FILTER(Filter), _) ->
    verify_assertion(Context, ?FILTER(Filter));
step(_, Context, <<"And">>, _, ?FILTER(Filter), _) ->
    verify_assertion(Context, ?FILTER(Filter));
step(_, Context, <<"Then">>, _, ?JOURNAL(Unit, Process), _) ->
    verify_assertion(Context, ?JOURNAL(Unit, Process));
step(_, Context, <<"And">>, _, ?JOURNAL(Unit, Process), _) ->
    verify_assertion(Context, ?JOURNAL(Unit, Process));
step(_, Context, <<"Then">>, _, ?THRESHOLD(Count, Window, Duration), _) ->
    verify_assertion(Context, ?THRESHOLD(Count, Window, Duration));
step(_, Context, <<"And">>, _, ?THRESHOLD(Count, Window, Duration), _) ->
    verify_assertion(Context, ?THRESHOLD(Count, Window, Duration));
step(_, Context, <<"Then">>, _, ?ACTION(Action), _) ->
    verify_assertion(Context, ?ACTION(Action));
step(_, Context, <<"And">>, _, ?ACTION(Action), _) ->
    verify_assertion(Context, ?ACTION(Action));
step(_, Context, <<"Then">>, _, ?COUNT(Name), _) ->
    verify_assertion(Context, ?COUNT(Name));
step(_, Context, <<"And">>, _, ?COUNT(Name), _) ->
    verify_assertion(Context, ?COUNT(Name));
step(_, Context, <<"Then">>, _, ?IGNORE(Name), _) ->
    verify_assertion(Context, ?IGNORE(Name));
step(_, Context, <<"And">>, _, ?IGNORE(Name), _) ->
    verify_assertion(Context, ?IGNORE(Name)).

verify_assertion(Context, Parts) ->
    steps_utils:ensure_admin(Context),
    finish(Context, check(assertion(Parts))).

assertion([?VERIFY]) -> verify;
assertion(?FILTER(Filter)) ->
    {settings, [{"filter", Filter}]};
assertion(?JOURNAL(Unit, Process)) ->
    {journal, Unit, Process};
assertion(?THRESHOLD(Count, Window, Duration)) ->
    {settings, [{"maxretry", Count}, {"findtime", Window}, {"bantime", Duration}]};
assertion(?ACTION(Action)) ->
    {settings, [{"action", Action}]};
assertion(?COUNT(Name)) -> {sample, count, Name};
assertion(?IGNORE(Name)) -> {sample, ignore, Name};
assertion(_) -> unknown.

finish(Context, {ok, _}) -> Context;
finish(Context, {error, Reason}) ->
    steps_utils:set_fail(Context, "SSH jail check failed: ~p", [Reason]).

helper(Verb) ->
    Args = ["/usr/bin/sudo", "-n", "--", "/usr/local/sbin/damage-sshd-jail", Verb],
    case exec:run(Args, [sync, stdout, stderr]) of
        {error, Reason} -> {error, {helper_failed, Verb, Reason}};
        Success -> Success
    end.

check(verify) -> helper("verify");
check({sample, Mode, Name}) ->
    case sample(Name) of
        undefined -> {error, {unknown_sample, Name}};
        Line when Mode =:= count -> check_sample(Name, Line, count);
        Line ->
            %% Empty output only proves exclusion if this filter can also match a known event.
            case check_sample("invalid user", sample("invalid user"), count) of
                {ok, _} -> check_sample(Name, Line, ignore);
                Error -> Error
            end
    end;
check(Expectation) ->
    case helper("inspect") of
        {ok, Output} ->
            Lines = string:lexemes(binary_to_list(stdout(Output)), "\n"),
            inspect(Expectation, [string:split(Line, "\t", all) || Line <- Lines]);
        Error -> Error
    end.

inspect({settings, Expected}, Rows) ->
    compare_settings(Expected, Rows);
inspect({journal, Unit, Process}, Rows) ->
    case values("journal", Rows) of
        [Journal] ->
            Alternatives = [string:trim(Match) || Match <- string:split(Journal, "+", all)],
            Expected = ["_SYSTEMD_UNIT=" ++ Unit, "_COMM=" ++ Process],
            case lists:usort(Alternatives) =:= lists:usort(Expected) of
                true -> {ok, Journal};
                false -> {error, {journal_alternatives_mismatch, Unit, Process, Journal}}
            end;
        Other -> {error, {invalid_inspection_field, "journal", Other}}
    end.

compare_settings([{Key, Expected} | Rest], Rows) ->
    case values(Key, Rows) of
        [Expected] -> compare_settings(Rest, Rows);
        Actual -> {error, {setting_mismatch, Key, {expected, Expected}, {got, Actual}}}
    end;
compare_settings([], _) -> {ok, matched}.

values(Key, Rows) -> [Value || [Field, Value] <- Rows, Field =:= Key].

stdout(Output) -> iolist_to_binary(proplists:get_value(stdout, Output, [])).

%% Use the installed jail's options. A fail2ban-regex without named-jail
%% resolution or -o ip support must fail the positive fixtures.
check_sample(Name, Line, Mode) ->
    Args = ["/usr/bin/fail2ban-regex", "-c", "/etc/fail2ban", "--usedns=no",
            "-o", "ip", Line, "sshd[logtype=journal]"],
    case exec:run(Args, [sync, stdout, stderr]) of
        {ok, Output} ->
            case {Mode, stdout(Output)} of
                {count, <<?IP>>} -> {ok, matched};
                {count, <<?IP, "\n">>} -> {ok, matched};
                {ignore, <<>>} -> {ok, ignored};
                {_, Actual} ->
                    Errors = iolist_to_binary(proplists:get_value(stderr, Output, [])),
                    {error, {filter_sample_mismatch, Name, Mode, Actual, Errors}}
            end;
        {error, Reason} -> {error, {filter_sample_failed, Name, Reason}}
    end.

%% Journal-shaped fixtures only. No sample text or addresses come from a feature.
sample("invalid user") ->
    "sshd-session[731]: Invalid user web_admin from " ?IP " port 44586";
sample("key exchange negotiation failure") ->
    "sshd-session[731]: Unable to negotiate with " ?IP " port 41484: "
    "no matching key exchange method found. Their offer: ecdh-sha2-nistp256 [preauth]";
sample("preauthentication disconnect") ->
    "sshd-session[731]: Connection closed by authenticating user root " ?IP " port 33702 [preauth]";
sample("preauthentication timeout") ->
    "sshd[731]: Timeout before authentication for connection from " ?IP " to 192.0.2.1, pid = 245056";
sample("invalid SSH banner") ->
    "sshd-session[731]: banner exchange: Connection from " ?IP " port 55648: invalid format [preauth]";
sample("non-PQ key exchange warning") ->
    "sshd-session[731]: WARNING: connection from " ?IP " port 44586 is not using a post-quantum "
    "key exchange algorithm: \"curve25519-sha256\" [preauth]";
sample("successful public-key login") ->
    "sshd-session[731]: Accepted publickey for operator from " ?IP " port 44586 ssh2";
sample(_) -> undefined.
