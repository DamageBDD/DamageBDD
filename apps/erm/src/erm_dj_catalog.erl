%% Metadata crawling, public IPFS publication and audio admission run independently.
%% Only the selected audio worker writes managed media. Its journal is synced
%% before changing either filesystem, so an interrupted commit can be retried.
-module(erm_dj_catalog).
-behaviour(gen_server).
-export([child_spec/0, start_link/0, start_link/1, index/0, pause/0, refresh/0, release/1,
         status/0, candidates/0, cached_ids/0, has_track/1, authorize/1, prepare/2, set_queue/1, set_queue/2,
         scores/1, music_root/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-define(DB, erm_dj_catalog_db).
-define(FLOOR, -(1 bsl 60)).
-record(st, {opts, provider, ipfs, media, dir, tracks, dirty, pages = [],
             releases = 0, indexed = 0, skipped = 0, pages_done = 0, cid = undefined,
             crawling = true, quota, cache = #{}, protected = #{}, journal = [],
             waiting = [], active = undefined, jobs = #{}, last = #{},
             retry_at = #{}, min_free, available = undefined}).

child_spec() -> #{id => ?MODULE, start => {?MODULE,start_link,[]}, restart => permanent,
                  shutdown => 10000, type => worker, modules => [?MODULE]}.
start_link() ->
    DJ = application:get_env(erm,dj,#{}),
    start_link(maps:merge(maps:without([catalog],DJ),maps:get(catalog,DJ,#{}))).
start_link(Opts) -> gen_server:start_link({local,?MODULE},?MODULE,Opts,[]).
index() -> call(index).
pause() -> call(pause).
release(Id) -> call({release,Id}).
refresh() -> call(refresh).
status() -> call(status).
music_root() ->
    case call(backend) of {ok,Mod,Opts} -> Mod:music_root(Opts); E -> E end.
candidates() ->
    case call(candidates) of {error,catalog_disabled} -> {ok,[]}; R -> R end.
cached_ids() -> case call(cached_ids) of {ok,Ids} -> Ids; _ -> [] end.
has_track(Id) -> call({has_track,Id}) =:= true.
authorize(#{id:=Id,sha256:=Hash,ipfs_cid:=Cid}) -> call({authorize,Id,Hash,Cid});
authorize(_) -> {error,invalid_catalog_track}.
prepare(Id,Score) when is_binary(Id), is_integer(Score) ->
    try gen_server:call(?MODULE,{prepare,Id,Score},infinity)
    catch exit:{noproc,_} -> {error,catalog_disabled}; exit:_ -> {error,catalog_stopped} end;
prepare(_,_) -> {error,invalid_recommendation}.
set_queue(Ids) -> set_queue(session,Ids).
set_queue(Owner,Ids) when (Owner =:= session orelse Owner =:= manual),
                          is_list(Ids), length(Ids) =< 101 ->
    case call({protect,Owner,Ids}) of {error,catalog_disabled} -> ok; R -> R end;
set_queue(_,_) -> {error,invalid_queue}.
scores(M) when is_map(M) -> gen_server:cast(?MODULE,{scores,M}).
call(M) ->
    try gen_server:call(?MODULE,M,10000)
    catch exit:{noproc,_} -> {error,catalog_disabled}; exit:_ -> {error,catalog_unavailable} end.

init(O) ->
    process_flag(trap_exit,true),
    Data = filename:absname(unicode:characters_to_list(maps:get(data_dir,O,default_dir()))),
    DbDir = filename:join(Data,"ektoplazm-index"),
    ok = filelib:ensure_dir(filename:join(DbDir,"catalog.dets")),
    ok = file:change_mode(DbDir,8#700),
    Opts = O#{data_dir => Data},
    P = maps:get(provider_module,O,erm_dj_ektoplazm),
    {module,P} = code:ensure_loaded(P),
    {ok,?DB} = dets:open_file(?DB,[{file,filename:join(DbDir,"catalog.dets")},{type,set}]),
    ok = file:change_mode(filename:join(DbDir,"catalog.dets"),8#600),
    Headroom=maps:get(min_free_bytes,O,512 bsl 20),
    true=is_integer(Headroom) andalso Headroom>=0,
    S0 = #st{opts=Opts,min_free=Headroom,provider=P,media=maps:get(media_module,O,erm_dj_media),
             ipfs=maps:get(ipfs_module,O,erm_dj_ipfs), quota=positive(quota_bytes,O,4 bsl 30),
             dir=filename:join([Data,"audio","ektoplazm"]),
             tracks=ets:new(catalog_tracks,[set]), dirty=ets:new(catalog_dirty,[ordered_set]),
             pages=P:catalog_seeds(), crawling=maps:get(autostart,O,true)},
    S = dets:foldl(fun restore/2,S0,?DB),
    self() ! crawl, self() ! publish, self() ! disk_check, self() ! dispatch,
    {ok,S}.

default_dir() ->
    filename:join([os:getenv("XDG_DATA_HOME",filename:join(os:getenv("HOME","."),".local/share")),
                   "erm","ecdj"]).
positive(K,M,Default) ->
    case maps:get(K,M,Default) of N when is_integer(N),N>0 -> N; _ -> error({invalid_option,K}) end.
restore({{release,Id},R,Published},S) ->
    insert_tracks(R,S),
    case Published of dirty -> ets:insert(S#st.dirty,{Id}); _ -> ok end,
    S#st{releases=S#st.releases+1,indexed=S#st.indexed+length(maps:get(tracks,R))};
restore({{cache,Id},Entry},S) -> S#st{cache=(S#st.cache)#{Id=>Entry}};
restore({cursor,Pages,Done,Skipped},S) -> S#st{pages=Pages,pages_done=Done,skipped=Skipped};
restore({catalog_cid,CID},S) -> S#st{cid=CID};
restore({protected,M},S) -> S#st{protected=M};
restore({journal,Ids},S) -> S#st{journal=Ids};
restore(_,S) -> S.

insert_tracks(R,S) ->
    lists:foreach(fun(T) ->
        case descriptor(R,T,S#st.opts) of
            {ok,D} -> ets:insert(S#st.tracks,{maps:get(id,D),D});
            unavailable -> ok
        end
    end,maps:get(tracks,R)).

descriptor(R,T,Opts) ->
    Base = maps:merge(maps:with([artist,tags,source_url,license,license_evidence],R),T),
    D = Base#{release_id=>maps:get(id,R), album=>maps:get(title,R), source=>ektoplazm},
    case {erm_dj_media:permitted(D,Opts), maps:get(audio_variant,Opts,full),D} of
        {ok,full,#{archive_url:=U}} when is_binary(U) -> {ok,D#{media_kind=>full}};
        {ok,preview,#{media_url:=U}} when is_binary(U) -> {ok,D#{media_kind=>preview}};
        _ -> unavailable
    end.

handle_call(status,_,S) ->
    {reply,#{releases=>S#st.releases,indexed_tracks=>S#st.indexed,
             candidates=>ets:info(S#st.tracks,size),pages_done=>S#st.pages_done,
             crawl_state=>crawl_state(S),pages_pending=>length(S#st.pages),skipped=>S#st.skipped,
             pending_metadata=>ets:info(S#st.dirty,size),catalog_cid=>S#st.cid,
             cached_tracks=>map_size(S#st.cache),charged_bytes=>total(S#st.cache),
             quota_bytes=>S#st.quota,min_free_bytes=>S#st.min_free,available_bytes=>S#st.available,cleanup_pending=>length(S#st.journal),
             fetch_queue=>length(S#st.waiting),jobs=>maps:keys(S#st.jobs),
             last_error=>S#st.last},S};
handle_call({authorize,Id,Hash,Cid},_,S) ->
    Allowed = case {ets:lookup(S#st.tracks,Id),maps:find(Id,S#st.cache)} of
        {[{Id,D}],{ok,#{track:=#{sha256:=Hash,ipfs_cid:=Cid},version:=Version}}} ->
            not lists:member(Id,S#st.journal) andalso revision(D)=:=Version;
        _ -> false
    end,
    {reply,case Allowed of true->ok; false->{error,metadata_changed} end,S};
handle_call(cached_ids,_,S) -> {reply,{ok,maps:keys(S#st.cache)},S};
handle_call(backend,_,S) -> {reply,{ok,S#st.ipfs,S#st.opts},S};
handle_call(pause,_,S) -> {reply,ok,S#st{crawling=false}};
handle_call({release,Id},_,S) ->
    case dets:lookup(?DB,{release,Id}) of
        [{{release,Id},R,Cid}] -> {reply,{ok,R#{metadata_cid=>Cid}},S};
        [] -> {reply,{error,unknown_release},S}
    end;
handle_call(index,_,S) -> self() ! crawl, {reply,ok,S#st{crawling=true}};
handle_call(refresh,_,S=#st{pages=[]}) ->
    P=S#st.provider,
    S1=save_cursor(S#st{pages=P:catalog_seeds(),pages_done=0,skipped=0,crawling=true}),
    self() ! crawl, {reply,ok,S1};
handle_call(refresh,_,S) -> {reply,{error,crawl_in_progress},S};
handle_call(candidates,_,S) ->
    Rows=ets:foldl(fun({_,T},Acc) ->
        M=maps:with([id,title,artist,album,tags,bpm,release_id,track_number,source_url,license,media_kind],T),
        [M#{source=>ektoplazm_catalog}|Acc]
    end,[],S#st.tracks),
    {reply,{ok,Rows},S};
handle_call({has_track,Id},_,S) -> {reply,ets:member(S#st.tracks,Id),S};
handle_call({protect,Owner,Ids},_,S) ->
    Filtered=lists:usort([I || I<-Ids, is_binary(I),
                               ets:member(S#st.tracks,I) orelse maps:is_key(I,S#st.cache)]),
    M=(S#st.protected)#{Owner=>Filtered},
    case M =:= S#st.protected of
        false -> save({protected,M}), self() ! dispatch;
        true -> ok
    end,
    {reply,ok,S#st{protected=M}};
handle_call({prepare,Id,Score},From,S) ->
    case ets:member(S#st.tracks,Id) of
        true -> enqueue(Id,Score,From,S);
        false -> {reply,{error,unknown_catalog_track},S}
    end;
handle_call(_,_,S) -> {reply,{error,bad_request},S}.

handle_cast({scores,M},S) ->
    C=maps:map(fun(Id,E) ->
        Score=maps:get(Id,M,?FLOOR),
        case is_integer(Score) andalso Score =/= maps:get(score,E) of
            true -> E1=E#{score=>Score}, ok=dets:insert(?DB,{{cache,Id},E1}), E1;
            false -> E
        end
    end,S#st.cache),
    {noreply,S#st{cache=C}};
handle_cast(_,S) -> {noreply,S}.

enqueue(Id,Score,From,S=#st{active=#{id:=Id,from:=Callers}=A}) ->
    {noreply,S#st{active=A#{from=>[From|Callers],score=>Score}}};
enqueue(Id,Score,From,S) ->
    case lists:keytake(Id,1,S#st.waiting) of
        {value,{Id,_,Callers},Rest} ->
            {noreply,S#st{waiting=[{Id,Score,[From|Callers]}|Rest]}};
        false when length(S#st.waiting)<16 ->
            self() ! dispatch, {noreply,S#st{waiting=S#st.waiting++[{Id,Score,[From]}]}};
        false -> {reply,{error,fetch_queue_full},S}
    end.

handle_info(crawl,S=#st{crawling=true,pages=[_|_]}) when not is_map_key(crawl,S#st.jobs) ->
    Now=erlang:monotonic_time(millisecond),
    Ready=[U || U<-S#st.pages, maps:get(U,S#st.retry_at,Now)=<Now],
    case Ready of
        [URL|_] ->
            P=S#st.provider,
            {noreply,worker(crawl,fun()->{URL,P:catalog_page(URL)} end,S)};
        [] ->
            Delay=lists:min([maps:get(U,S#st.retry_at)-Now || U<-S#st.pages]),
            later(crawl,max(1,Delay)), {noreply,S}
    end;
handle_info(publish,S) when not is_map_key(publish,S#st.jobs) ->
    Now=erlang:monotonic_time(millisecond),
    case {ets:first(S#st.dirty),maps:get(publish,S#st.retry_at,Now)} of
        {'$end_of_table',_} -> {noreply,S};
        {_,T} when T>Now -> {noreply,S};
        {Id,_} ->
            [{{release,Id},R,dirty}]=dets:lookup(?DB,{release,Id}),
            IP=S#st.ipfs, O=S#st.opts,
            F=fun()->case IP:put_metadata(R,O) of
                {ok,Cid}->case IP:catalog_root(O) of
                    {ok,Root}->{ok,Id,revision(R),Cid,Root}; E->E end;
                E->E end end,
            {noreply,worker(publish,F,S)}
    end;
handle_info(disk_check,S=#st{min_free=0}) -> {noreply,S};
handle_info(disk_check,S) ->
    Dir=disk_path(S#st.dir),
    {noreply,worker(disk_check,fun()->erm_dj_disk:available(Dir) end,S)};
handle_info(dispatch,S) -> {noreply,dispatch(S)};
handle_info({job,K,Pid,Result},S) ->
    case maps:get(K,S#st.jobs,undefined) of
        {Pid,Mon} ->
            erlang:demonitor(Mon,[flush]),
            {noreply,finished(K,Result,S#st{jobs=maps:remove(K,S#st.jobs)})};
        _ -> {noreply,S}
    end;
handle_info({'DOWN',Mon,process,Pid,Why},S) ->
    case [K || {K,{P,M}}<-maps:to_list(S#st.jobs),{P,M}=:={Pid,Mon}] of
        [K] -> {noreply,finished(K,{error,{worker_down,Why}},S#st{jobs=maps:remove(K,S#st.jobs)})};
        [] -> {noreply,S}
    end;
handle_info(_,S) -> {noreply,S}.

worker(K,F,S) when not is_map_key(K,S#st.jobs) ->
    Parent=self(),
    {Pid,Mon}=spawn_opt(fun()->
        R=try F() catch Class:Why->{error,{worker_failed,Class,Why}} end,
        Parent!{job,K,self(),R}
    end,[link,monitor]),
    S#st{jobs=(S#st.jobs)#{K=>{Pid,Mon}}};
worker(_,_,S) -> S.

finished(crawl,{URL,{ok,#{releases:=Rs,next:=Next,skipped:=Skipped}}},S) ->
    Tail=lists:delete(URL,S#st.pages),
    S1=lists:foldl(fun index_release/2,S,Rs),
    %% Style seeds give the first pass breadth. The main listing covers every
    %% style and is the only branch that needs deep pagination.
    More=case Next of
        none -> [];
        URL -> [];
        N when is_binary(N) ->
            case {maps:get(metadata_scope,S#st.opts,all), binary:match(URL,<<"/style/">>)} of
                {all,nomatch}->[N]; _->[] end
    end,
    S2=save_cursor(S1#st{pages=Tail++More,pages_done=S1#st.pages_done+1,
                         skipped=S1#st.skipped+Skipped,retry_at=maps:remove(URL,S1#st.retry_at)}),
    self() ! publish, self() ! dispatch, later(crawl,positive(page_interval_ms,S#st.opts,3000)), clear_error(crawl,S2);
finished(publish,{ok,Id,V,Cid,Root},S) ->
    case dets:lookup(?DB,{release,Id}) of
        [{{release,Id},R,dirty}] ->
            case revision(R)=:=V of
                true -> ok=dets:insert(?DB,{{release,Id},R,Cid}), ets:delete(S#st.dirty,Id);
                false -> ok
            end;
        _ -> ok
    end,
    save({catalog_cid,Root}), self() ! publish, clear_error(publish,S#st{cid=Root});
finished(crawl,{URL,{error,Why}},S) ->
    %% One unavailable style must not hold the main archive cursor hostage.
    Until=erlang:monotonic_time(millisecond)+retry_ms(S),
    S1=S#st{retry_at=(S#st.retry_at)#{URL=>Until}},
    later(crawl,positive(page_interval_ms,S#st.opts,3000)), record_error(crawl,{URL,Why},S1);
finished(K,{error,Why},S) when K=:=crawl; K=:=publish ->
    Delay=retry_ms(S), Until=erlang:monotonic_time(millisecond)+Delay,
    later(K,Delay), record_error(K,Why,S#st{retry_at=(S#st.retry_at)#{K=>Until}});
finished(disk_check,{ok,Free},S) ->
    later(disk_check,60000),
    handle_disk_sample(Free,S#st{available=Free});
finished(disk_check,{error,Why},S) ->
    later(disk_check,60000), record_error(disk,Why,S#st{available=undefined});
finished(verify,ok,S=#st{active=#{id:=Id}}) ->
    E=maps:get(Id,S#st.cache),
    case current(S) of
        true -> E1=E#{last_used=>erlang:system_time(microsecond),score=>active_score(S)},
                save({{cache,Id},E1}),
                reply_ready(maps:get(track,E),S#st{cache=(S#st.cache)#{Id=>E1}});
        false -> finish_audio({error,metadata_changed},S)
    end;
finished(verify,_,S=#st{active=#{id:=Id}}) ->
    %% A corrupt file stays protected until its queue releases it. A later
    %% idle cleanup removes the broken copy before the next acquisition.
    Entry=(maps:get(Id,S#st.cache))#{version=>invalid},
    save({{cache,Id},Entry}), retry_cached(S#st{cache=(S#st.cache)#{Id=>Entry}});
finished(download,{ok,Bin,Free},S) when is_binary(Bin),byte_size(Bin)>0 ->
    case current(S) of true->admit(Bin,Free,S#st{available=Free}); false->finish_audio({error,metadata_changed},S) end;
finished(commit,{ok,T,Charge},S=#st{active=#{id:=Id,descriptor:=D}}) ->
    case current(S) of
        true ->
            C=forget(S#st.journal,S#st.cache),
            Entry=#{track=>T,version=>revision(D),score=>active_score(S),bytes=>Charge,
                    last_used=>erlang:system_time(microsecond)},
            ok=dets:insert(?DB,{{cache,Id},Entry}), save({journal,[]}),
            reply_ready(T,S#st{cache=C#{Id=>Entry},journal=[]});
        false -> finish_audio({error,metadata_changed},S)
    end;
finished(clean,ok,S) ->
    C=forget(S#st.journal,S#st.cache), save({journal,[]}),
    self() ! dispatch, clear_error(clean,S#st{cache=C,journal=[]});
finished(clean,{error,Why},S) ->
    %% Waiting callers can retry when the local Kubo daemon recovers.
    lists:foreach(fun({_,_,Fs})->reply_all(Fs,{error,{cleanup_pending,Why}}) end,S#st.waiting),
    later(dispatch,retry_ms(S)), record_error(clean,Why,S#st{waiting=[]});
finished(_, {error,Why},S) -> finish_audio({error,Why},S);
finished(K,_,S) when K=:=crawl; K=:=publish ->
    later(K,retry_ms(S)), record_error(K,invalid_backend_reply,S);
finished(clean,_,S) -> finished(clean,{error,invalid_backend_reply},S);
finished(_,_,S) -> finish_audio({error,invalid_backend_reply},S).

index_release(R=#{id:=Id,tracks:=Ts},S) ->
    case dets:lookup(?DB,{release,Id}) of
        [{{release,Id},R,_}] -> S;
        Old ->
            {OldN,Delta}=case Old of
                [] -> {0,1};
                [{{release,Id},Previous,_}] ->
                    OldTs=maps:get(tracks,Previous),
                    lists:foreach(fun(T)->ets:delete(S#st.tracks,maps:get(id,T)) end,OldTs),
                    {length(OldTs),0}
            end,
            ok=dets:insert(?DB,{{release,Id},R,dirty}),
            ets:insert(S#st.dirty,{Id}), insert_tracks(R,S),
            S#st{releases=S#st.releases+Delta,indexed=S#st.indexed+length(Ts)-OldN}
    end.
save_cursor(S) -> save({cursor,S#st.pages,S#st.pages_done,S#st.skipped}), S.
save(Row) -> ok=dets:insert(?DB,Row), ok=dets:sync(?DB).
revision(D) -> crypto:hash(sha256,term_to_binary(D,[deterministic])).
total(C) -> maps:fold(fun(_,E,N)->N+maps:get(bytes,E) end,0,C).
crawl_state(#st{pages=[]}) -> complete;
crawl_state(#st{crawling=false}) -> paused;
crawl_state(_) -> indexing.
later(M,Ms) -> erlang:send_after(Ms,self(),M).
retry_ms(S) -> positive(retry_ms,S#st.opts,60000).
record_error(K,Why,S) -> S#st{last=(S#st.last)#{K=>Why}}.
clear_error(K,S) -> S#st{last=maps:remove(K,S#st.last)}.

dispatch(S=#st{active=A}) when A=/=undefined -> S;
dispatch(S) when is_map_key(clean,S#st.jobs) -> S;
dispatch(S=#st{journal=[_|_]=Ids}) ->
    Dir=S#st.dir,O=S#st.opts,M=S#st.media,IP=S#st.ipfs,
    worker(clean,fun()->remove_all(Ids,Dir,O,M,IP) end,S);
dispatch(S) ->
    %% Revoke stale/withdrawn audio as soon as its current queue releases it.
    Protected = locks(S),
    Stale = maps:fold(fun(Id,#{version:=Version},Acc) ->
        case maps:is_key(Id,Protected) orelse cached_revision(Id,Version,S) of
            true -> Acc; false -> [Id|Acc]
        end
    end,[],S#st.cache),
    case Stale of
        [] -> enforce_quota(S);
        Ids -> dispatch(journal(Ids,S))
    end.

cached_revision(Id,Version,S) ->
    case ets:lookup(S#st.tracks,Id) of
        [{Id,D}] -> revision(D)=:=Version;
        [] -> false
    end.

%% Only idle samples can initiate free-space maintenance. Admission always
%% measures the filesystem again, including while an album download was running.
handle_disk_sample(Free,S=#st{active=undefined,journal=[],min_free=Min}) when Free<Min ->
    case erm_dj_disk:pressure_plan(S#st.cache,locks(S),0,infinity,Min,Free) of
        {ok,[]} -> S;
        {ok,Ids} -> dispatch(journal(Ids,clear_error(disk,S)));
        {error,_} -> trim_available(record_error(disk,insufficient_reclaimable_space,S))
    end;
handle_disk_sample(_Free,S) -> clear_error(disk,S).

enforce_quota(S) ->
    case total(S#st.cache)>S#st.quota of
        true ->
            case plan(S#st.cache,0,infinity,S) of
                {ok,Ids} when Ids=/=[] -> dispatch(journal(Ids,S));
                _ -> trim_available(record_error(quota,protected_cache_exceeds_quota,S))
            end;
        false -> next_request(clear_error(quota,S))
    end.

%% A reduced budget may be impossible to meet while a large track plays.
%% Still release the unreserved files and report any remaining pressure.
trim_available(S) ->
    case maps:keys(maps:without(maps:keys(locks(S)),S#st.cache)) of
        [] -> next_request(S);
        Ids -> dispatch(journal(Ids,S))
    end.

next_request(S=#st{waiting=[]}) -> S;
next_request(S=#st{waiting=[{Id,Score,From}|More]}) ->
    S1=S#st{waiting=More,active=#{id=>Id,score=>Score,from=>From}},
    case ets:lookup(S#st.tracks,Id) of
        [] -> finish_audio({error,metadata_changed},S1);
        [{Id,D}] ->
            S2=S1#st{active=(S1#st.active)#{descriptor=>D}},
            case maps:find(Id,S#st.cache) of
                {ok,#{version:=V,track:=T}} ->
                    case V=:=revision(D) of
                        true -> M=S#st.media, worker(verify,fun()->M:verify_track(T) end,S2);
                        false -> retry_cached(S2)
                    end;
                error -> download(S2)
            end
    end.
retry_cached(S=#st{active=#{id:=Id}}) ->
    case maps:is_key(Id,locks(S)) of
        true -> finish_audio({error,protected_cache_changed},S);
        false -> download(S)
    end.

download(S=#st{active=#{id:=Id,descriptor:=D}}) ->
    M=S#st.media,O=S#st.opts,
    %% Avoid fetching an album if even the smallest admissible track cannot
    %% fit. A second check admits the measured size against the latest queue.
    Locked=locks(S), Score=active_score(S),
    Fixed=maps:fold(fun(I,E,N) ->
        case I=/=Id andalso (maps:is_key(I,Locked) orelse maps:get(score,E)>Score) of
            true->N+maps:get(bytes,E); false->N
        end
    end,0,S#st.cache),
    Limit=audio_limit(max(0,S#st.quota-Fixed),min(positive(max_audio_bytes,O,64 bsl 20),128 bsl 20)),
    case Limit>0 of
        true ->
            Headroom=S#st.min_free, Dir=S#st.dir,
            worker(download,fun()->
                case M:fetch_track(D,O,Limit) of
                    {ok,Bin} -> case free_bytes(Headroom,Dir) of
                        {ok,Free} -> {ok,Bin,Free}; E -> E end;
                    E -> E
                end
            end,S);
        false -> finish_audio({error,quota_exceeded},S)
    end.

audio_limit(Budget,Max) -> audio_limit(Budget,0,Max).
audio_limit(_,Low,Low) -> Low;
audio_limit(Budget,Low,High) ->
    Mid=(Low+High+1) div 2,
    case erm_dj_ipfs:charge(Mid)=<Budget of
        true->audio_limit(Budget,Mid,High);
        false->audio_limit(Budget,Low,Mid-1)
    end.

free_bytes(0,_) -> {ok,undefined};
free_bytes(_,Dir) -> erm_dj_disk:available(disk_path(Dir)).
disk_path(Dir) -> filename:join(Dir,"ecdj-tracks-v1").

admit(Bin,Free,S=#st{active=#{id:=Id,descriptor:=D}}) ->
    Charge=erm_dj_ipfs:charge(byte_size(Bin)),
    C=maps:remove(Id,S#st.cache), Score=active_score(S),
    case admission_plan(Id,C,Charge,Score,S) of
        {ok,QuotaVictims} ->
            Old=case maps:is_key(Id,S#st.cache) of true->[Id]; false->[] end,
            Victims=Old++QuotaVictims,
            case pressure(C,Victims,Charge,Free,S) of
                {ok,Extra} -> commit_audio(D,Bin,Charge,Victims++Extra,S);
                E -> finish_audio(E,S)
            end;
        E -> finish_audio(E,S)
    end.

admission_plan(Id,C,Charge,Score,S) ->
    %% Locks can change during a download. Replacing an active copy must
    %% satisfy the same last-moment protection check as evicting another ID.
    case maps:is_key(Id,S#st.cache) andalso maps:is_key(Id,locks(S)) of
        true -> {error,protected_cache_changed};
        false -> plan(C,Charge,Score,S)
    end.

pressure(_,_,_,_,#st{min_free=0}) -> {ok,[]};
pressure(C,Victims,Charge,Free,S) ->
    %% Kubo blocks may remain allocated until its next GC. Only the local
    %% playback copies are credited as immediate reclaimable filesystem bytes.
    Reclaimed=lists:sum([maps:get(bytes,maps:get(track,maps:get(I,S#st.cache))) || I<-Victims]),
    erm_dj_disk:pressure_plan(maps:without(Victims,C),locks(S),Charge,active_score(S),
                              S#st.min_free,Free+Reclaimed).

commit_audio(D,Bin,Charge,Victims,S) ->
    Id=maps:get(id,D), S1=journal(lists:usort([Id|Victims]),S),
    Dir=S#st.dir,O=S#st.opts,M=S#st.media,IP=S#st.ipfs, Min=S#st.min_free,
    F=fun()->
        case remove_all(Victims,Dir,O,M,IP) of
            ok -> case free_bytes(Min,Dir) of
                {ok,Free} when Min=:=0; Free>=Min+Charge ->
                    case M:store_track(D,Bin,Dir,O) of
                        {ok,T} -> case IP:put_track(T,O) of
                            {ok,Cid}->{ok,T#{ipfs_cid=>Cid,path=>unicode:characters_to_binary(maps:get(local_path,T))},Charge};
                            E->E end;
                        E->E end;
                {ok,_} -> {error,insufficient_free_space};
                E -> E
            end;
            E -> E
        end
    end,
    worker(commit,F,S1).
plan(C,Bytes,Score,S) ->
    erm_dj_ipfs:plan(C,locks(S),Bytes,Score,S#st.quota).
locks(S) ->
    maps:from_keys(lists:append(maps:values(S#st.protected)) ++ [I || {I,_,_}<-S#st.waiting],true).
journal(Ids,S) -> save({journal,Ids}), S#st{journal=Ids}.
remove_all([],_,_,_,_) -> ok;
remove_all([Id|More],Dir,O,M,IP) ->
    case M:remove_track(Dir,Id) of
        ok -> case IP:drop_track(Id,O) of
            ok -> remove_all(More,Dir,O,M,IP); E -> E end;
        E -> E
    end.
forget(Ids,C) ->
    lists:foldl(fun(I,A)->ok=dets:delete(?DB,{cache,I}), maps:remove(I,A) end,C,Ids).
active_score(S) -> maps:get(score,S#st.active).
current(#st{active=#{id:=Id,descriptor:=D},tracks=Tracks}) -> ets:lookup(Tracks,Id)=:=[{Id,D}].
reply_ready(T,S) -> finish_audio({ok,T},clear_error(audio,S)).
finish_audio(R,S) ->
    reply_all(maps:get(from,S#st.active),R), self() ! dispatch,
    S1=S#st{active=undefined},
    case R of {error,Why}->record_error(audio,Why,S1); _->S1 end.
reply_all(Fs,R) -> lists:foreach(fun(F)->gen_server:reply(F,R) end,Fs).
terminate(_,S) ->
    maps:foreach(fun(_,{P,_})->exit(P,kill) end,S#st.jobs), dets:close(?DB).
