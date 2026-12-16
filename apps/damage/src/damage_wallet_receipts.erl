%% Unsigned quotes die on restart. Once submission is possible, retain a
%% synchronised owner-scoped receipt. Never journal credentials or Gherkin.
-module(damage_wallet_receipts).
-behaviour(gen_server).
-export([start_link/0, offer/1, claim/3, save/1, lookup/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
offer(Quote) -> gen_server:call(?MODULE, {offer, Quote}).
claim(Address, Id, Sha) -> gen_server:call(?MODULE, {claim, Address, Id, Sha}).
save(Receipt) -> gen_server:call(?MODULE, {save, Receipt}, 15000).
lookup(Address, Id) -> gen_server:call(?MODULE, {lookup, Address, Id}).

init([]) ->
    Path = filename:join([damage_config:state_dir(), "wallet", "verification.dets"]),
    ok = filelib:ensure_dir(Path),
    {ok, ?MODULE} = dets:open_file(?MODULE, [{file, Path}, {type, set}]),
    ok = file:change_mode(Path, 8#600),
    {ok, #{}}.

handle_call({offer, #{quote_id := Id, address := Address} = Quote}, _, Quotes0) ->
    Now = erlang:system_time(second),
    Quotes = maps:filter(fun(_, Q) -> maps:get(expires_at, Q) > Now end, Quotes0),
    Count = length([ok || #{address := A} <- maps:values(Quotes), A =:= Address]),
    case map_size(Quotes) < 1024 andalso Count < 8 of
        true -> {reply, ok, Quotes#{Id => Quote}};
        false -> {reply, full, Quotes}
    end;
handle_call({claim, Address, Id, Sha}, _, Quotes) ->
    Now = erlang:system_time(second),
    case maps:find(Id, Quotes) of
        {ok, #{address := Address, feature_sha256 := Sha, expires_at := E} = Q} when E > Now ->
            {reply, {ok, Q}, maps:remove(Id, Quotes)};
        _ -> {reply, unavailable, Quotes}
    end;
handle_call({save, #{quote_id := Id} = Receipt}, _, Quotes) ->
    ok = dets:insert(?MODULE, {Id, Receipt}),
    ok = dets:sync(?MODULE),
    {reply, ok, Quotes};
handle_call({lookup, Address, Id}, _, Quotes) ->
    Result = case dets:lookup(?MODULE, Id) of
        [{Id, #{address := Address} = R}] -> {ok, R};
        [] -> missing;
        [{Id, _}] -> missing
    end,
    {reply, Result, Quotes}.

handle_cast(_, State) -> {noreply, State}.
handle_info(_, State) -> {noreply, State}.
terminate(_, _) -> dets:close(?MODULE).
