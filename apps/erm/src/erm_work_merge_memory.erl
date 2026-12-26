%% Local ECAI evidence from integrated examples and accepted EUnit previews.
%% The Git objects are the examples. No source, prompts or worktree paths
%% are copied to another store, and a match can only propose a new preview.
-module(erm_work_merge_memory).
-export([revision/1, recall/4, propose_runner/4]).
-import(erm_work_git, [git/2, raw/2]).

%% Acknowledging learning or deployment changes no resolution evidence.
revision(S) ->
    erm_work_os:digest(term_to_binary(lists:sort(examples(S)),[deterministic])).

examples(#{learning:=Jobs,items:=Items}) ->
    Index = maps:from_list([{{Id,H},true} || #{<<"item">>:=Id,<<"head">>:=H} <- Jobs]),
    [{{B,M,C,H,T,integrated},Manual} ||
        #{<<"id">>:=Id,<<"state">>:=State,<<"profile">>:=<<"eunit">>,
          <<"scope">>:=Scope,<<"eunit_scope">>:=Scope,
          <<"base">>:=B,<<"candidate">>:=C,<<"onto">>:=M,<<"integration">>:=H,
          <<"preview">>:=H,<<"preview_main">>:=M,
          <<"resolution">>:=#{<<"verified">>:=true,<<"commit">>:=H,<<"main">>:=M,
              <<"candidate">>:=C,<<"tree">>:=T,<<"paths">>:=Paths}=R} <- Items,
        lists:member(State,[<<"pending_learning">>,<<"pending_deployment">>,
                            <<"completed">>,<<"retired">>]),
        maps:is_key({Id,H},Index), maps:get(<<"automatic">>,R,false) =:= false,
        is_list(Paths), length(Paths) =< 64, is_list(maps:get(<<"automatic_paths">>,R,[])),
        Manual <- [Paths -- maps:get(<<"automatic_paths">>,R,[])], Manual =/= []] ++ previews(Items);
examples(_) -> [].

%% Before integration, an accepted manual example can inform another
%% preview on the very same main. Never train on a generated answer, a
%% post-queue edit, or an unverified draft. A preview ref is checked below.
previews(Items) ->
    [{{B,M,C,H,T,{preview,Id}},Manual} ||
        #{<<"id">>:=Id,<<"state">>:=State,<<"profile">>:=<<"eunit">>,
          <<"scope">>:=Scope,<<"eunit_scope">>:=Scope,<<"base">>:=B,<<"candidate">>:=C,
          <<"preview">>:=H,<<"preview_main">>:=M,
          <<"resolution">>:=#{<<"verified">>:=true,<<"queued">>:=false,<<"input">>:=Input,
              <<"commit">>:=H,<<"main">>:=M,<<"candidate">>:=C,<<"tree">>:=T,
              <<"paths">>:=Paths}=R}=I <- Items,
        (State =:= <<"accepted">> orelse State =:= <<"queued">>),
        maps:get(<<"auto_error">>,I,null) =:= null, maps:get(<<"integration">>,I,null) =:= null,
        maps:get(<<"automatic">>,R,false) =:= false,
        is_binary(Id), byte_size(Id) =:= 32, Input =:= erm_work_resolution:identity(I),
        is_list(Paths), length(Paths) =< 64, is_list(maps:get(<<"automatic_paths">>,R,[])),
        Manual <- [Paths -- maps:get(<<"automatic_paths">>,R,[])], Manual =/= []].

%% Only unresolved regular text enters this path after semantic and text
%% merging. Ambiguous or invalid history must never become a cold start.
recall(Repo,Main,Rows,Groups) ->
    Wanted = [Path || #{<<"clean">>:=false,<<"path">>:=Path,<<"base">>:=Base,
                        <<"main">>:=Left,<<"candidate">>:=Right} <- Rows,
              lists:all(fun(B) -> erm_work_git:first_marker(B) =:= nomatch end,
                        [Base,Left,Right])],
    case Wanted of
        [] -> #{};
        _ ->
            try
                Home = filename:join(erm_work_git:common(Repo),<<"erm-work">>),
                History = case file:read_link_info(erm_work_store:path(#{home=>Home})) of
                    {error,enoent} -> #{};
                    _ -> erm_work_store:merge_history(Home)
                end,
                Stages = maps:with(Wanted,maps:from_list(Groups)),
                Relevant = [{Ids,Shared} || {Ids,Paths} <- examples(History),
                            Shared <- [[P || P <- Paths,is_map_key(P,Stages)]], Shared =/= []],
                %% Do not silently truncate contradictory evidence.
                true = length(Relevant) =< 32,
                Picks = lists:foldl(fun({Ids,Paths},Acc) ->
                    erm_work_os:checkpoint(),
                    match(Repo,Main,Ids,Paths,Stages,Acc)
                end, #{}, Relevant),
                lists:foldl(fun(#{<<"path">>:=P}=Row,Acc) ->
                    case maps:is_key(P,Stages) of
                        false -> Acc;
                        true -> propose(Row,maps:get(P,Picks,none),Acc)
                    end
                end,#{},Rows)
            catch
                throw:{work_error,_} -> #{};
                error:_ -> #{}
            end
    end.

propose(_,ambiguous,Acc) -> Acc;
propose(#{<<"path">>:=P,<<"base">>:=B,<<"main">>:=M,<<"candidate">>:=C},Pick,Acc) ->
    case propose_runner(P,B,M,C) of
        {ok,Text,Rule} -> Acc#{P=>{runner,Text,Rule,Pick}};
        hold when Pick =:= none -> Acc;
        hold -> Acc#{P=>Pick}
    end.

available(Repo,Main,_,H,integrated) ->
    case erm_work_git:run(Repo,["merge-base","--is-ancestor",H,Main]) of
        {1,_} -> false;
        {0,_} -> true
    end;
available(Repo,Main,M,H,{preview,Id}) ->
    Main =:= M andalso re:run(Id,<<"^[a-f0-9]+$">>,[{capture,none}]) =:= match
        andalso erm_work_git:oid(Repo,<<"refs/erm/preview/",Id/binary,"/",H/binary>>) =:= H.

%% Current and historical commit IDs need not match. The ordered three
%% input blobs, path and all four regular-file modes must match exactly.
match(Repo,Main,{B,M,C,H,T,Source},Paths,Stages,Acc) ->
    true = lists:all(fun(Id) ->
        is_binary(Id) andalso byte_size(Id) =:= byte_size(Main) andalso
        re:run(Id,<<"^[0-9a-f]+\\z">>,[{capture,none}]) =:= match
    end,[B,M,C,H,T]),
    case available(Repo,Main,M,H,Source) of
        false -> Acc;
        true ->
            Parents = <<T/binary," ",M/binary," ",C/binary>>,
            Parents = git(Repo,["show","-s","--format=%T %P",H]),
            B = git(Repo,["show","-s","--format=%P",C]),
            B = git(Repo,["merge-base","--all",M,C]),
            [Base,Left,Right,Result] = [tree(Repo,Rev,Paths) || Rev <- [B,M,C,H]],
            lists:foldl(fun(P,A) ->
                case {maps:get(P,Base,none),maps:get(P,Left,none),
                      maps:get(P,Right,none),maps:get(P,Result,none),maps:get(P,Stages)} of
                    {{Mode,X},{Mode,Y},{Mode,Z},{Mode,Answer},
                     #{<<"1">>:={Mode,X},<<"2">>:={Mode,Y},<<"3">>:={Mode,Z}}=Entries}
                      when map_size(Entries) =:= 3,
                           (Mode =:= <<"100644">> orelse Mode =:= <<"100755">>) ->
                        case maps:get(P,A,none) of
                            none -> A#{P=>{H,Answer}};
                            %% Stable across outbox acknowledgments and item reordering.
                            {Earlier,Answer} -> A#{P=>{min(H,Earlier),Answer}};
                            _ -> A#{P=>ambiguous}
                        end;
                    _ -> A
                end
            end,Acc,Paths)
    end.

tree(Repo,Rev,Paths) ->
    Specs = [<<":(literal)",P/binary>> || P <- Paths],
    Entries = raw(Repo,["ls-tree","-z","--full-tree",Rev,"--"|Specs]),
    maps:from_list([begin
        [Info,Path] = binary:split(Row,<<"\t">>),
        [Mode,<<"blob">>,Blob] = binary:split(Info,<<" ">>,[global]),
        {Path,{Mode,Blob}}
    end || Row <- binary:split(Entries,<<0>>,[global,trim])]).

%% A build comprehension is an ordered list of source modules. Require
%% identical enclosing code and two disjoint insertions into the same base.
%% No escript is executed or scanned into VM atoms when preparing a proposal.
propose_runner(Path,B,L,R) when is_binary(Path), byte_size(Path) =< 256,
        is_binary(B), byte_size(B) =< 65536, is_binary(L), byte_size(L) =< 65536,
        is_binary(R), byte_size(R) =< 65536 ->
    try
        match = re:run(Path,<<"\\Aapps/erm/test/[a-z0-9_]+_isolated/run\\.escript\\z">>,[{capture,none}]),
        {Pre,Old,Post} = runner_list(B),
        {Pre,Left,Post} = runner_list(L),
        {Pre,Right,Post} = runner_list(R),
        Base = [N || {N,_} <- Old],
        New = fun(Entries) ->
            Base = [N || {N,_} <- Entries, lists:member(N,Base)],
            [_|_] = [N || {N,_} <- Entries, not lists:member(N,Base)]
        end,
        A = New(Left), C = New(Right),
        Combined = runner_weave(Base,Left,Right),
        Names = [N || {N,_} <- Combined],
        true = length(Names) =< 256 andalso length(lists:usort(Names)) =:= length(Names),
        Text = iolist_to_binary([Pre,lists:join(<<",">>,[T || {_,T} <- Combined]),Post]),
        true = byte_size(Text) =< 65536,
        {ok,Text,#{<<"rule">>=><<"isolated_runner_additions_v1">>,<<"modules">>=>Names,
                   <<"main_added">>=>A,<<"candidate_added">>=>C}}
    catch error:{badmatch,_} -> hold end;
propose_runner(_,_,_,_) -> hold.

runner_list(Text) ->
    <<"#!/usr/bin/env escript",_/binary>> = Text,
    Pattern = <<"(?m)^[ \\t]*\\[build\\(filename:join\\(Src, *atom_to_list\\(M\\) *\\+\\+ *"
                "\"\\.erl\"\\)\\) *\\|\\| *M *<-[ \\t\\r\\n]*\\[">>,
    {match,[[{Pos,Len}]]} = re:run(Text,Pattern,[global,{capture,first,index}]),
    <<Pre:(Pos+Len)/binary,Tail/binary>> = Text,
    [Raw,Rest] = binary:split(Tail,<<"]]">>),
    {_,_} = binary:match(Rest,<<"eunit:test(">>),
    Tokens = binary:split(Raw,<<",">>,[global]),
    true = length(Tokens) =< 256,
    Entries = [begin
        {match,[Name]} = re:run(T,<<"\\A[ \\t\\r\\n]*([a-z][a-zA-Z0-9_]{0,127})[ \\t\\r\\n]*\\z">>,
                                 [{capture,[1],binary}]),
        {Name,T}
    end || T <- Tokens],
    {Pre,Entries,<<"]]",Rest/binary>>}.

%% Consume each base anchor once, keeping original whitespace. Independent
%% additions in the same gap keep main's order followed by candidate's order.
runner_weave([],L,R) -> L ++ R;
runner_weave([M|Ms],[{M,_}=Head|L],[{M,_}|R]) -> [Head|runner_weave(Ms,L,R)];
runner_weave([M|_]=Base,[{M,_}|_]=L,[Head|R]) -> [Head|runner_weave(Base,L,R)];
runner_weave(Base,[Head|L],R) -> [Head|runner_weave(Base,L,R)].
