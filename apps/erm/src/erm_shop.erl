%% A single cashier per desktop. GTK events only request changes. The journal
%% must accept an intent before CLN sees it, and a receipt before the buyer does.
-module(erm_shop).
-behaviour(gen_server).
-export([show/0, close/0, start_link/0, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

show() ->
    case whereis(?MODULE) of
        undefined ->
            case prepare_gtk() of
                ok -> open();
                Error -> Error
            end;
        Pid -> gen_server:call(Pid, show)
    end.

prepare_gtk() ->
    try
        case whereis(gtkgs) of
            undefined -> {ok, _} = erm_sup:start_gtknode4_on_demand();
            _ -> ok
        end,
        gtknode4:await_ready(5000)
    catch _:_ -> {error, gtk_unavailable} end.

open() ->
    Result = case whereis(erm_sup) of
        undefined -> gen_server:start({local, ?MODULE}, ?MODULE, [], []);
        Sup -> supervisor:start_child(Sup, #{id => ?MODULE, restart => temporary,
                                            start => {?MODULE, start_link, []}})
    end,
    case Result of
        {ok, _} -> ok;
        {error, {already_started, Pid}} -> gen_server:call(Pid, show);
        Error -> Error
    end.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
close() ->
    case whereis(?MODULE) of undefined -> ok; P -> gen_server:stop(P) end.
status() ->
    case whereis(?MODULE) of undefined -> #{open => false}; P -> gen_server:call(P, status) end.

init(preview) ->
    case init_shop(#{mode => preview}) of
        {ok, State} -> {ok, State#{preview_session => true}};
        Error -> Error
    end;
init([]) ->
    init_shop(application:get_env(erm, shop, #{})).

init_shop(Options) ->
    process_flag(sensitive, true),
    process_flag(trap_exit, true),
    case erm_shop_model:config(Options) of
        {ok, #{mode := Mode} = C} ->
            case open_store(Mode,C) of
                {ok, Store, M} -> start_window(Store, M, C);
                {error, Why} -> {stop, Why}
            end;
        {error, Why} -> {stop, Why}
    end.

%% Never abandon an existing basket on a launch shortcut. Store selection
%% is journalled through the same transition as the in-window switcher.
open_store(Mode,C) ->
    case erm_shop_store:open(Mode) of
        {ok,Journal,#{cart := Cart} = M} = Open when Mode =:= woolworths, map_size(Cart) =:= 0 ->
            Before = maps:get(store_filter,M,woolworths),
            case maps:get(initial_store,C,Before) of
                Before -> Open;
                off when Before =/= woocommerce -> Open;
                off -> erm_shop_store:append(Journal,M,{select_store,woolworths});
                Requested -> erm_shop_store:append(Journal,M,{select_store,Requested})
            end;
        Result -> Result
    end.

start_window(Store, #{active := Active} = M, C) ->
    case maps:get(mode,C) of woolworths -> self() ! load_catalogue; _ -> ok end,
    Mon = monitor(process, gtkgs:server()),
    View = case Active of undefined -> shop; _ -> pay end,
    S = #{config => restore_source(C,M), model => M, store => Store, view => View, origin => shop,
          query => <<>>, category => all, sort => featured, page => 0,
          gtk_monitor => Mon, notice => <<>>, job => undefined, poll => undefined,
          search => undefined, qr => undefined, verified => false, blocked => false},
    case erm_shop_ui:open(S) of
        {ok, Ready} ->
            case Active of
                undefined -> {ok, Ready};
                _ -> {ok, check(Ready)}
            end;
        {error, _} = Error -> {stop, Error}
    end.

handle_call(stop_preview, _, #{preview_session := true} = S) ->
    {stop, normal, ok, S};
handle_call(stop_preview, _, S) ->
    {reply, {error, not_preview}, S};
handle_call(show, _, S) ->
    {reply, gtkgs:config(erm_shop_window, {show, true}), S};
handle_call(status, _, #{model := M, config := C, view := V, job := Job} = S) ->
    Phase = case maps:get(demo,S,maps:get(active,M)) of
        #{step := Step} -> Step;
        undefined -> idle;
        #{invoice := undefined} -> requesting;
        _ -> pending
    end,
    Screen = case V of {Kind, _} -> Kind; _ -> V end,
    {reply, #{open => true, view => Screen, mode => maps:get(mode,C), phase => Phase,
              catalogue => maps:get(store_filter,M,maps:get(mode,C)),
              busy => Job =/= undefined, blocked => maps:get(blocked,S),
              quantity => erm_shop_model:count(M), orders => length(maps:get(orders,M))}, S};
handle_call(_, _, S) -> {reply, {error, unsupported}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info(load_catalogue,#{config := #{mode := woolworths}} = S) ->
    {noreply,load_catalogue(S)};
handle_info({catalogue_changed,Pid},#{config := #{mode := woolworths}} = S) ->
    case Pid =:= whereis(erm_shop_catalogue) of
        true -> {noreply,load_catalogue(S)};
        false -> {noreply,S}
    end;
handle_info({gtkgs, erm_shop_window, Event, _, _}, S) when Event =:= destroy; Event =:= hidden ->
    {stop, normal, S};
handle_info({'DOWN', Mon, process, _, _}, #{gtk_monitor := Mon} = S) ->
    {stop, normal, S};
handle_info({gtkgs, erm_shop_window, keypress, _, [Key|_]}, S) ->
    {noreply, shortcut(Key,S)};
handle_info({gtkgs, _, click, Action, _}, S) -> {noreply, click(Action, S)};
handle_info({gtkgs, shop_search, change, _, [#{text := Text}]}, S) ->
    {noreply, search(Text, S)};
handle_info({gtkgs, shop_search, keypress, _, ['Return', Text]}, S) ->
    {noreply, search(Text, S)};
handle_info({timeout, Ref, {query, Text}}, #{search := Ref} = S) ->
    {noreply, draw(S#{search := undefined, query := Text, page := 0})};
handle_info({clear_cooldown,Msg},#{notice := Msg} = S) ->
    {noreply,notice(<<>>,S)};
handle_info({timeout, Ref, poll}, #{poll := Ref} = S) ->
    {noreply, check(S#{poll := undefined})};
handle_info({timeout, Ref, deadline}, #{job := #{timer := Ref, pid := Pid}} = S) ->
    exit(Pid, kill),
    {noreply, finish({error, cln_unavailable}, S)};
handle_info({shop_reply, Token, Reply}, #{job := #{token := Token, pid := Pid}} = S) ->
    Next = finish(Reply, S),
    Pid ! {accepted,Token},
    {noreply, Next};
handle_info({'DOWN', Mon, process, _, _}, #{job := #{monitor := Mon}} = S) ->
    {noreply, finish({error, cln_unavailable}, S)};
handle_info({clock, Hash}, #{verified := true, model := #{active :=
        #{invoice := #{payment_hash := Hash, expires_at := At}}}} = S) ->
    case At > erlang:system_time(second) of
        true ->
            erm_shop_ui:countdown(At),
            clock(Hash),
            {noreply, S};
        false -> {noreply, check(draw(drop_qr(S)))}
    end;
handle_info(_, S) -> {noreply, S}.

restore_source(#{mode := woolworths} = C,#{cart := Cart}) ->
    case [Id || <<"off-sample-",_/binary>> = Id <- maps:keys(Cart)] of
        [] -> C;
        _ -> samples(C)
    end;
restore_source(C,_) -> C.

samples(C) -> erm_shop_model:catalogue(C#{samples => true},#{products => erm_shop_estimate:samples()}).

%% Keep existing checkout and receipt snapshots pinned across background updates.
load_catalogue(#{config := C,view := V} = S) ->
    Store = maps:get(store_filter,maps:get(model,S),woolworths),
    Snapshot = erm_shop_catalogue:select(Store),
    New = case maps:get(products,Snapshot) of
        _ when is_map_key(samples,C) -> C;
        [] when Store =:= woocommerce ->
            maps:remove(woocommerce,C#{products := [],index := #{}});
        [] -> C;
        _ -> erm_shop_model:catalogue(C,Snapshot)
    end,
    Updated = S#{config := New,catalogue => maps:remove(products,Snapshot)},
    case V of
        _ when is_map_key(samples,C) -> Updated;
        {detail,Id} ->
            case is_map_key(Id,maps:get(index,New)) of
                true -> draw(Updated);
                false -> notice("The catalogue changed. Choose another item.",goto(shop,Updated))
            end;
        shop -> draw(Updated);
        saved -> draw(Updated);
        cart -> draw(Updated);
        _ -> Updated
    end.

switch_catalogue(#{mode := Mode} = C, S) ->
    case open_store(Mode,C) of
        {ok,Store,M} ->
            Next = S#{config := restore_source(C,M),store := Store,model := M,category := all,
                      page := 0,query := <<>>,origin := shop},
            case Mode of woolworths -> self() ! load_catalogue; _ -> ok end,
            Shop = goto(shop,maps:remove(catalogue,Next)),
            case {maps:get(initial_store,C,undefined),maps:get(store_filter,M,woolworths)} of
                {off,woocommerce} -> restored_cart(Shop);
                {woocommerce,Other} when Other =/= woocommerce -> restored_cart(Shop);
                _ -> Shop
            end;
        _ -> notice("Could not open the saved cart.",S)
    end.

restored_cart(S) ->
    notice("Restored your cart. Finish or empty it before changing stores.",S).

search(Text, #{view := V, search := Timer} = S) when (V =:= shop orelse V =:= saved),
                                                    is_binary(Text) ->
    cancel(Timer),
    S#{search := erlang:start_timer(140, self(), {query, string:slice(Text, 0, 128)})};
search(_, S) -> S.

shortcut(_,#{view := V} = S) when V =:= blocked; V =:= pay -> S;
shortcut(_,#{job := Job} = S) when Job =/= undefined -> S;
shortcut(focus_composer,#{view := V} = S) ->
    Next = case V of shop -> S; saved -> S; _ -> goto(shop,S) end,
    ok = gtkgs:config(shop_search,{setfocus,true}),
    Next;
shortcut(escape,#{view := {detail,_}} = S) -> click(back,S);
shortcut(escape,#{view := preview} = S) -> goto(cart,S);
shortcut(escape,#{view := {receipt,_}} = S) -> goto(orders,S);
shortcut(escape,#{view := V} = S) when V =:= shop; V =:= saved -> click(reset,S);
shortcut(escape,S) -> goto(shop,S);
shortcut(_,S) -> S.

%% The editable basket is frozen from explicit confirmation to reconciliation.
%% History and checkout navigation never create a fresh invoice.
click(_, #{blocked := true} = S) -> S;
click(_, #{job := #{kind := preflight}} = S) -> S;
click(_, #{view := pay, demo := _, job := Job} = S) when Job =/= undefined -> S;
click(demo_cancel, #{view := pay,demo := _} = S) ->
    goto(cart,maps:remove(demo,drop_qr(S)));
click({demo_wallet,Id}, #{view := pay,demo := #{step := scan,quote := #{id := Id}} = D} = S) ->
    draw(S#{demo := D#{step := wallet}});
click({demo_confirm,Id}, #{view := pay,demo := #{step := wallet,quote := #{id := Id} = Q}} = S) ->
    Next = maps:remove(demo,drop_qr(S)),
    case commit({demo_confirmed,Q,erlang:system_time(second)},Next) of
        #{blocked := true} = Bad -> Bad;
        #{model := #{orders := [O|_]}} = Done -> goto({receipt,O},Done)
    end;
click(_,#{view := pay,demo := _} = S) -> S;
click(refresh, #{view := pay} = S) -> check(S);
click(copy, #{view := pay, verified := true, model := #{active :=
        #{invoice := #{expires_at := At, bolt11 := Bolt}}}} = S) ->
    case At > erlang:system_time(second) of
        false -> check(draw(drop_qr(S)));
        true ->
            case erm_shop_qr:copy(Bolt) of
                ok -> notice("Invoice copied", S);
                _ -> notice("Clipboard unavailable. Scan the QR in your wallet.", S)
            end
    end;
click(_, #{model := #{active := A}} = S) when A =/= undefined -> S;
click(appearance,S) ->
    case erm_appearance:show() of
        ok -> S;
        _ -> erm_shop_ui:notice(<<"Could not open Theme & Appearance.">>),S
    end;
click(try_woocommerce, #{view := shop,config := #{mode := preview} = Original} = S) ->
    {ok,C} = erm_shop_model:config(#{mode => woocommerce}),
    switch_catalogue(C,S#{sample_config => Original});
click(try_woolworths, #{view := shop,config := #{mode := preview} = Original} = S) ->
    {ok,C} = erm_shop_model:config(#{mode => woolworths}),
    switch_catalogue(C#{initial_store => off},S#{sample_config => Original});
click(sample_shop, #{view := shop,sample_config := C,config := #{mode := woolworths}} = S) ->
    switch_catalogue(C,maps:remove(sample_config,S));
click({store,Store},#{view := shop,config := #{mode := woolworths} = C,
                      model := #{cart := Cart} = M} = S) when not is_map_key(samples,C) ->
    case lists:member(Store,[woolworths,coles,aldi,iga,australia,woocommerce])
         andalso Store =/= maps:get(store_filter,M,woolworths) of
        false -> S;
        true when map_size(Cart) > 0 ->
            notice("Finish or empty this cart before changing stores.",S);
        true ->
            case commit({select_store,Store},S) of
                #{blocked := true} = Failed -> Failed;
                Next ->
                    stop_search(Next),
                    load_catalogue(Next#{config := maps:remove(woocommerce,C#{products := [],index := #{}}),
                        page := 0,category := all,query := <<>>,search := undefined,notice := <<>>})
            end
    end;
click(A,#{config := #{mode := woolworths},model := #{cart := Cart}} = S)
        when (A =:= use_samples orelse A =:= use_catalogue), map_size(Cart) > 0 ->
    notice("Finish or empty this cart before switching products.",S);
click(use_samples,#{model := #{store_filter := woocommerce}} = S) -> S;
click(use_samples,#{view := V,config := #{mode := woolworths,products := []} = C} = S)
        when V =:= shop; V =:= saved ->
    goto(shop,S#{config := samples(C),page := 0,category := all,query := <<>>});
click(use_catalogue,#{view := shop,config := #{samples := true} = C} = S) ->
    New = maps:remove(samples,C#{products := [],index := #{}}),
    stop_search(S),
    load_catalogue(S#{config := New,page := 0,category := all,query := <<>>,search := undefined,notice := <<>>});
click({collection,Method},#{view := cart,config := #{mode := woolworths} = C} = S)
        when Method =:= counter; Method =:= drive_up ->
    erm_shop_ui:redraw_cart(S#{config := C#{collection := Method}});
click(sync_catalogue, #{view := shop,config := #{mode := woolworths}} = S) ->
    case erm_shop_catalogue:refresh() of
        ok -> load_catalogue(S#{notice := <<>>});
        {error,cooldown} ->
            At = maps:get(retry_at,erm_shop_catalogue:status(),erlang:system_time(second)),
            Seconds = max(1,At-erlang:system_time(second)),
            Text = case Seconds of
                N when N < 60 -> ["Refresh available in ",integer_to_list(N)," s."];
                N -> ["Refresh available in ",integer_to_list((N+59) div 60)," min."]
            end,
            #{notice := Msg} = Next = notice(Text,S),
            _ = erlang:send_after(min(4000,Seconds*1000),self(),{clear_cooldown,Msg}),
            Next;
        {error,syncing} -> S;
        _ -> notice("Could not start catalogue sync.",S)
    end;
click({demo_progress,Id,Stage} = E, #{view := {receipt,#{id := Id,outcome := Stage}},
                                       config := #{mode := woolworths}} = S)
        when Stage =:= confirmed; Stage =:= preparing; Stage =:= ready ->
    case commit(E,S) of
        #{blocked := true} = Bad -> Bad;
        Done -> click({receipt,Id},Done#{view := orders})
    end;
click(copy_project, #{view := V,config := #{mode := woolworths}} = S)
        when element(1,V) =:= receipt; V =:= cart ->
    case gtkgs:config(erm_shop_window,{clipboard_text,erm_shop_ui:project_url()}) of
        ok -> notice("Project link copied. Share it with a retailer or send feedback.",S);
        _ -> notice(erm_shop_ui:project_url(),S)
    end;
click({nav, V}, S) when V =:= shop; V =:= saved; V =:= cart; V =:= orders ->
    goto(V, S#{page := 0});
click({detail, Id}, #{view := V, config := #{index := Index}} = S)
  when (V =:= shop orelse V =:= saved), is_map_key(Id, Index) ->
    goto({detail, Id}, S#{origin := V});
click(back, #{view := {detail,_}, origin := V} = S) -> goto(V,S);
click({category, C}, S) -> draw(S#{category := C, page := 0});
click(sort, #{sort := Old} = S) ->
    Next = case Old of featured -> asc; asc -> desc; desc -> featured end,
    draw(S#{sort := Next, page := 0});
click(reset, S) ->
    ok = gtkgs:config(shop_search, {text, <<>>}),
    stop_search(S),
    draw(S#{query := <<>>, search := undefined, page := 0, category := all});
click({page, N}, S) when is_integer(N), N >= 0 -> draw(S#{page := N});
click({receipt, Id}, #{view := orders, model := #{orders := Orders}} = S) ->
    case [O || #{id := Key} = O <- Orders, Key =:= Id] of
        [O] -> goto({receipt, O}, S);
        [] -> S
    end;
click(export, #{view := orders, store := Store, model := M} = S) ->
    case erm_shop_store:export(Store, M) of
        {ok, Path} -> notice(["Saved ", Path], S);
        _ -> notice("Could not write journal export.", S)
    end;
click(checkout, #{view := cart, config := C, model := M} = S) ->
    case erm_shop_model:checkout(M,C) of
        {ok, Event} ->
            S1 = notice("Connecting to the merchant node…", S),
            ok = gtkgs:config(shop_primary, {enable, false}),
            work(preflight, fun() -> {erm_shop_cln:preflight(C), Event} end, S1);
        {demo,#{id := Id} = Q} ->
            D = #{quote => Q,step => scan},
            work(qr,fun() -> erm_shop_qr:render_demo(Id) end,goto(pay,S#{demo => D}));
        {error, preview} -> goto(preview, S);
        _ -> notice("Review the items in your cart first.", S)
    end;
click(Action, #{view := V, model := M, config := C} = S)
  when V =:= shop; V =:= saved; V =:= cart; element(1,V) =:= detail ->
    case erm_shop_model:edit(M, Action, C) of
        {ok, Event} ->
            case commit(Event, S) of
                #{blocked := true} = Failed -> Failed;
                S1 -> erm_shop_ui:edited(Action, S1#{notice := <<>>})
            end;
        {error, saved_limit} -> notice("You can save up to 100 products.",S);
        {error, quantity_limit} -> notice("You’ve reached the limit for this item.", S);
        _ -> S
    end;
click(_, S) -> S.

stop_search(#{search := T}) -> cancel(T).
goto(V,S) ->
    stop_search(S),
    draw(S#{view := V, search := undefined, notice := <<>>}).

draw(S) -> erm_shop_ui:draw(S).
notice(Text, S) ->
    Msg = unicode:characters_to_binary(Text),
    erm_shop_ui:notice(Msg),
    S#{notice := Msg}.

commit(Event, #{store := Store, model := Model} = S) ->
    case erm_shop_store:append(Store, Model, Event) of
        {ok, Next, Updated} -> S#{store := Next, model := Updated};
        {error, _} ->
            draw((drop_qr(S))#{blocked := true, view := blocked, notice := <<>>})
    end.

work(Kind, Fun, S) ->
    Parent = self(), Token = make_ref(),
    %% Let an encoder finish cleaning its private scratch files if the window
    %% closes mid-render. No result file changes hands without acknowledgement.
    Options = case Kind of qr -> [monitor]; _ -> [link,monitor] end,
    {Pid, Monitor} = spawn_opt(fun() ->
        process_flag(sensitive, true),
        Reply = try Fun() catch _:_ -> {error, cln_unavailable} end,
        Parent ! {shop_reply, Token, Reply},
        case {Kind,Reply} of
            {qr,{ok,Path}} ->
                Ref = monitor(process,Parent),
                receive
                    {accepted,Token} -> ok;
                    {'DOWN',Ref,process,Parent,_} -> erm_shop_qr:remove(Path)
                after 50000 -> erm_shop_qr:remove(Path) end;
            _ -> ok
        end
    end, Options),
    Timer = erlang:start_timer(45000, self(), deadline),
    S#{job := #{kind => Kind, token => Token, pid => Pid, monitor => Monitor, timer => Timer}}.

check(#{job := undefined, blocked := false, poll := Timer, model := #{active := O},
        config := #{mode := live} = C} = S) when is_map(O) ->
    cancel(Timer),
    %% Pin even a recovered order to the original merchant and network.
    Keys = [network, merchant, transport],
    case maps:with(Keys,O) =:= maps:with(Keys,C) of
        false -> notice("Restore this order’s merchant, network and connection settings.",S);
        true -> work(sync, fun() -> erm_shop_cln:sync(O,O#{mode => live}) end, S#{poll := undefined})
    end;
check(S) -> S.

finish(Reply, #{job := #{monitor := Mon, timer := Timer, kind := Kind}} = S) ->
    demonitor(Mon, [flush]),
    cancel(Timer),
    complete(Kind, Reply, S#{job := undefined}).

complete(preflight, {{ok, Node}, {opened,O}}, S) ->
    case commit({opened,O#{node_id => Node}}, S) of
        #{blocked := true} = Failed -> Failed;
        S1 -> check(goto(pay,S1))
    end;
complete(preflight, {{error, Why}, _}, S) -> notice(error_text(Why),draw(S));
complete(preflight, _, S) -> notice(error_text(cln_unavailable),draw(S));
complete(sync, {ok, I}, #{model := M = #{active := #{invoice := Prior}}} = S) ->
    case erm_shop_model:reconcile(M, I) of
        {error, Why} -> failed(Why,S);
        {ok, _} when Prior =:= I -> pending(I,S);
        {ok, _} ->
            case commit({invoice, I}, S) of
                #{blocked := true} = Failed -> Failed;
                #{model := #{active := undefined, orders := [O|_]}} = Done ->
                    goto({receipt,O}, drop_qr(Done));
                Next -> pending(I,Next)
            end
    end;
complete(sync, {error, Why}, S) -> failed(Why,S);
complete(qr, Reply, #{demo := _} = S) ->
    Path = case Reply of {ok,File} -> File; _ -> unavailable end,
    draw(S#{qr := Path});
complete(qr, Reply, #{model := #{active := #{invoice := I}}} = S) ->
    Path = case Reply of {ok, File} -> File; _ -> unavailable end,
    case maps:get(expires_at,I) > erlang:system_time(second) of
        true ->
            clock(maps:get(payment_hash,I)),
            later(3000,draw(S#{verified := true, qr := Path, notice := <<>>}));
        false -> later(3000,draw(drop_qr(S#{qr := Path})))
    end.

pending(_, #{verified := true} = S) -> later(3000,S);
pending(#{bolt11 := Bolt, expires_at := At}, S) ->
    case At > erlang:system_time(second) of
        true -> work(qr, fun() -> erm_shop_qr:render(Bolt) end, S);
        false -> later(3000,notice("Time elapsed. Checking final status with the node.",S))
    end.

failed(Why,S) ->
    later(10000,notice(error_text(Why),draw(drop_qr(S)))).
error_text(wrong_node) -> "Restore the original Lightning node to continue this order.";
error_text(wrong_network) -> "The node is on a different Bitcoin network. Check Shop settings.";
error_text(invalid_invoice) -> "Invoice details don’t match. Don’t pay. Ask the merchant to verify the order.";
error_text(invoice_missing) -> "The node can’t find this invoice. Don’t pay again. Check with the merchant.";
error_text(_) -> "Can’t reach the Lightning node. Check the connection and try again.".

later(Ms, S) -> S#{poll := erlang:start_timer(Ms, self(), poll)}.
clock(Hash) -> erlang:send_after(1000, self(), {clock, Hash}).
drop_qr(#{qr := Q} = S) ->
    erm_shop_qr:remove(Q),
    S#{qr := undefined, verified := false}.
cancel(undefined) -> ok;
cancel(T) -> _ = erlang:cancel_timer(T), ok.

%% Keep invoice strings and order contents out of OTP crash reports.
format_status(Status) ->
    maps:map(fun(Key, Value) ->
        case Key of
            state -> redacted;
            message -> redacted;
            log -> [];
            reason -> shop_failure;
            _ -> Value
        end
    end, Status).

terminate(_, S) ->
    case maps:get(job, S) of
        #{kind := qr} -> ok;
        #{pid := Pid} -> exit(Pid,kill);
        _ -> ok
    end,
    _ = drop_qr(S),
    erm_shop_ui:close().
