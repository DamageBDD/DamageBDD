%% Ektoplazm release adapter. No global/default licence is inferred.
%% Only a release's own entry and explicit licensing paragraph are trusted.
-module(erm_dj_ektoplazm).
-export([discover/0, discover/1, parse_discovery/1, fetch_release/1, parse_release/2,
         catalog_seeds/0, catalog_page/1, parse_catalog_page/2, media_url/2,
         release_url/1, parse_license/1]).

-define(LISTING, <<"https://ektoplazm.com/free-music">>).
-define(MAX_HTML, 2097152).

discover() -> discover(20).
discover(Limit) when is_integer(Limit), Limit > 0, Limit =< 100 ->
    case erm_dj_http:get(?LISTING) of
        {ok, Html} ->
            case parse_discovery(Html) of
                {ok, URLs} -> {ok, lists:sublist(URLs, Limit)};
                E -> E
            end;
        E -> E
    end;
discover(_) -> {error, invalid_limit}.

parse_discovery(Html) when is_binary(Html), byte_size(Html) =< ?MAX_HTML ->
    URLs = unique([U || Raw <- capture_all(Html, <<"<a\\b[^>]*href=[\"']([^\"']+)[\"']">>),
                        {ok, U} <- [release_url(decode(Raw))]]),
    {ok, lists:sublist(URLs, 100)};
parse_discovery(_) -> {error, invalid_html}.

fetch_release(URL) ->
    case release_url(URL) of
        {ok, Safe} ->
            case erm_dj_http:get(Safe) of
                {ok, HTML} -> parse_release(HTML, Safe);
                E -> E
            end;
        E -> E
    end.

%% Sample these styles first. The final stream spans the site's entire catalog.
catalog_seeds() ->
    [<<"https://ektoplazm.com/style/", S/binary>> ||
        S <- [<<"ambient">>, <<"goa">>, <<"techno">>, <<"darkpsy">>, <<"psy-dub">>]]
    ++ [?LISTING].

catalog_page(URL) ->
    case listing(URL) of
        {ok, _, _} ->
            case erm_dj_http:get(URL) of
                {ok, Html} -> parse_catalog_page(Html, URL);
                Error -> Error
            end;
        Error -> Error
    end.

%% A catalog page embeds complete release entries. Hash the release's actual
%% licence paragraphs, whose bytes are independent of pagination and player IDs.
parse_catalog_page(Html, URL) when is_binary(Html), byte_size(Html) =< ?MAX_HTML ->
    try
        {ok, Stream, Number} = listing(URL),
        {ok, Posts} = posts(Html, []),
        Results = [catalog_release(Post) || Post <- Posts],
        Releases = [R || {ok, R} <- Results],
        {ok, Next} = next_page(Html, URL, Stream, Number),
        {ok, #{releases => Releases, next => Next, skipped => length(Posts) - length(Releases)}}
    catch
        error:{badmatch, {error, Reason}} -> {error, Reason};
        _:_ -> {error, invalid_catalog_page}
    end;
parse_catalog_page(_, _) -> {error, invalid_html}.

posts(Html, Acc) ->
    case take_element(<<"div">>, <<"post">>, Html) of
        {ok, Post, Rest} -> posts(Rest, [Post | Acc]);
        {error, missing_release_content} when Acc =/= [] -> {ok, lists:reverse(Acc)};
        Error -> Error
    end.

listing(URL) ->
    case erm_dj_http:validate_url(URL) of
        {ok, Safe} ->
            P = uri_string:parse(Safe),
            Pattern = <<"^/((?:section/)?free-music|style/[a-z0-9-]+)(?:/page/([1-9][0-9]{0,5}))?/?$">>,
            case {maps:is_key(query,P), re:run(maps:get(path, P, <<>>), Pattern, [{capture,[1,2],binary}])} of
                {false, {match,[Name, N]}} ->
                    Stream = case Name of <<"free-music">> -> <<"section/free-music">>; _ -> Name end,
                    {ok, Stream, case N of <<>> -> 1; _ -> binary_to_integer(N) end};
                _ -> {error, invalid_catalog_url}
            end;
        Error -> Error
    end.

next_page(Html, URL, Stream, Current) ->
    Tags = capture_all(Html, <<"(<(?:link|a)\\b[^>]*>)">>),
    Candidates = [attr(Tag, <<"href">>) || Tag <- Tags,
        lists:member(<<"next">>, binary:split(attr(Tag, <<"rel">>), <<" ">>, [global]))],
    case Candidates of
        [] -> {ok, none};
        _ ->
            Number = Current + 1,
            case lists:any(fun(Href) ->
                Href =/= <<>> andalso listing(uri_string:resolve(decode(Href), URL)) =:= {ok, Stream, Number}
            end, Candidates) of
                true ->
                    %% /free-music/page/N is advertised in the pager on some pages
                    %% but returns a 404. The canonical category path is /section/.
                    {ok, <<"https://ektoplazm.com/", Stream/binary, "/page/", (integer_to_binary(Number))/binary>>};
                false -> {error, invalid_catalog_next}
            end
    end.

catalog_release(Post) ->
    Heading = heading(Post),
    case release_url(decode(first_capture(Heading, <<"<a\\b[^>]*href=[\"']([^\"']+)[\"']">>, <<>>))) of
        {ok, URL} -> parse_post(Post, URL, catalog);
        Error -> Error
    end.

parse_release(Html, URL) when is_binary(Html), byte_size(Html) =< ?MAX_HTML ->
    case {release_url(URL), first_element(<<"div">>, <<"post">>, Html)} of
        {{ok, PageURL}, {ok, Post}} -> parse_post(Post, PageURL, {detail, digest(Html)});
        {{error, _} = E, _} -> E;
        {_, E} -> E
    end;
parse_release(_, _) -> {error, invalid_html}.

parse_post(Post, PageURL, Mode) ->
    try
        {ok, Entry} = first_element(<<"div">>, <<"entry">>, Post),
        {ok, Rights} = rights(Entry, PageURL, Mode),
        Name = text(heading(Post)),
        true = byte_size(Name) > 0,
        {Artist, Album} = artist_album(Name),
        Header = first_capture(Post, <<"<h3\\b[^>]*>(.*?)</h3>">>, <<>>),
        Tags = unique([string:lowercase(text(T)) || T <-
             capture_all(Header, <<"<a\\b[^>]*href=[\"'](?:https://(?:www\\.)?ektoplazm\\.com)?/style/[^\"']*[\"'][^>]*>(.*?)</a>">>)]),
        Downloads = downloads(Entry),
        Base = Rights#{source => ektoplazm, artist => Artist, album => Album,
                       source_url => PageURL, tags => Tags},
        WithArchive = case [U || #{encoding := mp3, url := U} <- Downloads] of
            [U | _] -> Base#{archive_url => U};
            [] -> Base
        end,
        Tracks = tracks(Entry, WithArchive, Mode),
        {ok, Base#{id => digest(PageURL), title => Album, display_title => Name,
                   tracks => Tracks, downloads => Downloads}}
    catch
        error:{badmatch, {error, Reason}} -> {error, Reason};
        error:{badmatch, false} -> {error, missing_release_title};
        _:_ -> {error, invalid_release_page}
    end.

heading(Post) -> first_capture(Post, <<"<h[12]\\b[^>]*>(.*?)</h[12]>">>, <<>>).

rights(Entry, PageURL, Mode) ->
    case release_license(Entry) of
        {ok, Licence, Paragraphs} ->
            {Kind, Hash} = case Mode of
                catalog -> {catalog_release_license_paragraphs, digest(iolist_to_binary(Paragraphs))};
                {detail, H} -> {release_page_assertion, H}
            end,
            {ok, #{license => Licence, license_evidence => #{page_url => PageURL,
                 html_sha256 => Hash, kind => Kind, license_url => maps:get(url, Licence)}}};
        {error, Reason} when Mode =:= catalog -> {ok, #{license_status => Reason}};
        Error -> Error
    end.

downloads(Entry) ->
    Links = capture_all(Entry, <<"(<a\\b[^>]*>)">>),
    unique([#{url => U, format => zip, encoding => encoding(Tag, U)} ||
               Tag <- Links, {ok,U} <- [media_url(decode(attr(Tag, <<"href">>)), zip)]]).

encoding(Tag, URL) ->
    case string:lowercase(attr(Tag, <<"data-download-format">>)) of
        <<"mp3">> -> mp3;
        <<"flac">> -> flac;
        <<>> ->
            #{path := Path} = uri_string:parse(URL),
            case re:run(uri_string:percent_decode(Path), <<"(?:^|[ _-])(mp3|flac)\\.zip$">>,
                        [caseless, {capture,[1],binary}]) of
                {match, [Enc]} -> case string:lowercase(Enc) of <<"mp3">> -> mp3; _ -> flac end;
                nomatch -> unknown
            end;
        _ -> unknown
    end.

attr(Tag, Name) ->
    first_capture(Tag, <<"(?:^|\\s)",Name/binary,"\\s*=\\s*[\"']([^\"']*)[\"']">>, <<>>).

tracks(Entry, Base, Mode) ->
    Parts = lists:append([re:split(TL, <<"<br\\s*/?\\s*>">>, [caseless,{return,binary}]) ||
        TL <- capture_all(Entry, <<"<div\\b[^>]*class=[\"']tl[\"'][^>]*>(.*?)</div>">>)]),
    Rows = [Row || Row <- Parts, string:trim(Row) =/= <<>>],
    %% Keep a URL slot even if one link is invalid. Compilations sometimes
    %% have one album teaser for many tracks. Neither case justifies guessing.
    Audio = audio_slots(Entry),
    Slots = case length(Rows) =:= length(Audio) of
        true -> Audio;
        false -> lists:duplicate(length(Rows), none)
    end,
    Pairs = lists:zip(Rows, Slots),
    Catalog = [T || {N, {Row, Slot}} <- lists:enumerate(Pairs),
                    {ok,T} <- [track(Row, N, Slot, Base)]],
    case {Rows, Mode} of
        {[], _} -> orphan_previews(Audio, Base);
        {_, catalog} -> Catalog;
        {_, {detail,_}} -> [T || #{media_url := _} = T <- Catalog]
    end.

%% Older releases can supply a standalone audio link without tracklist rows.
%% Keep that recording discoverable using its original URL-based identity.
orphan_previews(Audio, Base) ->
    URL = maps:get(source_url, Base),
    [begin
         #{path := Path} = uri_string:parse(U),
         (maps:remove(archive_url,Base))#{id => digest(<<URL/binary, "#", U/binary>>),
               title => filename:basename(uri_string:percent_decode(Path)),
               track_number => N, media_url => U, media_kind => preview}
     end || {N,{ok,U}} <- lists:enumerate(Audio)].

audio_slots(Entry) ->
    case first_capture(Entry, <<"\\bdata-tracks=[\"']([^\"']+)[\"']">>, <<>>) of
        <<>> ->
            Links = capture_all(Entry, <<"<(?:a|source|audio)\\b[^>]*(?:href|src)=[\"']([^\"']+)[\"']">>),
            unique([{ok,U} || L <- Links, {ok,U} <- [media_url(decode(L),audio)]]);
        Data ->
            try jsx:decode(decode(Data)) of
                URLs when is_list(URLs) -> [media_url(U, audio) || U <- URLs];
                _ -> []
            catch _:_ -> [] end
    end.

track(Row, N, Slot, #{source_url := URL} = Base) ->
    case span(Row, <<"t">>) of
        <<>> -> error;
        Name ->
            Artist = case span(Row, <<"a">>) of <<>> -> maps:get(artist, Base); A -> A end,
            Title = case span(Row, <<"r">>) of <<>> -> Name; R -> <<Name/binary," ",R/binary>> end,
            Descriptor = Base#{track_number => N, title => Title, artist => Artist},
            T = case Slot of
                {ok, U} -> Descriptor#{id => digest(<<URL/binary, "#", U/binary>>),
                                       media_url => U, media_kind => preview};
                _ -> Descriptor#{id => digest(<<URL/binary,"#track:",(integer_to_binary(N))/binary>>),
                                 media_kind => metadata}
            end,
            {ok, with_tempo(T, span(Row, <<"d">>))}
    end.

span(Row, Class) ->
    text(first_capture(Row, <<"<span\\b[^>]*class=[\"']", Class/binary, "[\"'][^>]*>(.*?)</span>">>, <<>>)).

with_tempo(T, S) ->
    case re:run(S, <<"\\b([1-9][0-9]{0,2})\\s*BPM\\b">>, [caseless,{capture,[1],binary}]) of
        {match, [N]} -> case binary_to_integer(N) of B when B =< 400 -> T#{bpm => B}; _ -> T end;
        nomatch -> T
    end.

release_url(URL) ->
    case erm_dj_http:validate_url(URL) of
        {ok, U} ->
            P = uri_string:parse(U),
            case re:run(maps:get(path, P, <<>>), <<"^/free-music/[a-zA-Z0-9_-]+/?$">>) of
                {match, _} ->
                    case maps:is_key(query, P) of
                        true -> {error, invalid_release_url};
                        false -> {ok, uri_string:recompose(P#{host => <<"ektoplazm.com">>})}
                    end;
                nomatch -> {error, invalid_release_url}
            end;
        E -> E
    end.

media_url(URL, Kind) ->
    case erm_dj_http:validate_url(URL) of
        {ok, U} ->
            #{path := P} = uri_string:parse(U),
            Pattern = case Kind of
                audio -> <<"^/(audio|mp3|files)/.+\\.(mp3|ogg|flac|wav)$">>;
                zip -> <<"^/files/.+\\.zip$">>
            end,
            case re:run(P, Pattern, [caseless]) of
                {match, _} -> {ok, U};
                nomatch -> {error, unsupported_media_url}
            end;
        E -> E
    end.

release_license(Entry) ->
    %% Require a licensing statement inside the release body. A lone CC icon,
    %% linked artist biography or site footer is insufficient evidence.
    Paragraphs = capture_all(Entry, <<"<p\\b[^>]*>(.*?)</p>">>),
    Statements = [P || P <- Paragraphs,
        re:run(text(P), <<"(released under|licensed under|licensed to|licensed.*creative commons)">>, [caseless]) =/= nomatch],
    Links = unique(lists:append([capture_all(P, <<"<a\\b[^>]*href=[\"']([^\"']+)[\"']">>) || P <- Statements])),
    CCLinks = [L || L <- Links, re:run(L, <<"^https?://(?:www\\.)?creativecommons\\.org/">>, [caseless]) =/= nomatch],
    case CCLinks of
        [] -> {error, missing_release_license};
        _ ->
            Parsed = [parse_license(decode(L)) || L <- CCLinks],
            case lists:all(fun({ok, _}) -> true; (_) -> false end, Parsed) of
                false -> {error, unsupported_release_license};
                true ->
                    Licences = unique([L || {ok, L} <- Parsed]),
                    case Licences of [L] -> {ok, L, Statements}; _ -> {error, ambiguous_release_license} end
            end
    end.

parse_license(URL) ->
    case re:run(URL, <<"^https?://(?:www\\.)?creativecommons\\.org/licenses/(by|by-sa|by-nd|by-nc|by-nc-sa|by-nc-nd)/(1\\.0|2\\.0|2\\.5|3\\.0|4\\.0)/?(?:deed(?:\\.[a-z]+)?)?$">>,
                [caseless, {capture, [1, 2], binary}]) of
        {match, [Code0, Version]} ->
            Code = string:lowercase(Code0),
            Canonical = <<"https://creativecommons.org/licenses/", Code/binary, "/", Version/binary, "/">>,
            {ok, #{id => <<"CC-", (string:uppercase(Code))/binary, "-", Version/binary>>,
                   url => Canonical, version => Version,
                   nc => binary:match(Code, <<"nc">>) =/= nomatch,
                   nd => binary:match(Code, <<"nd">>) =/= nomatch,
                   sa => binary:match(Code, <<"sa">>) =/= nomatch}};
        nomatch -> {error, unsupported_license}
    end.

%% Narrow HTML element extraction with balanced same-name tags. This is not
%% an HTML renderer: malformed or changed page structure fails closed.
first_element(Tag, Class, Html) ->
    case take_element(Tag, Class, Html) of
        {ok, Body, _Rest} -> {ok, Body};
        E -> E
    end.

take_element(Tag, Class, Html) ->
    Pattern = <<"<", Tag/binary, "\\b[^>]*>">>,
    case re:run(Html, Pattern, [global, caseless, {capture, first, index}]) of
        {match, Matches} -> find_element(Matches, Tag, Class, Html);
        nomatch -> {error, missing_release_content}
    end.
find_element([], _, _, _) -> {error, missing_release_content};
find_element([[{Start, Len}] | More], Tag, Class, Html) ->
    Open = binary:part(Html, Start, Len),
    Classes = first_capture(Open, <<"\\bclass=[\"']([^\"']*)[\"']">>, <<>>),
    case lists:member(Class, binary:split(Classes, <<" ">>, [global])) of
        true ->
            Tail = binary:part(Html, Start + Len, byte_size(Html) - Start - Len),
            case close_position(Tag, Tail) of
                {ok, N, CloseLen} ->
                    End = N + CloseLen,
                    {ok, binary:part(Tail, 0, N), binary:part(Tail, End, byte_size(Tail)-End)};
                E -> E
            end;
        false -> find_element(More, Tag, Class, Html)
    end.
close_position(Tag, Html) ->
    Pattern = <<"</?", Tag/binary, "\\b[^>]*>">>,
    case re:run(Html, Pattern, [global, caseless, {capture, first, index}]) of
        {match, Matches} -> closing(Matches, Html, 1);
        nomatch -> {error, malformed_release_content}
    end.
closing([], _, _) -> {error, malformed_release_content};
closing([[{Pos, Len}] | More], Html, Depth) ->
    Token = binary:part(Html, Pos, Len),
    New = case Token of <<"</", _/binary>> -> Depth - 1; _ -> Depth + 1 end,
    case New of 0 -> {ok, Pos, Len}; _ -> closing(More, Html, New) end.

capture_all(B, P) ->
    case re:run(B, P, [global, caseless, dotall, {capture, [1], binary}]) of
        {match, Rows} -> [V || [V] <- Rows];
        nomatch -> []
    end.
first_capture(B, P, Default) -> case capture_all(B, P) of [X | _] -> X; [] -> Default end.
text(B) ->
    Stripped = re:replace(B, <<"<[^>]*>">>, <<" ">>, [global, {return, binary}]),
    string:trim(re:replace(decode(Stripped), <<"\\s+">>, <<" ">>, [global, {return, binary}])).
decode(B) ->
    Basic = lists:foldl(fun({From, To}, A) -> binary:replace(A, From, To, [global]) end,
                        B, [{<<"&quot;">>, <<"\"">>}, {<<"&#039;">>, <<"'">>},
                            {<<"&apos;">>, <<"'">>}, {<<"&lt;">>, <<"<">>},
                            {<<"&gt;">>, <<">">>}, {<<"&nbsp;">>, <<" ">>},
                            {<<"&amp;">>, <<"&">>}]),
    decode_numeric(Basic).
decode_numeric(B) ->
    case re:run(B, <<"&#(x[0-9a-fA-F]+|[0-9]+);">>,
                [global, {capture, [0, 1], index}]) of
        {match, Matches} -> iolist_to_binary(decode_entities(Matches, B, 0, []));
        nomatch -> B
    end.
decode_entities([], B, Pos, Acc) ->
    lists:reverse([binary:part(B, Pos, byte_size(B) - Pos) | Acc]);
decode_entities([[{Start, Len}, {DigitStart, DigitLen}] | More], B, Pos, Acc) ->
    Digits = binary:part(B, DigitStart, DigitLen),
    Replacement = try
        N = case Digits of <<"x", Hex/binary>> -> binary_to_integer(Hex, 16); _ -> binary_to_integer(Digits) end,
        Converted = unicode:characters_to_binary([N]),
        case is_binary(Converted) of true -> Converted; false -> <<"?">> end
    catch _:_ -> <<"?">> end,
    Prefix = binary:part(B, Pos, Start - Pos),
    decode_entities(More, B, Start + Len, [Replacement, Prefix | Acc]).
artist_album(Name) ->
    case re:split(Name, <<" +(?:-|", 16#e2, 16#80, 16#93, "|",16#e2,16#80,16#94,") +">>, [{return, binary}, {parts, 2}]) of
        [Artist, Album] -> {Artist, Album};
        _ -> {<<"Various Artists">>, Name}
    end.
unique(L) -> unique(L, #{}, []).
unique([], _, Acc) -> lists:reverse(Acc);
unique([X | Xs], Seen, Acc) ->
    case maps:is_key(X, Seen) of
        true -> unique(Xs, Seen, Acc);
        false -> unique(Xs, Seen#{X => true}, [X | Acc])
    end.
digest(B) -> hex(crypto:hash(sha256, B)).
hex(B) -> string:lowercase(binary:encode_hex(B)).
