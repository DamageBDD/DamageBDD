%% Apache-2.0. Operator-requested explanation of an existing read-only result.
%% The model may permute existing findings. No model text is displayed or used
%% as an instruction, price, limit, approval, or order.
-module(damage_mm_advisor).
-export([explain/1,explain/2,local_models/0]).
-ifdef(TEST).
-export([explain/4,local_models/1]).
-endif.

-define(FLAGS, [target_met, wide_book, independent_feed, daily_limited,
                billing_isolated, inventory_heavy]).

explain(Brief) ->
    explain(Brief, application:get_env(damage, mm_advisor, off)).

explain(Brief, Config) ->
    explain(Brief, Config, fun request/2, 5000).

explain(#{issues := Issues} = Brief, Config, Request, Timeout)
  when is_list(Issues), length(Issues) =< 64 ->
    Catalog = catalog(),
    Flags = maps:with(?FLAGS, Brief),
    Known = [I || I <- lists:uniq(Issues), maps:is_key(I, Catalog)],
    Valid = map_size(Flags) =:= length(?FLAGS) andalso
        lists:all(fun is_boolean/1, maps:values(Flags)) andalso
        lists:all(fun(I) -> maps:is_key(I, Catalog) end, Issues),
    case {Valid, Known, Config} of
        {false, _, _} -> fallback(invalid_brief, Known);
        {true, [], _} -> fallback(no_findings, []);
        {true, [_], _} -> fallback(single_finding, Known);
        {true, _, off} -> fallback(disabled, Known);
        {true, _, _} ->
            case route(Config) of
                {ok, Route} -> rank(Flags, Known, Route, Request, Timeout);
                error -> fallback(invalid_local_config, Known)
            end
    end;
explain(_, _, _, _) ->
    fallback(invalid_brief, []).

fallback(Reason, Issues) -> report(deterministic, Reason, Issues).

report(Source, Reason, Issues) ->
    Catalog = catalog(),
    #{mode => advisory_only, source => Source, reason => Reason,
      findings => [#{issue => I, explanation => maps:get(I, Catalog)} || I <- Issues]}.

%% Bound the whole operation, including model verification. Return only the small
%% validated permutation through the monitor. No late response can reach a
%% caller's mailbox after timeout.
rank(Flags, Issues, Route, Request, Timeout) ->
    Tag = make_ref(),
    {Pid, Monitor} = spawn_monitor(fun() ->
        Outcome = try
            local_rank(Flags, Issues, Route, Request)
        catch _:_ -> {error, unavailable} end,
        exit({Tag, Outcome})
    end),
    receive
        {'DOWN', Monitor, process, Pid, {Tag, {ok, Ordered}}} ->
            report(ecai_local, ranked, Ordered);
        {'DOWN', Monitor, process, Pid, {Tag, {error, Reason}}} ->
            fallback(Reason, Issues);
        {'DOWN', Monitor, process, Pid, _} ->
            fallback(unavailable, Issues)
    after Timeout ->
        exit(Pid, kill),
        erlang:demonitor(Monitor, [flush]),
        fallback(timeout, Issues)
    end.

%% A pool selected by provider/model may route to a different machine or a
%% metered provider. Pin the existing ECAI client's destination and give the
%% caller no transport options. The operator must control this loopback server,
%% disable cloud forwarding and pin a trusted locally installed GGUF digest.
route(#{model := Model, model_digest := Digest} = Config)
  when map_size(Config) =:= 2, is_binary(Model), byte_size(Model) =< 128,
       is_binary(Digest), byte_size(Digest) =:= 64 ->
    Valid = re:run(Model, <<"^[a-z0-9][a-z0-9._-]*:[a-z0-9][a-z0-9._-]*\\z">>,
                   [{capture, none}]) =:= match andalso
        binary:match(Model, <<"cloud">>) =:= nomatch andalso
        re:run(Digest, <<"^[0-9a-f]{64}\\z">>, [{capture, none}]) =:= match,
    case Valid of
        true -> {ok, Config};
        false -> error
    end;
route(_) -> error.

request(tags, Options) -> ecai_ollama_client:tags(Options);
request(Prompt, Options) -> ecai_ollama_client:generate_json_with_meta(Prompt, Options).

local_options() ->
    #{provider => ollama, host => "127.0.0.1", port => 11434, proxy => direct,
      transport => tcp, auth => none, store => false, connect_timeout => 300,
      response_decode => json_binary}.

%% Local catalog only. The operator explicitly chooses and pins one entry.
local_models() -> local_models(fun request/2).
local_models(Request) -> catalog(Request,local_options()).
catalog(Request,Options) ->
    Opts = Options#{health_timeout => 800, max_response_bytes => 262144},
    try Request(tags, Opts) of
        {ok, #{provider := ollama, models := Models}} when is_map(Models) ->
            Rows = [Config || {Name, #{provider := ollama, digest := Hex, size := Size,
                       details := #{<<"format">> := <<"gguf">>}}} <- maps:to_list(Models),
                       is_integer(Size), Size > 0,
                       {ok, Config} <- [route(#{model => Name, model_digest => Hex})]],
            {ok, lists:sort(Rows)};
        _ -> {error, unavailable}
    catch _:_ -> {error, unavailable} end.

local_rank(Flags, Issues, #{model := Model} = Pin, Request) ->
    Opts = (local_options())#{model => Model},
    case catalog(Request,Opts) of
        {ok, Rows} ->
            case lists:member(Pin, Rows) of
                false -> {error, unverified_model};
                true -> infer(Flags, Issues, Request, Opts, Model)
            end;
        _ -> {error, unavailable}
    end.

infer(Flags, Issues, Request, Opts, Model) ->
    Reply = Request(prompt(Flags, Issues), Opts#{timeout => 3800,
        max_output_tokens => 128, max_response_bytes => 16384, temperature => 0,
        format => schema(length(Issues))}),
    validate(Reply, Model, Issues).

schema(N) ->
    Order = #{type => <<"array">>, minItems => N, maxItems => N, uniqueItems => true,
              items => #{type => <<"integer">>, minimum => 1, maximum => N}},
    #{type => <<"object">>, properties => #{order => Order},
      required => [<<"order">>], additionalProperties => false}.

validate({ok, #{<<"order">> := Order} = Reply,
          #{provider := ollama, model := Model, done_reason := <<"stop">>}}, Model, Issues)
  when map_size(Reply) =:= 1, is_list(Order), length(Order) =:= length(Issues) ->
    case lists:sort(Order) =:= lists:seq(1, length(Issues)) of
        true -> {ok, [lists:nth(I, Issues) || I <- Order]};
        false -> {error, invalid_reply}
    end;
validate({ok, _, _}, _, _) -> {error, invalid_reply};
validate(_, _, _) -> {error, unavailable}.

prompt(Flags, Issues) ->
    Catalog = catalog(),
    Items = [#{id => N, finding => maps:get(I, Catalog)}
             || {N, I} <- lists:enumerate(Issues)],
    Data = jsx:encode(Flags#{items => Items}),
    <<"Prioritize the supplied market-making diagnostics for human review. ",
      "Consider unresolved orders, service pricing and unreliable prices ",
      "before opportunities to improve two-sided depth. ",
      "Return only a JSON object with key \"order\" containing an array of ",
      "every integer id exactly once, highest priority first.\n", Data/binary>>.

catalog() ->
    #{billing_exposed => <<"Spot billing pauses during local quoting. Set an independent service tariff on billing hosts.">>,
      billing_unavailable => <<"Service pricing is unavailable. Verify its independent inputs.">>,
      independent_reference_required => <<"A fresh independent price is required. The book midpoint alone cannot establish it.">>,
      independent_reference_invalid => <<"The independent observations failed validation. Check freshness, volume and source agreement.">>,
      unsafe_spread_guard => <<"The configured spread ceiling exceeds 500 basis points. Review the policy before activation.">>,
      public_spread_limit => <<"The public spread exceeds the guard. A pair at the edges may leave the middle empty.">>,
      daily_submission_limit => <<"Remaining daily submission capacity constrains the ladder, including replacements.">>,
      starter_daily_limit => <<"The comparison starter profile lacks daily allowance. Its limit is separate from the evaluated policy.">>,
      sell_budget_base => <<"The configured DAMAGE sell cap is too small even at the highest possible in-band ask.">>,
      budget_exhausted => <<"The remaining gross submission budget cannot cover this ladder. Review the journal.">>,
      inventory_heavy => <<"The inventory is concentrated in the base asset. Check downside exposure and quote-currency capacity.">>,
      insufficient_depth => <<"The requested depth is not covered within the measured price band.">>,
      capacity_shortfall => <<"Check spendable balances, reserves, fees and the per-order and daily limits against the target.">>,
      worker_enabled => <<"The live worker is enabled. Check its activity before reviewing another session.">>,
      account_orders_present => <<"The venue reports existing orders. Reconcile ownership and locked funds.">>,
      cleanup_pending => <<"A cancellation still needs terminal confirmation. Reconcile it before any replacement.">>,
      api_denied => <<"Check the saved exchange refusal and verify the API key permissions.">>,
      native_policy_off => <<"The native market-making policy is not configured. Review inventory and reference controls.">>,
      depth_policy_off => <<"Depth enforcement is off. Public order visibility alone cannot confirm the target.">>,
      insufficient_reference_samples => <<"Too few recent trades met the sampling criteria. Check trade age and notional.">>,
      insufficient_bid_depth => <<"Buy depth in the measured band falls short of the target.">>,
      insufficient_ask_depth => <<"Sell depth in the measured band falls short of the target.">>,
      insufficient_both_sides => <<"Both sides are below the requested in-band depth.">>,
      journal_orders_present => <<"Local order records remain. Compare them with the exchange before resuming.">>,
      no_qualifying_candidate => <<"No candidate met the filters. Review the reported constraints.">>}.
