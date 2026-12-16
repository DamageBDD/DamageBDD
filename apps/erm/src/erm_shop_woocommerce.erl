%% Public WooCommerce Store API products only. The configured WordPress
%% site root is the only authority. Never follow links returned by a shop.
-module(erm_shop_woocommerce).
-export([configure/1, endpoint/2, fetch/1, fetch/2, restore/1]).

-define(PER_PAGE, 100).
-define(MAX_PAGES, 3).

configure(#{url := Input} = Opts) ->
    try
        {Host,Path} = site(Input),
        URL = <<"https://",Host/binary,Path/binary>>,
        Name = text(unicode:characters_to_binary(maps:get(name,Opts,Host)),64),
        true = Name =/= <<>>,
        <<Prefix:10/binary,_/binary>> = crypto:hash(sha256,URL),
        {ok,#{url => URL,name => Name,key => binary:encode_hex(Prefix,lowercase)}}
    catch error:_ -> {error,invalid_woocommerce_url} end;
configure(URL) when is_list(URL); is_binary(URL) -> configure(#{url => URL});
configure(_) -> {error,invalid_woocommerce_url}.

%% Canonicalise host, default port and trailing slash, preserving subdirectory
%% case. Only literal, unreserved path components are allowed.
site(Input) ->
    URL = unicode:characters_to_binary(Input),
    true = byte_size(URL) =< 2048,
    #{scheme := Scheme,host := Raw,path := Path} = URI = uri_string:parse(URL),
    <<"https">> = string:lowercase(Scheme),
    443 = maps:get(port,URI,443),
    0 = map_size(maps:without([scheme,host,port,path],URI)),
    true = byte_size(Raw) =< 253,
    Host = string:lowercase(Raw),
    %% Require a dotted DNS name with an alphabetic or IDN top-level label.
    match = re:run(Host,<<"^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.)+"
                         "(?:[a-z]{2,63}|xn--[a-z0-9-]{1,58}[a-z0-9])\\z">>,[{capture,none}]),
    false = lists:member(lists:last(binary:split(Host,<<".">>,[global])),
                         [<<"localhost">>,<<"local">>,<<"internal">>]),
    match = re:run(Path,<<"^(?:/[a-zA-Z0-9._~-]+)*/?\\z">>,[{capture,none}]),
    [] = [P || P <- binary:split(Path,<<"/">>,[global]),P =:= <<".">> orelse P =:= <<"..">>],
    {Host,string:trim(Path,trailing,"/")}.

endpoint(URL,Page) when is_integer(Page), Page >= 1, Page =< ?MAX_PAGES ->
    try
        {Host,Path} = site(URL),
        Target = <<Path/binary,"/wp-json/wc/store/v1/products?per_page=100&page=",
                   (integer_to_binary(Page))/binary,"&orderby=id&order=asc&type=simple">>,
        {ok,binary_to_list(Host),Target}
    catch error:_ -> {error,invalid_woocommerce_url} end;
endpoint(_,_) -> {error,invalid_woocommerce_url}.

fetch(Config) -> fetch(Config,fun erm_shop_catalogue_http:woocommerce/2).

fetch(Config,Get) ->
    case configure(Config) of
        {ok,#{url := URL}} ->
            try pages(URL,Get,1,undefined,0,[])
            catch error:_ -> {error,invalid_response} end;
        Error -> Error
    end.

%% WordPress reports totals before the local checks. Compare raw page lengths
%% and reject a later error or inconsistent page before publishing anything.
pages(URL,Get,Page,Previous,Last,Acc) ->
    case Get(URL,Page) of
        {error,_} = Error -> Error;
        {ok,Body,Headers} ->
            Rows = json:decode(Body),
            N = length(Rows),
            true = N =< ?PER_PAGE,
            Total = header(<<"x-wp-total">>,Headers),
            Pages = header(<<"x-wp-totalpages">>,Headers),
            true = Previous =:= undefined orelse Previous =:= {Total,Pages},
            More = more(Page,N,Total,Pages),
            %% A cache or plugin may ignore page= and repeat page one.
            IDs = [maps:get(<<"id">>,R) || R <- Rows],
            High = case IDs of [] -> Last; _ -> lists:max(IDs) end,
            true = N =:= 0 orelse High > Last,
            Items = [product(R) || R <- Rows],
            Next = [Items|Acc],
            case More andalso Page < ?MAX_PAGES of
                true -> pages(URL,Get,Page+1,{Total,Pages},High,Next);
                false -> result(Total,lists:append(lists:reverse(Next)))
            end
    end.

header(Key,Headers) ->
    case maps:find(Key,Headers) of
        error -> undefined;
        {ok,B} ->
            match = re:run(B,<<"^[0-9]{1,9}\\z">>,[{capture,none}]),
            binary_to_integer(B)
    end.

more(1,0,T,P) when (T =:= 0 orelse T =:= undefined), (P =:= 0 orelse P =:= 1 orelse P =:= undefined) ->
    false;
more(_,N,undefined,undefined) -> N =:= ?PER_PAGE;
more(Page,N,undefined,Pages) ->
    true = Page =< Pages andalso N > 0 andalso (Page =:= Pages orelse N =:= ?PER_PAGE),
    Page < Pages;
more(Page,N,Total,Pages) ->
    true = Pages =:= undefined orelse Pages =:= (Total+?PER_PAGE-1) div ?PER_PAGE,
    N = min(?PER_PAGE,Total-(Page-1)*?PER_PAGE),
    Page*?PER_PAGE < Total.

result(Total,Rows) ->
    Products = lists:uniq(fun(P) -> maps:get(code,P) end,[P || P <- Rows,is_map(P)]),
    case Products of
        [] ->
            case lists:member(unsupported_currency,Rows) of
                true -> {error,unsupported_currency};
                false -> {error,empty_catalogue}
            end;
        _ ->
            Count = case Total of undefined -> length(Rows); _ -> Total end,
            {ok,#{total => Count,products => Products}}
    end.

%% Some older Store API versions omit type on a type-filtered request.
product(#{<<"id">> := Id,<<"name">> := Name} = Row)
        when is_integer(Id), Id > 0, Id < 10000000000000000000, is_binary(Name) ->
    case maps:get(<<"type">>,Row,<<"simple">>) =:= <<"simple">> andalso
         maps:get(<<"has_options">>,Row,false) =:= false andalso
         maps:get(<<"variation">>,Row,<<>>) =:= <<>> andalso
         maps:get(<<"is_password_protected">>,Row,false) =:= false andalso
         maps:get(<<"status">>,Row,<<"publish">>) =:= <<"publish">> andalso
         not lists:member(maps:get(<<"catalog_visibility">>,Row,<<>>),[<<"hidden">>,<<"search">>]) of
        true -> priced(Row,integer_to_binary(Id),text(Name,160),maps:get(<<"prices">>,Row));
        false -> skip
    end.

%% Use the active price in integer minor units, never formatted HTML,
%% regular_price, sale_price, or prices.raw_prices with arbitrary precision.
priced(_,_,<<>>,_) -> skip;
priced(Row,Code,Name,#{<<"currency_code">> := <<"AUD">>,<<"currency_minor_unit">> := 2,
                        <<"price">> := Value} = Prices) ->
    case {maps:get(<<"price_range">>,Prices,null),cents(Value)} of
        {null,Price} when Price > 0, Price =< 1000000 ->
            #{code => Code,name => Name,category => category(maps:get(<<"categories">>,Row,[])),
              sku => text(maps:get(<<"sku">>,Row,<<>>),64),aud_cents => Price,
              limit => limit(Row),on_sale => maps:get(<<"on_sale">>,Row,false) =:= true};
        _ -> skip
    end;
priced(_,_,_,#{<<"currency_code">> := C,<<"currency_minor_unit">> := D})
        when C =/= <<"AUD">>; D =/= 2 -> unsupported_currency.

cents(V) when is_integer(V) -> V;
cents(V) when is_binary(V), byte_size(V) =< 7 ->
    case re:run(V,<<"^[0-9]+\\z">>,[{capture,none}]) of
        match -> binary_to_integer(V);
        nomatch -> 0
    end;
cents(_) -> 0.

category([#{<<"name">> := Name}|_]) ->
    C = case text(Name,37) of
        <<>> -> <<"Goods">>;
        Label ->
            case length(unicode:characters_to_list(Label)) > 36 of
                true -> hd(binary:split(Label,<<",">>));
                false -> Label
            end
    end,
    case plain(C,36) of <<>> -> <<"Goods">>; Category -> Category end;
category(_) -> <<"Goods">>.

%% The demo increments by one. A minimum or multiple other than one needs a
%% different quantity editor, so leave those entries viewable but disabled.
limit(#{<<"is_in_stock">> := true,<<"is_purchasable">> := true} = R) ->
    Buy = maps:get(<<"add_to_cart">>,R,#{}),
    case maps:get(<<"is_on_backorder">>,R,false) =:= false andalso
         maps:get(<<"stock_status">>,R,<<"instock">>) =:= <<"instock">> andalso
         is_map(Buy) andalso maps:get(<<"minimum">>,Buy,1) =:= 1 andalso
         maps:get(<<"multiple_of">>,Buy,1) =:= 1 of
        false -> 0;
        true ->
            Single = maps:get(<<"sold_individually">>,R,maps:get(<<"is_sold_individually">>,R,false)),
            Max = case Single of false -> 99; _ -> 1 end,
            Remaining = case maps:get(<<"low_stock_remaining">>,R,null) of null -> 99; X -> X end,
            min(Max,min(bound(Remaining),bound(maps:get(<<"maximum">>,Buy,99))))
    end;
limit(_) -> 0.

bound(N) when is_integer(N), N > 0 -> min(N,99);
bound(_) -> 0.

%% GTK receives plain UTF-8 labels. Do not copy HTML, media or URLs from
%% product descriptions, cart links or extensible plugin fields.
text(B,Limit) when is_binary(B), byte_size(B) =< 4096 ->
    NoTags = re:replace(B,<<"<[^<>]*>">>,<<" ">>,[global,{return,binary}]),
    plain(entities(NoTags),Limit);
text(_,_) -> <<>>.

%% Decode WordPress typography once, then strip direction overrides, control
%% characters and angle brackets even if they came from numeric references.
entities(B) ->
    Pattern = <<"&(#(?:[0-9]{1,7}|[xX][0-9a-fA-F]{1,6})|amp|quot|apos|nbsp|ndash|mdash|rsquo);">>,
    case re:run(B,Pattern,[global,{capture,first,index}]) of
        nomatch -> B;
        {match,Matches} ->
            {Parts,End} = lists:foldl(fun([{Start,N}],{Acc,Offset}) ->
                Prefix = binary:part(B,Offset,Start-Offset),
                Ref = binary:part(B,Start+1,N-2),
                {[entity(Ref),Prefix|Acc],Start+N}
            end,{[],0},Matches),
            iolist_to_binary(lists:reverse(Parts,[binary:part(B,End,byte_size(B)-End)]))
    end.

entity(<<"amp">>) -> $&;
entity(<<"quot">>) -> $";
entity(<<"apos">>) -> $';
entity(<<"nbsp">>) -> $\s;
entity(<<"ndash">>) -> <<16#2013/utf8>>;
entity(<<"mdash">>) -> <<16#2014/utf8>>;
entity(<<"rsquo">>) -> <<16#2019/utf8>>;
entity(<<"#",X,N/binary>>) when X =:= $x; X =:= $X -> scalar(binary_to_integer(N,16));
entity(<<"#",N/binary>>) -> scalar(binary_to_integer(N)).

scalar(C) when C > 16#10ffff; C >= 16#d800, C =< 16#dfff -> $\s;
scalar(C) -> <<C/utf8>>.

plain(B,Limit) when is_binary(B), byte_size(B) =< 4096 ->
    S = re:replace(B,"[<>\\s\\p{Cc}\\p{Cf}\\p{Z}]+"," ",[unicode,global,{return,list}]),
    unicode:characters_to_binary(string:trim(lists:sublist(string:trim(S),Limit))).

restore(#{<<"code">> := Code,<<"name">> := Name,<<"category">> := Category,
          <<"sku">> := SKU,<<"aud_cents">> := Price,<<"limit">> := Limit,<<"on_sale">> := Sale} = Row)
        when map_size(Row) =:= 7, is_binary(Code), Name =/= <<>>, Category =/= <<>>,
             is_integer(Price), Price > 0, Price =< 1000000, is_integer(Limit), Limit >= 0,
             Limit =< 99, is_boolean(Sale) ->
    match = re:run(Code,<<"^[1-9][0-9]{0,18}\\z">>,[{capture,none}]),
    Name = plain(Name,160),
    Category = plain(Category,36),
    SKU = plain(SKU,64),
    #{code => Code,name => Name,category => Category,sku => SKU,
      aud_cents => Price,limit => Limit,on_sale => Sale}.
