%% Read-only context for a failed check. Neither diagnostics nor ECAI rows
%% can widen the approved application scope or provide text for the prompt.
-module(erm_work_feedback_ecai).
-export([hints/2, hints/3]).

-define(NAME, "[a-z][A-Za-z0-9_]{0,99}").

-spec hints(map(), binary()) -> [binary()].
hints(Item, Excerpt) ->
    hints(Item, Excerpt, erm_work_info:snapshot()).

%% The head of the snapshot and the commit indexed by the learner can differ.
%% Ignore unavailable graphs independently, so a broken unrelated queue does
%% not suppress evidence for an application with a complete graph.
hints(#{<<"main_head">> := Head, <<"scope">> := Scope}, Excerpt,
      #{<<"producer">> := <<"erm_work_ecai">>, <<"schema">> := 1,
        <<"branch">> := <<"main">>, <<"head">> := Head, <<"modules">> := Rows,
        <<"learner">> := #{<<"source_commit">> := Head, <<"ready">> := true}} = Data)
        when is_binary(Head), is_binary(Scope), is_binary(Excerpt),
             byte_size(Excerpt) > 0, byte_size(Excerpt) =< 1800 ->
    try
        %% A valid diagnostic prefix can end at a malformed UTF-8 byte.
        %% Reject both invalid and incomplete input before matching lines.
        Excerpt = unicode:characters_to_binary(Excerpt, utf8, utf8),
        match = re:run(Head, <<"\\A[a-f0-9]{40}(?:[a-f0-9]{24})?\\z">>, [{capture, none}]),
        #{<<"current">> := true, <<"unavailable">> := Missing} = erm_work_info:summary(Data, Head),
        false = lists:member(<<"learner">>, Missing) orelse lists:member(<<"modules">>, Missing),
        Apps = [A || <<"apps/", A/binary>> <- erm_work_git:scope_paths(Scope),
                     not lists:member(<<"modules:", A/binary>>, Missing)],
        Nodes = maps:from_list([{{A, M}, Related}
                                || #{<<"app">> := A, <<"module">> := M, <<"related">> := Related} <- Rows,
                                   lists:member(A, Apps)]),
        suggest(Excerpt, Apps, Nodes)
    catch
        throw:{work_error, _} -> [];
        error:_ -> []
    end;
hints(_, _, _) -> [].

suggest(Excerpt, Apps, Nodes) ->
    %% Direct evidence outranks all neighbours. Related edges are meaningful
    %% only within the same app and must end at another known module.
    Direct = lists:uniq([Key || Line <- binary:split(Excerpt, <<"\n">>, [global, trim_all]),
                               {App, Name} <- evidence(string:trim(Line)),
                               Key <- resolve(App, Name, Apps, Nodes)]),
    Names = lists:uniq([M || {_, M} <- Direct]),
    case Names of
        [A, B, C | _] -> [A, B, C];
        _ ->
            {ok, Safe} = re:compile(<<"\\A" ?NAME "\\z">>),
            Near = [N || {App, _} = Key <- Direct, N <- maps:get(Key, Nodes),
                         maps:is_key({App, N}, Nodes), is_binary(N),
                         re:run(N, Safe, [{capture, none}]) =:= match],
            lists:sublist(lists:uniq(Names ++ Near), 3)
    end.

%% A test module may not be indexed. Use its exact production counterpart
%% only when that name resolves unambiguously inside the approved scope.
resolve(App, Name, Apps, Nodes) ->
    Allowed = [A || A <- Apps, App =:= <<>> orelse App =:= A],
    Match = fun(M) -> [{A, M} || A <- Allowed, maps:is_key({A, M}, Nodes)] end,
    Keys = case Match(Name) of
        [] ->
            case re:run(Name, <<"\\A(" ?NAME ")_tests\\z">>, [{capture, [1], binary}]) of
                {match, [Base]} -> Match(Base);
                nomatch -> []
            end;
        Known -> Known
    end,
    case Keys of [_] -> Keys; _ -> [] end.

%% Accept only compiler locations, EUnit failure headers and stack frames.
%% Do not search arbitrary prose for module names or load atoms from output.
evidence(Line) ->
    File = <<"\\A(?:===> Compiling )?(?:(?:/build/)?apps/([a-z][a-z0-9_]{0,127})/)?"
             "(?:(?:src|test)/(?:[A-Za-z0-9_]+/)*)?(" ?NAME ")\\.erl(?::[0-9]+\\b| failed\\b)">>,
    case re:run(Line, File, [{capture, [1, 2], binary}]) of
        {match, [App, M]} -> [{App, M}];
        nomatch -> eunit(Line)
    end.

eunit(Line) ->
    Cases = <<"\\A(?:"
              "(?:ERM FAIL FAST: (?:test|group) |\\[?)\\{(" ?NAME ")," ?NAME ",[0-9]+[,}]|"
              "(?:[0-9]+\\) +|in function +|in call from +)(" ?NAME "):" ?NAME "(?:/\\d+|\\()|"
              "(" ?NAME "):.*\\*failed\\*)">>,
    case re:run(Line, Cases, [{capture, [1, 2, 3], binary}]) of
        {match, Matches} -> [{<<>>, M} || M <- Matches, M =/= <<>>];
        nomatch -> []
    end.
