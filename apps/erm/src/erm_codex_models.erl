%% Workbench choices are identifiers only. Credentials and endpoints belong
%% to the trusted Codex profile, never to a repository or a chat message.
-module(erm_codex_models).
-export([default/0, saved/1, resolve/2, next/2, labels/1, choices/1]).

default() -> {<<"openai">>, null}.

saved(Doc) ->
    {P, M} = Choice = maps:get(<<"codex_selection">>, Doc, default()),
    true = valid(P) andalso (M =:= null orelse valid(M)),
    Choice.

resolve(Doc, Options) ->
    {Previous, LastModel} = saved(Doc),
    Provider = maps:get(provider, Options, Previous),
    Model = maps:get(model, Options, LastModel),
    erm_work_os:require(maps:get(thread, Doc) =:= null orelse Provider =:= Previous,
                        "This thread belongs to another provider. Create a new export to switch."),
    erm_work_os:require(lists:member(Model, maps:get(Provider, catalog(), [])),
                        "Provider or model unavailable. Check ERM's codex_models configuration."),
    {Provider, Model}.

catalog() ->
    Base = #{<<"openai">> => [null, <<"gpt-5.4">>, <<"gpt-5.3-codex">>]},
    case application:get_env(erm, codex_models, #{}) of
        Config when is_map(Config) -> maps:fold(fun add/3, Base, Config);
        _ -> Base
    end.

add(P, Models, Acc) when is_list(Models) ->
    case valid(P) andalso Models =/= [] andalso lists:all(fun valid/1, Models) of
        true ->
            Prefix = case P of <<"openai">> -> [null]; _ -> [] end,
            Acc#{P => Prefix ++ lists:uniq(Models)};
        false -> Acc
    end;
add(_, _, Acc) -> Acc.

valid(Id) ->
    is_binary(Id) andalso byte_size(Id) =< 128 andalso
        re:run(Id, <<"^[a-zA-Z0-9][a-zA-Z0-9._:/-]*\\z">>, [{capture, none}]) =:= match.

choices({P, _}) ->
    Catalog = catalog(),
    {lists:sort(maps:keys(Catalog)), maps:get(P, Catalog, [])}.

next(provider, {P, _} = Selection) ->
    Catalog = catalog(),
    case cycle(P, lists:sort(maps:keys(Catalog))) of
        P -> Selection;
        New -> {New, hd(maps:get(New, Catalog))}
    end;
next(model, {P, M} = Selection) ->
    case choices(Selection) of
        {_, []} -> Selection;
        {_, Models} -> {P, cycle(M, Models)}
    end.

cycle(Value, Values) ->
    case lists:dropwhile(fun(V) -> V =/= Value end, Values) of
        [_, Next | _] -> Next;
        _ -> hd(Values)
    end.

labels({P, M}) ->
    Name = case M of null -> <<"Codex default">>; _ -> M end,
    {<<"Provider · "/utf8, P/binary>>, <<"Model · "/utf8, Name/binary>>}.
