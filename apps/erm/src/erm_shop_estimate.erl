%% Illustrative prices for the disconnected shopping demo. No remote price,
%% stock level, tax, exchange rate or merchant inventory enters this model.
-module(erm_shop_estimate).
-export([products/2, valid_overrides/1, samples/0]).

%% Opt-in presentation data only. These IDs cannot collide with numeric OFF codes.
samples() ->
    [#{code => <<"sample-",N/binary>>,name => Name,brand => Brand,quantity => Size,category => Cat}
     || {N,Name,Brand,Size,Cat} <- [
        {<<"1">>,<<"Extra creamy milk">>,<<"Southern Dairy">>,<<"2 L">>,<<"Milk">>},
        {<<"2">>,<<"Sourdough loaf">>,<<"Bakery">>,<<"600 g">>,<<"Bread">>},
        {<<"3">>,<<"Greek yoghurt">>,<<"Southern Dairy">>,<<"500 g">>,<<"Yoghurt">>},
        {<<"4">>,<<"Baby spinach">>,<<"Garden Fresh">>,<<"100 g">>,<<"Vegetables">>},
        {<<"5">>,<<"Dark chocolate">>,<<"Cocoa Co.">>,<<"100 g">>,<<"Chocolate">>},
        {<<"6">>,<<"Roasted almonds">>,<<"Wholefoods">>,<<"150 g">>,<<"Nuts">>}
    ]].

valid_overrides(M) when is_map(M) ->
    maps:fold(fun(Code, Price, Valid) ->
        Valid andalso is_binary(Code) andalso byte_size(Code) =< 24 andalso
        re:run(Code, <<"^[0-9]+\\z">>, [{capture, none}]) =:= match andalso
        is_integer(Price) andalso Price > 0 andalso Price =< 1000000
    end, true, M);
valid_overrides(_) -> false.

products(Rows, Overrides) ->
    true = valid_overrides(Overrides),
    [product(Row, Overrides) || Row <- Rows].

product(#{code := Code, name := Name, brand := Brand, quantity := Quantity,
          category := RawCategory}, Overrides) ->
    {Category, Base, Size} = preset(RawCategory, Name),
    {Cents, Basis} = case maps:find(Code, Overrides) of
        {ok, N} -> {N, <<"Demo estimate set locally for this barcode.">>};
        error -> estimate(Base, Size, Quantity)
    end,
    Source = case Code of <<"sample-",_/binary>> -> <<"Fictional sample">>; _ -> <<"Barcode ",Code/binary>> end,
    Details = [B || B <- [Brand, Quantity, RawCategory, Source, Basis],
                    B =/= <<>>],
    #{id => <<"off-", Code/binary>>, name => Name, category => Category,
      description => iolist_to_binary(lists:join(<<"  ·  "/utf8>>, Details)),
      art => none, image => undefined, limit => 99, aud_cents => Cents,
      code => Code, brand => Brand, quantity => Quantity}.

%% Prefer the most specific OFF category. Use the name only as a fallback.
%% Each row gives a demo price in cents and reference pack in grams or mL.
preset(Category, Name) ->
    Rules = [
        {<<"Snacks">>, 350, 150, "snack snacks chips crisps biscuits cookies chocolate crackers bars confectionery nuts"},
        {<<"Meals">>, 750, 400, "meals pizzas pizza soups soup lasagne lasagna dumplings"},
        {<<"Pantry">>, 450, 500, "beans lentils chickpeas legumes"},
        {<<"Dairy">>, 450, 500, "dairy yoghurt yoghurts yogurt yogurts cheese cheeses butter cream"},
        {<<"Drinks">>, 300, 1000, "beverages drinks juice juices water waters milk milks soda lemonade"},
        {<<"Bakery">>, 400, 600, "bakery bread breads loaves rolls wraps cakes muffins bagels"},
        {<<"Protein">>, 950, 500, "meat meats beef lamb pork chicken fish seafood tuna salmon tofu eggs"},
        {<<"Produce">>, 500, 1000, "fruit fruits vegetables salads apples bananas berries tomatoes potatoes"}
    ],
    case classify(Category, Rules) of
        unknown ->
            case classify(Name, Rules) of
                unknown -> {<<"Pantry">>, 450, 500};
                Match -> Match
            end;
        Match -> Match
    end.

classify(Text, Rules) ->
    Tokens = string:lexemes(string:casefold(Text), " -,&/()"),
    lists:foldl(fun
        ({Class, Base, Size, Words}, unknown) ->
            case lists:any(fun(W) -> lists:member(W, Tokens) end,
                           string:lexemes(list_to_binary(Words), " ")) of
                true -> {Class, Base, Size};
                false -> unknown
            end;
        (_, Found) -> Found
    end, unknown, Rules).

%% Simple pack tiers keep unusual sizes from generating extreme prices.
%% Round half up to a whole cent only after applying the multiplier.
estimate(Base, Size, Quantity) ->
    {Percent, Label} = case measure(Quantity) of
        unknown -> {100, <<"default pack">>};
        N when N * 2 =< Size -> {75, <<"small pack">>};
        N when N >= Size * 3 -> {250, <<"bulk pack">>};
        N when N * 2 >= Size * 3 -> {150, <<"large pack">>};
        _ -> {100, <<"standard pack">>}
    end,
    {(Base * Percent + 50) div 100,
     <<"Demo estimate based on category and ", Label/binary, ".">>}.

%% Only use unambiguous weights and volumes. Unsupported units, ranges,
%% count-only packs and incomplete labels get the category default.
measure(Quantity) ->
    Pattern = <<"^(?:([1-9][0-9]?)\\s*[x×]\\s*)?([0-9]{1,5})(?:[.,]([0-9]{1,3}))?\\s*(g|kg|ml|l)\\z"/utf8>>,
    case re:run(Quantity, Pattern, [caseless, unicode, {capture, all_but_first, binary}]) of
        {match, [Count, Whole, Fraction, Unit]} ->
            Packs = case Count of <<>> -> 1; _ -> binary_to_integer(Count) end,
            <<Digits:3/binary, _/binary>> = <<Fraction/binary, "000">>,
            Thousandths = Packs * (binary_to_integer(Whole) * 1000 + binary_to_integer(Digits)),
            case string:lowercase(Unit) of
                _ when Thousandths =:= 0 -> unknown;
                U when U =:= <<"kg">>; U =:= <<"l">> -> Thousandths;
                _ -> (Thousandths + 999) div 1000
            end;
        nomatch -> unknown
    end.
