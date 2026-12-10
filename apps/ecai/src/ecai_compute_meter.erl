%% Durable per-account admission metering. One fixed DAMAGE tariff is paid
%% before each new node inference request; completed failures are charged too.
%% Payment/dispatch uncertainty is held for reconciliation, never auto-retried.
-module(ecai_compute_meter).
-behaviour(gen_server).
-export([start_link/0, start_link/1, run/4, public_status/1,
         receipt/2, close_uncertain/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2,
         code_change/3, format_status/1]).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).
run(Owner, Key, Fingerprint, Fun) ->
    gen_server:call(?MODULE, {run, Owner, Key, Fingerprint, Fun}, infinity).
public_status(Owner) -> gen_server:call(?MODULE, {status, Owner}, 5000).
%% Trusted local operator API only; these operations are not HTTP routes.
receipt(Owner, Key) -> gen_server:call(?MODULE, {receipt, Owner, Key}, 5000).
close_uncertain(Owner, Key, Note) ->
    gen_server:call(?MODULE, {close_uncertain, Owner, Key, Note}, 5000).

init(Opts) ->
    process_flag(trap_exit, true),
    Path = maps:get(path, Opts, filename:join(ecai_paths:index_state_dir(), "compute_meter.dets")),
    ok = ecai_paths:ensure_parent(Path),
    Backend = maps:get(backend, Opts,
        application:get_env(ecai, compute_damage_backend, ecai_compute_damage)),
    Price = maps:get(price_units, Opts, application:get_env(ecai, compute_damage_price_units, 100000000)),
    case is_atom(Backend) andalso is_integer(Price) andalso Price > 0 andalso
            Price =< 9007199254740991 of
        false -> {stop, invalid_compute_meter_configuration};
        true ->
            case dets:open_file(ecai_compute_meter_dets, [{file, Path}, {type, set}]) of
                {ok, T} ->
                    ok = file:change_mode(Path, 8#600),
                    %% No outstanding worker survives a service restart. Even a
                    %% confirmed payment cannot prove that dispatch did not run.
                    Pending = dets:foldl(fun({K, R}, A) ->
                        case lists:member(maps:get(state, R), [charging, executing]) of
                            true -> [{K, R#{state => uncertain}} | A]; false -> A
                        end
                    end, [], T),
                    ok = dets:insert(T, Pending), ok = dets:sync(T),
                    {ok, #{table => T, backend => Backend, price => Price, workers => #{}}};
                {error, _} -> {stop, compute_meter_store_unavailable}
            end
    end.

handle_call({receipt, Owner, Key}, _From, S) ->
    Result = case dets:lookup(maps:get(table, S), {Owner, Key}) of
        [{_, R}] -> {ok, maps:without([result, fingerprint], R)};
        [] -> {error, compute_receipt_not_found}
    end,
    {reply, Result, S};
handle_call({close_uncertain, Owner, Key, Note}, _From, S)
        when is_binary(Note), byte_size(Note) > 0, byte_size(Note) =< 1024 ->
    case dets:lookup(maps:get(table, S), {Owner, Key}) of
        [{_, #{state := uncertain} = R}] ->
            %% An explicit operator acknowledgement releases the account gate;
            %% it does not refund payment, replay inference or erase evidence.
            Closed = R#{state => closed, operator_note => Note,
                closed_at_ms => erlang:system_time(millisecond)},
            ok = save({Owner, Key}, Closed, S),
            {reply, {ok, maps:without([result, fingerprint], Closed)}, S};
        [{_, #{state := closed} = R}] ->
            {reply, {ok, maps:without([result, fingerprint], R)}, S};
        [{_, _}] -> {reply, {error, compute_receipt_not_uncertain}, S};
        [] -> {reply, {error, compute_receipt_not_found}, S}
    end;
handle_call({close_uncertain, _, _, _}, _From, S) ->
    {reply, {error, invalid_operator_note}, S};
handle_call({status, Owner}, _From, S) ->
    Rows = owner_rows(Owner, S),
    Unresolved = length([R || R <- Rows, maps:get(state, R) =:= uncertain]),
    Busy = lists:any(fun(R) -> lists:member(maps:get(state, R), [charging, executing]) end, Rows),
    B = maps:get(backend, S),
    Available = try B:available() =:= true catch _:_ -> false end,
    {reply, #{price_units => maps:get(price, S), decimals => 8, currency => <<"DAMAGE">>,
        unit => <<"inference_request">>, available => Available,
        unresolved_count => Unresolved, in_flight => Busy,
        failure_policy => <<"admitted_requests_are_charged">>}, S};
handle_call({run, Owner, Key, Fingerprint, Fun}, From, S) ->
    case valid(Owner, Key, Fingerprint, Fun) of
        false -> {reply, {error, invalid_compute_request}, S};
        true ->
            StoreKey = {Owner, Key},
            case dets:lookup(maps:get(table, S), StoreKey) of
                [{_, #{fingerprint := Other}}] when Other =/= Fingerprint ->
                    {reply, {error, idempotency_conflict}, S};
                [{_, #{state := completed, result := Result} = R}] ->
                    {reply, {ok, Result, meta(R, true)}, S};
                [{_, #{state := rejected, reason := Why}}] ->
                    {reply, {error, Why}, S};
                [{_, #{state := uncertain}}] ->
                    {reply, {error, compute_reconciliation_required}, S};
                [{_, #{state := closed}}] ->
                    {reply, {error, compute_request_closed}, S};
                [{_, _}] -> {reply, {error, compute_request_in_progress}, S};
                [] -> admit(StoreKey, Fingerprint, Fun, From, S)
            end
    end;
handle_call({charged, StoreKey, Proof}, {Pid, _}, S) ->
    %% Only the worker assigned by admission can move this receipt to dispatch.
    case maps:find(Pid, maps:get(workers, S)) of
        {ok, #{key := StoreKey}} ->
            [{_, R}] = dets:lookup(maps:get(table, S), StoreKey),
            ok = save(StoreKey, R#{state => executing, payment => Proof}, S),
            {reply, ok, S};
        _ -> {reply, {error, stale_compute_worker}, S}
    end;
handle_call(_, _From, S) -> {reply, {error, unsupported_operation}, S}.

admit({Owner, _} = Key, Fingerprint, Fun, From, S) ->
    Rows = owner_rows(Owner, S),
    case lists:any(fun(R) -> maps:get(state, R) =:= uncertain end, Rows) of
        true -> {reply, {error, compute_reconciliation_required}, S};
        false ->
            case lists:any(fun(R) -> lists:member(maps:get(state, R), [charging, executing]) end, Rows) of
                true -> {reply, {error, account_compute_busy}, S};
                false ->
                    Receipt = binary:encode_hex(crypto:hash(sha256,
                        term_to_binary({ecai_compute_admission_v1, Key, Fingerprint}))),
                    R = #{owner => Owner, fingerprint => Fingerprint, receipt_id => Receipt,
                        price_units => maps:get(price, S), state => charging,
                        created_at_ms => erlang:system_time(millisecond)},
                    ok = save(Key, R, S),
                    Parent = self(), Backend = maps:get(backend, S),
                    %% Link workers so an abrupt service death cannot leave a
                    %% previous generation dispatching behind the restarted ledger.
                    {Pid, Ref} = spawn_opt(fun() -> work(Parent, Backend, Key, R, Fun) end,
                        [link, monitor]),
                    W = #{key => Key, from => From, monitor => Ref},
                    {noreply, S#{workers := (maps:get(workers, S))#{Pid => W}}}
            end
    end.

work(Parent, Backend, {Owner, _} = Key, R, Fun) ->
    Payment = try Backend:charge(Owner, maps:get(price_units, R),
        maps:get(receipt_id, R), maps:get(fingerprint, R))
    catch _:_ -> {uncertain, undefined} end,
    Result = case Payment of
        {ok, Proof} when is_map(Proof) ->
            ok = gen_server:call(Parent, {charged, Key, Proof}, infinity),
            %% Redact exceptions: client headers/prompts can appear in reasons.
            Value = try Fun() catch _:_ -> {error, compute_execution_failed} end,
            {completed, Value};
        {error, Why} when is_atom(Why) -> {rejected, Why};
        {uncertain, Hash} -> {uncertain, Hash};
        _ -> {uncertain, undefined}
    end,
    Parent ! {compute_result, self(), Result}.

handle_info({compute_result, Pid, Result}, S) -> finish(Pid, Result, S);
handle_info({'DOWN', _Ref, process, Pid, _Reason}, S) ->
    finish(Pid, {uncertain, undefined}, S);
handle_info(_, S) -> {noreply, S}.

finish(Pid, Result, S) ->
    case maps:take(Pid, maps:get(workers, S)) of
        error -> {noreply, S};
        {#{key := Key, from := From, monitor := Ref}, Rest} ->
            erlang:demonitor(Ref, [flush]),
            [{_, R}] = dets:lookup(maps:get(table, S), Key),
            {New, Reply} = case Result of
                {completed, Value} ->
                    C = R#{state => completed, result => Value},
                    {C, {ok, Value, meta(C, false)}};
                {rejected, Why} ->
                    {R#{state => rejected, reason => Why}, {error, Why}};
                {uncertain, Hash} ->
                    {R#{state => uncertain, possible_tx_hash => Hash},
                     {error, compute_reconciliation_required}}
            end,
            ok = save(Key, New, S),
            gen_server:reply(From, Reply),
            {noreply, S#{workers := Rest}}
    end.

meta(R, Replayed) ->
    #{receipt_id => maps:get(receipt_id, R), price_units => maps:get(price_units, R),
      decimals => 8, currency => <<"DAMAGE">>, unit => <<"inference_request">>,
      payment => maps:get(payment, R, #{}), replayed => Replayed}.
owner_rows(Owner, S) ->
    dets:foldl(fun({{O, _}, R}, A) when O =:= Owner -> [R | A]; (_, A) -> A end,
        [], maps:get(table, S)).
save(K, R, S) ->
    T = maps:get(table, S), ok = dets:insert(T, {K, R}), dets:sync(T).
valid(O, K, F, Fun) ->
    is_binary(O) andalso byte_size(O) > 0 andalso byte_size(O) =< 256 andalso
    is_binary(K) andalso byte_size(K) >= 1 andalso byte_size(K) =< 128 andalso
    is_binary(F) andalso byte_size(F) > 0 andalso byte_size(F) =< 256 andalso
    is_function(Fun, 0).
handle_cast(_, S) -> {noreply, S}.
terminate(_, S) ->
    maps:foreach(fun(Pid, _) -> exit(Pid, shutdown) end, maps:get(workers, S)),
    dets:close(maps:get(table, S)).
code_change(_, S, _) -> {ok, S}.
format_status(Status) ->
    maps:map(fun
        (state, _) -> redacted; (message, _) -> redacted;
        (reason, _) -> redacted; (log, _) -> []; (_, V) -> V
    end, Status).
