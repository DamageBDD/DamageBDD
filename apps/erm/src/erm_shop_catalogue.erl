%% One local OFF snapshot, independent of the payment worker. Start on first
%% use and keep scheduling while the ERM desktop is up, even with Shop closed.
-module(erm_shop_catalogue).
-behaviour(gen_server).
-include_lib("kernel/include/file.hrl").
-export([start_link/0, ensure_started/0, status/0, snapshot/0, refresh/0]).
-export([init/1,handle_call/3,handle_info/2,handle_cast/2,terminate/2]).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).

ensure_started() ->
    case whereis(?MODULE) of
        undefined ->
            Result = case whereis(erm_sup) of
                undefined -> gen_server:start({local,?MODULE},?MODULE,[],[]);
                Sup -> supervisor:start_child(Sup,#{id => ?MODULE, restart => transient,
                    start => {?MODULE,start_link,[]}})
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
snapshot() ->
    case call(snapshot) of
        {error,_} -> #{products => [], total => 0, count => 0, synced_at => undefined,
                       last_error => unavailable, syncing => false, next_sync => undefined};
        Data -> Data
    end.

call(Request) ->
    try gen_server:call(?MODULE,Request,1500)
    catch exit:_ -> {error,unavailable} end.

init([]) ->
    Interval = case application:get_env(erm,shop_catalogue_interval,21600) of
        I when is_integer(I), I >= 3600, I =< 604800 -> I;
        _ -> 21600
    end,
    setup(fun erm_shop_off:fetch/0,Interval);
init(Args) -> test_init(Args).

-ifdef(ERM_SHOP_TEST_NODE).
test_init({test,Fetch,Interval}) -> setup(Fetch,Interval).
-else.
test_init(_) -> {stop,badarg}.
-endif.

setup(Fetch,Interval) ->
    process_flag(trap_exit,true),
    Dir = filename:join(filename:basedir(user_cache,"erm"),"shop"),
    Path = filename:join(Dir,"off-au-woolworths-v1.json"),
    Data = load(Path),
    Now = erlang:system_time(second),
    At = maps:get(synced_at,Data),
    Delay = case At of undefined -> 0; _ -> max(0,At+Interval-Now) end,
    S = Data#{path => Path, fetch => Fetch, interval => Interval, failures => 0,
              last_error => undefined, job => undefined, timer => undefined,
              retry_at => case At of undefined -> 0; _ -> At+60 end},
    {ok,schedule(S,Delay)}.

handle_call(snapshot,_,S) ->
    D = maps:with([products,total,synced_at,last_error,next_sync,retry_at],S),
    {reply,D#{count => length(maps:get(products,D)), syncing => maps:get(job,S) =/= undefined},S};
handle_call(refresh,_,#{job := Job} = S) when Job =/= undefined ->
    {reply,{error,syncing},S};
handle_call(refresh,_,#{retry_at := At,timer := T} = S) ->
    case At > erlang:system_time(second) of
        true -> {reply,{error,cooldown},S};
        false ->
            _ = erlang:cancel_timer(T),
            {reply,ok,start_fetch(S)}
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.

handle_info({timeout,T,sync},#{timer := T,job := undefined} = S) when is_reference(T) ->
    {noreply,start_fetch(S)};
handle_info({result,Token,Reply},#{job := {_,Token,Deadline}} = S) ->
    _ = erlang:cancel_timer(Deadline),
    {noreply,finish(Reply,S#{job := undefined})};
handle_info({timeout,D,deadline},#{job := {Pid,_,D}} = S) ->
    exit(Pid,kill),
    {noreply,finish({error,timeout},S#{job := undefined})};
handle_info({'EXIT',Pid,_},#{job := {Pid,_,D}} = S) ->
    _ = erlang:cancel_timer(D),
    {noreply,finish({error,sync_failed},S#{job := undefined})};
handle_info(_,S) -> {noreply,S}.

start_fetch(#{fetch := Fetch,path := Path} = S) ->
    Parent = self(), Token = make_ref(),
    Pid = spawn_link(fun() ->
        Result = try Fetch() of
            {ok,Data} -> save(Path,Data#{synced_at => erlang:system_time(second)});
            {error,_} = Error -> Error
        catch _:_ -> {error,sync_failed} end,
        Parent ! {result,Token,Result}
    end),
    notify(S#{job := {Pid,Token,erlang:start_timer(150000,self(),deadline)},
              next_sync := undefined,timer := undefined}).

finish({ok,Data},#{interval := Interval} = S) ->
    Clean = S#{failures := 0, last_error := undefined, retry_at := erlang:system_time(second)+60},
    notify(schedule(maps:merge(Clean,Data),Interval));
finish({error,Reason},#{failures := F,interval := Interval} = S) ->
    Delay = case Reason of
        {retry_after,Secs} -> max(60,Secs);
        {http_status,Code} when Code >= 400, Code < 500, Code =/= 429 -> Interval;
        _ -> min(Interval,(60 bsl min(F,8)) + rand:uniform(15))
    end,
    notify(schedule(S#{failures := F+1,last_error := Reason,
                       retry_at := erlang:system_time(second)+Delay},Delay)).

schedule(S,Delay) ->
    S#{timer := erlang:start_timer(Delay*1000,self(),sync),
       next_sync => erlang:system_time(second)+Delay}.

notify(S) ->
    case whereis(erm_shop) of undefined -> ok; Pid -> Pid ! {catalogue_changed,self()} end,
    S.
terminate(_,#{job := {Pid,_,_}}) -> exit(Pid,kill),ok;
terminate(_,_) -> ok.

%% No prices, order data, credentials or executable Erlang terms in the cache.
load(Path) ->
    try
        {ok,#file_info{type = regular,size = Size}} = file:read_link_info(Path),
        true = Size =< 2097152,
        {ok,B} = file:read_file(Path),
        #{<<"synced_at">> := At,<<"total">> := Total,<<"products">> := Rows} = json:decode(B),
        true = is_integer(At) andalso At > 0 andalso At =< erlang:system_time(second),
        true = is_integer(Total) andalso Total >= length(Rows) andalso Total =< 999999999,
        true = Rows =/= [] andalso length(Rows) =< 300,
        Ps = [restore(Row) || Row <- Rows],
        true = length(lists:usort([maps:get(code,P) || P <- Ps])) =:= length(Ps),
        #{products => Ps,total => Total,synced_at => At}
    catch _:_ -> #{products => [],total => 0,synced_at => undefined} end.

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
            ok = file:write(F,json:encode(Data)),
            ok = file:sync(F)
        after ok = file:close(F) end,
        ok = file:rename(Tmp,Path),
        {ok,Data}
    catch _:_ -> {error,cache_write_failed}
    after _ = file:delete(Tmp) end.
