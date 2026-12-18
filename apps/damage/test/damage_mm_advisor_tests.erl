-module(damage_mm_advisor_tests).
-include_lib("eunit/include/eunit.hrl").

%% All inference and catalog reads are test doubles. Never use the live API.
brief() ->
    #{issues => [public_spread_limit, insufficient_depth], target_met => false,
      wide_book => true, independent_feed => false, daily_limited => true,
      billing_isolated => true, inventory_heavy => true}.
model() -> <<"example:2b">>.
digest() -> binary:copy(<<"ab">>, 32).
config() -> #{model => model(), model_digest => digest()}.
entry() ->
    #{provider => ollama, digest => digest(), size => 1000000000,
      details => #{<<"format">> => <<"gguf">>}}.
catalog(Entry) -> {ok, #{provider => ollama, models => #{model() => Entry}}}.
meta() -> #{provider => ollama, model => model(), done_reason => <<"stop">>}.
order() -> #{<<"order">> => [2, 1]}.
issues(Report) -> [I || #{issue := I} <- maps:get(findings, Report)].
no_calls(Brief, Config) ->
    Parent = self(),
    Ref = make_ref(),
    Report = damage_mm_advisor:explain(Brief, Config, fun(_, _) -> Parent ! Ref end, 500),
    receive Ref -> error(unexpected_request) after 0 -> ok end,
    ?assertMatch(#{mode := advisory_only, source := deterministic}, Report),
    Report.

catalog_filter_test() ->
    E = entry(),
    Catalog = fun(tags, #{host := "127.0.0.1", proxy := direct, auth := none}) ->
        {ok, #{provider => ollama, models => #{model() => E, <<"unsafe:cloud">> => E,
            <<"other:tag">> => E#{provider => openai}, <<"unverified:latest">> => E#{digest => <<>>}}}}
    end,
    ?assertEqual({ok, [config()]}, damage_mm_advisor:local_models(Catalog)),
    ?assertEqual({error, unavailable}, damage_mm_advisor:local_models(fun(_, _) -> exit(timeout) end)).

opt_in_test() ->
    Report = no_calls(brief(), off),
    ?assertEqual(disabled, maps:get(reason, Report)),
    ?assertEqual(maps:get(issues, brief()), issues(Report)),
    ?assertMatch(#{reason := no_findings}, no_calls((brief())#{issues => []}, config())),
    ?assertMatch(#{reason := single_finding},
        no_calls((brief())#{issues => [cleanup_pending, cleanup_pending]}, config())).

invalid_brief_test() ->
    lists:foreach(fun(B) ->
        Report = no_calls(B, config()),
        ?assertEqual(invalid_brief, maps:get(reason, Report)),
        ?assertEqual(nomatch, binary:match(term_to_binary(Report), <<"PRIVATE">>))
    end, [#{}, maps:remove(target_met, brief()), (brief())#{daily_limited => <<"PRIVATE">>},
          (brief())#{issues => [insufficient_depth, <<"PRIVATE">>]},
          (brief())#{issues => [unknown, cleanup_pending]},
          (brief())#{issues => [insufficient_depth | malformed]},
          (brief())#{issues => lists:duplicate(65, insufficient_depth)}]).

reject_unsafe_config_test() ->
    C = config(),
    lists:foreach(fun(Config) ->
        ?assertMatch(#{reason := invalid_local_config}, no_calls(brief(), Config))
    end, [true, C#{provider => openai}, C#{host => "example.com"}, C#{proxy => auto},
          C#{auth => bearer}, C#{model => <<"example:cloud">>}, C#{model => <<"x:2b-cloud">>},
          C#{model => <<"x:Cloud">>}, C#{model => <<"repo/example:latest">>},
          C#{model => <<"x:b\n">>}, C#{model_digest => <<>>},
          C#{model_digest => binary:copy(<<"z">>, 64)}, maps:remove(model_digest, C)]).

verify_model_before_prompt_test() ->
    E = entry(),
    lists:foreach(fun(Entry) ->
        Report = damage_mm_advisor:explain(brief(), config(),
            fun(tags, _) -> catalog(Entry) end, 500),
        ?assertMatch(#{source := deterministic, reason := unverified_model}, Report)
    end, [E#{digest => <<"wrong">>}, E#{provider => openai}, E#{size => 0},
          E#{details => #{}}, E#{details => #{<<"format">> => <<"remote">>}}]).

local_rank_and_redaction_test() ->
    Parent = self(),
    Ref = make_ref(),
    Call = fun
        (tags, Opts) -> Parent ! {Ref, tags, Opts}, catalog(entry());
        (Prompt, Opts) ->
            Parent ! {Ref, Prompt, Opts},
            {ok, order(), (meta())#{private => <<"PRIVATE">>}}
    end,
    B = (brief())#{client_id => <<"PRIVATE">>, price => <<"PRIVATE">>,
                   balances => <<"PRIVATE">>, api_key => <<"PRIVATE">>},
    R = damage_mm_advisor:explain(B, config(), Call, 1000),
    ?assertMatch(#{mode := advisory_only, source := ecai_local, reason := ranked}, R),
    ?assertEqual([insufficient_depth, public_spread_limit], issues(R)),
    ?assertEqual(lists:reverse(maps:get(findings, no_calls(brief(), off))), maps:get(findings, R)),
    CatalogOptions = receive {Ref, tags, First} -> First after 0 -> error(no_probe) end,
    {Prompt, Options} = receive {Ref, P, O} -> {P, O} after 0 -> error(no_inference) end,
    receive {Ref, _, _} -> error(unexpected_retry) after 0 -> ok end,
    lists:foreach(fun(Opts) ->
        ?assertMatch(#{provider := ollama, host := "127.0.0.1", port := 11434,
            proxy := direct, transport := tcp, auth := none,
            store := false, response_decode := json_binary}, Opts),
        ?assertEqual(model(), maps:get(model, Opts))
    end, [CatalogOptions, Options]),
    ?assertMatch(#{max_output_tokens := 128, max_response_bytes := 16384}, Options),
    Schema = jsx:decode(jsx:encode(maps:get(format, Options)), [return_maps]),
    ?assertMatch(#{<<"properties">> := #{<<"order">> := #{<<"maxItems">> := 2}}}, Schema),
    [_, Data] = binary:split(Prompt, <<"\n">>),
    ?assertMatch(#{<<"wide_book">> := true, <<"items">> := [_, _]},
                 jsx:decode(Data, [return_maps])),
    ?assertEqual(nomatch, binary:match(term_to_binary({Prompt, Options, R}), <<"PRIVATE">>)).

invalid_ranking_test() ->
    Replies = [{ok, #{<<"order">> => Values}, meta()}
               || Values <- [[1], [1, 1], [0, 2], [1, 3], [1, 2, 3], [1.0, 2],
                            [1, <<"2">>], <<"PRIVATE">>]],
    lists:foreach(fun(Reply) ->
        R = damage_mm_advisor:explain(brief(), config(),
            fun(tags, _) -> catalog(entry()); (_, _) -> Reply end, 500),
        ?assertMatch(#{reason := invalid_reply, source := deterministic}, R),
        ?assertEqual(maps:get(issues, brief()), issues(R)),
        ?assertEqual(nomatch, binary:match(term_to_binary(R), <<"PRIVATE">>))
    end, [{ok, (order())#{<<"set_price">> => <<"PRIVATE">>}, meta()},
          {ok, order(), (meta())#{provider => openai}},
          {ok, order(), (meta())#{model => <<"other">>}},
          {ok, order(), (meta())#{done_reason => <<"length">>}},
          {ok, order(), maps:remove(done_reason, meta())} | Replies]).

no_retries_or_raw_errors_test() ->
    Ref = make_ref(),
    Parent = self(),
    F = fun(tags, _) -> catalog(entry()); (_, _) ->
        Parent ! Ref, {error, {inference_uncertain, <<"PRIVATE">>}}
    end,
    R = damage_mm_advisor:explain(brief(), config(), F, 500),
    ?assertMatch(#{source := deterministic, reason := unavailable}, R),
    ?assertEqual(nomatch, binary:match(term_to_binary(R), <<"PRIVATE">>)),
    receive Ref -> ok after 0 -> error(missing_request) end,
    receive Ref -> error(unexpected_retry) after 0 -> ok end,
    ?assertEqual(R, damage_mm_advisor:explain(brief(), config(),
        fun(_, _) -> erlang:error(<<"PRIVATE">>) end, 500)).

timeout_test() ->
    R = damage_mm_advisor:explain(brief(), config(), fun(_, _) -> timer:sleep(5000) end, 10),
    ?assertMatch(#{source := deterministic, reason := timeout}, R),
    ?assertEqual(maps:get(issues, brief()), issues(R)).
