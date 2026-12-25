%% Persist replies before routing. A stale or ambiguous response must stay in
%% the inbox without changing any work item, even on an explicit association.
-module(erm_work_inbox).
-include_lib("kernel/include/file.hrl").
-export([import_patch/3, associate/3, dismiss/3, prepare/2, downloads/3, summarizer/2, summarize/3]).
-export([codex/5, from_codex/2, codex_bound/2, replacement/3]).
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
    Prefix = case re:run(Data, <<"^(?:diff --git |--- )">>, [multiline, {capture, first, index}]) of
        {match, [{Pos, _}]} ->
            %% Git accepts concatenated replies. A second bare routing line
            %% must never attach a different session's changes to the first.
            Body = binary:part(Data, Pos, byte_size(Data)-Pos),
            case re:run(Body, <<"^X-ERM-">>, [multiline,caseless,{capture,none}]) of
                nomatch -> binary:part(Data, 0, Pos);
                _ -> malformed()
            end;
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
    Headers = headers(Data),
    {Action, Item} = route(S, Headers, Target),
    validate_name(maps:get(<<"name">>,Patch), maps:get(<<"token">>,Item)),
    #{<<"state">> := State, <<"token">> := Token} = Item,
    case Bound of
        null -> new_association(S,Repo,Rows,Patch,Action,Item,State,Token,Sha);
        Token when Target =/= null, map_get(<<"patch">>,Item)=:=Sha -> Item;
        _ -> require(false,"Duplicate patch already associated")
    end.

new_association(S,Repo,Rows,Patch,Action,Item,State,Token,Sha) ->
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

prepare(S = #{inbox := Rows}, Item = #{<<"id">> := Id, <<"token">> := Token, <<"patch">> := Sha}) ->
    Patches = [D || #{<<"token">> := T, <<"digest">> := H, <<"data">> := D} <- Rows,
                    T =:= Token, H =:= Sha],
    require(length(Patches) =:= 1,"Missing patch"),
    try candidate(S, Item, hd(Patches)) of
        {Commit, Changed} ->
            {_, Result} = erm_work_store:change(S, Item, <<"prepared">>,
                             #{<<"state">> => <<"review">>, <<"candidate">> => Commit}),
            Result#{<<"changed">> => Changed}
    catch
        throw:{work_error, Why} = Error ->
            Details = #{<<"message">> => erm_work_info:display(Why, 1500)},
            S1 = erm_work_store:event(S, Id, <<"diagnostic">>, Details),
            erm_work_store:change(S1, Item, <<"failed">>, #{<<"state">> => <<"repair">>}),
            throw(Error)
    end.

%% Explicit operator replacement only. Stage against the original manifest
%% without changing the ledger until the new session journal is durable.
replacement(S=#{inbox:=Rows},I=#{<<"token">>:=Token},Path) ->
    Name = filename:basename(Path),
    Data = read_patch(Path),
    require(headers(Data) =:= none andalso erm_work_watch:filename_token(Name) =:= none,
            "Use a plain replacement diff without export headers or token filename"),
    Hash = digest(Data),
    require(not lists:any(fun(R) -> maps:get(<<"digest">>,R) =:= Hash end,Rows),
            "Replacement already in inbox. Check work history."),
    {Commit,_} = candidate(S,I#{<<"patch">>=>Hash},Data),
    Row = #{<<"name">>=>erm_work_info:display(Name,100),<<"token">>=>Token,<<"digest">>=>Hash,
            <<"data">>=>Data,<<"received">>=>erlang:system_time(second),<<"dismissed">>=>null,
            <<"source">>=><<"repair">>},
    {S#{inbox:=[Row|Rows]},maps:remove(<<"codex_handoff">>,I#{<<"candidate">>=>Commit,<<"patch">>=>Hash})}.

candidate(S,Item,Data) ->
    candidate(S,Item,Data,undefined).

candidate(S = #{repo := Repo, home := Home, exports := Exports},
        Item = #{<<"id">> := Id, <<"title">> := Title, <<"base">> := Base,
                 <<"scope">> := Scope, <<"token">> := Token, <<"patch">> := Sha}, Data, Expected) ->
    clean(Repo, Item),
    Exported = [M || #{<<"token">> := T, <<"item">> := K, <<"manifest">> := M} <- Exports,
                     T =:= Token, K =:= Id],
    require(length(Exported) =:= 1, "Missing or ambiguous export"),
    Manifest = json:decode(hd(Exported)),
    require(digest(Data) =:= Sha andalso maps:get(<<"token">>, Manifest) =:= Token andalso
            maps:get(<<"base">>, Manifest) =:= Base andalso maps:get(<<"scope">>, Manifest) =:= Scope
            andalso maps:get(<<"item">>,Manifest,Id) =:= Id
            andalso maps:get(<<"target">>,Manifest,<<"main">>) =:= <<"main">>
            andalso is_map(maps:get(<<"files">>, Manifest)), "Export integrity error"),
    Message = <<Title/binary, "\n\nERM-Work: ", Id/binary, "\nERM-Patch: ", Sha/binary>>,
    {Commit, Paths} = erm_work_git:prepare(Repo, Home, Manifest, Data, Message),
    require(Expected =:= undefined orelse Expected =:= erm_work_git:git(Repo,["rev-parse",<<Commit/binary,"^{tree}">>]),
            "Patch did not reproduce the Codex workspace"),
    erm_work_store:ref(S, Item, <<"candidate">>, Commit),
    {Commit, Paths}.

%% Ignore unrelated files, including exports belonging to another repository.
%% Full live tokens are the only automatic selectors. Never infer from a title,
%% path similarity, timestamp, current selection or the number of open tasks.
summarizer(#{exports:=Exports,inbox:=Rows},Mode) ->
    Known = maps:from_keys([T || #{<<"token">>:=T} <- Exports],true),
    %% Held replies remain evidence against a competing reply in a later
    %% poll. Only a new digest can actually create an inbox record.
    Seen = maps:from_keys([H || #{<<"digest">>:=H,<<"token">>:=T,<<"dismissed">>:=D} <- Rows,
                               Mode =:= new orelse T =/= null orelse D =/= null],true),
    fun(Name,H,Data,Acc) ->
        case maps:is_key(H,Seen) of
            true -> Acc;
            false -> record_match(H,identify(Name,Data,Known),Acc)
        end
    end.

record_match(_,unrelated,Acc) -> Acc;
record_match(H,{target,T,_}=Match,Acc) ->
    unique({token,T},H,unique({digest,H},Match,Acc));
record_match(H,Hold,Acc) -> unique({digest,H},Hold,Acc).

unique(Key,Value,Acc) ->
    case maps:find(Key,Acc) of
        error -> Acc#{Key=>Value};
        {ok,Value} -> Acc;
        _ -> Acc#{Key=>conflict}
    end.

summarize(Batch,Fun,Acc) ->
    lists:foldl(fun(#{name:=N,digest:=H,data:=Data},A) -> Fun(N,H,Data,A) end,Acc,Batch).

downloads(S,Entries,Survey) ->
    %% Recheck each stable entry with the current ledger, including any
    %% assignments made by other batches or a competing Workbench window.
    Fun = summarizer(S,new),
    Relevant = [E || E=#{name:=N,digest:=H,data:=Data} <- Entries,
                    map_size(Fun(N,H,Data,#{})) > 0],
    Summary = summarize(Relevant,Fun,#{}),
    {Rev,Next,_} = lists:foldl(fun(E=#{digest:=H}, {Reports,State,Done}=Acc) ->
        case maps:is_key(H,Done) of
            true -> Acc;
            false ->
                Match = decision(H,Summary,Survey),
                {Report,New} = ingest(State,E,Match),
                {[Report|Reports],New,Done#{H=>true}}
        end
    end,{[],S,#{}},Relevant),
    {Next,lists:reverse(Rev)}.

decision(H,Summary,Survey) ->
    case {maps:get({digest,H},Summary),maps:get({digest,H},Survey,missing)} of
        {{target,T,_}=Match,Match} ->
            case {maps:get({token,T},Summary),maps:get({token,T},Survey)} of
                {H,H} -> Match;
                _ -> {hold,<<"Several distinct replies for one export. Review before associating.">>}
            end;
        {{hold,_}=Hold,_} -> Hold;
        _ -> {hold,<<"Conflicting or changed session identity during download scan">>}
    end.

validate_name(Name, Token) ->
    case erm_work_watch:filename_token(Name) of
        none -> ok;
        {ok,Token} -> ok;
        _ -> require(false, "Patch filename and export disagree")
    end.

identify(Name, Data, Known) ->
    NameToken = erm_work_watch:filename_token(Name),
    Tagged = case NameToken of {ok,T0} -> maps:is_key(T0,Known); _ -> false end,
    try headers(Data) of
        {T,B} when is_map_key(T,Known) ->
            case NameToken of
                none -> {target,T,B};
                {ok,T} -> {target,T,B};
                _ -> {hold,<<"Conflicting filename and routing headers">>}
            end;
        none when Tagged -> {ok,T} = NameToken, {target,T,filename};
        _ when Tagged -> {hold,<<"Unknown export headers on a named reply">>};
        _ -> unrelated
    catch throw:{work_error,Why} ->
        %% Only inspect the preamble. Hunk text cannot select a repository.
        Prefix = hd(binary:split(binary:part(Data,0,min(byte_size(Data),65536)),<<"diff --git ">>)),
        case Tagged orelse lists:any(fun(T) -> binary:match(Prefix,T) =/= nomatch end,maps:keys(Known)) of
            true -> {hold,Why};
            false -> unrelated
        end
    end.

ingest(S, #{name := Name,data := Data,digest := H}, Match) ->
    require(digest(Data) =:= H andalso byte_size(Data) =< ?MAX_PATCH, "Invalid downloaded patch"),
    Patch = #{<<"digest">>=>H,<<"data">>=>Data,<<"token">>=>null,<<"dismissed">>=>null,
              <<"received">>=>erlang:system_time(second),<<"name">>=>Name},
    case Match of
        {hold,Why} -> hold(S,Patch,Why);
        {target,Token,Base} ->
            try auto_candidate(S,Token,Base,H,Data) of
                {I,Candidate,Changed} ->
                    Row = Patch#{<<"token">>:=Token},
                    enqueue(S,I,Row,Candidate,Changed)
            catch throw:{work_error,Why} -> hold(S,Patch,Why)
            end
    end.

enqueue(S=#{inbox:=Rows},I,Row=#{<<"token">>:=Token,<<"digest">>:=H},Candidate,Changed) ->
    Bound = S#{inbox:=Rows++[Row]},
    Seq = length(maps:get(events,S)) + 1,
    CodexToken = case maps:get(<<"source">>,Row,null) of <<"codex">> -> Token; _ -> null end,
    {Next,_} = erm_work_store:change(Bound,I,<<"verification_queued">>,
        #{<<"state">>=><<"verification_queued">>,<<"candidate">>=>Candidate,<<"resolution">>=>null,
          <<"merge_check">>=>null,<<"recheck_from">>=>null,
          <<"codex_token">>=>CodexToken,<<"codex_handoff">>=>null,<<"report_profile">>=>null,
          <<"verification_order">>=>Seq,<<"patch">>=>H,<<"token">>=>Token,
          <<"auto_job">>=>null,<<"auto_profile">>=>null,<<"auto_log">>=>null,<<"eunit_scope">>=>null,
          <<"preview">>=>null,<<"preview_main">>=>null,<<"preview_log">>=>null,
          <<"auto_error">>=>null,<<"profile">>=>null,<<"retry_main">>=>null,<<"retry_from_main">>=>null}),
    {#{<<"id">>=>maps:get(<<"id">>,I),<<"patch">>=>H,<<"changed">>=>Changed,
       <<"status">>=><<"verification_queued">>},Next}.

%% The source flag is set by the local staging code only. Neither a reply
%% filename nor any header can authorize replacing an existing candidate.
%% Guidance is also rendered for older and partially populated ledger rows.
%% Missing identity is never evidence of a Codex submission.
from_codex(#{inbox:=Rows},#{<<"token">>:=Token,<<"patch">>:=Digest})
  when is_list(Rows), is_binary(Token), Token =/= <<>>, is_binary(Digest), Digest =/= <<>> ->
    lists:any(fun
        (#{<<"source">>:=<<"codex">>,<<"token">>:=T,<<"digest">>:=H}) ->
            Token =:= T andalso Digest =:= H;
        (_) -> false
    end,Rows);
from_codex(_,_) -> false.

codex_bound(#{inbox:=Rows},#{<<"token">>:=T,<<"codex_token">>:=T,<<"patch">>:=H,<<"candidate">>:=C,
        <<"codex_handoff">>:=#{<<"token">>:=T,<<"original_token">>:=Old,<<"patch">>:=H,<<"candidate">>:=C}})
  when is_list(Rows), is_binary(T), T =/= <<>>, is_binary(Old), Old =/= <<>>, T =/= Old,
       is_binary(C), C =/= <<>>, is_binary(H), H =/= <<>> ->
    lists:any(fun
        (#{<<"token">>:=Token,<<"digest">>:=Digest}) -> Token =:= Old andalso Digest =:= H;
        (_) -> false
    end,Rows);
codex_bound(S,I) -> from_codex(S,I).

codex(S=#{inbox:=Rows},I=#{<<"token">>:=Token,<<"base">>:=Base,<<"state">>:=State,
                         <<"patch">>:=Prev,<<"id">>:=Id},Data,Tree,Revise) ->
    require(byte_size(Data) =< ?MAX_PATCH andalso headers(Data) =:= {Token,Base},
            "Invalid Codex patch envelope or patch over 16 MiB"),
    H = digest(Data),
    Allowed = State =:= <<"exported">> orelse
        (Revise =:= true andalso codex_bound(S,I) andalso
         lists:member(State,[<<"review">>,<<"checked">>,<<"verified">>])),
    case H =:= Prev of
        true -> #{<<"status">>=><<"unchanged">>,<<"id">>=>Id,<<"patch">>=>H};
        false ->
            require(Allowed, "Review the current candidate first. Explicitly revise after verification."),
            require(not lists:any(fun(P) -> maps:get(<<"digest">>,P) =:= H end,Rows),
                    "This patch was already recorded. Review its history."),
            Row = #{<<"digest">>=>H,<<"data">>=>Data,<<"token">>=>Token,<<"source">>=><<"codex">>,
                    <<"name">>=><<"erm-",Token/binary,".patch">>,
                    <<"received">>=>erlang:system_time(second),<<"dismissed">>=>null},
            {Candidate,Changed} = candidate(S,I#{<<"patch">>=>H},Data,Tree),
            Evidence = maps:with([<<"patch">>,<<"candidate">>,<<"state">>,<<"profile">>,
                                 <<"preview">>,<<"auto_log">>,<<"preview_log">>],I),
            S1 = erm_work_store:event(S,Id,<<"codex_submission">>,
                #{<<"digest">>=>H,<<"previous">>=>Evidence}),
            element(1,enqueue(S1,I,Row,Candidate,Changed))
    end.

auto_candidate(S=#{items:=Items},Token,Base,H,Data) ->
    Matches = [I || I=#{<<"token">>:=T,<<"state">>:=<<"exported">>} <- Items, T=:=Token],
    require(length(Matches)=:=1, "Superseded export or session already has a reply"),
    [Item] = Matches,
    require(Base =:= filename orelse Base =:= maps:get(<<"base">>,Item),"Wrong snapshot base"),
    {Commit,Changed} = candidate(S,Item#{<<"patch">>=>H},Data),
    {Item,Commit,Changed}.

hold(S=#{inbox:=Rows},Patch=#{<<"digest">>:=H},Why) ->
    Reason = erm_work_info:display(Why,600),
    Report = #{<<"status">>=><<"held">>,<<"digest">>=>H,<<"reason">>=>Reason},
    S1 = erm_work_store:event(S#{inbox:=Rows++[Patch#{<<"reason">>=>Reason}]},null,<<"held">>,Report),
    {Report,erm_work_store:save(S1)}.
