%% Optional, read-only learning for account chat. The conversation store owns
%% private examples. Never copy a prompt or a reply into the code learner.
-module(ecai_chat_learning).
-export([context/2, within/3]).

context(Owner, Query) when is_binary(Owner), Owner =/= <<>>, is_binary(Query) ->
    case application:get_env(ecai, chat_learning_enabled, true) of
        true when Query =/= <<>> ->
            within(fun() -> lookup(Owner, Query) end, chat_learning_timeout_ms, 250);
        true -> {ready, []};
        _ -> {disabled, []}
    end;
context(_, _) -> {disabled, []}.

%% Only consult content the account can already request via the code profile.
%% A configured code index replaces the architecture card on that profile.
lookup(Owner, Query) ->
    case application:get_env(ecai, ollama_api_enabled, true) =:= true andalso
         application:get_env(ecai, ollama_api_code_index_dir) =:= undefined andalso
         relevant(Query) of
        false -> {ready, []};
        true ->
            case ecai_compute:resolve_model(Owner, <<"ecai/code:latest">>) of
                {ok, #{profile := code}} -> architecture();
                _ -> {unavailable, []}
            end
    end.

relevant(Query) ->
    lists:any(fun
        (<<"ecai_", _/binary>>) -> true;
        (<<"erm_", _/binary>>) -> true;
        (<<"damage_", _/binary>>) -> true;
        (T) -> lists:member(T, [<<"ecai">>, <<"damagebdd">>, <<"erm">>])
    end, ecai_tokenizer:tokens(Query)).

%% Only the high-level purpose is allowed. Inference metadata, source bodies,
%% internal notes, logs, configuration and repair data stay out of chat.
architecture() ->
    case ecai_codebase_learning:architecture() of
        {ok, #{<<"system_purpose">> := B}} when is_binary(B) ->
            Prefix = binary:part(B, 0, min(byte_size(B), 2048)),
            Text = case unicode:characters_to_binary(Prefix) of
                T when is_binary(T) -> T;
                {incomplete, T, _} -> T;
                _ -> <<>>
            end,
            case string:trim(Text) of
                <<>> -> {ready, []};
                Purpose -> {ready, [#{retrieval_index => <<"ecai-learning">>,
                    title => <<"ECAI learned architecture summary (advisory)">>,
                    text => Purpose}]}
            end;
        not_found -> {ready, []};
        {ok, _} -> {ready, []};
        _ -> {unavailable, []}
    end.

%% A slow store or index must not consume the generation deadline. Only
%% read-only work runs here. Never time out and retry a model or payment.
within(Fun, Key, Default) ->
    Budget = case application:get_env(ecai, Key, Default) of
        N when is_integer(N), N > 0, N =< 30000 -> N;
        _ -> Default
    end,
    Parent = self(), Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() ->
        process_flag(sensitive, true),
        Result = try Fun() catch _:_ -> {unavailable, []} end,
        Parent ! {Ref, Result}
    end),
    receive
        {Ref, Value} -> demonitor(Mon, [flush]), Value;
        {'DOWN', Mon, process, Pid, _} -> {unavailable, []}
    after Budget ->
        exit(Pid, kill),
        receive {'DOWN', Mon, process, Pid, _} -> ok end,
        receive {Ref, _} -> ok after 0 -> ok end,
        {timeout, []}
    end.
