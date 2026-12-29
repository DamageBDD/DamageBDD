%% Static navigation links from the origin selected by steps_http.
-module(steps_linkcheck).
-license("Apache-2.0").
-export([step/6, step_dry/6, matches_step/1]).

-define(CHECK(P, D, L), ["I recursively check links from", P, "to depth", D,
                          "with at most", L, "requests"]).
-define(NO_BROKEN, ["there should be no broken links"]).

matches_step(?CHECK(_, _, _)) -> true;
matches_step(?NO_BROKEN) -> true;
matches_step(_) -> false.

%% The HTTP Given may not have populated base_url during preview. Validate
%% syntax and quote the maximum request cost without doing any I/O.
step_dry(Config, Context, <<"When">> = KW, N, ?CHECK(Path, Depth, Limit) = Parts, Args) ->
    prepare(Config, Context, Path, Depth, Limit, fun(C, #{limit := Max}) ->
        meter(Config, C, KW, N, Parts, Args, Max)
    end);
step_dry(Config, Context, <<"Then">> = KW, N, ?NO_BROKEN = Parts, Args) ->
    steps_utils:step_dry(Config, Context, KW, N, Parts, Args).

step(Config, Context, <<"When">>, N, ?CHECK(Path, Depth, Limit) = Parts, Args) ->
    KW = <<"When">>,
    case proplists:get_value(dry_run, Config, false) of
        true -> step_dry(Config, Context, KW, N, Parts, Args);
        false ->
            prepare(Config, Context, Path, Depth, Limit, fun(C, Options) ->
                Base = maps:get(base_url, C, undefined),
                Owner = maps:get(public_key, C, undefined),
                case damage_linkcheck:run(Base, Owner, Options) of
                    {ok, #{requests := Requests} = Report} ->
                        C1 = meter(Config, C#{link_check => Report}, KW, N, Parts, Args, Requests),
                        print_report(Config, C1, KW, N, Report),
                        C1;
                    {error, Why} -> C#{fail => message(Why)}
                end
            end)
    end;
step(_Config, Context, <<"Then">>, _N, ?NO_BROKEN, _Args) ->
    case maps:get(link_check, Context, undefined) of
        #{complete := true, broken_count := 0, requests := Requests} when Requests > 0 -> Context;
        #{broken := _, incomplete := _} = Report -> Context#{fail => summary(Report)};
        _ -> Context#{fail => <<"Run a link check before asserting its result">>}
    end.

prepare(Config, Context, Path, Depth, Limit, Fun) ->
    C = maps:remove(link_check, Context),
    case {proplists:get_value(concurrency, Config, 1), damage_linkcheck:options(Path, Depth, Limit)} of
        {1, {ok, Options}} -> Fun(C, Options);
        {1, {error, _}} ->
            C#{fail => <<"Use a path starting with /, depth 0 to 8 and 1 to 200 requests">>};
        _ -> C#{fail => <<"Recursive link checks require concurrency = 1">>}
    end.

meter(Config, Context, KW, N, Parts, Args, Units) ->
    C = steps_utils:step_dry(Config, Context, KW, N, Parts, Args),
    C#{step_spend => maps:get(step_spend, C) * max(1, Units)}.

message(invalid_server) ->
    <<"Set the HTTP(S) server before checking links, without credentials, query or fragment">>;
message(monitor_target_not_authorized) ->
    <<"Verify the server in Domains or grant this account the exact monitor origin">>;
message(Why) -> iolist_to_binary([<<"Cannot start link check (">>, atom_to_binary(Why, utf8), <<")">>]).

print_report(Config, C, KW, N, Report) ->
    case proplists:get_value(formatters, Config, []) of
        [] -> ok;
        _ -> formatter:format(Config, print,
            {KW, N, ["Link check"], jsx:encode(Report), C, success})
    end.

summary(#{requests := Requests, broken_count := Count, broken := Broken, incomplete := Why} = Rpt) ->
    Status = case Why of
        none -> <<>>;
        _ -> [<<", incomplete (">>, atom_to_binary(Why, utf8), <<") at ">>,
            short(maps:get(stopped_at, Rpt, <<>>))]
    end,
    Details = [[<<"\n">>, reason(R), <<" ">>, short(URL), <<" linked from ">>, short(Source)]
        || #{source := Source, url := URL, reason := R} <- lists:sublist(Broken, 5)],
    iolist_to_binary([<<"Link check made ">>, quantity(Requests, <<"request">>),
        <<", found ">>, quantity(Count, <<"failure">>), Status, Details]).

quantity(1, Noun) -> [<<"1 ">>, Noun];
quantity(N, Noun) -> [integer_to_binary(N), <<" ">>, Noun, <<"s">>].

reason(Status) when is_integer(Status) -> [<<"HTTP ">>, integer_to_binary(Status)];
reason(Why) -> atom_to_binary(Why, utf8).

short(<<Prefix:240/binary, _/binary>>) -> <<Prefix/binary, "...">>;
short(URL) -> URL.
