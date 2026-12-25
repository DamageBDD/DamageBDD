%% Learn only from local ERM integrations in the ECAI learning outbox.
%% The Git objects are the examples. No source, prompts or worktree paths
%% are copied to another store, and a match can only propose a new preview.
-module(erm_work_merge_memory).
-export([revision/1, recall/4]).
-import(erm_work_git, [git/2, raw/2]).

%% Acknowledging learning or deployment changes no resolution evidence.
revision(S) ->
    erm_work_os:digest(term_to_binary(lists:sort(examples(S)),[deterministic])).

examples(#{learning:=Jobs,items:=Items}) ->
    Index = maps:from_list([{{Id,H},true} || #{<<"item">>:=Id,<<"head">>:=H} <- Jobs]),
    [{{B,M,C,H,T},Manual} ||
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
        Manual <- [Paths -- maps:get(<<"automatic_paths">>,R,[])], Manual =/= []];
examples(_) -> [].

%% Only unresolved regular text enters this path, after semantic and text
%% merging have run. A missing ledger, ambiguous answer, bad receipt, or
%% unbounded search leaves the item for review. Cancellation must propagate.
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
                History = erm_work_store:merge_history(Home),
                Stages = maps:with(Wanted,maps:from_list(Groups)),
                Relevant = [{Ids,Shared} || {Ids,Paths} <- examples(History),
                            Shared <- [[P || P <- Paths,is_map_key(P,Stages)]], Shared =/= []],
                %% Do not silently truncate contradictory evidence.
                true = length(Relevant) =< 32,
                Picks = lists:foldl(fun({Ids,Paths},Acc) ->
                    erm_work_os:checkpoint(),
                    match(Repo,Main,Ids,Paths,Stages,Acc)
                end, #{}, Relevant),
                maps:filter(fun(_,Pick) -> Pick =/= ambiguous end,Picks)
            catch
                throw:{work_error,_} -> #{};
                error:_ -> #{}
            end
    end.

%% Current and historical commit IDs need not match. The ordered three
%% input blobs, path and all four regular-file modes must match exactly.
match(Repo,Main,{B,M,C,H,T},Paths,Stages,Acc) ->
    true = lists:all(fun(Id) ->
        is_binary(Id) andalso byte_size(Id) =:= byte_size(Main) andalso
        re:run(Id,<<"^[0-9a-f]+\\z">>,[{capture,none}]) =:= match
    end,[B,M,C,H,T]),
    case erm_work_git:run(Repo,["merge-base","--is-ancestor",H,Main]) of
        {1,_} -> Acc;
        {0,_} ->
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
