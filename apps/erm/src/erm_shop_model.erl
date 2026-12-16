%% Only the local merchant catalogue can issue invoices. An immutable, reviewed
%% quote can become an order. Neither a UI action nor a timer can settle one.
-module(erm_shop_model).
-export([config/1, products/0, filter/4, quote/2, edit/3, checkout/2,
         new/0, apply_event/2, reconcile/2, journal/1, amount/1, count/1, catalogue/2, apply_demo/2, aud/1]).

%% WooCommerce and OFF both use the existing AUD demo and journal.
%% This alias selects the storefront on launch without enabling CLN.
config(#{mode := woocommerce} = Opts) ->
    case config(Opts#{mode := woolworths}) of
        {ok,C} -> {ok,C#{initial_store => woocommerce}};
        Error -> Error
    end;
config(#{mode := woolworths} = Opts) ->
    Prices = maps:get(estimates_cents,Opts,#{}),
    case erm_shop_estimate:valid_overrides(Prices) of
        true ->
            {ok,#{mode => woolworths, merchant => <<"ERM Shop">>, products => [], index => #{},
                  estimates_cents => Prices,
                  collection => counter}};
        false -> {error,invalid_shop_config}
    end;
config(Opts) when is_map(Opts) ->
    try
        Mode = maps:get(mode, Opts, preview),
        Defaults = case Mode of
            preview -> #{merchant => <<"ERM Supply">>, products => products(),
                         network => regtest, pickup => <<"Collect at the ERM counter">>};
            live -> #{}
        end,
        C = maps:merge(Defaults, Opts),
        #{merchant := Merchant, pickup := Pickup, network := Network, products := Ps} = C,
        T = maps:get(transport, C, embedded),
        Expiry = maps:get(expiry_seconds, C, 900),
        Bps = maps:get(included_tax_bps, C, 0),
        true = lists:member(T, [embedded, rest]),
        true = lists:member(Network, [bitcoin, testnet, regtest, signet]),
        true = valid_text(Merchant, 64) andalso valid_text(Pickup, 250),
        true = integer_in(Expiry, 60, 86400) andalso integer_in(Bps, 0, 10000),
        true = is_list(Ps) andalso length(Ps) > 0 andalso length(Ps) =< 100,
        Items = [product(P) || P <- Ps],
        Index = maps:from_list([{maps:get(id, P), P} || P <- Items]),
        true = map_size(Index) =:= length(Items),
        {ok, #{mode => Mode, merchant => Merchant, pickup => Pickup,
               network => Network, transport => T, expiry_seconds => Expiry,
               included_tax_bps => Bps, products => Items, index => Index}}
    catch _:_ -> {error, invalid_shop_config} end;
config(_) -> {error, invalid_shop_config}.

catalogue(#{mode := woolworths} = C,#{store := woocommerce,shop_key := Key,
                                       store_name := Name,products := Rows}) ->
    Items = [woo_item(P,Key) || P <- Rows],
    index(C#{woocommerce => #{key => Key,name => Name}},featured(Items));
catalogue(#{mode := woolworths,estimates_cents := Overrides} = C,#{products := Rows}) ->
    index(maps:remove(woocommerce,C),erm_shop_estimate:products(Rows,Overrides)).

index(C,Items) ->
    C#{products := Items,index := maps:from_list([{maps:get(id,P),P} || P <- Items])}.

woo_item(#{code := Code,sku := SKU,category := Category} = P,Key) ->
    Ref = case SKU of <<>> -> <<"Product ",Code/binary>>; _ -> <<"SKU ",SKU/binary>> end,
    P#{id => <<"wc-",Key/binary,"-",Code/binary>>,source => woocommerce,
       description => <<Category/binary,"  ·  "/utf8,Ref/binary>>}.

%% Lead with one available item from each department before filling the
%% first page. Keep each department's remaining items in catalogue order.
featured(Items) ->
    {Available,Unavailable} = lists:partition(fun(#{limit := L}) -> L > 0 end,Items),
    First = lists:uniq(fun(#{category := Cat}) -> Cat end,Available),
    First ++ (Available -- First) ++ Unavailable.

product(#{id := Id, name := Name, sats := Price} = P) ->
    true = valid_id(Id) andalso valid_text(Name, 80),
    true = integer_in(Price, 1, 100000000),
    Category = maps:get(category, P, <<"Goods">>),
    Desc = maps:get(description, P, Name),
    true = valid_text(Category, 28) andalso valid_text(Desc, 500),
    Limit = maps:get(limit, P, 99),
    true = integer_in(Limit, 0, 99),
    Art = maps:get(art, P, none),
    true = lists:member(Art, [mug, notebook, tote, cap, print, flask, none]),
    Image = maps:get(image, P, undefined),
    true = Image =:= undefined orelse
        (valid_text(Image, 1024) andalso filename:pathtype(Image) =:= absolute),
    #{id => Id, name => Name, sats => Price, category => Category, art => Art,
      image => Image, description => Desc, limit => Limit}.

integer_in(N, Min, Max) -> is_integer(N) andalso N >= Min andalso N =< Max.
valid_id(B) -> is_binary(B) andalso byte_size(B) =< 48 andalso
    re:run(B, <<"^[A-Za-z0-9][A-Za-z0-9_-]*\\z">>, [{capture, none}]) =:= match.
valid_text(B, N) ->
    is_binary(B) andalso byte_size(B) =< N andalso unicode:characters_to_binary(B) =:= B
    andalso string:trim(B) =/= <<>> andalso re:run(B, <<"[\\x00-\\x1f\\x7f]">>) =:= nomatch.

products() ->
    [#{id => atom_to_binary(Art), name => Name, art => Art, category => Category,
       sats => Price, description => Detail} ||
     {Art, Name, Category, Price, Detail} <- [
       {mug, <<"Relay mug">>, <<"Desk">>, 3200,
        <<"Glazed cobalt ceramic with a rounded handle and a white lightning bolt. Holds 350 ml.">>},
       {notebook, <<"Grid notebook">>, <<"Desk">>, 1800,
        <<"A5 hardback with a 5 mm grid, elastic closure and ribbon bookmark. 160 pages.">>},
       {tote, <<"Loop tote">>, <<"Carry">>, 4200,
        <<"Natural canvas and long cobalt handles. Fits a 15-inch laptop and a notebook.">>},
       {cap, <<"Node cap">>, <<"Wear">>, 3600,
        <<"Six panels, a curved brim and an embroidered gold bolt. Adjustable back strap.">>},
       {print, <<"Protocol print">>, <<"Desk">>, 2400,
        <<"Geometric sunrise on warm white, heavyweight paper. A3 portrait, supplied unframed.">>},
       {flask, <<"Signal flask">>, <<"Carry">>, 5900,
        <<"500 ml insulated steel bottle with a matte amber finish and a loop cap.">>}
    ]].

filter(Products, Query, Category, Sort) ->
    Words = string:lexemes(string:casefold(Query), " \t\n"),
    Matches = [P || P <- Products,
        Category =:= all orelse maps:get(category, P) =:= Category,
        matches(P, Words)],
    case Sort of
        featured -> Matches;
        asc -> lists:sort(fun(A,B) -> price(A) =< price(B) end, Matches);
        desc -> lists:sort(fun(A,B) -> price(A) >= price(B) end, Matches)
    end.

price(#{sats := Sats}) -> Sats;
price(#{aud_cents := Cents}) -> Cents.

matches(_, []) -> true;
matches(P, Words) ->
    Haystack = string:casefold(iolist_to_binary(lists:join(<<" ">>,
        [maps:get(K, P) || K <- [name, category, description]]))),
    lists:all(fun(W) -> binary:match(Haystack, W) =/= nomatch end, Words).

new() -> #{cart => #{}, saved => [], active => undefined, orders => [],
           hashes => #{}, ids => #{}}.

count(#{cart := Cart}) -> lists:sum(maps:values(Cart)).

edit(#{active := undefined, cart := Cart, saved := Saved0}, Action, #{index := Index} = C) ->
    Saved = case maps:get(mode,C,preview) of
        woolworths -> Saved0;
        _ -> [I || I <- Saved0, is_map_key(I, Index)]
    end,
    case Action of
        {save, Id} when is_map_key(Id, Index) ->
            case lists:member(Id, Saved) of
                true -> {ok, {basket, Cart, lists:delete(Id, Saved)}};
                false when length(Saved) >= 100 -> {error, saved_limit};
                false -> {ok, {basket, Cart, [Id|Saved]}}
            end;
        {remove, Id} -> {ok, {basket, maps:remove(Id, Cart), Saved}};
        {change, Id, Delta} when is_map_key(Id, Index), (Delta =:= 1 orelse Delta =:= -1) ->
            Qty = maps:get(Id, Cart, 0) + Delta,
            #{limit := Max} = maps:get(Id, Index),
            if
                Delta =:= 1, Qty =:= 1, map_size(Cart) >= 100 -> {error, quantity_limit};
                Qty =:= 0 -> {ok, {basket, maps:remove(Id, Cart), Saved}};
                Qty > 0, Qty =< Max -> {ok, {basket, Cart#{Id => Qty}, Saved}};
                true -> {error, quantity_limit}
            end;
        _ -> {error, unknown_item}
    end;
edit(_, _, _) -> {error, checkout_active}.

%% Both listed and estimated AUD prices stay separate from CLN amounts.
quote(#{cart := Cart}, #{mode := woolworths,index := Index} = C) ->
    Lines = [#{id => Id, qty => Qty, name => maps:get(name,P), unit_cents => maps:get(aud_cents,P)}
        || {Id,Qty} <- lists:sort(maps:to_list(Cart)), {ok,P} <- [maps:find(Id,Index)],
           integer_in(Qty,1,maps:get(limit,P))],
    case length(Lines) =:= map_size(Cart) of
        true ->
            Bill = maps:with([woocommerce],C),
            {ok,Bill#{lines => Lines,total_cents => cents(Lines)}};
        false -> {error,unavailable_items}
    end;
quote(#{cart := Cart}, #{index := Index, included_tax_bps := Bps}) ->
    Lines = [#{id => Id, qty => Qty, name => maps:get(name, P), unit_msat => 1000 * maps:get(sats,P)}
        || {Id, Qty} <- lists:sort(maps:to_list(Cart)), {ok,P} <- [maps:find(Id, Index)],
           integer_in(Qty, 1, maps:get(limit, P))],
    case length(Lines) =:= map_size(Cart) of
        true -> {ok, totals(Lines, Bps)};
        false -> {error, unavailable_items}
    end.

totals(Lines, Bps) ->
    Total = lists:sum([Qty * Unit || #{qty := Qty, unit_msat := Unit} <- Lines]),
    %% Inclusive tax, half up once at order level, to the nearest millisatoshi.
    Tax = (Total * Bps + (10000 + Bps) div 2) div (10000 + Bps),
    #{lines => Lines, total_msat => Total, included_tax_bps => Bps, tax_msat => Tax}.

cents(Lines) -> lists:sum([Qty * Unit || #{qty := Qty,unit_cents := Unit} <- Lines]).

checkout(#{active := undefined} = Model, #{mode := woolworths} = C) ->
    case quote(Model,C) of
        {ok,#{total_cents := 0}} -> {error,empty_cart};
        {ok,Q} -> {demo,Q#{id => binary:encode_hex(crypto:strong_rand_bytes(16),lowercase),
                            collection => maps:get(collection,C)}};
        Error -> Error
    end;
checkout(#{active := undefined} = Model, #{mode := live} = Config) ->
    case quote(Model, Config) of
        {ok, #{total_msat := 0}} -> {error, empty_cart};
        {ok, Quote} ->
            Id = binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
            Details = maps:with([merchant, network, transport, pickup, expiry_seconds], Config),
            Order = maps:merge(Details, Quote),
            {ok, {opened, Order#{id => Id, label => <<"erm-shop-",Id/binary>>,
                created_at => erlang:system_time(second), invoice => undefined}}};
        Error -> Error
    end;
checkout(_, #{mode := preview}) -> {error, preview};
checkout(_, _) -> {error, checkout_active}.

%% Only the demo store replays these records. Quotes are pinned when entering
%% checkout. The customer's simulated acknowledgement is the only commit.
apply_demo(#{cart := Cart} = M,{select_store,Store}) when map_size(Cart) =:= 0 ->
    true = lists:member(Store,[woolworths,coles,aldi,iga,australia,woocommerce]),
    M#{store_filter => Store};
apply_demo(M,{basket,_,_} = E) -> apply_event(M,E);
apply_demo(#{cart := Cart,orders := Orders,ids := Ids} = M,
           {demo_confirmed,#{id := Id,lines := Lines,total_cents := Amount} = Q,At}) ->
    Prefix = demo_prefix(maps:get(store_filter,M,woolworths),Q),
    true = is_binary(Id) andalso is_integer(At) andalso At > 0,
    true = lists:member(maps:get(collection,Q),[counter,drive_up]),
    match = re:run(Id,<<"^[a-f0-9]{32}\\z">>,[{capture,none}]),
    true = not is_map_key(Id,Ids) andalso map_size(Cart) > 0 andalso length(Lines) =:= map_size(Cart),
    Cart = maps:from_list([{I,N} || #{id := I,qty := N,name := Name,
                                     unit_cents := Price} = L <- Lines,
                           map_size(L) =:= 4, binary:match(I,Prefix) =:= {0,byte_size(Prefix)},
                           valid_text(Name,640), integer_in(Price,1,1000000)]),
    Amount = cents(Lines),
    O = Q#{outcome => confirmed,created_at => At},
    M#{cart := #{},ids := Ids#{Id => true},orders := [O|Orders]};
apply_demo(#{orders := Orders} = M,{demo_progress,Id,Stage}) ->
    [O] = [Item || #{id := I,outcome := Old} = Item <- Orders, I =:= Id, Old =:= Stage],
    Next = case Stage of confirmed -> preparing; preparing -> ready; ready -> collected end,
    M#{orders := [case Item =:= O of true -> O#{outcome := Next}; false -> Item end || Item <- Orders]}.

%% Scope the journal to a merchant even if two sites reuse an integer ID.
demo_prefix(woocommerce,#{woocommerce := #{key := Key,name := Name} = Merchant} = Q)
        when map_size(Q) =:= 5, map_size(Merchant) =:= 2 ->
    match = re:run(Key,<<"^[a-f0-9]{20}\\z">>,[{capture,none}]),
    true = valid_text(Name,256),
    <<"wc-",Key/binary,"-">>;
demo_prefix(Store,Q) when Store =/= woocommerce, map_size(Q) =:= 4 -> <<"off-">>.

aud(Cents) when is_integer(Cents), Cents >= 0 ->
    iolist_to_binary(io_lib:format("A$~B.~2..0B",[Cents div 100,Cents rem 100])).

%% These are the only transitions replayed by the journal. Reject malformed,
%% duplicate or out-of-sequence records instead of silently starting afresh.
apply_event(#{active := undefined} = M, {basket, Cart, Saved}) ->
    true = is_map(Cart) andalso map_size(Cart) =< 100,
    true = lists:all(fun({I,N}) -> valid_id(I) andalso integer_in(N,1,99) end, maps:to_list(Cart)),
    true = is_list(Saved) andalso length(Saved) =< 100 andalso lists:all(fun valid_id/1, Saved),
    true = length(lists:usort(Saved)) =:= length(Saved),
    M#{cart := Cart, saved := Saved};
apply_event(#{active := undefined, ids := Ids, cart := Cart} = M, {opened,
        #{id := Id, label := Label, invoice := undefined, lines := Lines,
          total_msat := Total, included_tax_bps := Bps} = O}) ->
    true = is_binary(Id) andalso byte_size(Id) =:= 32 andalso not is_map_key(Id, Ids),
    match = re:run(Id, <<"^[a-f0-9]{32}$">>, [{capture, none}]),
    #{merchant := Merchant, network := Net, pickup := Pickup, transport := T,
      created_at := Created, expiry_seconds := Expiry} = O,
    true = valid_text(Merchant,64) andalso valid_text(Pickup,250),
    true = lists:member(Net, [bitcoin, testnet, regtest, signet]),
    true = lists:member(T,[embedded,rest]) andalso integer_in(Expiry,60,86400),
    true = is_integer(Created) andalso Created > 0,
    case maps:find(node_id,O) of
        {ok, Node} -> <<_:33/binary>> = binary:decode_hex(Node);
        error -> ok
    end,
    <<"erm-shop-",Id/binary>> = Label,
    true = length(Lines) =:= map_size(Cart) andalso Total > 0 andalso integer_in(Bps,0,10000),
    Cart = maps:from_list([{I,Q} || #{id := I, qty := Q, unit_msat := U, name := Name} <- Lines,
                          integer_in(U,1000,100000000000), U rem 1000 =:= 0, valid_text(Name,80)]),
    Expected = totals(Lines, Bps),
    Expected = maps:with(maps:keys(Expected), O),
    M#{active := O, ids := Ids#{Id => true}};
apply_event(M, {invoice, Invoice}) ->
    {ok, Next} = reconcile(M, Invoice),
    Next.

reconcile(#{active := #{label := Label, total_msat := Due, invoice := Prev} = O,
            hashes := Hashes, orders := History} = M,
          #{label := Label, amount_msat := Due, payment_hash := Hash, bolt11 := Bolt,
            expires_at := Expires, status := Status} = I) ->
    try
        true = is_binary(Bolt) andalso byte_size(Bolt) > 0 andalso byte_size(Bolt) =< 8192,
        true = is_integer(Expires) andalso Expires > 0,
        true = is_binary(Hash) andalso byte_size(Hash) =:= 64,
        Hash = binary:encode_hex(binary:decode_hex(Hash), lowercase),
        false = is_map_key(Hash, Hashes),
        Keys = [label, amount_msat, payment_hash, bolt11, expires_at],
        true = Prev =:= undefined orelse maps:with(Keys, Prev) =:= maps:with(Keys, I),
        Bound = O#{invoice := I},
        case Status of
            unpaid when map_size(I) =:= 6 -> {ok, M#{active := Bound}};
            expired when map_size(I) =:= 6 ->
                {ok, M#{active := undefined, hashes := Hashes#{Hash => true},
                        orders := [closed(Bound, expired)|History]}};
            paid when map_size(I) =:= 8 ->
                #{paid_at := At, received_msat := Got} = I,
                true = is_integer(At) andalso At > 0 andalso is_integer(Got) andalso Got > 0,
                Outcome = case Got =:= Due of true -> paid; false -> review end,
                {ok, M#{active := undefined, cart := #{}, hashes := Hashes#{Hash => true},
                        orders := [closed(Bound, Outcome)|History]}}
        end
    catch _:_ -> {error, invalid_invoice} end;
reconcile(_, _) -> {error, invalid_invoice}.

closed(#{invoice := I} = Order, Outcome) ->
    Order#{invoice := maps:remove(bolt11, I), outcome => Outcome}.

%% Cash received is a customer deposit until the merchant fulfils the order.
%% Amount discrepancies are wholly held in suspense for manual reconciliation.
journal(#{outcome := expired}) -> [];
journal(#{outcome := Result, invoice := #{received_msat := Got}}) ->
    Account = case Result of paid -> customer_deposits; review -> suspense end,
    [{lightning, Got, 0}, {Account, 0, Got}].

amount(Msat) when is_integer(Msat), Msat >= 0 ->
    Whole = lists:reverse(groups(lists:reverse(integer_to_list(Msat div 1000)))),
    Fraction = case Msat rem 1000 of 0 -> []; N -> io_lib:format(".~3..0B", [N]) end,
    iolist_to_binary([Whole, Fraction, " sats"]).
groups([A,B,C,D|T]) -> [A,B,C,$,|groups([D|T])];
groups(T) -> T.
