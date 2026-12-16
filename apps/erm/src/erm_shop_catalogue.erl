%% Read-only online catalogues, independent of the payment worker. Start on first
%% use and keep scheduling while the ERM desktop is up, even with Shop closed.
-module(erm_shop_catalogue).
-behaviour(gen_server).
-include_lib("kernel/include/file.hrl").
-export([start_link/0, start_link/1, ensure_started/0, status/0, snapshot/0, select/1, refresh/0]).
-export([init/1,handle_call/3,handle_info/2,handle_cast/2,terminate/2]).

-define(DEFAULT_SHOP,<<"https://fruitandveg2u.com.au">>).

start_link() -> start_link(woolworths).
start_link(Store) -> gen_server:start_link({local,?MODULE},?MODULE,{initial,Store},[]).

ensure_started() -> ensure_started(woolworths).
ensure_started(Store) ->
    case whereis(?MODULE) of
        undefined ->
            Result = case whereis(erm_sup) of
                undefined -> gen_server:start({local,?MODULE},?MODULE,{initial,Store},[]);
                Sup -> supervisor:start_child(Sup,#{id => ?MODULE, restart => transient,
                    start => {?MODULE,start_link,[Store]}})
            end,
            case Result of
                {ok,_} -> ok;
                {error,{already_started,_}} -> ok;
                _ -> {error,unavailable}
            end;
        _ -> ok
    end.

refresh() ->
    case ensure_started() of
        ok -> call(refresh);
        Error -> Error
    end.
status() -> maps:remove(products,snapshot()).
select(Store) ->
    case lists:member(Store,[woolworths,coles,aldi,iga,australia,woocommerce]) of
        true -> _ = ensure_started(Store),view({select,Store});
        false -> view(unsupported)
    end.
snapshot() -> view(snapshot).
view(Request) ->
    case call(Request) of
        {error,_} -> #{products => [], total => 0, count => 0, synced_at => undefined,
                       last_error => unavailable, syncing => false, next_sync => undefined};
        Data -> Data
    end.

call(Request) ->
    try gen_server:call(?MODULE,Request,1500)
    catch exit:_ -> {error,unavailable} end.

init([]) -> init({initial,woolworths});
init({initial,Store}) when Store =:= woolworths; Store =:= coles; Store =:= aldi;
                           Store =:= iga; Store =:= australia; Store =:= woocommerce ->
    Interval = case application:get_env(erm,shop_catalogue_interval,21600) of
        I when is_integer(I), I >= 3600, I =< 604800 -> I;
        _ -> 21600
    end,
    setup({fun erm_shop_off:fetch/1,fun erm_shop_catalogue_http:delta/1},
          fun erm_shop_woocommerce:fetch/1,Interval,Store);
init(Args) -> test_init(Args).

-ifdef(ERM_SHOP_TEST_NODE).
test_init({test,Fetch,Interval}) ->
    setup(Fetch,fun(_) -> {error,offline} end,Interval,woolworths);
test_init({test,Fetch,Woo,Store,Interval}) -> setup(Fetch,Woo,Interval,Store).
-else.
test_init(_) -> {stop,badarg}.
-endif.

%% Schedule only the selected store. Allow one worker per provider so a
%% long OFF download never holds up WooCommerce or shares its retry limits.
setup(Fetch,Woo,Interval,Store) ->
    process_flag(trap_exit,true),
    S = #{fetch => Fetch,woo => Woo,interval => Interval,entries => #{},store => Store,
          timer => undefined,jobs => #{},gate => 0,search_down => 0},
    {ok,activate(Store,S)}.

provider(woocommerce) -> woocommerce;
provider(_) -> off.

job(#{store := Store,jobs := Jobs}) -> maps:get(provider(Store),Jobs,undefined).

gate(#{store := woocommerce}) -> 0;
gate(#{gate := Gate}) -> Gate.

cache(Name) ->
    filename:join([filename:basedir(user_cache,"erm"),"shop",Name]).

asset(Name) ->
    Base = case code:priv_dir(erm) of
        {error,_} ->
            case filelib:is_dir("apps/erm/priv/shop") of
                true -> "apps/erm/priv";
                false -> "priv"
            end;
        Priv -> Priv
    end,
    filename:join([Base,"shop",Name]).

woo_config() ->
    Default = #{url => ?DEFAULT_SHOP,name => <<"Fruit and Veg 2U">>},
    erm_shop_woocommerce:configure(application:get_env(erm,shop_woocommerce,Default)).

woo_entry({ok,#{key := Key,name := Name,url := Url} = Shop},Interval) ->
    Path = cache("woocommerce-" ++ binary_to_list(Key) ++ "-v1.json"),
    Data = case load_woo(Path,Key) of
        {ok,Saved} -> Saved;
        _ when Url =:= ?DEFAULT_SHOP ->
            case load_woo(asset("woocommerce-au.json"),Key) of
                {ok,Starter} -> Starter#{origin := woo_seed};
                _ -> empty()
            end;
        _ -> empty()
    end,
    At = case maps:get(origin,Data) of woo_cache -> maps:get(synced_at,Data); _ -> undefined end,
    initial(woocommerce,Path,Data#{shop => Shop,shop_key => Key,store_name => Name},At,Interval);
woo_entry({error,Reason},Interval) ->
    E = initial(woocommerce,undefined,(empty())#{shop => invalid},undefined,Interval),
    E#{last_error := Reason,next_sync := erlang:system_time(second)+Interval}.

empty() -> #{products => [],total => 0,synced_at => undefined,origin => empty}.

%% The merchant key is checked inside the file as well as in its path.
load_woo(Path,Key) ->
    try
        {ok,#file_info{type = regular,size = Size}} = file:read_link_info(Path),
        true = Size =< 2097152,
        {ok,B} = file:read_file(Path),
        #{<<"shop_key">> := Key,<<"total">> := Total,<<"synced_at">> := At,
          <<"products">> := Rows} = json:decode(B),
        true = is_integer(At) andalso At > 0 andalso At =< erlang:system_time(second)+300,
        true = is_integer(Total) andalso Total >= length(Rows) andalso Total =< 999999999,
        true = Rows =/= [] andalso length(Rows) =< 300,
        Ps = [erm_shop_woocommerce:restore(Row) || Row <- Rows],
        true = length(lists:usort([maps:get(code,P) || P <- Ps])) =:= length(Ps),
        {ok,#{products => Ps,total => Total,synced_at => At,origin => woo_cache}}
    catch _:_ -> error end.


entry(Store,#{interval := Interval,fetch := Fetch}) ->
    Path = cache("off-au-" ++ atom_to_list(Store) ++ "-v1.json"),
    Cached = load(Path),
    Data = case {Fetch,maps:get(products,Cached)} of
        {F,_} when is_function(F) -> Cached;
        {_,[]} ->
            case erm_shop_off_bulk:read(asset("off-au.jsonl"),Store) of
                {ok,Rows} -> maps:merge(Cached,Rows#{origin => bundled});
                _ -> Cached
            end;
        _ -> Cached
    end,
    %% Re-read an explicitly configured export on startup, even when a
    %% previous network snapshot is still within its normal interval.
    At = case application:get_env(erm,shop_catalogue_export,undefined) of
        undefined -> maps:get(synced_at,Data);
        _ -> undefined
    end,
    initial(Store,Path,Data,At,Interval).

initial(Store,Path,Data,At,Interval) ->
    Data#{path => Path,store => Store,failures => 0,last_error => undefined,
          retry_at => case At of undefined -> 0; _ -> At+60 end,
          next_sync => case At of undefined -> 0; _ -> At+Interval end}.

activate(woocommerce,#{entries := Entries,jobs := Jobs,interval := Interval} = S) ->
    Config = woo_config(),
    Shop = case Config of {ok,C} -> C; _ -> invalid end,
    case maps:get(woocommerce,Entries,undefined) of
        #{shop := Shop} when map_get(store,S) =:= woocommerce -> S;
        #{shop := Shop} -> schedule(S#{store := woocommerce});
        _ ->
            %% A changed URL must not inherit a previous merchant's products.
            stop_job(maps:get(woocommerce,Jobs,undefined)),
            E = woo_entry(Config,Interval),
            schedule(S#{store := woocommerce,entries := Entries#{woocommerce => E},
                        jobs := maps:remove(woocommerce,Jobs)})
    end;
activate(Store,#{entries := Entries} = S) ->
    New = case maps:is_key(Store,Entries) of
        true -> Entries;
        false -> Entries#{Store => entry(Store,S)}
    end,
    schedule(S#{entries := New,store := Store}).

current(#{entries := Entries,store := Store}) -> maps:get(Store,Entries).

public(S) ->
    Gate = gate(S), Job = job(S),
    Phase = case Job of undefined -> idle; _ -> maps:get(phase,Job) end,
    E = current(S),
    D = maps:without([path,failures,shop],E),
    Due = max(Gate,maps:get(next_sync,E)),
    D#{count => length(maps:get(products,E)),syncing => Job =/= undefined,phase => Phase,
       retry_at := max(Gate,maps:get(retry_at,E)),
       next_sync := case Job of undefined -> Due; _ -> undefined end}.

handle_call(snapshot,_,S) -> {reply,public(S),S};
handle_call({select,Store},_,#{store := Store} = S) when Store =/= woocommerce -> {reply,public(S),S};
handle_call({select,Store},_,S) when Store =:= woolworths; Store =:= coles; Store =:= aldi;
                                   Store =:= iga; Store =:= australia; Store =:= woocommerce ->
    New = activate(Store,S),
    {reply,public(New),New};
handle_call(refresh,_,#{timer := T} = S) ->
    Now = erlang:system_time(second),
    case public(S) of
        #{syncing := true} -> {reply,{error,syncing},S};
        #{retry_at := At} when At > Now -> {reply,{error,cooldown},S};
        _ ->
            _ = erlang:cancel_timer(T),
            {reply,ok,start_fetch(S)}
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.

handle_info({timeout,T,sync},#{timer := T} = S) when is_reference(T) ->
    {noreply,start_fetch(S)};
handle_info({daily,Token},#{jobs := #{off := #{token := Token,store := Store} = J} = Jobs,
                             entries := Entries} = S) ->
    E = maps:get(Store,Entries),
    {noreply,notify(S#{jobs := Jobs#{off := J#{phase := daily}},
        search_down := erlang:system_time(second)+3600,
        entries := Entries#{Store := E#{search_error => {http_status,503}}}})};
handle_info({result,Token,Reply},S) -> complete(token,Token,Reply,S);
handle_info({timeout,D,deadline},S) -> complete(deadline,D,{error,timeout},S);
handle_info({'EXIT',Pid,_},S) -> complete(pid,Pid,{error,sync_failed},S);
handle_info(_,S) -> {noreply,S}.

complete(Key,Ref,Reply,#{jobs := Jobs} = S) ->
    case [J || J <- maps:values(Jobs),maps:get(Key,J) =:= Ref] of
        [#{store := Store,deadline := D,phase := Phase} = J] ->
            case Key of deadline -> stop_job(J); _ -> erlang:cancel_timer(D) end,
            Rest = maps:remove(provider(Store),Jobs),
            {noreply,finish(Reply,Store,Phase,S#{jobs := Rest})};
        [] -> {noreply,S}
    end.

stop_job(undefined) -> ok;
stop_job(#{pid := Pid,deadline := D}) ->
    _ = erlang:cancel_timer(D),exit(Pid,kill),ok.

source(#{store := woocommerce,woo := Woo} = S) ->
    {woocommerce,{Woo,maps:get(shop,current(S))}};
source(#{fetch := F}) when is_function(F) -> {test,F};
source(#{fetch := Fetch,search_down := Down}) ->
    case application:get_env(erm,shop_catalogue_export,undefined) of
        undefined ->
            {Search,Get} = Fetch,
            case Down > erlang:system_time(second) andalso daily_enabled() of
                true -> {daily,Get};
                false -> {search,{Search,Get}}
            end;
        File -> {file,File}
    end.

daily_enabled() -> application:get_env(erm,shop_catalogue_daily,true) =:= true.

start_fetch(#{store := Store,jobs := Jobs} = S) ->
    Parent = self(), Token = make_ref(),
    #{products := Rows,path := Path} = current(S),
    {Phase,_} = Source = source(S),
    Pid = spawn_link(fun() ->
        Result = try fetch(Source,Store,Rows,fun() -> Parent ! {daily,Token} end) of
            {ok,Data} -> save(Path,Data#{synced_at => erlang:system_time(second)});
            {error,_} = Error -> Error
        catch _:_ -> {error,sync_failed} end,
        Parent ! {result,Token,Result}
    end),
    Timeout = case Phase of file -> 1200000; test -> 150000; woocommerce -> 150000; _ -> 810000 end,
    J = #{pid => Pid,token => Token,deadline => erlang:start_timer(Timeout,self(),deadline),
          store => Store,phase => Phase},
    notify(S#{jobs := Jobs#{provider(Store) => J},timer := undefined}).

fetch({woocommerce,{_,invalid}},_,_,_) -> {error,invalid_woocommerce_url};
fetch({woocommerce,{Woo,#{key := Key} = Shop}},woocommerce,_,_) ->
    case Woo(Shop) of
        {ok,#{products := [_|_]} = Data} -> {ok,Data#{origin => woocommerce,shop_key => Key}};
        {ok,_} -> {error,empty_catalogue};
        {error,_} = Error -> Error
    end;
fetch({test,Fetch},_,_,_) -> Fetch();
fetch({file,File},Store,_,_) ->
    case (is_list(File) orelse is_binary(File)) andalso filename:pathtype(File) =:= absolute of
        true -> origin(file,erm_shop_off_bulk:read(File,Store));
        false -> {error,bulk_unavailable}
    end;
fetch({search,{Search,Get}},Store,Rows,Notify) ->
    case Search(Store) of
        {error,{http_status,503}} = Error ->
            case daily_enabled() of
                true -> Notify(),fetch({daily,Get},Store,Rows,Notify);
                false -> Error
            end;
        Result -> origin(search,Result)
    end;
fetch({daily,Get},Store,Rows,_) ->
    case daily(Get,Store,Rows) of
        {ok,Data} -> {ok,Data#{origin => daily,search_error => {http_status,503}}};
        {error,Why} -> {error,{search_503,Why}}
    end.

origin(Source,{ok,Data}) -> {ok,Data#{origin => Source}};
origin(_,{error,_} = Error) -> Error.

%% The latest public file is a change set, not a replacement catalogue.
%% Retain rows outside the batch and drop changed rows that lost this tag.
daily(Get,Store,Rows) ->
    case Get(<<"index.txt">>) of
        {ok,Index} ->
            case [N || N <- binary:split(Index,[<<"\r">>,<<"\n">>],[global]),
                       re:run(N,<<"^openfoodfacts_products_[0-9]{10}_[0-9]{10}\\.json\\.gz\\z">>,
                              [{capture,none}]) =:= match] of
                [] -> {error,invalid_bulk};
                Names ->
                    Name = lists:max(Names),
                    case batch(Name,Get) of
                        {ok,Changes} -> merge_changes(Name,Store,Changes,Rows);
                        Error -> Error
                    end
            end;
        Error -> Error
    end.

merge_changes(Name,Store,Changes,Rows) ->
    %% Keep the order of featured products stable while updating them.
    Known = maps:from_list([{Code,true} || #{code := Code} <- Rows]),
    Updated = [P || #{code := Code} = Old <- Rows,
                    {ok,P} <- [maps:find(Store,maps:get(Code,Changes,#{Store => Old}))]],
    Extra = [P || {Code,Tags} <- lists:sort(maps:to_list(Changes)),
                  not is_map_key(Code,Known),{ok,P} <- [maps:find(Store,Tags)]],
    %% Reserve up to one page for new arrivals at the 300-item limit.
    Keep = 300 - min(6,length(Extra)),
    Products = lists:sublist(lists:sublist(Updated,Keep) ++ Extra,300),
    case Products of
        [] -> {error,empty_catalogue};
        _ when Products =:= Rows -> {error,no_changes};
        _ -> {ok,#{products => Products,total => length(Products),batch => Name}}
    end.

%% Share a validated daily download across stores and restarts. Persist only
%% the small AU subset with a fixed schema, never the raw worldwide dump.
batch(Name,Get) ->
    Path = cache("off-au-daily-v1.json"),
    try
        {ok,#file_info{type = regular,size = Size}} = file:read_link_info(Path),
        true = Size =< 16777216,
        {ok,B} = file:read_file(Path),
        #{<<"batch">> := Name,<<"rows">> := Items} = json:decode(B),
        true = length(Items) =< 20000,
        Map = maps:from_list([restore_change(I) || I <- Items]),
        true = map_size(Map) =:= length(Items),
        {ok,Map}
    catch _:_ ->
        case Get(Name) of
            {ok,Body} ->
                case erm_shop_off_bulk:changes(Body) of
                    {ok,Changes} = Result when map_size(Changes) > 0 ->
                        Rows = [#{product => maps:get(australia,Tags),stores => maps:keys(Tags)}
                                || Tags <- maps:values(Changes)],
                        _ = save(Path,#{batch => Name,rows => Rows}),
                        Result;
                    _ -> {error,invalid_bulk}
                end;
            Error -> Error
        end
    end.

restore_change(#{<<"product">> := Row,<<"stores">> := Tags}) ->
    #{code := Code} = P = restore(Row),
    Stores = [K || K <- [australia,woolworths,coles,aldi,iga],lists:member(atom_to_binary(K),Tags)],
    true = length(Tags) =:= length(Stores) andalso lists:member(australia,Stores),
    {Code,maps:from_list([{K,P} || K <- Stores])}.

finish(Reply,Store,Phase,#{entries := Entries,interval := Interval,fetch := F} = S) ->
    E = maps:get(Store,Entries),
    Now = erlang:system_time(second),
    {New,Pause} = case Reply of
        {ok,Data} ->
            Clean = E#{failures := 0,last_error := undefined,unchanged => false,search_error => undefined,
                       next_sync := Now+Interval,retry_at := Now+60},
            {maps:merge(maps:remove(batch,Clean),Data),0};
        {error,{search_503,no_changes}} ->
            %% No matching edits in a valid batch. Preserve provenance and
            %% the time of the last actual update on the existing snapshot.
            {E#{failures := 0,last_error := undefined,unchanged => true,
                search_error => {http_status,503},next_sync := Now+Interval,retry_at := Now+60},0};
        {error,Reason} ->
            Failures = maps:get(failures,E),
            {Delay,Hold} = backoff(Reason,Interval,Failures),
            {E#{failures := Failures+1,last_error := Reason,next_sync := Now+Delay,
                retry_at := Now+Delay},Hold}
    end,
    Gate = case {Phase,is_function(F)} of
        {woocommerce,_} -> maps:get(gate,S);
        {file,_} -> 0;
        {_,true} -> 0;
        {search,_} -> Now+max(7,Pause);
        _ -> Now+Pause
    end,
    Updated = S#{entries := Entries#{Store := New},gate := Gate},
    case provider(maps:get(store,S)) =:= provider(Store) of
        true -> notify(schedule(Updated));
        false -> Updated
    end.

backoff({retry_after,Secs},_,_) -> {max(60,Secs),max(60,Secs)};
backoff({search_503,{retry_after,_} = R},I,F) -> backoff(R,I,F);
backoff({search_503,empty_catalogue},Interval,_) -> {Interval,0};
backoff({search_503,_},Interval,_) -> {min(3600,Interval),60};
backoff({http_status,503},Interval,_) -> {min(3600,Interval),60};
backoff({http_status,429},_,_) -> {60,60};
backoff({http_status,Code},Interval,_) when Code >= 400, Code < 500 -> {Interval,0};
backoff(_,Interval,F) -> {min(Interval,(60 bsl min(F,8)) + rand:uniform(15)),0}.

schedule(#{timer := Timer} = S) ->
    case Timer of undefined -> ok; _ -> erlang:cancel_timer(Timer) end,
    case job(S) of
        undefined ->
            Due = max(gate(S),maps:get(next_sync,current(S))),
            Delay = max(0,Due-erlang:system_time(second)),
            S#{timer := erlang:start_timer(Delay*1000,self(),sync)};
        _ -> S#{timer := undefined}
    end.

notify(S) ->
    case whereis(erm_shop) of undefined -> ok; Pid -> Pid ! {catalogue_changed,self()} end,
    S.
terminate(_,#{jobs := Jobs}) -> lists:foreach(fun stop_job/1,maps:values(Jobs)).

%% OFF caches exclude prices. WooCommerce prices live only in its separate snapshots.
load(Path) ->
    try
        {ok,#file_info{type = regular,size = Size}} = file:read_link_info(Path),
        true = Size =< 2097152,
        {ok,B} = file:read_file(Path),
        #{<<"synced_at">> := At,<<"total">> := Total,<<"products">> := Rows} = Saved = json:decode(B),
        true = is_integer(At) andalso At > 0 andalso At =< erlang:system_time(second),
        true = is_integer(Total) andalso Total >= length(Rows) andalso Total =< 999999999,
        true = Rows =/= [] andalso length(Rows) =< 300,
        Ps = [restore(Row) || Row <- Rows],
        true = length(lists:usort([maps:get(code,P) || P <- Ps])) =:= length(Ps),
        Origin = case maps:get(<<"origin">>,Saved,undefined) of
            <<"daily">> -> daily;
            <<"file">> -> file;
            _ -> cache
        end,
        #{products => Ps,total => Total,synced_at => At,origin => Origin}
    catch _:_ -> #{products => [],total => 0,synced_at => undefined,origin => empty} end.

restore(Row) ->
    P = maps:from_list([{K,maps:get(atom_to_binary(K),Row)} ||
                        K <- [code,name,brand,quantity,category]]),
    true = erm_shop_off:valid_product(P),
    P.

save(Path,Data) ->
    Dir = filename:dirname(Path),
    Tmp = Path ++ "." ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    try
        ok = filelib:ensure_dir(Path),
        {ok,#file_info{uid = Me}} = file:read_file_info("/proc/self"),
        {ok,#file_info{type = directory,uid = Me}} = file:read_link_info(Dir),
        ok = file:change_mode(Dir,8#700),
        {ok,F} = file:open(Tmp,[write,binary,raw,exclusive]),
        try
            ok = file:change_mode(Tmp,8#600),
            ok = file:write(F,json:encode(maps:remove(search_error,Data))),
            ok = file:sync(F)
        after ok = file:close(F) end,
        ok = file:rename(Tmp,Path),
        {ok,Data}
    catch _:_ -> {error,cache_write_failed}
    after _ = file:delete(Tmp) end.
