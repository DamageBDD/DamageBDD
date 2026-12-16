%%% NIP-01 validation and NIP-71/NIP-92 media event helpers. OTP 27+.
%%% All externally sourced events MUST pass verify/1 before model insertion.
-module(erm_lens_nostr).
-ifdef(TEST).
-export([signature_result/1]).
-endif.
-export([
    verify/1,
    verifier_status/0,
    event_fields/1,
    validate/1,
    id/1,
    canonical/1,
    post/1,
    tags/2,
    last_tag/2,
    matches/2,
    draft/4,
    picture/5, picture/6,
    reaction/2,
    comment/3,
    hex/1,
    is_hex/2
]).

-spec verify(map()) -> ok | {error, term()}.
verify(E) ->
    case validate(E) of
        ok ->
            try
                Hash = crypto:hash(sha256, canonical(E)),
                case hex(Hash) =:= maps:get(<<"id">>, E) of
                    false ->
                        {error, bad_event_id};
                    true ->
                        Pub = binary:decode_hex(maps:get(<<"pubkey">>, E)),
                        Sig = binary:decode_hex(maps:get(<<"sig">>, E)),
                        verify_signature(Hash, Pub, Sig)
                end
            catch
                _:_ -> {error, verification_failed}
            end;
        Error ->
            Error
    end.

%% Only a missing top-level verifier is "unavailable". An undef from inside
%% its implementation (or another exception) is a local verifier fault, never
%% evidence that an event signature is valid. No fallback accepts unsigned data.
verify_signature(Hash, Pub, Sig) ->
    case verifier_status() of
        #{available := true} ->
            signature_result(fun() -> nostrlib_schnorr:verify(Hash, Pub, Sig) end);
        _ -> {error, schnorr_verifier_unavailable}
    end.

signature_result(Verify) ->
    try Verify() of
        true -> ok;
        _ -> {error, bad_signature}
    catch
        _:_ -> {error, schnorr_verifier_failed}
    end.

%% Availability check only: no crypto work or relay access on a status request.
verifier_status() ->
    Status = case code:ensure_loaded(nostrlib_schnorr) of
        {module, nostrlib_schnorr} ->
            case erlang:function_exported(nostrlib_schnorr, verify, 3) of
                true -> #{available => true, reason => ready};
                false -> #{available => false, reason => missing_verify_api}
            end;
        {error, nofile} -> #{available => false, reason => missing_module};
        _ -> #{available => false, reason => load_failed}
    end,
    Status#{module => nostrlib_schnorr, code_path => code:which(nostrlib_schnorr)}.

%% Strip unsigned extension fields before retention and retransmission.
event_fields(E) ->
    maps:with(
        [
            <<"id">>,
            <<"pubkey">>,
            <<"sig">>,
            <<"created_at">>,
            <<"kind">>,
            <<"content">>,
            <<"tags">>
        ],
        E
    ).

-spec validate(term()) -> ok | {error, invalid_event}.
validate(E) ->
    %% Malformed local terms (including improper tag lists) fail closed too.
    try
        validate_fields(E)
    catch
        _:_ -> {error, invalid_event}
    end.

validate_fields(#{
    <<"id">> := Id,
    <<"pubkey">> := Pub,
    <<"sig">> := Sig,
    <<"created_at">> := T,
    <<"kind">> := K,
    <<"content">> := C,
    <<"tags">> := Tags
}) when
    is_integer(T),
    T >= 0,
    T =< 9007199254740991,
    is_integer(K),
    K >= 0,
    K =< 65535,
    is_binary(C),
    byte_size(C) =< 65536,
    is_list(Tags),
    length(Tags) =< 256
->
    GoodTags = valid_tags(Tags, 256, 98304),
    case
        is_hex(Id, 64) andalso is_hex(Pub, 64) andalso is_hex(Sig, 128) andalso
            utf8(C) andalso GoodTags
    of
        true -> ok;
        false -> {error, invalid_event}
    end;
validate_fields(_) ->
    {error, invalid_event}.

%% Count byte budgets incrementally, without allocating term_to_binary/1 for
%% an attacker-controlled tag tree. Include small per-element framing costs.
valid_tags([], _Left, Budget) ->
    Budget >= 0;
valid_tags([Tag | Rest], Left, Budget) when Left > 0, Budget >= 0 ->
    case tag_budget(Tag, 32, Budget - 2) of
        {ok, Remaining} -> valid_tags(Rest, Left - 1, Remaining);
        error -> false
    end;
valid_tags(_, _, _) ->
    false.

tag_budget([], _Left, Budget) when Budget >= 0 -> {ok, Budget};
tag_budget([V | Rest], Left, Budget) when
    Left > 0,
    is_binary(V),
    byte_size(V) =< 8192,
    Budget >= byte_size(V) + 4
->
    case utf8(V) of
        true -> tag_budget(Rest, Left - 1, Budget - byte_size(V) - 4);
        false -> error
    end;
tag_budget(_, _, _) ->
    error.

utf8(B) -> is_list(unicode:characters_to_list(B, utf8)).
is_hex(B, N) when is_binary(B), byte_size(B) =:= N ->
    lists:all(
        fun(C) ->
            (C >= $0 andalso C =< $9) orelse
                (C >= $a andalso C =< $f)
        end,
        binary_to_list(B)
    );
is_hex(_, _) ->
    false.
hex(B) -> string:lowercase(binary:encode_hex(B)).
id(E) -> hex(crypto:hash(sha256, canonical(E))).

%% NIP-01 canonical JSON; never serialize the entire map to calculate an ID.
%% Preserve UTF-8, do not escape '/' or add whitespace.
canonical(E) ->
    iolist_to_binary([
        "[0,",
        quoted(maps:get(<<"pubkey">>, E)),
        ",",
        integer_to_binary(maps:get(<<"created_at">>, E)),
        ",",
        integer_to_binary(maps:get(<<"kind">>, E)),
        ",",
        array([array([quoted(V) || V <- Tag]) || Tag <- maps:get(<<"tags">>, E)]),
        ",",
        quoted(maps:get(<<"content">>, E)),
        "]"
    ]).
array(Values) -> ["[", lists:join(",", Values), "]"].
quoted(B) -> [$", [escape(C) || <<C>> <= B], $"].
escape($") -> <<"\\\"">>;
escape($\\) -> <<"\\\\">>;
escape(8) -> <<"\\b">>;
escape(9) -> <<"\\t">>;
escape(10) -> <<"\\n">>;
escape(12) -> <<"\\f">>;
escape(13) -> <<"\\r">>;
escape(C) when C < 32 -> io_lib:format("\\u~4.16.0b", [C]);
escape(C) -> C.

tags(E, Name) -> [V || [N, V | _] <- maps:get(<<"tags">>, E, []), N =:= Name].
last_tag(E, Name) ->
    case tags(E, Name) of
        [] -> undefined;
        Values -> lists:last(Values)
    end.

-spec post(map()) -> {ok, map()} | skip.
post(E = #{<<"kind">> := K}) when
    K =:= 20; K =:= 1; K =:= 21; K =:= 22; K =:= 34235; K =:= 34236
->
    %% Hide content warnings; kind-1 replies remain in their thread.
    Warning = lists:any(
        fun([<<"content-warning">> | _]) -> true; (_) -> false end,
        maps:get(<<"tags">>, E, [])
    ),
    Reply = K =:= 1 andalso tags(E, <<"e">>) =/= [],
    Imeta = [
        M
     || [<<"imeta">> | Values] <- maps:get(<<"tags">>, E, []),
        M <- [parse_imeta(Values, E)], M =/= skip
    ],
    %% Legacy video events used top-level url/m/duration tags. Do not turn
    %% arbitrary links into media; only supported direct MP4/WebM sources.
    Legacy = case lists:member(K, [21, 22, 34235, 34236]) of
        true -> case parse_media(#{
            <<"url">> => tag_value(E, <<"url">>, <<>>),
            <<"m">> => tag_value(E, <<"m">>, <<>>),
            <<"x">> => tag_value(E, <<"x">>, <<>>),
            <<"alt">> => tag_value(E, <<"alt">>, <<>>),
            <<"dim">> => tag_value(E, <<"dim">>, <<>>),
            <<"image">> => tag_value(E, <<"image">>, <<>>)
        }, E) of skip -> []; LegacyMedia -> [LegacyMedia] end;
        false -> []
    end,
    Content = case K of
        1 -> content_media(maps:get(<<"content">>, E, <<>>));
        _ -> []
    end,
    %% Never bypass a declared hash/duration by rediscovering the same URL in
    %% content when its imeta is invalid. Unrelated bare URLs still work.
    Declared = [U || [<<"imeta">> | Vs] <- maps:get(<<"tags">>, E, []),
        <<"url ", U/binary>> <- Vs],
    Fallback = [M || M <- Legacy ++ Content,
        not lists:member(maps:get(url, M), Declared)],
    Media = unique_images(Imeta ++ Fallback),
    Images = lists:sublist([M || M <- Media, maps:get(type, M, image) =:= image], 10),
    Videos = lists:sublist([M || M <- Media, maps:get(type, M, image) =:= video], 4),
    case Warning orelse Reply orelse (Images =:= [] andalso Videos =:= []) of
        true -> skip;
        false ->
            {ok, #{
                event => E,
                id => maps:get(<<"id">>, E),
                author => maps:get(<<"pubkey">>, E),
                created_at => maps:get(<<"created_at">>, E),
                caption => maps:get(<<"content">>, E),
                title => tag_value(E, <<"title">>, <<>>),
                hashtags => lists:usort([string:lowercase(T) || T <- tags(E, <<"t">>)]),
                media_type => case Videos of [] -> image; _ -> video end,
                short_form => lists:member(K, [1, 22, 34236]),
                images => Images,
                videos => Videos
            }}
    end;
post(_) -> skip.

tag_value(E, Key, Default) ->
    case last_tag(E, Key) of undefined -> Default; Value -> Value end.

parse_imeta(Values, E) ->
    Fields = lists:foldl(
        fun(V, A) ->
            case binary:split(V, <<" ">>) of
                [Key, Value] -> A#{Key => Value};
                _ -> A
            end
        end, #{}, Values
    ),
    parse_media(Fields, E).

parse_media(Fields, E) ->
    Url = maps:get(<<"url">>, Fields, <<>>),
    Mime0 = normalize_mime(maps:get(<<"m">>, Fields, <<>>)),
    Hash = maps:get(<<"x">>, Fields, <<>>),
    Type = media_type(Mime0, Url),
    Duration = duration(maps:get(<<"duration">>, Fields,
        tag_value(E, <<"duration">>, <<>>))),
    case safe_url(Url) andalso Type =/= unsupported andalso
        (Hash =:= <<>> orelse is_hex(Hash, 64)) andalso
        (Type =/= video orelse Duration =/= invalid)
    of
        true ->
            Base = #{url => Url, mime => media_mime(Type, Mime0, Url),
                alt => maps:get(<<"alt">>, Fields, <<>>), sha256 => Hash},
            case Type of
                image -> Base;
                video -> Base#{type => video, duration => Duration,
                    thumbnail => safe_thumbnail(maps:get(<<"image">>, Fields, <<>>)),
                    dimensions => maps:get(<<"dim">>, Fields, <<>>)}
            end;
        false -> skip
    end.

%% Real relay events often include codecs in the MIME value. The downloader
%% verifies the actual container; keep only the normalized media type here.
normalize_mime(Mime) ->
    [Base | _] = binary:split(Mime, <<";">>),
    string:lowercase(string:trim(Base)).

media_type(Mime, Url) ->
    case lists:member(Mime, [<<"video/mp4">>, <<"video/webm">>]) orelse
        (Mime =:= <<>> andalso video_extension(Url)) of
        true -> video;
        false -> case image_mime(Mime) orelse
            (Mime =:= <<>> andalso image_extension(Url)) of
                true -> image;
                false -> unsupported
            end
    end.
media_mime(video, <<>>, Url) ->
    case re:run(Url, <<"\\.webm(?:[?]|$)">>, [caseless, {capture, none}]) of
        match -> <<"video/webm">>;
        _ -> <<"video/mp4">>
    end;
media_mime(_, Mime, _) -> Mime.
video_extension(Url) ->
    re:run(Url, <<"\\.(mp4|webm)(?:[?]|$)">>, [caseless, {capture, none}]) =:= match.
safe_thumbnail(Url) ->
    case safe_url(Url) of true -> Url; false -> <<>> end.

%% Duration is only a discovery hint; the media worker verifies real duration.
%% Malformed/negative values cannot bypass the configured duration limit.
duration(<<>>) -> undefined;
duration(B) when is_binary(B), byte_size(B) =< 24 ->
    case re:run(B, <<"^[0-9]+(?:\\.[0-9]+)?$">>, [{capture, none}]) of
        match ->
            try
                N = case binary:match(B, <<".">>) of
                    nomatch -> binary_to_integer(B);
                    _ -> binary_to_float(B)
                end,
                case N > 0 andalso N =< 86400 of true -> N; false -> invalid end
            catch _:_ -> invalid end;
        nomatch -> invalid
    end;
duration(_) -> invalid.
image_mime(M) ->
    lists:member(M, [
        <<"image/png">>,
        <<"image/jpeg">>,
        <<"image/webp">>,
        <<"image/gif">>,
        <<"image/avif">>,
        <<"image/apng">>
    ]).
image_extension(Url) ->
    re:run(
        Url,
        <<"\\.(png|jpe?g|webp|gif|avif)(?:[?#]|$)">>,
        [caseless, {capture, none}]
    ) =:= match.
safe_url(<<"https://", _/binary>> = Url) when byte_size(Url) =< 4096 ->
    %% DNS/IP policy remains in the pinned HTTPS decoder, never in GTK.
    try
        #{scheme := <<"https">>, host := Host} = U = uri_string:parse(Url),
        byte_size(Host) > 0 andalso
            not maps:is_key(userinfo, U) andalso
            not maps:is_key(fragment, U) andalso
            maps:get(port, U, 443) =:= 443 andalso
            lists:all(fun(X) -> X > 32 andalso X =/= 127 end, binary_to_list(Url))
    catch
        _:_ -> false
    end;
safe_url(_) ->
    false.
content_media(C) ->
    case re:run(C, <<"https://[^\\s<>\\\"]+">>, [global, {capture, first, binary}]) of
        {match, URLs} ->
            [M || [U] <- URLs,
                M <- [parse_media(#{<<"url">> => U}, #{})], M =/= skip];
        nomatch -> []
    end.
unique_images(Images) ->
    {_, Rev} = lists:foldl(
        fun(M, {Seen, A}) ->
            U = maps:get(url, M),
            case maps:is_key(U, Seen) of
                true -> {Seen, A};
                false -> {Seen#{U => true}, [M | A]}
            end
        end,
        {#{}, []},
        Images
    ),
    lists:reverse(Rev).

%% Also enforce subscriptions locally: a relay is not a trusted query engine.
matches(E, F) ->
    lists:all(
        fun
            ({<<"kinds">>, Ks}) ->
                lists:member(maps:get(<<"kind">>, E, -1), Ks);
            ({<<"authors">>, Ps}) ->
                lists:member(maps:get(<<"pubkey">>, E, <<>>), Ps);
            ({<<"ids">>, Ids}) ->
                lists:member(maps:get(<<"id">>, E, <<>>), Ids);
            ({<<"since">>, T}) ->
                maps:get(<<"created_at">>, E, -1) >= T;
            ({<<"until">>, T}) ->
                maps:get(<<"created_at">>, E, T + 1) =< T;
            ({<<$#, Name/binary>>, Values}) ->
                lists:any(fun(V) -> lists:member(V, Values) end, tags(E, Name));
            ({<<"limit">>, _}) ->
                true;
            (_) ->
                false
        end,
        maps:to_list(F)
    ).

draft(Pub, Kind, Content, Tags) ->
    #{
        <<"pubkey">> => Pub,
        <<"kind">> => Kind,
        <<"content">> => Content,
        <<"created_at">> => erlang:system_time(second),
        <<"tags">> => Tags
    }.
picture(Pub, Url, Mime, Alt, Caption) ->
    picture(Pub, Url, Mime, Alt, Caption, <<"Picture">>).
picture(Pub, Url, Mime, Alt, Caption, Title) ->
    case
        is_hex(Pub, 64) andalso safe_url(Url) andalso image_mime(Mime) andalso
            is_binary(Alt) andalso byte_size(Alt) =< 8000 andalso utf8(Alt) andalso
            is_binary(Caption) andalso byte_size(Caption) =< 65536 andalso utf8(Caption) andalso
            is_binary(Title) andalso byte_size(Title) > 0 andalso byte_size(Title) =< 256 andalso
            utf8(Title)
    of
        true ->
            {ok,
                draft(Pub, 20, Caption, [
                    [<<"title">>, Title],
                    [
                        <<"imeta">>,
                        <<"url ", Url/binary>>,
                        <<"m ", Mime/binary>>,
                        <<"alt ", Alt/binary>>
                    ],
                    [<<"m">>, Mime]
                ])};
        false ->
            {error, invalid_image_url_or_mime}
    end.
reaction(Pub, E) ->
    draft(Pub, 7, <<"+">>, [
        [<<"e">>, maps:get(<<"id">>, E)],
        [<<"p">>, maps:get(<<"pubkey">>, E)],
        [<<"k">>, integer_to_binary(maps:get(<<"kind">>, E))]
    ]).
comment(Pub, E, Text) ->
    Id = maps:get(<<"id">>, E),
    Author = maps:get(<<"pubkey">>, E),
    K = integer_to_binary(maps:get(<<"kind">>, E)),
    case K of
        <<"1">> ->
            draft(Pub, 1, Text, [
                [<<"e">>, Id, <<>>, <<"root">>],
                [<<"p">>, Author]
            ]);
        _ ->
            draft(Pub, 1111, Text, [
                [<<"E">>, Id, <<>>, Author],
                [<<"K">>, K],
                [<<"P">>, Author],
                [<<"e">>, Id, <<>>, Author],
                [<<"k">>, K],
                [<<"p">>, Author]
            ])
    end.
