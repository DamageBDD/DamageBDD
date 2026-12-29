%% Bounded, anonymous same-origin navigation checks. Only the monitor's
%% authorized, pinned target can supply the connection address.
-module(damage_linkcheck).
-license("Apache-2.0").
-export([options/3, run/3, check/3]).

-define(MAX_HOPS, 5).
-define(MAX_REFS, 2048).
-define(MAX_BODY, 1048576).
-define(TIME_MS, 60000).
-define(MAX_FINDINGS, 25).

-record(crawl, {
    origin, depth, limit, deadline, fetch,
    queue = queue:new(), scheduled = #{}, visited = #{},
    skipped = 0, redirects = 0, count = 0, findings = [], incomplete = none, stopped_at = <<>>
}).

%% A root-relative path cannot select a different authority in dry or live runs.
options(Path0, Depth0, Limit0) ->
    try
        Path = iolist_to_binary(Path0),
        <<"/", _/binary>> = Path,
        false = is_network_path(Path),
        {ok, <<"https://example.invalid", Canonical/binary>>} =
            resolve(Path, <<"https://example.invalid/">>),
        %% Leave room for the longest authorized host and port.
        true = byte_size(Canonical) =< 3800,
        Depth = number(Depth0),
        Limit = number(Limit0),
        true = Depth >= 0 andalso Depth =< 8 andalso Limit >= 1 andalso Limit =< 200,
        {ok, #{path => Canonical, depth => Depth, limit => Limit}}
    catch _:_ -> {error, invalid_link_check_options} end.

is_network_path(<<"//", _/binary>>) -> true;
is_network_path(_) -> false.

number(N) when is_integer(N) -> N;
number(S) ->
    B = iolist_to_binary(S),
    true = byte_size(B) =< 3,
    binary_to_integer(B).

run(Base, Owner, Options) ->
    case damage_monitor_target:parse_url(Base) of
        {ok, Target} ->
            case damage_monitor_target:authorize(Target, Owner) of
                ok ->
                    case damage_monitor_target:pin(Target, Owner) of
                        {ok, Pinned} ->
                            Fetch = fun(Path, Left) -> request(Pinned, Path, Left) end,
                            {ok, check(Pinned, Options, Fetch)};
                        Error -> Error
                    end;
                Error -> Error
            end;
        _ -> {error, invalid_server}
    end.

request(#{ip := IP, port := Port, scheme := Scheme, authority := Host} = Target, Path, Left) ->
    Connect = min(3000, Left div 2),
    Opts = #{proxy => direct, protocols => [http], retry => 0, close => true,
        tcp_opts => case tuple_size(IP) of 8 -> [inet6]; _ -> [inet] end,
        max_response_bytes => ?MAX_BODY, timeout => min(7000, Left - Connect),
        connect_timeout => Connect, decode => raw},
    Headers = [{<<"host">>, Host}, {<<"accept-encoding">>, <<"identity">>},
        {<<"user-agent">>, <<"DamageBDD-linkcheck/1">>}],
    try
        Transport = case Scheme of
            <<"https">> -> Opts#{transport => tls, tls_opts => damage_monitor_target:tls_options(Target)};
            <<"http">> -> Opts#{transport => tcp}
        end,
        damage_gun:request(get, inet:ntoa(IP), Port, Path, Headers, <<>>, Transport)
    catch _:_ -> {error, network_or_tls_error} end.

%% The same traversal is used by production and by deterministic fixture tests.
%% Fetch receives only an origin-form path (including query) and remaining time.
check(#{origin := Origin}, #{path := Path, depth := Depth, limit := Limit}, Fetch) ->
    <<"/", _/binary>> = Path,
    Root = <<Origin/binary, Path/binary>>,
    C = #crawl{origin = Origin, depth = Depth, limit = Limit, fetch = Fetch,
        deadline = erlang:monotonic_time(millisecond) + ?TIME_MS},
    Result = walk(enqueue(Root, 0, <<"seed">>, C)),
    #{start_url => redact(Root), max_depth => Depth, max_requests => Limit,
        requests => map_size(Result#crawl.visited), redirects => Result#crawl.redirects,
        skipped => Result#crawl.skipped, complete => Result#crawl.incomplete =:= none,
        incomplete => Result#crawl.incomplete, stopped_at => Result#crawl.stopped_at,
        broken_count => Result#crawl.count,
        broken => lists:reverse(Result#crawl.findings)}.

%% Breadth-first ordering gives the shortest discovered depth precedence.
%% Bound the queue itself, including duplicate-heavy and query-generated sites.
enqueue(URL, D, Source, #crawl{scheduled = Known, queue = Q, limit = Limit} = C) ->
    case maps:is_key(URL, Known) of
        true -> C;
        false when map_size(Known) >= Limit -> incomplete(request_limit, URL, C);
        false -> C#crawl{scheduled = Known#{URL => true}, queue = queue:in({URL, D, Source}, Q)}
    end.

walk(#crawl{queue = Q} = C) ->
    case queue:out(Q) of
        {empty, _} -> C;
        {{value, {URL, D, Source}}, Rest} ->
            walk(visit(URL, D, Source, [], C#crawl{queue = Rest}))
    end.

%% Redirects consume requests but not link depth. Follow immediately so a
%% redirect to a queued page expands it at the correct depth, exactly once.
visit(URL, D, Source, Chain, #crawl{visited = Seen, limit = Limit, deadline = End} = C) ->
    Left = End - erlang:monotonic_time(millisecond),
    case lists:member(URL, Chain) of
        true -> broken(Source, URL, redirect_loop, C);
        false when length(Chain) > ?MAX_HOPS -> broken(Source, URL, redirect_limit, C);
        false when is_map_key(URL, Seen) ->
            %% Replay cached redirect edges, never their requests. A long
            %% chain must fail even when its suffix was visited first.
            case maps:get(URL, Seen) of
                {redirect, Next} -> visit(Next, D, URL, [URL | Chain], C);
                _ -> C
            end;
        false when map_size(Seen) >= Limit -> incomplete(request_limit, URL, C);
        false when Left < 2 -> incomplete(time_limit, URL, C);
        false ->
            #crawl{origin = Origin, fetch = Fetch} = C,
            N = byte_size(Origin),
            <<Origin:N/binary, Path/binary>> = URL,
            C1 = C#crawl{visited = Seen#{URL => true}},
            C2 = handle(Fetch(Path, Left), URL, D, Source, Chain, C1),
            case erlang:monotonic_time(millisecond) >= End of
                true -> incomplete(time_limit, URL, C2);
                false -> C2
            end
    end.

handle({ok, #{status := S, headers := H}}, URL, D, _Source, Chain, C)
        when S =:= 301; S =:= 302; S =:= 303; S =:= 307; S =:= 308 ->
    C1 = C#crawl{redirects = C#crawl.redirects + 1},
    case resolve(header(<<"location">>, H), URL) of
        {ok, Next} ->
            case internal(Next, C#crawl.origin) of
                true ->
                    Visited = (C1#crawl.visited)#{URL => {redirect, Next}},
                    visit(Next, D, URL, [URL | Chain], C1#crawl{visited = Visited});
                false -> broken(URL, Next, external_redirect, C1)
            end;
        _ -> broken(URL, URL, invalid_redirect, C1)
    end;
handle({ok, #{status := S, headers := H, body := B}}, URL, D, _Source, _, C)
        when S >= 200, S < 300, D < C#crawl.depth ->
    [Type | _] = binary:split(header(<<"content-type">>, H), <<";">>),
    case lower(trim(Type)) of
        T when T =:= <<"text/html">>; T =:= <<"application/xhtml+xml">> ->
            case lower(header(<<"content-encoding">>, H)) of
                _ when S =:= 206 -> incomplete(partial_html, URL, C);
                E when E =:= <<>>; E =:= <<"identity">> ->
                    expand(damage_link_html:links(B, ?MAX_REFS), URL, D, C);
                _ -> incomplete(unsupported_encoding, URL, C)
            end;
        _ when D =:= 0 -> incomplete(non_html_seed, URL, C);
        _ -> C
    end;
handle({ok, #{status := S}}, _, _, _, _, C) when S >= 200, S < 300 -> C;
handle({ok, #{status := S}}, URL, _, Source, _, C) ->
    broken(Source, URL, S, C);
handle({error, response_too_large}, URL, _, _, _, C) ->
    incomplete(response_too_large, URL, C);
handle({error, _}, URL, _, Source, _, C) ->
    broken(Source, URL, network_or_tls_error, C).

header(Key, Headers) ->
    case [V || {K, V} <- Headers, lower(K) =:= Key] of
        [Value | _] -> trim(Value);
        [] -> <<>>
    end.

%% HTTP header bytes need not form a valid Unicode string.
lower(B) ->
    << <<(if C >= $A, C =< $Z -> C + 32; true -> C end)>> || <<C>> <= B >>.

trim(B) -> list_to_binary(string:trim(binary_to_list(B), both, " \t")).

expand({error, Why}, URL, _D, C) -> incomplete(Why, URL, C);
expand({ok, Base, Hrefs}, URL, D, C) ->
    %% An external base also changes the meaning of root-relative references.
    %% Resolve against it, then gate each resulting URL independently.
    case document_base(Base, URL) of
        {ok, Effective} ->
            lists:foldl(fun(Ref, Acc) -> link(Ref, Effective, URL, D + 1, Acc) end, C, Hrefs);
        _ -> incomplete(invalid_base, URL, C)
    end.

document_base(undefined, URL) -> {ok, URL};
document_base(Base, _) when byte_size(Base) > 4096 -> invalid;
document_base(Base, URL) ->
    case trim(Base) of
        <<>> -> {ok, URL};
        <<"#", _/binary>> -> {ok, URL};
        Ref -> resolve(Ref, URL)
    end.

link(Ref, Base, Source, D, C) ->
    case resolve(Ref, Base) of
        {ok, URL} ->
            case internal(URL, C#crawl.origin) of
                true -> enqueue(URL, D, Source, C);
                false -> skip(C)
            end;
        skip -> skip(C);
        invalid -> broken(Source, <<"(invalid href)">>, invalid_url, C)
    end.

skip(C) -> C#crawl{skipped = C#crawl.skipped + 1}.

%% Resolve before comparing origins. Never pass an absolute URL or a Host
%% value derived from an HTML attribute to the HTTP client.
resolve(Ref, Base) when is_binary(Ref), byte_size(Ref) =< 4096 ->
    try
        R = string:trim(Ref),
        case re:run(R, <<"^(?:#|$|(?!https?:)[a-z][a-z0-9+.-]*:)">>, [caseless, {capture, none}]) of
            match -> skip;
            nomatch ->
                nomatch = re:run(R, <<"[\\x00-\\x1f\\x7f\\\\]|%(?:[01][0-9a-f]|7f|5c)">>,
                    [caseless, {capture, none}]),
                %% Encode spaces and UTF-8 without double-escaping existing %HH sequences.
                Encoded = uri_string:quote(R, ":/?#[]@!$&'()*+,;=%"),
                Parsed = uri_string:normalize(uri_string:resolve(Encoded, Base), [return_map]),
                #{scheme := S, host := Host, path := <<"/", _/binary>> = Path} = Parsed,
                false = is_network_path(Path),
                Port = maps:get(port, Parsed, 80),
                true = is_integer(Port) andalso Port > 0 andalso Port =< 65535,
                true = S =:= <<"http">> orelse S =:= <<"https">>,
                true = Host =/= <<>>,
                false = maps:is_key(userinfo, Parsed),
                URL = uri_string:recompose(maps:remove(fragment, Parsed)),
                true = byte_size(URL) =< 4096,
                {ok, URL}
        end
    catch _:_ -> invalid end;
resolve(_, _) -> invalid.

internal(URL, Origin) ->
    N = byte_size(Origin),
    case URL of
        <<Origin:N/binary, "/", _/binary>> -> true;
        _ -> false
    end.

incomplete(Why, URL, #crawl{incomplete = none} = C) ->
    C#crawl{incomplete = Why, stopped_at = redact(URL)};
incomplete(_, _, C) -> C.

broken(Source, URL, Why, #crawl{count = Count, findings = Findings} = C) ->
    Updated = case Count < ?MAX_FINDINGS of
        true -> [#{source => redact(Source), url => redact(URL), reason => Why} | Findings];
        false -> Findings
    end,
    C#crawl{count = Count + 1, findings = Updated}.

redact(URL) ->
    case binary:split(URL, <<"?">>) of
        [Path, _] -> <<Path/binary, "?[redacted]">>;
        _ -> URL
    end.
