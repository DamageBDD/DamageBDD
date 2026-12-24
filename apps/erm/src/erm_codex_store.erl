%% One atomic, private journal per export. Multiple CLI/desktop instances can
%% work on unrelated exports concurrently. No credentials or raw RPC frames.
-module(erm_codex_store).
-include_lib("kernel/include/file.hrl").
-export([bind/2,item/1,lease/1,release/1,load/1,save/2,append/2,summary/1,migrate/2,with_idle/2]).
-export([binding/2,transcript/2,feedback_pin/2,claim_feedback/2]).
-import(erm_work_os,[require/2]).
-define(MAX, 8 bsl 20).

require_token(Token) ->
    require(is_binary(Token) andalso
            re:run(Token,<<"^[0-9a-f]{32}\\z">>,[{capture,none}])=:=match,
            "Create a session or export this item first").

bind(Repo,Selector) ->
    erm_work_store:with(erm_work_trust:validate(Repo),true,fun(S) ->
        I = erm_work_store:resolve(S,Selector),
        binding(S,I)
    end).

%% Under the ledger lock use its validated item, without re-entering bind/2.
binding(#{repo:=Repo,home:=Home},I) ->
    Token = maps:get(<<"token">>,I,null),
    require_token(Token),
    #{repo=>Repo,home=>Home,id=>maps:get(<<"id">>,I),token=>Token,
      scope=>maps:get(<<"scope">>,I),base=>maps:get(<<"base">>,I)}.

%% Local, read-only viewer for an accepted or integrated item. No account
%% metadata, session startup, prompts, model calls or journal writes.
transcript(S,I) ->
    #{<<"history">>:=History} = summary(binding(S,I)),
    Lines = [[Kind,"\n",Text,"\n\n"] || #{<<"type">>:=Kind,<<"text">>:=Text} <- History,
             is_binary(Text), lists:member(Kind,[<<"user">>,<<"assistant">>,<<"steer">>,
                                                <<"result">>,<<"error">>,<<"diff">>])],
    case Lines of
        [] -> <<"No saved Codex messages for this item.">>;
        _ -> iolist_to_binary(Lines)
    end.

item(#{repo:=Repo,home:=H,id:=Id,token:=T,base:=Base,scope:=Scope}) ->
    erm_work_store:with(erm_work_trust:validate(Repo),true,fun(S) ->
        I = erm_work_store:resolve(S,Id),
        require(maps:get(home,S)=:=H andalso maps:get(<<"id">>,I)=:=Id andalso
                maps:get(<<"token">>,I,null)=:=T andalso maps:get(<<"base">>,I)=:=Base
                andalso maps:get(<<"scope">>,I)=:=Scope,
                "The export changed. Reopen the work item."),
        I#{<<"main_head">>=>maps:get(main,S)}
    end).

%% Pin the entire journal, including any later user turn on this same
%% thread. A migrated journal retains its old token and cannot authorize
%% feedback for a new export without a corresponding local submission.
feedback_pin(#{id:=Id,token:=Token}=B,Patch) ->
    #{active:=false,account:=A,thread:=T,history:=History}=D = load(B),
    true = is_binary(A) andalso byte_size(A) =:= 64,
    true = is_binary(T) andalso byte_size(T) > 0 andalso byte_size(T) =< 256,
    #{<<"type">>:=<<"result">>,<<"thread_id">>:=T,<<"turn_id">>:=U,
      <<"id">>:=Id,<<"patch">>:=Patch,<<"status">>:=Status} = lists:last(History),
    true = is_binary(U) andalso byte_size(U) > 0,
    true = Status =:= <<"verification_queued">> orelse Status =:= <<"unchanged">>,
    require(maps:get(<<"feedback_export">>,D,null) =/= Token,
            "Automatic feedback already attempted for this export."),
    {D,erm_work_os:digest(term_to_binary(D,[deterministic]))}.

%% Only the session owner may call this under its per-export lease. The
%% reservation survives failures, interruptions and process restarts.
claim_feedback(#{token:=Token}=B,D) ->
    D = load(B),
    true = maps:get(<<"feedback_export">>,D,null) =/= Token,
    save(B,D#{<<"feedback_export">>=>Token}).

path(#{home:=H,token:=T}) -> filename:join(H,<<"codex-",T/binary,".etf">>).

%% Hold the native cross-VM lock for the life of this session, never the
%% repository ledger lock. A monitor also frees it on an untrappable kill.
lease(B) ->
    Owner = self(),
    {Pid,Ref} = spawn_monitor(fun() ->
        Parent = monitor(process,Owner),
        try erm_work_os:lock(<<(path(B))/binary,".lock">>,fun() ->
            Owner ! {locked,self()},
            receive
                {release,Owner} -> ok;
                {'DOWN',Parent,process,Owner,_} -> ok
            end
        end) catch throw:{work_error,_} -> ok end
    end),
    receive
        {locked,Pid} -> {Pid,Ref};
        {'DOWN',Ref,process,Pid,_} ->
            throw({work_error,<<"This session is busy in another ERM process. Close it there first.">>})
    after 5000 ->
        Pid ! {release,Owner},
        throw({work_error,<<"Timed out opening the session">>})
    end.

release({Pid,Ref}) ->
    Pid ! {release,self()},
    receive {'DOWN',Ref,process,Pid,_} -> ok after 3000 -> ok end;
release(_) -> ok.

load(#{id:=Id,token:=T,base:=Base}=B) ->
    P = path(B),
    Uid = erm_work_os:uid(),
    case file:read_link_info(P) of
        {error,enoent} -> #{version=>1,id=>Id,token=>T,base=>Base,
                            thread=>null,account=>null,history=>[],active=>false};
        {ok,#file_info{type=regular,mode=M,uid=Uid,size=Size}} when
                M band 8#077 =:= 0, Size =< ?MAX + 64 ->
            try
                {ok,<<"ERMC",1,H:32/binary,Bytes/binary>>} = file:read_file(P),
                H = crypto:hash(sha256,Bytes),
                #{version:=1,id:=Id,token:=T,base:=Base,thread:=Thread,history:=Hist,
                  active:=Active}=D = binary_to_term(Bytes,[safe]),
                true = (Thread=:=null orelse is_binary(Thread)) andalso
                    is_list(Hist) andalso is_boolean(Active) andalso
                    is_boolean(maps:get(source_tools,D,false)),
                D
            catch _:_ -> throw({work_error,<<"Invalid Codex history. Inspect it before retrying.">>}) end;
        _ -> throw({work_error,<<"Unsafe or oversized Codex history file">>})
    end.

save(B,D) ->
    Bin = term_to_binary(D),
    require(byte_size(Bin)=< ?MAX,"Codex history too large"),
    ok = erm_work_os:atomic_write(path(B),[<<"ERMC",1>>,crypto:hash(sha256,Bin),Bin]),
    D.

%% Called under the ledger lock. Never wait for an open chat which may
%% itself be waiting for the ledger. Do not create or rewrite its journal.
with_idle(B=#{token:=T},Fun) ->
    require_token(T),
    case erm_work_os:try_lock(<<(path(B))/binary,".lock">>,fun() ->
        Original = load(B),
        require(not maps:get(active,Original),"Recover the interrupted Codex turn before resolving conflicts."),
        Result = Fun(erm_work_os:digest(term_to_binary(Original,[deterministic]))),
        require(load(B) =:= Original,"Codex history changed. Inspect the work item before continuing."),
        Result
    end) of
        {ok,Result} -> Result;
        busy -> require(false,"Close this item's Codex chat first. Its history will be retained.")
    end.

%% The old journal and workspace remain intact. Hold its session lease
%% until the replacement ledger binding is committed.
migrate(B=#{token:=OldToken},Publish) ->
    require_token(OldToken),
    case erm_work_os:try_lock(<<(path(B))/binary,".lock">>,fun() ->
        D = load(B),
        require(not maps:get(active,D),"Resolve the interrupted Codex turn before changing the export"),
        %% Acquire before building the archive. A busy session must not
        %% leave an unroutable replacement snapshot on disk.
        Publish(fun(NewToken) ->
            require_token(NewToken),
            Next = B#{token:=NewToken},
            require(file:read_link_info(path(Next)) =:= {error,enoent},"Replacement journal already exists"),
            _ = save(Next,D#{token:=NewToken}),
            ok
        end)
    end) of
        {ok,Result} -> Result;
        busy -> require(false,"Close the Codex chat before changing the export. Its history will be retained")
    end.

append(#{history:=Rows}=D,E) ->
    %% Only final messages and state transitions are persisted. Keep recent
    %% turns bounded while the Codex server keeps its own resumable rollout.
    Recent = trim([E|lists:reverse(Rows)],256,6 bsl 20,[]),
    D#{history:=Recent}.

trim([],_,_,Acc) -> Acc;
trim(_,0,_,Acc) -> Acc;
trim([E|Tail],N,Left,Acc) ->
    case Left-erlang:external_size(E) of
        Size when Size >= 0 -> trim(Tail,N-1,Size,[E|Acc]);
        _ -> Acc
    end.

summary(B) ->
    D = load(B),
    #{<<"id">>=>maps:get(id,B),<<"thread_id">>=>maps:get(thread,D),
      <<"history">>=>maps:get(history,D),<<"incomplete">>=>maps:get(active,D)}.
