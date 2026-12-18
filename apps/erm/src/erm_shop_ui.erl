%% Native GTKGS. Keep search, navigation and the primary action mounted while
%% changing the page. Use flow boxes for reflow without a resize/poll loop.
-module(erm_shop_ui).
-ifdef(ERM_APPEARANCE_ISOLATED).
-export([css/0]).
-endif.
-export([open/1, draw/1, edited/2, countdown/1, notice/1, close/0, project_url/0, redraw_cart/1]).

open(#{config := C} = S) ->
    try
        ok = gtkgs:set_themed_stylesheet(erm_shop_style, css()),
        Window = w(window, erm_shop_window, gtkgs:server(),
            [{title,"ERM Shop"}, {wm_class,"erm_shop"}, {wm_instance,"erm_shop"},
             {width,1060}, {height,825}, {min_width,425}, {min_height,440},
             {class,"erm_shop"}, {chat_shortcuts,true}, {show,false}]),
        Root = col(Window,0,""),
        Banner = w(flow,undefined,Root,[{spacing,8},{min_children,1},{max_children,2},
             {class,"shop_head"},{hexpand,true},{valign,start}]),
        Head = row(Banner,10,""),
        label(Head,"ϟ","shop_logo",[{align,center},{valign,center}]),
        w(label,shop_brand,Head,[{label,maps:get(merchant,C)},{class,"shop_brand"},{wrap,true}]),
        w(label,shop_badge,Head,[{class,"shop_badge"},{valign,center}]),
        Nav = w(frame,shop_nav,Banner,[{orient,horizontal},{spacing,2},{valign,center},{align,'end'}]),
        [btn(Nav,Name,Text,{nav,View},"shop_nav",[]) ||
            {Name,Text,View} <- [{shop_home,"Shop",shop},{shop_saved,"Saved",saved},
                                {shop_orders,"Orders",orders}]],
        w(button,shop_appearance,Nav,[{icon_name,"preferences-system-symbolic"},
            {class,"shop_nav"},{tooltip,"Theme & Appearance"},{accessible_label,"Theme & Appearance"},
            {data,appearance}]),
        Tools = w(frame,shop_tools,Root,[{orient,horizontal},{spacing,10},{class,"shop_tools"}]),
        w(entry,shop_search,Tools,[{placeholder,"Find a product…  (Ctrl+L)"}, {change_events,true},
            {class,"shop_search"}, {hexpand,true}, {width_chars,10}]),
        btn(Tools,shop_sort,"Featured",sort,"shop_sort",[{tooltip,"Change price order"}]),
        btn(Tools,shop_reset,"Reset",reset,"shop_plain",[]),
        w(scrolled,shop_scroll,Root,[{orient,vertical},{spacing,0},{expand,true},
            {hscroll,never},{vscroll,automatic}]),
        w(label,shop_notice,Root,[{class,"shop_notice"},{wrap,true},{show,false}]),
        Foot = row(Root,12,"shop_foot"),
        Widgets = maps:get(widgets,maps:get(capabilities,gtknode4:status(),#{}),[]),
        Wrapper = case lists:member(motion,Widgets) of true -> motion; false -> frame end,
        Text = w(Wrapper,shop_motion,Foot,[{hexpand,true}]),
        Summary = col(Text,3,""),
        w(label,shop_hint,Summary,[{align,fill},{class,"shop_muted"},{wrap,true}]),
        w(label,shop_total,Summary,[{align,fill},{class,"shop_price"},{wrap,true}]),
        btn(Foot,shop_primary,"",none,"shop_primary",[{valign,center}]),
        Ready = draw(S),
        ok = gtkgs:config(Window,{show,true}),
        {ok,Ready}
    catch _:_ -> close(), {error,shop_window_unavailable} end.

close() ->
    try gtkgs:destroy(erm_shop_window), gtkgs:remove_stylesheet(erm_shop_style)
    catch _:_ -> ok end.

draw(#{view := V, model := M,config := C} = S) ->
    set(shop_brand,{label,maps:get(merchant,C)}),
    set(shop_badge,{label,case maps:get(mode,C) of
        preview -> "PREVIEW";
        woolworths when map_get(store_filter,M) =:= woocommerce -> "DEMO  ·  NO ORDERS";
        woolworths when is_map_key(samples,C) -> "OFFLINE SAMPLES  ·  DEMO";
        woolworths -> "DEMO  ·  NOT CONNECTED";
        live -> string:uppercase(atom_to_binary(maps:get(network,C)))
    end}),
    Gallery = V =:= shop orelse V =:= saved,
    Locked = V =:= pay orelse V =:= blocked,
    set(shop_nav,{show,not Locked}),
    set(shop_tools,{show,Gallery}),
    case Gallery of
        true ->
            case gtkgs:read(shop_search,text) =:= maps:get(query,S) of
                true -> ok;
                false -> set(shop_search,{text,maps:get(query,S)})
            end,
            Sort = case maps:get(sort,S) of
                featured -> "Featured"; asc -> "Price ↑"; desc -> "Price ↓"
            end,
            set(shop_sort,{label,Sort}),
            set(shop_reset,{show,maps:get(query,S) =/= <<>> orelse maps:get(category,S) =/= all});
        false -> ok
    end,
    [set(Name,{classes,selected(V =:= Tab,"shop_nav")}) ||
        {Name,Tab} <- [{shop_home,shop},{shop_saved,saved},{shop_orders,orders}]],
    set(shop_saved,{label,saved_label(M,C)}),
    notice(maps:get(notice,S)),
    footer(S),
    _ = gtkgs:destroy(shop_page),
    Page = w(frame,shop_page,shop_scroll,[{orient,vertical},{spacing,14},
                {class,"shop_page"},{hexpand,true}]),
    Cards = case V of
        shop -> gallery(Page,S);
        saved -> gallery(Page,S);
        {detail,Id} -> detail(Page,Id,S);
        cart -> cart(Page,S);
        pay -> payment(Page,S), #{};
        preview -> preview(Page,S), #{};
        orders -> orders(Page,S), #{};
        {receipt,O} -> receipt(Page,O), #{};
        blocked ->
            empty(Page,"Journal unavailable",
                "The last change could not be saved. Close and reopen Shop to reconcile the order before taking payment. Check disk space, permissions and other open Shop sessions."),
            #{}
    end,
    set(shop_scroll,{scroll_value,0}),
    S#{cards => Cards}.

edited(Action, #{view := V, model := M, cards := Cards, config := #{index := Ix}} = S) ->
    notice(<<>>),
    Id = element(2,Action),
    Qty = maps:get(Id,maps:get(cart,M),0),
    Next = case {V, Action, maps:find(Id,Cards)} of
        {saved, {save,_}, _} -> draw(S);
        {cart, _, _} when Qty =:= 0 -> redraw_cart(S);
        {cart, _, {ok,#{qty := Q, subtotal := Line, plus := Plus}}} ->
            #{limit := Limit} = P = maps:get(Id,Ix),
            set(Q,{label,integer_to_binary(Qty)}),
            set(Plus,{enable,Qty < Limit}),
            set(Line,{label,price(P,Qty)}),
            case erm_shop_model:quote(M,maps:get(config,S)) of
                {ok,Quote} -> set(shop_breakdown,{label,breakdown(Quote)});
                _ -> ok
            end,
            footer(S), S;
        {_, _, {ok,#{add := Add, save := Save}}} ->
            P = maps:get(Id,Ix),
            update_buttons(P,M,Add,Save),
            set(shop_saved,{label,saved_label(M,maps:get(config,S))}),
            footer(S), S;
        _ -> draw(S)
    end,
    case Action of
        {save,_} -> ok;
        _ ->
            _ = gtkgs:read(shop_motion,type) =:= motion andalso gtkgs_motion:sequence(shop_motion,[
                #{to => #{x => 5},duration => 85},#{to => #{x => 0},duration => 140}])
    end,
    Next.

redraw_cart(S) ->
    Top = gtkgs:read(shop_scroll,scroll_value),
    Next = draw(S),
    case is_number(Top) of true -> set(shop_scroll,{scroll_value,Top}); false -> ok end,
    Next.

saved_label(#{saved := Saved},#{index := Index}) ->
    saved_label(#{saved => [I || I <- Saved, is_map_key(I,Index)]}).

saved_label(#{saved := []}) -> "Saved";
saved_label(#{saved := Saved}) -> ["Saved  ",integer_to_list(length(Saved))].

notice(B) -> set(shop_notice,[{label,B},{show,B =/= <<>>}]).
footer(#{view := V, model := M, config := C} = S) ->
    N = erm_shop_model:count(M),
    Quote = erm_shop_model:quote(M,C),
    Sum = case Quote of {ok,Q} -> total(Q); _ -> "Review unavailable items" end,
    Items = case N of 1 -> "1 item"; _ -> [integer_to_list(N)," items"] end,
    Demo = maps:get(mode,C) =:= woolworths,
    Woo = maps:get(store_filter,M,undefined) =:= woocommerce,
    Summary = case Woo of true -> "Demo subtotal"; false -> "Demo estimate" end,
    Basket = case Woo of true -> "Demo cart"; false -> "Estimate" end,
    {Hint,Total,Caption,Data,Enabled} = case V of
        blocked -> {"Checkout paused","Reopen Shop to retry","",none,false};
        orders when Demo -> {"Simulated orders","No payments","Shop",{nav,shop},true};
        {receipt,#{outcome := collected}} when Demo ->
            {"Demo complete","Nothing charged","Shop again",{nav,shop},true};
        {receipt,#{id := Id,outcome := Stage}} when Demo ->
            CTA = case Stage of confirmed -> "Simulate picking"; preparing -> "Mark ready"; ready -> "Simulate pickup" end,
            {"Demo order",outcome(Stage),CTA,{demo_progress,Id,Stage},true};
        pay when Demo ->
            #{step := Step,quote := #{id := Id} = Bill} = maps:get(demo,S),
            case Step of
                scan -> {Summary,total(Bill),"Simulate scan",{demo_wallet,Id},maps:get(qr,S) =/= undefined};
                wallet -> {Summary,total(Bill),"Confirm demo",{demo_confirm,Id},true}
            end;
        cart when Demo, N > 0 ->
            {[Basket,"   ·   ",Items],Sum,"Try checkout",checkout,element(1,Quote) =:= ok};
        _ when Demo, N > 0 ->
            {[Basket,"   ·   ",Items],Sum,"Review cart  →",{nav,cart},true};
        _ when Demo, Woo, V =/= cart -> {"Listed prices in AUD","Demo only","View cart",{nav,cart},true};
        _ when Demo, V =/= cart -> {"Indicative AUD prices","Demo only","View cart",{nav,cart},true};
        orders -> {"Accounting","Payment journal","Export CSV",export,has_receipts(M)};
        {receipt,#{outcome := expired}} -> {"Invoice expired","No payment received","Review cart",{nav,cart},true};
        {receipt,#{outcome := review}} -> {"Merchant review","Payment amount differs","All orders",{nav,orders},true};
        {receipt,O} -> {"Payment received",money(maps:get(total_msat,O)),"Continue shopping",{nav,shop},true};
        pay ->
            #{active := Active} = M,
            {"Order total",money(maps:get(total_msat,Active)),"Check payment",refresh,true};
        preview -> {"Preview only",Sum,"Return to cart",{nav,cart},true};
        cart when N > 0 ->
            CTA = case maps:get(mode,C) of live -> "Create Lightning invoice"; preview -> "Preview checkout" end,
            {["Total   ·   ",Items],Sum,CTA,checkout,element(1,Quote) =:= ok};
        cart -> {"Your cart","Empty","Browse products",{nav,shop},true};
        _ when N =:= 0 ->
            {case maps:get(mode,C) of preview -> "Sample catalogue"; live -> "Lightning checkout" end,
             "Local pickup","View cart",{nav,cart},true};
        _ -> {["Cart   ·   ",Items],Sum,"Review cart  →",{nav,cart},true}
    end,
    set(shop_hint,{label,Hint}), set(shop_total,{label,Total}),
    set(shop_primary,[{label,Caption},{data,Data},{enable,Enabled},{show,V =/= blocked}]),
    S.

gallery(Page, #{view := V, category := Category, config := C, query := Query,
                page := N, sort := Sort, model := M} = S) ->
    catalogue_bar(Page,S),
    All = maps:get(products,C),
    Products = [P || P <- All, V =:= shop orelse lists:member(maps:get(id,P),maps:get(saved,M))],
    Results = erm_shop_model:filter(Products,Query,Category,Sort),
    filters(Page,All,Category,length(Results)),
    case Results of
        [] when All =:= [] ->
            empty_catalogue(Page,S),
            case maps:get(store_filter,M,woolworths) of
                woocommerce -> ok;
                _ -> btn(Page,undefined,"Try offline samples",use_samples,"shop_soft",[{align,start}])
            end, #{};
        [] when Products =:= [] ->
            empty(Page,"Save something for later","Select the heart on a product to find it here."),
            btn(Page,undefined,"Browse products",{nav,shop},"shop_soft",[{align,start}]), #{};
        [] ->
            empty(Page,"No matches","Try a different word or remove the current filters."),
            btn(Page,undefined,"Clear filters",reset,"shop_soft",[{align,start}]), #{};
        _ ->
            Grid = flow(Page,15,3,true),
            {Visible,Number,Last} = slice(Results,N,6),
            Cards = maps:from_list([card(Grid,P,M) || P <- Visible]),
            pager(Page,Number,Last),
            Cards
    end.

filters(_,[],_,_) -> ok;
filters(Page,All,Category,Count) ->
    Bar = row(Page,10,""),
    Filters = flow(Bar,5,9,false),
    [btn(Filters,undefined,case K of all -> "All"; _ -> K end,
         {category,K},selected(K =:= Category,"shop_chip"),[]) ||
         K <- [all|lists:usort([maps:get(category,P) || P <- All])]],
    label(Bar,case Count of 1 -> "1 item"; _ -> [integer_to_list(Count)," items"] end,
          "shop_muted",[{valign,center}]).

empty_catalogue(Page,#{model := M,view := V} = S) ->
    Store = maps:get(store_filter,M,woolworths),
    Sync = maps:get(catalogue,S,#{}),
    case {V,Store,maps:get(syncing,Sync,true)} of
        {saved,_,_} ->
            empty(Page,"No products to show","Return to Shop to choose a different catalogue."),
            btn(Page,undefined,"Browse products",{nav,shop},"shop_soft",[{align,start}]);
        {_,woocommerce,true} ->
            empty(Page,"Loading WooCommerce products","Fetching the store’s public catalogue.");
        {_,woocommerce,false} ->
            empty(Page,"No WooCommerce products available",
                  "Check the store URL and AUD pricing, or choose another catalogue.");
        {_,australia,true} ->
            empty(Page,"Loading Australian groceries","Products will appear here as soon as they’re ready.");
        {_,australia,false} ->
            empty(Page,"Catalogue unavailable","Try the offline demo while you wait for the next update.");
        _ ->
            empty(Page,["No ",store_label(Store)," products loaded"],
                  "Store tags depend on community contributions. Select All Australia to browse across stores.")
    end.

catalogue_bar(Page,#{config := #{mode := preview},view := shop}) ->
    Options = flow(Page,8,2,false),
    btn(Options,undefined,"Try Australian groceries  →",try_woolworths,"shop_soft",[]),
    btn(Options,undefined,"Browse WooCommerce  →",try_woocommerce,"shop_soft",[]);
catalogue_bar(Page,#{config := #{samples := true},view := V}) ->
    label(Page,"Offline samples  /  Fictional groceries and prices","shop_product",[{wrap,true}]),
    case V of
        shop -> btn(Page,undefined,"Return to catalogue",use_catalogue,"shop_soft",[{align,start}]);
        _ -> ok
    end;
catalogue_bar(Page,#{config := #{mode := woolworths},model := M,view := V} = S) ->
    Store = maps:get(store_filter,M,woolworths),
    Bar = flow(Page,8,2,false),
    Info = col(Bar,3,""),
    Sync = maps:get(catalogue,S,#{}),
    {Title,Source} = case Store of
        woocommerce ->
            {maps:get(store_name,Sync,<<"WooCommerce">>),
             "WooCommerce  ·  AUD prices and availability at capture  ·  Demo checkout"};
        _ -> {"Australian groceries","Open Food Facts contributors · ODbL · AUD estimates · No live stock"}
    end,
    label(Info,case V of shop -> Title; saved -> ["Saved  /  ",store_label(Store)] end,
          "shop_product",[{wrap,true}]),
    label(Info,Source,"shop_muted",[{wrap,true}]),
    label(Info,sync_status(Sync),"shop_muted",[{wrap,true}]),
    case V of
        shop ->
            Buttons = w(frame,undefined,Bar,[{orient,horizontal},{spacing,6},{align,'end'},{valign,center}]),
            case maps:is_key(sample_config,S) of
                true -> btn(Buttons,undefined,"Sample shop",sample_shop,"shop_plain",[]);
                false -> ok
            end,
            btn(Buttons,undefined,"Refresh",sync_catalogue,"shop_soft",
                [{enable,not maps:get(syncing,Sync,true)}]),
            Stores = flow(Page,6,6,true),
            [btn(Stores,undefined,store_label(K),{store,K},selected(K =:= Store,"shop_store"),
                 [{tooltip,store_tip(K)}]) || K <- [woolworths,coles,aldi,iga,australia,woocommerce]];
        _ -> ok
    end;
catalogue_bar(_,_) -> ok.

store_label(woocommerce) -> "WooCommerce";
store_label(woolworths) -> "Woolworths";
store_label(coles) -> "Coles";
store_label(aldi) -> "ALDI";
store_label(iga) -> "IGA";
store_label(australia) -> "All Australia".

store_tip(woocommerce) -> "Browse the configured store’s public products";
store_tip(iga) -> "Includes Piedemonte’s IGA. Coverage varies by store.";
store_tip(australia) -> "Include Australian products without a store tag";
store_tip(Store) -> ["Australian products tagged ",store_label(Store)," on Open Food Facts"].

sync_status(Sync) ->
    Source = case maps:get(origin,Sync,empty) of
        woocommerce -> "Store API";
        woo_cache -> "Saved store catalogue";
        woo_seed -> "Offline selection";
        bundled -> "Bundled catalogue";
        search -> "Product search";
        file -> "Local export";
        daily -> "Daily updates · Partial catalogue";
        cache -> "Saved catalogue";
        empty -> []
    end,
    Matches = case Sync of
        #{count := N,total := Total} when N < Total -> io_lib:format("~B of ~B matches",[N,Total]);
        _ -> []
    end,
    Error = maps:get(last_error,Sync,undefined),
    Search = case {Error,maps:get(search_error,Sync,undefined)} of
        {undefined,{http_status,503}} -> "Search HTTP 503";
        _ -> []
    end,
    Status = case {maps:get(syncing,Sync,true),maps:get(phase,Sync,idle)} of
        {true,daily} -> "Fetching daily updates…";
        {true,file} -> "Reading local export…";
        {true,_} -> "Updating…";
        {false,_} -> sync_result(Error,Sync)
    end,
    Snapshot = case Sync of
        #{store := woocommerce,synced_at := At} when is_integer(At) -> ["Captured ",timestamp(At)];
        _ -> []
    end,
    Action = case {Snapshot,Error,maps:get(syncing,Sync,true)} of
        {[_|_],undefined,false} -> [];
        _ -> Status
    end,
    lists:join(" · ",[Part || Part <- [Source,Snapshot,Matches,Search,Action],Part =/= []]).

sync_result(undefined,#{unchanged := true}) -> "No new daily updates";
sync_result(undefined,#{synced_at := At}) when is_integer(At) -> ["Updated ",timestamp(At)];
sync_result(undefined,_) -> [];
sync_result(Reason,Sync) ->
    Retry = case maps:get(next_sync,Sync,undefined) of
        At when is_integer(At) -> [" · Retry ",timestamp(At)];
        _ -> []
    end,
    [sync_error(Reason),Retry].

sync_error({search_503,Reason}) -> ["Search HTTP 503 · Daily export · ",sync_error(Reason)];
sync_error({http_status,Code}) -> ["HTTP ",integer_to_list(Code)];
sync_error({retry_after,_}) -> "Refresh paused by server";
sync_error(invalid_woocommerce_url) -> "Check shop_woocommerce in ERM settings";
sync_error(unsupported_currency) -> "The store must list prices in AUD";
sync_error(invalid_response) -> "Invalid catalogue response";
sync_error(empty_catalogue) -> "No matching products";
sync_error(bulk_unavailable) -> "Export unavailable";
sync_error(invalid_bulk) -> "Invalid export";
sync_error(cache_write_failed) -> "Couldn’t save catalogue";
sync_error(timeout) -> "Update timed out";
sync_error(catalogue_dns_failed) -> "Couldn’t resolve a public store address";
sync_error(catalogue_proxy_failed) -> "Check the catalogue proxy and CA trust";
sync_error(catalogue_http_failed) -> "Connection failed";
sync_error(_) -> "Update failed".

timestamp(At) ->
    {{Y,M,D},{H,Min,_}} = calendar:system_time_to_local_time(At,second),
    io_lib:format("~2..0B/~2..0B/~B  ~2..0B:~2..0B",[D,M,Y,H,Min]).

price(#{aud_cents := Cents},N) -> erm_shop_model:aud(Cents*N);
price(#{sats := Sats},N) -> money(Sats*N*1000).
total(#{total_cents := Cents}) -> erm_shop_model:aud(Cents);
total(#{total_msat := MSat}) -> money(MSat).

card(Grid,#{id := Id, name := Name} = P,M) ->
    Card = col(Grid,0,"shop_card"),
    picture(Card,P,140),
    Info = col(Card,8,"shop_info"),
    Top = row(Info,6,""),
    label(Top,Name,"shop_product",[{wrap,true},{hexpand,true}]),
    Save = heart(Top,Id,Name),
    Bottom = row(Info,6,""),
    label(Bottom,price(P,1),"shop_money",[{hexpand,true}]),
    btn(Bottom,undefined,"Details",{detail,Id},"shop_plain",[{tooltip,["View ",Name]}]),
    Add = btn(Bottom,undefined,"Add",{change,Id,1},"shop_soft",[{tooltip,["Add ",Name," to cart"]}]),
    update_buttons(P,M,Add,Save),
    {Id,#{save => Save, add => Add}}.

heart(Parent,Id,Name) ->
    btn(Parent,undefined,"♡",{save,Id},"shop_heart",[{tooltip,["Save or unsave ",Name]}]).

update_buttons(#{id := Id,limit := Limit} = Product,#{cart := Cart,saved := Saved},Add,Save) ->
    Qty = maps:get(Id,Cart,0),
    Label = if Limit =:= 0, is_map_key(sku,Product) -> "Unavailable";
               Limit =:= 0 -> "Sold out";
               Qty =:= 0 -> "+ Add";
               true -> ["+ Add  ·  ",integer_to_list(Qty)]
            end,
    set(Add,[{label,Label},{enable,Qty < Limit}]),
    Liked = lists:member(Id,Saved),
    set(Save,[{label,case Liked of true -> "♥"; false -> "♡" end},
              {classes,selected(Liked,"shop_heart")}]).

picture(Parent,#{source := woocommerce,category := Cat,limit := Limit,on_sale := Sale},_) ->
    Tint = case string:lowercase(Cat) of
        <<"fruit">> -> "mug";
        <<"vegetables">> -> "tote";
        <<"herbs">> -> "flask";
        <<"specials">> -> "print";
        <<"set boxes">> -> "cap";
        _ -> "notebook"
    end,
    Box = col(Parent,6,"shop_info shop_art_" ++ Tint),
    label(Box,string:uppercase(Cat),"shop_kicker",[{wrap,true}]),
    Status = case Limit of 0 -> "Unavailable"; 1 -> "Available  ·  Limit 1"; _ -> "Available" end,
    Line = row(Box,6,""),
    label(Line,Status,"shop_product",[{hexpand,true},{wrap,true}]),
    case Sale andalso Limit > 0 of
        true -> label(Line,"ON SALE","shop_sale",[{valign,center}]);
        false -> ok
    end;
picture(Parent,#{code := Code,category := Category,quantity := Qty,brand := Brand},_) ->
    Tint = case Category of
        <<"Drinks">> -> "flask"; <<"Dairy">> -> "cap"; <<"Bakery">> -> "mug";
        <<"Produce">> -> "tote"; <<"Snacks">> -> "print"; _ -> "notebook"
    end,
    Box = col(Parent,4,"shop_info shop_art_" ++ Tint),
    label(Box,string:uppercase(Category),"shop_kicker"),
    label(Box,case Brand of <<>> -> Code; _ -> Brand end,"shop_product",[{wrap,true}]),
    label(Box,case Qty of <<>> -> "Pack size unspecified"; _ -> Qty end,"shop_muted",[{wrap,true}]);
picture(Parent,#{art := Art, image := Image, category := Category},H) ->
    Path = case Image of
        undefined -> filename:join([priv(),"shop",atom_to_list(Art) ++ ".svg"]);
        _ -> Image
    end,
    Class = case Image of undefined -> "shop_art_" ++ atom_to_list(Art); _ -> "shop_art_none" end,
    case filelib:is_regular(Path) of
        true -> w(picture,undefined,Parent,[{file,Path},{min_height,H},{class,Class},{hexpand,true}]);
        false -> label(Parent,string:uppercase(Category),"shop_placeholder",[{min_height,H},{align,center}])
    end.

priv() ->
    case code:priv_dir(erm) of
        {error,_} ->
            case filelib:is_dir("apps/erm/priv/shop") of
                true -> filename:absname("apps/erm/priv");
                false -> filename:absname("priv")
            end;
        Dir -> filename:absname(Dir)
    end.

detail(Page,Id,#{model := M, config := C}) ->
    P = maps:get(Id,maps:get(index,C)),
    btn(Page,undefined,"←  Back to products",back,"shop_plain",[{align,start}]),
    Grid = flow(Page,18,2,true),
    Image = col(Grid,0,"shop_card"),
    picture(Image,P,240),
    Info = col(Grid,14,"shop_panel"),
    label(Info,string:uppercase(maps:get(category,P)),"shop_kicker"),
    label(Info,maps:get(name,P),"shop_title",[{wrap,true}]),
    label(Info,price(P,1),"shop_price"),
    body(Info,maps:get(description,P)),
    case maps:is_key(aud_cents,P) of
        true when is_map_key(woocommerce,C) ->
            body(Info,[maps:get(name,maps:get(woocommerce,C)),
                       " · Listed price and availability at the last capture. No stock is reserved."]);
        true when is_map_key(samples,C) -> body(Info,"Fictional product for offline demonstrations.");
        true -> body(Info,"Indicative price only. Open Food Facts community data. No store stock or pricing connection.");
        false -> body(Info,maps:get(pickup,C))
    end,
    L = maps:get(limit,P),
    label(Info,["Limit per order   ",integer_to_list(L)],"shop_muted"),
    Actions = row(Info,8,""),
    Save = heart(Actions,Id,maps:get(name,P)),
    Add = btn(Actions,undefined,"Add",{change,Id,1},"shop_primary",[{hexpand,true}]),
    update_buttons(P,M,Add,Save),
    #{Id => #{add => Add, save => Save}}.

cart(Page,#{model := #{cart := Cart} = M, config := C}) ->
    header(Page,"01   /   REVIEW","Your cart"),
    case map_size(Cart) of
        0 -> body(Page,"Add an item to see your order total here."), #{};
        _ ->
            Cards = maps:from_list([cart_line(Page,Id,Qty,maps:get(index,C))
                                    || {Id,Qty} <- lists:sort(maps:to_list(Cart))]),
            Panel = col(Page,8,"shop_panel"),
            case maps:get(mode,C) of
                woolworths ->
                    case maps:find(woocommerce,C) of
                        {ok,#{name := Store}} -> label(Panel,[Store,"  ·  Demo pickup"],"shop_product",[{wrap,true}]);
                        error -> ok
                    end,
                    label(Panel,"HOW WOULD YOU LIKE TO COLLECT?","shop_kicker",[{wrap,true}]),
                    Methods = flow(Panel,6,2,true),
                    [btn(Methods,undefined,collection(K),{collection,K},
                         selected(K =:= maps:get(collection,C),"shop_chip"),[]) || K <- [counter,drive_up]];
                _ ->
                    label(Panel,"LOCAL PICKUP","shop_kicker"),
                    body(Panel,maps:get(pickup,C))
            end,
            case erm_shop_model:quote(M,C) of
                {ok,Q} ->
                    w(label,shop_breakdown,Panel,[{class,"shop_muted"},{label,breakdown(Q)},
                                                   {align,fill},{wrap,true}]);
                _ -> body(Panel,"Remove unavailable items before checkout.")
            end,
            body(Panel,case maps:get(mode,C) of
                woolworths -> "Pickup is simulated. Try the full checkout without placing an order or paying.";
                live -> "This cart locks until payment or expiry. Check routing fees in your wallet before paying.";
                preview -> "Preview checkout uses sample prices. No invoice or payment will be created."
            end),
            case maps:get(mode,C) of woolworths -> support(Panel); _ -> ok end,
            btn(Page,undefined,"←  Continue shopping",{nav,shop},"shop_plain",[{align,start}]),
            Cards
    end.

cart_line(Page,Id,Qty,Ix) ->
    Line = row(Page,16,"shop_line"),
    case maps:find(Id,Ix) of
        {ok,#{name := Name,limit := Limit} = P} when Qty =< Limit ->
            thumbnail(Line,P),
            Panel = col(Line,8,""),
            Top = row(Panel,12,""),
            label(Top,Name,"shop_product",[{hexpand,true},{wrap,true}]),
            Sub = label(Top,price(P,Qty),"shop_money"),
            Actions = row(Panel,6,""),
            btn(Actions,undefined,"−",{change,Id,-1},"shop_step",[{tooltip,["Decrease ",Name]}]),
            Q = label(Actions,integer_to_binary(Qty),"shop_qty",[{align,center},{width_chars,3}]),
            Plus = btn(Actions,undefined,"+",{change,Id,1},"shop_step",
                       [{enable,Qty < Limit},{tooltip,["Increase ",Name]}]),
            label(Actions,[price(P,1)," each"],"shop_muted",[{hexpand,true},{wrap,true}]),
            btn(Actions,undefined,"Remove",{remove,Id},"shop_plain",[]),
            {Id,#{qty => Q, plus => Plus, subtotal => Sub}};
        _ ->
            Panel = col(Line,8,""),
            body(Panel,[Id," is no longer available in that quantity."]),
            btn(Panel,undefined,"Remove",{remove,Id},"shop_plain",[{align,start}]),
            {Id,#{}}
    end.

thumbnail(Parent,#{art := Art,image := undefined}) when Art =/= none ->
    %% CSS uses a scaled background to keep the product thumbnail compact.
    w(frame,undefined,Parent,[{class,"shop_thumb shop_art_" ++ atom_to_list(Art)},
                              {valign,center},{min_width,76},{min_height,64}]);
thumbnail(_,_) -> ok.

breakdown(#{woocommerce := _,total_cents := Cents}) ->
    ["Product subtotal  ",erm_shop_model:aud(Cents),"   ·   No shipping or checkout fees calculated"];
breakdown(#{total_cents := Cents}) ->
    ["Estimated total  ",erm_shop_model:aud(Cents),"   ·   Nothing to pay"];
breakdown(#{tax_msat := Tax, included_tax_bps := Bps, total_msat := Total}) ->
    Tail = case Bps of
        0 -> "No added fees";
        _ -> [money(Tax)," tax included"]
    end,
    ["Items  ",money(Total),"   ·   Pickup  0 sats   ·   ",Tail].

preview(Page,#{config := C,model := M}) ->
    {ok,Q} = erm_shop_model:quote(M,C),
    header(Page,"02   /   PREVIEW","Lightning checkout"),
    Summary = col(Page,10,"shop_panel"),
    label(Summary,money(maps:get(total_msat,Q)),"shop_amount"),
    body(Summary,"Preview mode keeps your cart editable. No funds can move."),
    body(Summary,"A live shop displays a one-time invoice here. Scan it in your wallet and confirm the amount and merchant."),
    lines(Summary,Q).

collection(counter) -> "In-store counter";
collection(drive_up) -> "Drive-up pickup".

project_url() -> <<"https://damagebdd.com/socials.html">>.

support(Panel) ->
    label(Panel,"Help make ERM Shop real","shop_product",[{wrap,true}]),
    body(Panel,"Support the project by sharing feedback or introducing us to a retailer for a pilot."),
    label(Panel,project_url(),"shop_muted",[{selectable,true},{wrap,true}]),
    btn(Panel,undefined,"Copy project link",copy_project,"shop_soft",[{align,start}]).

payment(Page,#{demo := #{quote := Bill,step := Step},qr := QR}) ->
    header(Page,"02   /   DEMO CHECKOUT",case Step of scan -> "Lightning checkout"; wallet -> "Review in demo wallet" end),
    Grid = flow(Page,16,2,true),
    Scan = col(Grid,10,"shop_scan"),
    Details = col(Grid,12,"shop_panel"),
    case Step of
        scan ->
            label(Scan,"DEMO QR   ·   NO PAYMENT","shop_kicker"),
            case QR of
                undefined -> body(Scan,"Preparing demo QR…");
                unavailable -> body(Scan,"QR unavailable. You can still simulate the scan.");
                Path -> w(picture,shop_qr,Scan,[{file,Path},{align,center},
                            {min_width,245},{min_height,245},{class,"shop_qr"}])
            end,
            body(Scan,"Use Simulate scan below. This QR contains a demo reference only.");
        wallet ->
            label(Scan,"SIMULATED WALLET","shop_kicker"),
            label(Scan,total(Bill),"shop_amount"),
            body(Scan,"Confirm to preview your receipt and follow a simulated pickup. No funds will move.")
    end,
    btn(Scan,undefined,"Back to cart",demo_cancel,"shop_soft",[{align,start}]),
    case maps:find(woocommerce,Bill) of
        {ok,#{name := Store}} ->
            label(Details,Store,"shop_product",[{wrap,true}]),
            label(Details,"DEMO SUBTOTAL","shop_kicker");
        error -> label(Details,"ESTIMATED TOTAL","shop_kicker")
    end,
    label(Details,total(Bill),"shop_amount"),
    label(Details,collection(maps:get(collection,Bill)),"shop_product"),
    body(Details,"Simulated pickup only. No payment or order will be sent."),
    lines(Details,Bill);
payment(Page,#{model := #{active := O}, verified := Verified, qr := QR}) ->
    header(Page,"02   /   LIGHTNING","Pay with your wallet"),
    Grid = flow(Page,16,2,true),
    Scan = col(Grid,10,"shop_scan"),
    Details = col(Grid,12,"shop_panel"),
    I = maps:get(invoice,O),
    case {Verified,I} of
        {true,#{expires_at := At}} ->
            case QR of
                unavailable ->
                    body(Scan,"QR unavailable. Copy the invoice into your Lightning wallet.");
                Path ->
                    w(picture,shop_qr,Scan,[{file,Path},{align,center},
                        {min_width,290},{min_height,290},{class,"shop_qr"}])
            end,
            w(label,shop_clock,Scan,[{align,center},{class,"shop_money"}]),
            countdown(At),
            btn(Scan,shop_copy,"Copy invoice",copy,"shop_soft",[{align,center}]);
        {_,undefined} ->
            label(Scan,"Requesting invoice","shop_product"),
            body(Scan,"The merchant node must verify the invoice before you can pay.");
        _ ->
            label(Scan,"Checking payment","shop_product"),
            body(Scan,"If you’ve already sent payment, wait for confirmation. Don’t pay twice.")
    end,
    label(Details,order_number(O),"shop_kicker"),
    label(Details,money(maps:get(total_msat,O)),"shop_amount",[{wrap,true}]),
    body(Details,[maps:get(merchant,O),"   ·   ",string:uppercase(atom_to_binary(maps:get(network,O)))]),
    lines(Details,O),
    body(Details,"Check the amount and merchant in your wallet before confirming. This screen updates automatically."),
    body(Details,maps:get(pickup,O)).

countdown(At) ->
    N = max(0,At - erlang:system_time(second)),
    set(shop_clock,{label,io_lib:format("Expires in ~2..0B:~2..0B",[N div 60,N rem 60])}).

orders(Page,#{model := #{orders := Orders} = M, page := N}) ->
    header(Page,"HISTORY","Orders"),
    case Orders of
        [] -> body(Page,"Your orders will appear here.");
        _ ->
            {Visible,Num,Last} = slice(Orders,N,10),
            [begin
                Line = row(Page,12,"shop_line"),
                Text = col(Line,4,""),
                label(Text,[order_number(O),"   ·   ",outcome(Result)],"shop_product",
                      [{hexpand,true},{wrap,true}]),
                label(Text,when_text(O),"shop_muted",[{wrap,true}]),
                label(Line,total(O),"shop_money",[{wrap,true}]),
                btn(Line,undefined,"View",{receipt,Id},"shop_soft",[])
            end || #{id := Id,outcome := Result} = O <- Visible],
            pager(Page,Num,Last),
            case has_receipts(M) of
                true -> body(Page,"CSV includes all received payments, with debit and credit amounts in msat.");
                false -> ok
            end
    end.

has_receipts(#{orders := List}) -> lists:any(fun(O) -> maps:is_key(invoice,O) andalso maps:get(outcome,O) =/= expired end,List).

receipt(Page,#{total_cents := _,outcome := Stage} = O) ->
    header(Page,"03   /   DEMO RECEIPT",outcome(Stage)),
    Grid = flow(Page,16,2,true),
    Panel = col(Grid,10,"shop_panel"),
    label(Panel,order_number(O),"shop_kicker"),
    label(Panel,total(O),"shop_amount"),
    label(Panel,collection(maps:get(collection,O)),"shop_product"),
    case maps:find(woocommerce,O) of
        {ok,#{name := Store}} -> label(Panel,["WooCommerce  ·  ",Store],"shop_muted",[{wrap,true}]);
        error -> ok
    end,
    body(Panel,"Demo only. No funds moved and no retailer received an order."),
    lines(Panel,O),
    Steps = col(Grid,10,"shop_panel"),
    label(Steps,"SIMULATED PICKUP","shop_kicker"),
    case Stage of
        ready ->
            <<_:26/binary,Code:6/binary>> = maps:get(id,O),
            label(Steps,["Demo pickup code  ",string:uppercase(Code)],"shop_money");
        _ -> ok
    end,
    Stages = [confirmed,preparing,ready,collected],
    {Done,[_|Future]} = lists:splitwith(fun(K) -> K =/= Stage end,Stages),
    [label(Steps,["✓  ",outcome(K)],"shop_muted") || K <- Done],
    label(Steps,["●  ",outcome(Stage)],"shop_price",[{wrap,true}]),
    [label(Steps,["○  ",outcome(K)],"shop_muted") || K <- Future],
    support(Steps),
    btn(Page,undefined,"All orders",{nav,orders},"shop_plain",[{align,start}]);

receipt(Page,#{outcome := Outcome, invoice := I} = O) ->
    header(Page,order_number(O),outcome(Outcome)),
    Panel = col(Page,10,"shop_panel"),
    label(Panel,[maps:get(merchant,O),"   ·   ",atom_to_binary(maps:get(network,O))],"shop_product",
          [{wrap,true}]),
    body(Panel,when_text(O)),
    case Outcome of
        expired -> body(Panel,"The node confirmed expiry. Your items are still in the cart.");
        paid ->
            label(Panel,money(maps:get(received_msat,I)),"shop_amount"),
            body(Panel,["Pickup   ·   ",maps:get(pickup,O)]);
        review ->
            body(Panel,["Received ",money(maps:get(received_msat,I))," against ",
                        money(maps:get(total_msat,O))," due. Ask the merchant to reconcile this before pickup. Do not pay again."])
    end,
    lines(Panel,O),
    body(Panel,breakdown(O)),
    label(Panel,"PAYMENT HASH","shop_kicker"),
    label(Panel,maps:get(payment_hash,I),"shop_hash",[{selectable,true},{wrap,true}]),
    label(Panel,"INVOICE LABEL","shop_kicker"),
    label(Panel,maps:get(label,O),"shop_hash",[{selectable,true},{wrap,true}]),
    btn(Page,undefined,"All orders",{nav,orders},"shop_plain",[{align,start}]).

order_number(#{total_cents := _,id := <<Short:8/binary,_/binary>>}) -> ["DEMO  ",string:uppercase(Short)];
order_number(#{id := <<Short:8/binary,_/binary>>}) -> ["ORDER  ",string:uppercase(Short)].
outcome(confirmed) -> "Demo confirmed";
outcome(preparing) -> "Picking items";
outcome(ready) -> "Ready for pickup";
outcome(collected) -> "Collected";
outcome(paid) -> "Payment received";
outcome(expired) -> "Invoice expired";
outcome(review) -> "Amount needs review".

when_text(#{total_cents := _,created_at := At}) -> timestamp(At);
when_text(#{invoice := I}) ->
    {Text,At} = case I of
        #{paid_at := N} -> {"Received",N};
        #{expires_at := N} -> {"Expired",N}
    end,
    [Text,"   ",calendar:system_time_to_rfc3339(At,[{unit,second},{offset,"Z"}])].

lines(Panel,#{lines := Lines}) ->
    [begin
         R = row(Panel,8,"shop_receipt_line"),
         label(R,[integer_to_list(Qty)," × ",Name],"shop_body",[{wrap,true},{hexpand,true}]),
         label(R,case L of
             #{unit_cents := Cents} -> erm_shop_model:aud(Qty*Cents);
             #{unit_msat := Unit} -> money(Qty*Unit)
         end,"shop_money")
     end || #{name := Name, qty := Qty} = L <- Lines].

slice(List,N,Size) ->
    Last = (length(List)-1) div Size,
    Num = min(N,Last),
    {lists:sublist(List,Num*Size+1,Size),Num,Last}.
pager(_,_,0) -> ok;
pager(Page,N,Last) ->
    R = row(Page,10,""),
    btn(R,undefined,"Previous",{page,N-1},"shop_soft",[{enable,N > 0}]),
    label(R,io_lib:format("~B / ~B",[N+1,Last+1]),"shop_muted",[{hexpand,true},{align,center}]),
    btn(R,undefined,"Next",{page,N+1},"shop_soft",[{enable,N < Last}]).

money(N) -> erm_shop_model:amount(N).
empty(Page,Title,Text) -> label(Page,Title,"shop_title",[{wrap,true}]), body(Page,Text).
header(Page,Small,Big) ->
    Group = col(Page,4,""),
    label(Group,Small,"shop_kicker"),
    label(Group,Big,"shop_title",[{wrap,true}]).
body(P,Text) -> label(P,Text,"shop_body",[{wrap,true}]).
selected(true,Class) -> Class ++ " shop_selected";
selected(false,Class) -> Class.
label(P,T,C) -> label(P,T,C,[]).
label(P,T,C,Opts) ->
    Limit = case proplists:get_value(wrap,Opts,false) of
        true -> [{max_width_chars,36}];
        false -> []
    end,
    w(label,undefined,P,[{label,T},{class,C},{align,fill}|Limit ++ Opts]).
btn(P,Name,Text,Action,Class,Opts) ->
    w(button,Name,P,[{label,Text},{data,Action},{class,Class}|Opts]).
row(P,Gap,C) -> w(frame,undefined,P,[{orient,horizontal},{spacing,Gap},{class,C}]).
col(P,Gap,C) -> w(frame,undefined,P,[{orient,vertical},{spacing,Gap},{class,C},{hexpand,true}]).
flow(P,Gap,Max,Equal) ->
    w(flow,undefined,P,[{spacing,Gap},{min_children,1},{max_children,Max},
                        {homogeneous,Equal},{hexpand,true},{valign,start}]).
w(T,undefined,P,Opts) -> {gtkgs_ref,_,_} = gtkgs:create(T,P,Opts);
w(T,Name,P,Opts) -> {gtkgs_ref,_,_} = gtkgs:create(T,Name,P,Opts).
set(Key,Opts) -> ok = gtkgs:config(Key,Opts).

css() ->
    Thumb = [begin
        Uri = uri_string:quote(unicode:characters_to_binary(
              filename:join([priv(),"shop",Name ++ ".svg"])), "/"),
        [".erm_shop .shop_thumb.shop_art_",Name," {background-image:url('file://",Uri,
         "');background-size:cover;background-position:center;}\n"]
    end || Name <- ["mug","notebook","tote","cap","print","flask"]],
    iolist_to_binary([base_css(),Thumb]).

%% Product illustrations retain their own colours. Text-only cards use the
%% palette, and the invoice QR keeps its neutral white quiet zone.
base_css() -> <<
".erm_shop {background:{{bg}};color:{{text}};font-family:{{font}};font-size:{{15px}};}\n"
".erm_shop label,.erm_shop button label,.erm_shop entry text {color:inherit;}\n"
".erm_shop scrolledwindow,.erm_shop viewport {background:transparent;}\n"
".erm_shop .shop_head {background:{{surface}};padding:15px 24px;border-bottom:1px solid {{border}};}\n"
".erm_shop .shop_brand {font-size:{{22px}};font-weight:800;letter-spacing:-0.6px;}\n"
".erm_shop .shop_sale {background:{{card}};color:{{good}};border-radius:6px;padding:3px 7px;font-size:{{10px}};font-weight:800;letter-spacing:1px;}\n"
".erm_shop .shop_logo {background:{{accent}};color:{{on_accent}};border-radius:12px;font-weight:900;font-size:{{28px}};min-width:38px;min-height:38px;}\n"
".erm_shop .shop_badge {color:{{warning}};background:{{warning_tint}};font-weight:800;font-size:{{10px}};letter-spacing:1px;border-radius:7px;padding:5px 9px;margin:6px 0;}\n"
".erm_shop .shop_tools {padding:16px 24px 0;}\n"
".erm_shop .shop_search {background:{{input}};color:{{text}};caret-color:{{accent_text}};border:1px solid {{border}};border-radius:11px;box-shadow:none;min-height:39px;padding:0 13px;}\n"
".erm_shop .shop_search placeholder {color:{{muted}};}\n"
".erm_shop entry selection {background:{{accent}};color:{{on_accent}};}\n"
".erm_shop .shop_page {padding:13px 24px 22px;}\n"
".erm_shop flowboxchild {padding:0;border:none;background:transparent;}\n"
".erm_shop button {background:none;color:{{text}};box-shadow:none;text-shadow:none;border:1px solid transparent;border-radius:10px;font-weight:600;font-size:{{14px}};min-height:30px;min-width:24px;padding:2px 12px;}\n"
".erm_shop button:hover {background:{{hover}};color:{{text}};}\n"
".erm_shop button:active {background:{{active}};color:{{text}};}\n"
".erm_shop button.shop_chip {border-radius:18px;padding:0 11px;}\n"
".erm_shop button.shop_store,.erm_shop button.shop_sort,.erm_shop button.shop_step {background:{{surface}};border:1px solid {{border}};}\n"
".erm_shop button.shop_store:hover,.erm_shop button.shop_step:hover,.erm_shop button.shop_sort:hover {border-color:{{focus}};background:{{hover}};}\n"
".erm_shop button.shop_chip.shop_selected,.erm_shop button.shop_store.shop_selected {background:{{accent}};border-color:{{accent}};color:{{on_accent}};}\n"
".erm_shop button.shop_nav.shop_selected,.erm_shop button.shop_soft {background:{{tint}};color:{{accent_text}};}\n"
".erm_shop button.shop_soft:hover,.erm_shop button.shop_nav:hover {background:{{hover}};color:{{text}};}\n"
".erm_shop button.shop_step {padding:1px 7px;font-size:{{18px}};}\n"
".erm_shop button.shop_plain {color:{{accent_text}};padding:2px 8px;font-size:{{13px}};}\n"
".erm_shop button.shop_heart {color:{{muted}};padding:0 3px;font-size:{{21px}};min-height:26px;}\n"
".erm_shop button.shop_heart.shop_selected {color:{{danger}};}\n"
".erm_shop button.shop_primary {background:{{accent}};color:{{on_accent}};font-size:{{15px}};font-weight:700;padding:7px 22px;border-radius:12px;}\n"
".erm_shop button.shop_primary:hover {background:{{accent_hover}};color:{{on_accent}};}\n"
".erm_shop button:disabled,.erm_shop button.shop_primary:disabled,.erm_shop button.shop_soft:disabled,.erm_shop button.shop_step:disabled {background:{{card_alt}};color:{{muted}};border-color:{{border}};}\n"
".erm_shop button:focus-visible,.erm_shop entry:focus-within {outline:2px solid {{focus}};outline-offset:1px;}\n"
".erm_shop .shop_card,.erm_shop .shop_scan,.erm_shop .shop_line,.erm_shop .shop_panel {background:{{card}};border:1px solid {{border}};border-radius:16px;}\n"
".erm_shop .shop_card {padding:7px;}\n"
".erm_shop .shop_line {padding:14px 12px;}\n"
".erm_shop .shop_panel,.erm_shop .shop_scan {padding:22px;}\n"
".erm_shop .shop_info {padding:9px 8px 5px;}\n"
".erm_shop .shop_product {font-weight:700;font-size:{{17px}};}\n"
".erm_shop .shop_kicker {font-size:{{12px}};font-weight:800;color:{{accent_text}};letter-spacing:1px;}\n"
".erm_shop .shop_title {font-size:{{28px}};font-weight:800;letter-spacing:-0.6px;}\n"
".erm_shop .shop_amount {font-size:{{30px}};font-weight:800;color:{{accent_text}};}\n"
".erm_shop .shop_money,.erm_shop .shop_qty {font-size:{{15px}};font-weight:700;}\n"
".erm_shop .shop_price {font-size:{{19px}};font-weight:700;}\n"
".erm_shop .shop_muted,.erm_shop .shop_hash {color:{{muted}};font-size:{{13px}};}\n"
".erm_shop .shop_hash {font-family:monospace;}\n"
".erm_shop .shop_body {font-size:{{15px}};color:{{text}};}\n"
".erm_shop .shop_receipt_line {padding-top:10px;border-top:1px solid {{border}};}\n"
".erm_shop .shop_notice {color:{{warning}};background:{{warning_tint}};padding:10px 22px;}\n"
".erm_shop .shop_foot {padding:14px 24px;background:{{surface}};border-top:1px solid {{border}};}\n"
".erm_shop .shop_qr {background:white;}\n"
".erm_shop .shop_placeholder {color:{{accent_text}};font-weight:800;letter-spacing:2px;font-size:{{18px}};}\n"
".erm_shop .shop_art_mug,.erm_shop .shop_art_notebook,.erm_shop .shop_art_tote,.erm_shop .shop_art_cap,.erm_shop .shop_art_print,.erm_shop .shop_art_flask {background:{{card_alt}};border-radius:11px;}\n"
".erm_shop .shop_info.shop_art_mug {border-left:3px solid {{warning}};}\n"
".erm_shop .shop_info.shop_art_notebook {border-left:3px solid {{secondary}};}\n"
".erm_shop .shop_info.shop_art_tote {border-left:3px solid {{good}};}\n"
".erm_shop .shop_info.shop_art_cap {border-left:3px solid {{info}};}\n"
".erm_shop .shop_info.shop_art_print {border-left:3px solid {{danger}};}\n"
".erm_shop .shop_info.shop_art_flask {border-left:3px solid {{accent}};}\n"
>>.
