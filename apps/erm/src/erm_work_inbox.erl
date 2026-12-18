%% Persist replies before routing. A stale or ambiguous response must stay in
%% the inbox without changing any work item, even on an explicit association.
-module(erm_work_inbox).
-include_lib("kernel/include/file.hrl").
-export([import_patch/3, associate/3, dismiss/3, prepare/2]).
-import(erm_work_os, [require/2, digest/1]).

-define(MAX_PATCH, 16 bsl 20).

import_patch(S = #{inbox := Rows}, Path, Target) ->
    Data = read_patch(Path),
    Sha = digest(Data),
    Saved = case lists:any(fun(P) -> maps:get(<<"digest">>, P) =:= Sha end, Rows) of
        true -> S;
        false ->
            Patch = #{<<"digest">> => Sha, <<"data">> => Data, <<"token">> => null,
                      <<"name">> => erm_work_info:display(filename:basename(Path), 100),
                      <<"received">> => erlang:system_time(second), <<"dismissed">> => null},
            erm_work_store:save(S#{inbox := Rows ++ [Patch]})
    end,
    associate(Saved, Sha, Target).

read_patch(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular, size = Size, inode = Inode, major_device = Device}} ->
            require(Size > 0 andalso Size =< ?MAX_PATCH, "Patch must be between 1 byte and 16 MiB"),
            {ok, F} = file:open(Path, [raw, binary, read]),
            try
                {ok, #file_info{type = regular, inode = Inode, major_device = Device}} =
                    file:read_file_info(F),
                case file:read(F, ?MAX_PATCH + 1) of
                    {ok, Data} when byte_size(Data) =:= Size -> Data;
                    _ -> throw({work_error, <<"Patch changed during import">>})
                end
            after
                file:close(F)
            end;
        _ -> throw({work_error, <<"Expected a regular patch file">>})
    end.

%% Never interpret a header-like line in a hunk as routing evidence.
headers(Data) ->
    Prefix = case re:run(Data, <<"^diff --git ">>, [multiline, {capture, first, index}]) of
        {match, [{Pos, _}]} -> binary:part(Data, 0, Pos);
        nomatch -> Data
    end,
    case re:run(Prefix, <<"^[ \\t]*x-erm-[^\\r\\n]*">>,
                [multiline, caseless, global, {capture, first, binary}]) of
        nomatch -> none;
        {match, [[A], [B]]} ->
            case lists:sort([header(A), header(B)]) of
                [{base, Base}, {token, Token}] -> {Token, Base};
                _ -> malformed()
            end;
        _ -> malformed()
    end.

header(Line) ->
    Pattern = <<"^X-ERM-(Export: [0-9a-f]{32}|Base: [0-9a-f]{40}(?:[0-9a-f]{24})?)[ \\t]*\\z">>,
    case re:run(Line, Pattern, [{capture, [1], binary}]) of
        {match, [<<"Export: ", Token/binary>>]} -> {token, Token};
        {match, [<<"Base: ", Base/binary>>]} -> {base, Base};
        nomatch -> malformed()
    end.

malformed() -> throw({work_error, <<"Malformed routing headers">>}).

associate(S = #{inbox := Rows, repo := Repo}, Selector, Target) ->
    Matches = [R || R = #{<<"digest">> := D, <<"name">> := N} <- Rows,
                    D =:= Selector orelse N =:= Selector],
    require(length(Matches) =:= 1, "Select one inbox filename or full SHA-256"),
    [#{<<"digest">> := Sha, <<"token">> := Bound, <<"dismissed">> := Reason,
       <<"data">> := Data} = Patch] = Matches,
    require(Reason =:= null, "Previously dismissed patch"),
    require(Bound =:= null, "Duplicate patch already associated"),
    {Action, Item} = route(S, headers(Data), Target),
    #{<<"state">> := State, <<"token">> := Token} = Item,
    require(State =:= <<"exported">> andalso is_binary(Token),
            "Export again before replacing an earlier patch"),
    clean(Repo, Item),
    Changed = [case P =:= Patch of true -> P#{<<"token">> := Token}; false -> P end || P <- Rows],
    {_, Result} = erm_work_store:change(S#{inbox := Changed}, Item, Action,
                       #{<<"state">> => <<"received">>, <<"patch">> => Sha}),
    Result.

route(S, none, Target) ->
    require(Target =/= null, "Missing headers. Review the inbox and explicitly associate the file."),
    {<<"associated">>, erm_work_store:resolve(S, Target)};
route(S = #{items := Items}, {Token, Base}, Target) ->
    Matches = [I || I = #{<<"token">> := T, <<"base">> := B} <- Items, T =:= Token, B =:= Base],
    require(length(Matches) =:= 1, "Unknown or superseded export. Patch retained in inbox."),
    [Item] = Matches,
    require(Target =:= null orelse erm_work_store:resolve(S, Target) =:= Item,
            "Wrong work item. Retained in inbox."),
    {<<"routed">>, Item}.

dismiss(S = #{inbox := Rows}, Sha, Reason) ->
    require(erm_work_info:display(Reason, 100) =/= <<>>, "Record a reason"),
    Matches = [P || P = #{<<"digest">> := D, <<"token">> := null, <<"dismissed">> := null} <- Rows,
                    D =:= Sha],
    require(length(Matches) =:= 1, "Use the full digest of an unassigned patch"),
    [Patch] = Matches,
    Changed = [case P =:= Patch of true -> P#{<<"dismissed">> := Reason}; false -> P end || P <- Rows],
    Details = #{<<"digest">> => Sha, <<"reason">> => Reason},
    erm_work_store:save(erm_work_store:event(S#{inbox := Changed}, null, <<"dismissed">>, Details)),
    #{<<"dismissed">> => Sha}.

clean(Repo, #{<<"path">> := Path, <<"branch">> := Branch, <<"base">> := Base}) ->
    erm_work_git:clean(Repo, Path, Branch, Base).

prepare(S = #{repo := Repo, home := Home, exports := Exports, inbox := Rows},
        Item = #{<<"id">> := Id, <<"title">> := Title, <<"base">> := Base,
                 <<"scope">> := Scope, <<"token">> := Token, <<"patch">> := Sha}) ->
    clean(Repo, Item),
    Exported = [M || #{<<"token">> := T, <<"item">> := K, <<"manifest">> := M} <- Exports,
                     T =:= Token, K =:= Id],
    Patches = [D || #{<<"token">> := T, <<"digest">> := H, <<"data">> := D} <- Rows,
                    T =:= Token, H =:= Sha],
    require(length(Exported) =:= 1 andalso length(Patches) =:= 1, "Missing patch or export"),
    [Data] = Patches,
    Manifest = json:decode(hd(Exported)),
    require(digest(Data) =:= Sha andalso maps:get(<<"token">>, Manifest) =:= Token andalso
            maps:get(<<"base">>, Manifest) =:= Base andalso maps:get(<<"scope">>, Manifest) =:= Scope
            andalso is_map(maps:get(<<"files">>, Manifest)), "Export integrity error"),
    Message = <<Title/binary, "\n\nERM-Work: ", Id/binary, "\nERM-Patch: ", Sha/binary>>,
    try
        {Commit, Paths} = erm_work_git:prepare(Repo, Home, Manifest, Data, Message),
        erm_work_store:ref(S, Item, <<"candidate">>, Commit),
        {Commit, Paths}
    of
        {Candidate, Changed} ->
            {_, Result} = erm_work_store:change(S, Item, <<"prepared">>,
                             #{<<"state">> => <<"review">>, <<"candidate">> => Candidate}),
            Result#{<<"changed">> => Changed}
    catch
        throw:{work_error, Why} = Error ->
            Details = #{<<"message">> => erm_work_info:display(Why, 1500)},
            S1 = erm_work_store:event(S, Id, <<"diagnostic">>, Details),
            erm_work_store:change(S1, Item, <<"failed">>, #{<<"state">> => <<"repair">>}),
            throw(Error)
    end.
