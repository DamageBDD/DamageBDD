%% Bounded, encrypted, SINGLE-NODE store. Not a distributed/HA database.
%% One logical root per DETS insert avoids multi-record transaction ambiguity.
%% All successful mutations are synced before acknowledgement.
-module(damage_jabber_store).
-behaviour(gen_server).
-export([start_link/0, start_link/3, read/1, update/1, empty/0, encrypt/3, decrypt/3, rate/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3,
         format_status/1]).
-define(TABLE, damage_jabber_store_dets).

start_link() ->
    C = damage_jabber:config(),
    Binding = {1, maps:get(network_id, C), maps:get(registry_contract, C), maps:get(domain, C)},
    start_link(maps:get(data_file, C), damage_jabber:seal_key(), Binding).
start_link(Path, Key, Binding) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, {Path, Key, Binding}, []).
rate(Owner) -> gen_server:call(?MODULE, {rate, Owner}, 5000).
read(Fun) -> gen_server:call(?MODULE, {read, Fun}, 10000).
update(Fun) -> gen_server:call(?MODULE, {update, Fun}, 10000).
empty() -> #{schema => 1, snapshot => #{checked_at => 0}, accounts => #{}, intents => #{},
             conversations => #{}, requests => #{}, sessions => #{}, idempotency => #{}}.

init({Path, Key, Binding}) ->
    process_flag(trap_exit, true),
    [code:ensure_loaded(M) || M <- [damage_jabber_registry, damage_jabber_sync,
                                   damage_chat_gateway, damage_chat_worker, damage_jabber_chain, damage_ejabberd]],
    ok = filelib:ensure_dir(Path),
    ok = file:change_mode(filename:dirname(Path), 8#700),
    %% Refuse to silently repair a corrupt ownership database.
    {ok, ?TABLE} = dets:open_file(?TABLE, [{file, Path}, {type, set}, {repair, false}]),
    ok = file:change_mode(Path, 8#600),
    Root = case dets:lookup(?TABLE, root) of
        [] -> empty();
        [{root, Envelope}] -> decrypt(Envelope, Key, Binding)
    end,
    #{schema := 1} = Root,
    %% A persisted wall clock is not evidence that a restarted reader is fresh.
    SafeRoot = Root#{snapshot := (maps:get(snapshot, Root))#{checked_at => 0}},
    {ok, #{root => SafeRoot, key => Key, binding => Binding}}.

handle_call({rate, Owner}, _From, State) ->
    Now = erlang:monotonic_time(second),
    Rates0 = maps:get(rates, State, #{}),
    Rates = maps:filter(fun(_, {T, _}) -> Now - T < 60 end, Rates0),
    {Start, Count} = maps:get(Owner, Rates, {Now, 0}),
    case Count < damage_jabber:get(requests_per_minute, 60) andalso map_size(Rates) < 10000 of
        true -> {reply, ok, State#{rates => Rates#{Owner => {Start, Count + 1}}}};
        false -> {reply, {error, rate_limited}, State#{rates => Rates}}
    end;
handle_call({read, Fun}, _From, #{root := Root} = State) ->
    {reply, evaluate_read(Fun, Root), State};
handle_call({update, Fun}, _From, #{root := Root, key := Key, binding := Binding} = State) ->
    case evaluate_update(Fun, Root) of
        {ok, Reply, Next} ->
            PlainSize = byte_size(term_to_binary(Next)),
            case PlainSize =< damage_jabber:get(max_store_bytes, 16777216) of
                false -> {reply, {error, store_capacity}, State};
                true ->
                    %% Do not catch disk errors and then continue serving stale data.
                    ok = dets:insert(?TABLE, {root, encrypt(Next, Key, Binding)}),
                    ok = dets:sync(?TABLE),
                    {reply, Reply, State#{root := Next}}
            end;
        {error, _} = Error -> {reply, Error, State}
    end;
handle_call(_, _From, State) -> {reply, {error, bad_request}, State}.

evaluate_read(Fun, Root) ->
    try Fun(Root) catch throw:{bridge_error, C} -> {error, C}; _:_ -> {error, store_request_failed} end.
evaluate_update(Fun, Root) ->
    try Fun(Root) of
        {Reply, Next} when is_map(Next) -> {ok, Reply, Next};
        _ -> {error, store_request_failed}
    catch throw:{bridge_error, C} -> {error, C}; _:_ -> {error, store_request_failed}
    end.

encrypt(Term, Key, Binding) ->
    IV = crypto:strong_rand_bytes(12),
    {Cipher, Tag} = crypto:crypto_one_time_aead(aes_256_gcm, Key, IV,
        term_to_binary(Term), term_to_binary(Binding), 16, true),
    {1, IV, Cipher, Tag}.
decrypt({1, IV, Cipher, Tag}, Key, Binding) ->
    case crypto:crypto_one_time_aead(aes_256_gcm, Key, IV, Cipher,
                                   term_to_binary(Binding), Tag, false) of
        Plain when is_binary(Plain) -> binary_to_term(Plain, [safe]);
        _ -> error(store_integrity_failed)
    end.
handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.
terminate(_, _) -> dets:close(?TABLE).
code_change(_, S, _) -> {ok, S}.
format_status(Status) ->
    %% Never put encryption keys or conversation data in sys/crash reports.
    maps:without([message, reason, log], Status#{state => redacted}).
