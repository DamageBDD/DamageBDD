%% Stream Open Food Facts exports. The world dump is sampled, but daily
%% changes must be complete and valid before publishing any updated rows.
-module(erm_shop_off_bulk).
-include_lib("kernel/include/file.hrl").
-export([read/2, changes/1]).

-define(MAX_ROW, 4194304).
-define(MAX_ITEMS, 300).
-define(MAX_DELTA_BYTES, 1073741824).
-define(MAX_DELTA_ITEMS, 20000).

changes(<<31,139,_/binary>> = Gzip) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z,31,reset),
        Initial = {changes,?MAX_DELTA_BYTES,{<<>>,jsonl,changes,#{},[]}},
        {changes,_,{Last,jsonl,changes,Items,[]}} = chunks(Z,Gzip,Initial),
        ok = zlib:inflateEnd(Z),
        {<<>>,jsonl,changes,Final,[]} = row(Last,jsonl,changes,Items,[]),
        {ok,Final}
    catch error:_ -> {error,invalid_bulk}
    after zlib:close(Z) end;
changes(_) -> {error,invalid_bulk}.

chunks(Z,<<B:65536/binary,Rest/binary>>,S) -> chunks(Z,Rest,inflate(Z,B,S));
chunks(_,<<>>,S) -> S;
chunks(Z,B,S) -> inflate(Z,B,S).

read(Path,Store) when Store =:= woolworths; Store =:= coles; Store =:= aldi;
                      Store =:= iga; Store =:= australia ->
    try
        {ok,#file_info{type=regular}} = file:read_file_info(Path),
        {ok,F} = file:open(Path,[read,raw,binary]),
        try
            case file:read(F,65536) of
                {ok,<<31,139,_/binary>> = B} -> gzip(F,B,Store);
                {ok,B} -> stream(F,plain,B,{<<>>,header,Store,#{},[]});
                eof -> {error,empty_catalogue};
                _ -> {error,bulk_unavailable}
            end
        catch
            throw:{limit,Rows} -> result(Rows);
            error:_ -> {error,invalid_bulk}
        after file:close(F) end
    catch error:_ -> {error,bulk_unavailable} end;
read(_,_) -> {error,invalid_bulk}.

gzip(F,B,Store) ->
    Z = zlib:open(),
    try
        %% Accept concatenated gzip members. inflateEnd also detects a short
        %% download when EOF occurs before the sample limit has been reached.
        ok = zlib:inflateInit(Z,31,reset),
        stream(F,Z,B,{<<>>,header,Store,#{},[]})
    after zlib:close(Z) end.

stream(F,Z,B,State) ->
    Next = inflate(Z,B,State),
    case file:read(F,65536) of
        {ok,More} -> stream(F,Z,More,Next);
        eof ->
            case Z of plain -> ok; _ -> ok = zlib:inflateEnd(Z) end,
            {Last,Fmt,Store,Seen,Rows} = Next,
            {_,_,_,_,Final} = row(Last,Fmt,Store,Seen,Rows),
            result(Final);
        _ -> {error,bulk_unavailable}
    end.

inflate(plain,B,S) -> consume(B,S);
inflate(Z,B,S) ->
    case zlib:safeInflate(Z,B) of
        {continue,Out} -> inflate(Z,<<>>,consume(iolist_to_binary(Out),S));
        {finished,Out} -> consume(iolist_to_binary(Out),S)
    end.

consume(B,{changes,Remaining,S}) ->
    true = byte_size(B) =< Remaining,
    {changes,Remaining-byte_size(B),consume(B,S)};
consume(B,{Prefix,Fmt,Store,Seen,Rows}) ->
    case binary:match(B,<<"\n">>) of
        nomatch ->
            true = byte_size(Prefix)+byte_size(B) < ?MAX_ROW,
            {<<Prefix/binary,B/binary>>,Fmt,Store,Seen,Rows};
        {N,1} ->
            true = byte_size(Prefix)+N < ?MAX_ROW,
            <<Part:N/binary,10,Rest/binary>> = B,
            Line = case Prefix of <<>> -> Part; _ -> <<Prefix/binary,Part/binary>> end,
            consume(Rest,row(Line,Fmt,Store,Seen,Rows))
    end.

row(<<>>,Fmt,Store,Seen,Rows) -> {<<>>,Fmt,Store,Seen,Rows};
row(Line,jsonl,changes,Items,[]) ->
    Next = change(json:decode(Line),Items),
    true = map_size(Next) =< ?MAX_DELTA_ITEMS,
    {<<>>,jsonl,changes,Next,[]};
row(<<239,187,191,Line/binary>>,header,Store,Seen,Rows) -> row(Line,header,Store,Seen,Rows);
row(Line,header,Store,Seen,Rows) ->
    case string:trim(Line) of
        <<>> -> {<<>>,header,Store,Seen,Rows};
        <<"{",_/binary>> -> row(Line,jsonl,Store,Seen,Rows);
        Header ->
            Keys = binary:split(Header,<<"\t">>,[global]),
            true = lists:member(<<"countries_tags">>,Keys) andalso lists:member(<<"code">>,Keys),
            {<<>>,Keys,Store,Seen,Rows}
    end;
row(Line,Fmt,Store,Seen,Rows) ->
    %% Avoid decoding millions of irrelevant rows. product/2 enforces the
    %% exact country and store on structured fields after this cheap check.
    Item = case binary:match(Line,<<"en:australia">>) of
        nomatch -> skip;
        _ -> erm_shop_off:product(decode(Fmt,Line),Store)
    end,
    case Item of
        #{code := Code} when not is_map_key(Code,Seen) ->
            case map_size(Seen)+1 of
                ?MAX_ITEMS -> throw({limit,[Item|Rows]});
                _ -> {<<>>,Fmt,Store,Seen#{Code => true},[Item|Rows]}
            end;
        _ -> {<<>>,Fmt,Store,Seen,Rows}
    end.

%% Replacing the full set of matching tags also handles a store being
%% removed from a product in a more recent row for the same code.
change(#{<<"code">> := Code} = Row,Items) ->
    case erm_shop_off:product(Row,australia) of
        skip -> maps:remove(Code,Items);
        _ ->
            Normalized = normalize(Row),
            ByStore = maps:from_list([{Store,P} || Store <- [australia,woolworths,coles,aldi,iga],
                P <- [erm_shop_off:product(Normalized,Store)], P =/= skip]),
            Items#{binary:copy(Code) => ByStore}
    end;
change(Row,Items) when is_map(Row) -> Items.

decode(jsonl,Line) -> normalize(json:decode(Line));
decode(Keys,Line) ->
    Values = binary:split(string:trim(Line,trailing,"\r"),<<"\t">>,[global]),
    %% A shifted column can attribute the wrong store to a product. Discard
    %% that row without invalidating unrelated products from the export.
    case length(Keys) =:= length(Values) of
        true -> normalize(maps:from_list(lists:zip(Keys,Values)));
        false -> skip
    end.

normalize(M) ->
    Stores = split(maps:get(<<"stores_tags">>,M,maps:get(<<"stores">>,M,<<>>))),
    Cats = case split(maps:get(<<"categories_tags_en">>,M,maps:get(<<"categories_en">>,M,<<>>))) of
        [] -> [binary:replace(Name,<<"-">>,<<" ">>,[global]) ||
               <<"en:",Name/binary>> <- split(maps:get(<<"categories_tags">>,M,[]))];
        List -> List
    end,
    M#{<<"countries_tags">> => split(maps:get(<<"countries_tags">>,M,<<>>)),
       <<"stores_tags">> => [string:casefold(S) || S <- Stores,is_binary(S)],
       <<"categories_tags_en">> => Cats}.

split(B) when is_binary(B) -> [string:trim(T) || T <- binary:split(B,<<",">>,[global]), T =/= <<>>];
split(L) when is_list(L) -> L;
split(_) -> [].

result([]) -> {error,empty_catalogue};
result(Rows) -> {ok,#{total => length(Rows),products => lists:reverse(Rows)}}.
