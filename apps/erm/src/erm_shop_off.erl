%% A read-only Open Food Facts search. The two tags are checked again on
%% every record. No remote field can turn a result into a merchant product.
-module(erm_shop_off).
-export([fetch/0, fetch/1, product/2, valid_product/1]).
-ifdef(ERM_SHOP_TEST_NODE).
-export([fetch/2,fetch/3]).
fetch(Get,Pause) -> fetch(woolworths,Get,Pause).
-endif.

%% OFF asks clients to use data dumps beyond a few hundred rows, and caps
%% search at 10 requests/minute. Local search never makes a network request.
-define(MAX_PAGES, 3).
-define(PAGE_DELAY_MS, 7000).

fetch() -> fetch(woolworths).
fetch(Store) ->
    fetch(Store,fun erm_shop_catalogue_http:get/1, fun timer:sleep/1).

fetch(Store,Get, Pause) ->
    try pages(Store,Get, Pause, 1, undefined, []) of
        {ok, Total, Rows} ->
            Products = lists:uniq(fun(#{code := Code}) -> Code end, Rows),
            case Products of
                [] -> {error, empty_catalogue};
                _ -> {ok, #{total => Total, products => Products}}
            end;
        {error, _} = Error -> Error
    catch
        error:_ -> {error, invalid_response}
    end.

url(Store,Page) ->
    Filter = case Store of
        australia -> <<>>;
        _ -> <<"&stores_tags=",(atom_to_binary(Store))/binary>>
    end,
    <<"https://world.openfoodfacts.org/api/v2/search?"
      "countries_tags_en=australia",Filter/binary,
      "&fields=code,product_name_en,product_name,brands,quantity,"
      "categories_tags_en,countries_tags,stores_tags"
      "&sort_by=popularity_key&page_size=100&page=", (integer_to_binary(Page))/binary>>.

pages(Store,Get, Pause, Page, Previous, Acc) ->
    case Get(url(Store,Page)) of
        {error, _} = Error -> Error;
        {ok, Body} ->
            #{<<"products">> := Rows} = Data = json:decode(Body),
            Page = number(maps:get(<<"page">>, Data)),
            Total = number(maps:get(<<"count">>, Data)),
            Size = number(maps:get(<<"page_size">>, Data)),
            true = Size >= 1 andalso Size =< 100,
            true = Previous =:= undefined orelse Previous =:= {Total, Size},
            Skip = (Page - 1) * Size,
            Skip = number(maps:get(<<"skip">>, Data, Skip)),
            %% page_count counts rows on this page, not pages in the result.
            N = length(Rows),
            N = number(maps:get(<<"page_count">>, Data, N)),
            N = min(Size, Total - Skip),
            Items = [P || Row <- Rows, P <- [product(Row,Store)], P =/= skip],
            %% An entire unusable page signals a filter or schema problem.
            %% Never publish the other pages as a completed sync.
            true = Items =/= [] orelse Total =:= 0,
            Next = [Items | Acc],
            case Skip + N < Total andalso Page < ?MAX_PAGES of
                true ->
                    ok = Pause(?PAGE_DELAY_MS),
                    pages(Store,Get, Pause, Page + 1, {Total, Size}, Next);
                false ->
                    {ok, Total, lists:append(lists:reverse(Next))}
            end
    end.

number(N) when is_integer(N), N >= 0, N =< 999999999 -> N;
number(B) when is_binary(B), byte_size(B) =< 9 -> number(binary_to_integer(B)).

product(#{<<"code">> := Code, <<"countries_tags">> := Countries} = Row,Store) when is_list(Countries) ->
    Stores = maps:get(<<"stores_tags">>,Row,[]),
    case valid_code(Code) andalso lists:member(<<"en:australia">>, Countries)
                          andalso (Store =:= australia orelse
                                   tagged(Stores,atom_to_binary(Store))) of
        true ->
            Name = case field(Row, <<"product_name_en">>, 160) of
                <<>> -> field(Row, <<"product_name">>, 160);
                English -> English
            end,
            case Name of
                <<>> -> skip;
                _ -> #{code => binary:copy(Code), name => Name,
                       brand => field(Row, <<"brands">>, 96),
                       quantity => field(Row, <<"quantity">>, 48),
                       category => category(maps:get(<<"categories_tags_en">>, Row, []))}
            end;
        false -> skip
    end;
product(_,_) -> skip.

tagged(Tags,Store) when is_list(Tags) ->
    lists:any(fun(T) -> is_binary(T) andalso byte_size(T) =< 100 andalso
                        matches_store(string:casefold(string:trim(T)),Store) end,Tags);
tagged(_,_) -> false.

%% OFF sometimes records the specific grocery shop. Recognise this named
%% branch explicitly without matching arbitrary strings containing "iga".
matches_store(<<"piedemonte's iga">>,<<"iga">>) -> true;
matches_store(Tag,Store) -> Tag =:= Store.

category([_|_] = Values) -> clean(lists:last(Values), 96);
category(_) -> <<>>.

field(Row, Key, Limit) -> clean(maps:get(Key, Row, <<>>), Limit).

%% Drop controls and text direction overrides, collapse whitespace and
%% truncate on a codepoint boundary. Ignore oversized or non-text values.
clean(B, Limit) when is_binary(B), byte_size(B) =< 4096 ->
    case unicode:characters_to_list(B) of
        Chars when is_list(Chars) ->
            Plain = re:replace(Chars, "[\\s\\p{Cc}\\p{Cf}\\p{Z}]+", " ",
                               [unicode, global, {return, list}]),
            unicode:characters_to_binary(string:trim(lists:sublist(string:trim(Plain), Limit)));
        _ -> <<>>
    end;
clean(_, _) -> <<>>.

valid_code(Code) ->
    is_binary(Code) andalso byte_size(Code) =< 24 andalso
    re:run(Code, <<"^[0-9]+\\z">>, [{capture, none}]) =:= match.

%% Recheck the exact schema before exposing any cached data in GTK.
valid_product(#{code := Code, name := Name, brand := Brand,
                quantity := Quantity, category := Category} = Product) ->
    map_size(Product) =:= 5 andalso valid_code(Code) andalso Name =/= <<>> andalso
    Name =:= clean(Name, 160) andalso Brand =:= clean(Brand, 96) andalso
    Quantity =:= clean(Quantity, 48) andalso Category =:= clean(Category, 96);
valid_product(_) -> false.
