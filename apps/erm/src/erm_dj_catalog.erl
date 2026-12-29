%% Metadata crawling, public IPFS publication and audio admission run independently.
%% Only the selected audio worker writes managed media. Its journal is synced
%% before changing either filesystem, so an interrupted commit can be retried.
-module(erm_dj_catalog).
-behaviour(gen_server).
-include_lib("kernel/include/file.hrl").
-export([child_spec/0, start/0, start_cached/0, start_link/0, start_link/1, index/0, pause/0, refresh/0, release/1,
         status/0, candidates/0, cached_ids/0, cached_track/1, has_track/1, authorize/1,
         acquire_stream/1, release_stream/1, prepare/2, prepare_cached/2, set_queue/1, set_queue/2, set_queue/3,
         scores/1, music_root/0, export_starter/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-define(DB, erm_dj_catalog_db).
-define(FLOOR, -(1 bsl 60)).
-record(st, {opts, provider, ipfs, media, dir, tracks, dirty, pages = [],
             releases = 0, indexed = 0, skipped = 0, pages_done = 0, cid = undefined,
             crawling = true, quota, cache = #{}, protected = #{}, reservations = #{}, journal = [], leases = #{},
             waiting = [], active = undefined, jobs = #{}, last = #{},
             retry_at = #{}, min_free, available = undefined,
             starter = #{}, starter_audio = #{}, car_export = #{state=>idle},
             last_fetch = undefined}).

child_spec() -> #{id => ?MODULE, start => {?MODULE,start_link,[]}, restart => permanent,
                  shutdown => 10000, type => worker, modules => [?MODULE]}.
%% The public entry point owns the worker under erm_sup. Inspecting status
%% does not start the crawler or depend on an open desktop window.
start() ->
    case ensure_started(normal) of
        {ok,Pid}=Started when is_pid(Pid) -> gen_server:cast(Pid,activate), Started;
        Error -> Error
    end.

%% Restore existing managed files on a cold on-demand desktop. A cached
%% request must never start an ordinary crawler or create an empty index.
start_cached() -> ensure_started(cached).
ensure_started(Mode) ->
    case startup_state() of
        #{state:=running,pid:=Pid} -> {ok,Pid};
        #{state:=not_started} ->
            case start_child(Mode) of
                {error,{already_started,Pid}} -> {ok,Pid};
                {error,already_present} when Mode=:=cached -> {error,no_cache};
                {error,already_present} ->
                    case supervisor:restart_child(erm_sup,?MODULE) of
                        {error,running} -> case whereis(?MODULE) of
                            undefined->{error,catalog_unavailable}; Pid->{ok,Pid} end;
                        R -> R
                    end;
                R -> R
            end;
        #{state:=disabled} -> {error,catalog_disabled};
        #{state:=Reason} -> {error,Reason}
    end.

start_child(normal) -> supervisor:start_child(erm_sup,child_spec());
start_child(cached) ->
    case existing_index(options()) of
        true -> supervisor:start_child(erm_sup,(child_spec())#{start=>{?MODULE,start_link,[cached]}});
        false -> {error,no_cache}
    end.

existing_index(O) ->
    Path=filename:join([data_dir(O),"ektoplazm-index","catalog.dets"]),
    case file:read_link_info(Path) of
        {ok,#file_info{type=regular,size=N}} when N>0 -> true;
        _ -> false
    end.

startup_state() ->
    DJ=application:get_env(erm,dj,#{}),
    Catalog=maps:get(catalog,DJ,#{}),
    Mode=maps:get(enabled,Catalog,on_demand),
    DM=application:get_env(erm,display_manager,#{}),
    Session=case DM of L when is_list(L)->proplists:get_value(mode,L,user);
                       M when is_map(M)->maps:get(mode,M,user); _->user end,
    Worker=whereis(?MODULE),
    State=case {Session,Worker,Mode,whereis(erm_sup)} of
        {greeter,_,_,_}->not_a_user_session;
        {session_host,_,_,_}->not_a_user_session;
        {_,Pid,_,_} when is_pid(Pid)->running;
        {_,_,false,_}->disabled;
        {_,_,_,undefined}->erm_not_started;
        {_,_,V,_} when V=:=true; V=:=on_demand->not_started;
        _->disabled
    end,
    case State of
        running -> #{state=>State,enabled=>Mode,pid=>Worker};
        _ -> #{state=>State,enabled=>Mode}
    end.

options() ->
    DJ = application:get_env(erm,dj,#{}),
    maps:merge(maps:without([catalog],DJ),maps:get(catalog,DJ,#{})).
data_dir(O) -> filename:absname(unicode:characters_to_list(maps:get(data_dir,O,default_dir()))).
start_link() -> start_link(options()).
start_link(cached) ->
    O=options(),
    case existing_index(O) andalso maps:get(enabled,O,on_demand)=/=false of
        true -> start_link(O#{'$cache_only'=>true});
        false -> ignore
    end;
start_link(Opts) -> gen_server:start_link({local,?MODULE},?MODULE,Opts,[]).
index() -> call(index).
pause() -> call(pause).
release(Id) -> call({release,Id}).
refresh() -> call(refresh).
status() ->
    case whereis(?MODULE) of
        undefined -> startup_state();
        _ -> call(status)
    end.
export_starter(Path) -> call({export_starter,Path}).
music_root() ->
    case call(backend) of {ok,Mod,Opts} -> Mod:music_root(Opts); E -> E end.
candidates() ->
    case call(candidates) of {error,catalog_disabled} -> {ok,[]}; R -> R end.
cached_ids() -> case call(cached_ids) of {ok,Ids} -> Ids; _ -> [] end.
cached_track(Id) -> call({cached_track,Id}).
%% Stream leases are ephemeral and caller-monitored. They neither replace
%% the desktop queue nor persist stale reservations across an ERM restart.
acquire_stream(#{id:=Id,sha256:=Hash,ipfs_cid:=Cid}) -> call({acquire_stream,Id,Hash,Cid});
acquire_stream(_) -> {error,invalid_catalog_track}.
release_stream(Lease) when is_reference(Lease) -> call({release_stream,Lease});
release_stream(_) -> {error,invalid_stream_lease}.
has_track(Id) -> call({has_track,Id}) =:= true.
authorize(#{id:=Id,sha256:=Hash,ipfs_cid:=Cid}) -> call({authorize,Id,Hash,Cid});
authorize(_) -> {error,invalid_catalog_track}.
%% Local reads do not queue behind an unrelated archive transfer or a
%% stranded Kubo cleanup. Hold a monitored lease during verification and
%% recheck the current descriptor before returning any playback path.
prepare_cached(Id,Score) when is_binary(Id), is_integer(Score) ->
    case call({reserve_cached,Id}) of
        {ok,Lease,T,Media} ->
            try
                case Media:verify_track(T) of
                    ok -> call({cache_hit,Lease,Score});
                    {error,_}=Error -> Error;
                    _ -> {error,invalid_backend_reply}
                end
            catch _:_ -> {error,cache_verification_failed}
            after release_stream(Lease) end;
        Error -> Error
    end;
prepare_cached(_,_) -> {error,invalid_recommendation}.

prepare(Id,Score) when is_binary(Id), is_integer(Score) ->
    gen_server:cast(?MODULE,activate),
    case prepare_cached(Id,Score) of
        {ok,_}=Hit -> Hit;
        _ ->
            %% Recheck in the serialized queue. Another caller may have
            %% finished a fetch or repair since this lookup missed.
            try gen_server:call(?MODULE,{prepare,Id,Score},infinity)
            catch exit:{noproc,_} -> {error,catalog_disabled}; exit:_ -> {error,catalog_stopped} end
    end;
prepare(_,_) -> {error,invalid_recommendation}.
set_queue(Ids) -> set_queue(session,Ids).
set_queue(Owner,Ids) -> set_queue(Owner,Ids,[]).
%% Ready audio must remain immutable while MPV or a stream is using it.
%% An incoming selection only reserves admission space: its stale/corrupt
%% cached copy can be repaired before it becomes a ready playback entry.
set_queue(Owner,Ids,Preparing) when (Owner =:= session orelse Owner =:= manual),
                          is_list(Ids), length(Ids) =< 101,
                          is_list(Preparing), length(Preparing) =< 101 ->
    case call({protect,Owner,Ids,Preparing}) of {error,catalog_disabled} -> ok; R -> R end;
set_queue(_,_,_) -> {error,invalid_queue}.
scores(M) when is_map(M) -> gen_server:cast(?MODULE,{scores,M}).
call(M) ->
    try gen_server:call(?MODULE,M,10000)
    catch exit:{noproc,_} -> {error,catalog_disabled}; exit:_ -> {error,catalog_unavailable} end.

init(O) ->
    process_flag(trap_exit,true),
    Data = data_dir(O),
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
    Root=starter_root(O),
    %% Old snapshot-only rows cannot authorize audio after an operator
    %% changes roots or disables the starter. Live rows have an untagged CID.
    case dets:lookup(?DB,starter_snapshot) of
        [{starter_snapshot,1,Root,_,_}] when Root=/=false -> ok;
        [] -> ok;
        _ -> ok=dets:delete(?DB,starter_snapshot), ok=dets:sync(?DB)
    end,
    _=dets:select_delete(?DB,[{{{release,'_'},'_',{starter,'$1','_'}},
                              [{'=/=','$1',{const,Root}}],[true]}]),
    S0 = #st{opts=Opts,starter=initial_starter(Root),min_free=Headroom,provider=P,media=maps:get(media_module,O,erm_dj_media),
             ipfs=maps:get(ipfs_module,O,erm_dj_ipfs), quota=positive(quota_bytes,O,4 bsl 30),
             dir=filename:join([Data,"audio","ektoplazm"]),
             tracks=ets:new(catalog_tracks,[set]), dirty=ets:new(catalog_dirty,[ordered_set]),
             pages=P:catalog_seeds(), crawling=maps:get(autostart,O,true)},
    S = dets:foldl(fun restore/2,S0,?DB),
    case maps:get('$cache_only',O,false) of
        true -> {ok,S};
        false -> start_jobs(), {ok,S}
    end.

start_jobs() ->
    self() ! starter, self() ! crawl, self() ! publish, self() ! disk_check, self() ! dispatch.

activate(S=#st{opts=#{'$cache_only':=true}=O}) ->
    start_jobs(), S#st{opts=maps:remove('$cache_only',O)};
activate(S) -> S.

default_dir() ->
    filename:join([os:getenv("XDG_DATA_HOME",filename:join(os:getenv("HOME","."),".local/share")),
                   "erm","ecdj"]).
positive(K,M,Default) ->
    case maps:get(K,M,Default) of N when is_integer(N),N>0 -> N; _ -> error({invalid_option,K}) end.
starter_root(O) ->
    case maps:get(starter_root,O,default) of
        default -> erm_dj_starter:root();
        false -> false;
        V when is_binary(V); is_list(V) -> unicode:characters_to_binary(V)
    end.
initial_starter(false) -> #{state=>disabled,root=>false};
initial_starter(Root) -> #{state=>pending,root=>Root,releases=>0,tracks=>0,recordings=>0}.
restore({starter_snapshot,1,Root,Stats,Refs},S=#st{starter=#{root:=Root}}) when Root=/=false ->
    S#st{starter=Stats#{root=>Root,state=>ready,loaded_from=>dets},starter_audio=Refs};
restore({{release,Id},R,{starter,_,Published}},S) -> restore({{release,Id},R,Published},S);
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
    {reply,#{state=>running,starter=>S#st.starter,car_export=>S#st.car_export,
             active_fetch=>active_fetch(S),last_fetch=>S#st.last_fetch,releases=>S#st.releases,indexed_tracks=>S#st.indexed,
             candidates=>ets:info(S#st.tracks,size),pages_done=>S#st.pages_done,
             crawl_state=>crawl_state(S),pages_pending=>length(S#st.pages),skipped=>S#st.skipped,
             pending_metadata=>ets:info(S#st.dirty,size),catalog_cid=>S#st.cid,
             cached_tracks=>map_size(S#st.cache),active_streams=>map_size(S#st.leases),charged_bytes=>total(S#st.cache),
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
handle_call({cached_track,Id},_,S) -> {reply,cached_track(Id,S),S};
handle_call({reserve_cached,Id},{Pid,_},S) ->
    case cached_track(Id,S) of
        {ok,T} when map_size(S#st.leases)<128 ->
            Mon=erlang:monitor(process,Pid),
            {reply,{ok,Mon,T,S#st.media},S#st{leases=(S#st.leases)#{Mon=>{Pid,Id}}}};
        {ok,_} -> {reply,{error,stream_unavailable},S};
        Error -> {reply,Error,S}
    end;
handle_call({cache_hit,Mon,Score},{Pid,_},S) when is_integer(Score) ->
    case maps:find(Mon,S#st.leases) of
        {ok,{Pid,Id}} ->
            case cached_track(Id,S) of
                {ok,T} ->
                    S1=touch_cached(Id,Score,S),
                    {reply,{ok,T},record_fetch(T,cache,S1)};
                Error -> {reply,Error,S}
            end;
        _ -> {reply,{error,stream_unavailable},S}
    end;
handle_call({acquire_stream,Id,Hash,Cid},{Pid,_},S) ->
    Allowed = case {ets:lookup(S#st.tracks,Id),maps:find(Id,S#st.cache)} of
        {[{Id,D}],{ok,#{track:=#{sha256:=Hash,ipfs_cid:=Cid},version:=Version}}} ->
            not lists:member(Id,S#st.journal) andalso revision(D)=:=Version;
        _ -> false
    end,
    case Allowed andalso map_size(S#st.leases)<128 of
        true ->
            Mon=erlang:monitor(process,Pid),
            {reply,{ok,Mon},S#st{leases=(S#st.leases)#{Mon=>{Pid,Id}}}};
        false -> {reply,{error,stream_unavailable},S}
    end;
handle_call({release_stream,Mon},{Pid,_},S) ->
    case maps:find(Mon,S#st.leases) of
        {ok,{Pid,_}} ->
            erlang:demonitor(Mon,[flush]), self()!dispatch,
            {reply,ok,S#st{leases=maps:remove(Mon,S#st.leases)}};
        error -> {reply,ok,S};
        _ -> {reply,{error,not_lease_owner},S}
    end;
handle_call(backend,_,S) -> {reply,{ok,S#st.ipfs,S#st.opts},S};
handle_call({export_starter,_},_,S=#st{starter=#{root:=false}}) -> {reply,{error,starter_disabled},S};
handle_call({export_starter,_},_,S) when is_map_key(car_export,S#st.jobs) -> {reply,{error,busy},S};
handle_call({export_starter,Path},_,S) when is_binary(Path); is_list(Path) ->
    {reply,ok,car_export(Path,S)};
handle_call(pause,_,S) -> {reply,ok,S#st{crawling=false}};
handle_call({release,Id},_,S) ->
    case dets:lookup(?DB,{release,Id}) of
        [{{release,Id},R,Tag}] -> {reply,{ok,R#{metadata_cid=>published(Tag)}},S};
        [] -> {reply,{error,unknown_release},S}
    end;
handle_call(index,_,S) -> self() ! crawl, {reply,ok,activate(S#st{crawling=true})};
handle_call(refresh,From,S=#st{opts=#{'$cache_only':=true}}) -> handle_call(refresh,From,activate(S));
handle_call(refresh,_,S=#st{pages=[]}) ->
    P=S#st.provider,
    S1=save_cursor(S#st{pages=P:catalog_seeds(),pages_done=0,skipped=0,crawling=true}),
    self() ! crawl, {reply,ok,S1};
handle_call(refresh,_,S) -> {reply,{error,crawl_in_progress},S};
handle_call(candidates,_,S) ->
    %% Residency is only a ranking hint. Never hand out a path here. prepare/2
    %% still verifies the selected manifest and file before releasing a track.
    Rows=ets:foldl(fun({Id,T},Acc) ->
        M=maps:with([id,title,artist,album,tags,bpm,release_id,track_number,source_url,license,media_kind],T),
        Row=M#{source=>ektoplazm_catalog},
        case cached_descriptor(Id,T,S) of
            true -> [Row#{cached=>true}|Acc];
            false -> [Row|Acc]
        end
    end,[],S#st.tracks),
    {reply,{ok,Rows},S};
handle_call({has_track,Id},_,S) -> {reply,ets:member(S#st.tracks,Id),S};
handle_call({protect,Owner,Ids,Preparing},_,S) ->
    M=(S#st.protected)#{Owner=>queue_ids(Ids,S)},
    Reservations=(S#st.reservations)#{Owner=>queue_ids(Preparing,S)},
    case M =:= S#st.protected of
        false -> save({protected,M});
        true -> ok
    end,
    case M =/= S#st.protected orelse Reservations =/= S#st.reservations of
        true -> self() ! dispatch;
        false -> ok
    end,
    {reply,ok,S#st{protected=M,reservations=Reservations}};
handle_call({prepare,Id,Score},From,S) ->
    case ets:member(S#st.tracks,Id) of
        true -> enqueue(Id,Score,From,activate(S));
        false -> {reply,{error,unknown_catalog_track},S}
    end;
handle_call(_,_,S) -> {reply,{error,bad_request},S}.

queue_ids(Ids,S) ->
    lists:usort([I || I<-Ids, is_binary(I),
                     ets:member(S#st.tracks,I) orelse maps:is_key(I,S#st.cache)]).

handle_cast(activate,S) -> {noreply,activate(S)};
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
    {noreply,S#st{active=A#{from=>watch_caller(From,Callers),score=>Score}}};
enqueue(Id,Score,From,S) ->
    case lists:keytake(Id,1,S#st.waiting) of
        {value,{Id,_,Callers},Rest} ->
            {noreply,S#st{waiting=[{Id,Score,watch_caller(From,Callers)}|Rest]}};
        false when length(S#st.waiting)<16 ->
            self() ! dispatch,
            {noreply,S#st{waiting=S#st.waiting++[{Id,Score,watch_caller(From,#{})}]}};
        false -> {reply,{error,fetch_queue_full},S}
    end.

watch_caller({Pid,_}=From,Callers) ->
    Callers#{erlang:monitor(process,Pid)=>From}.

caller_down(Mon,S=#st{leases=Leases}) when is_map_key(Mon,Leases) ->
    self()!dispatch,
    S#st{leases=maps:remove(Mon,Leases)};
caller_down(Mon,S=#st{active=#{from:=Callers}=A}) when is_map_key(Mon,Callers) ->
    Remaining=maps:remove(Mon,Callers),
    S1=S#st{active=A#{from=>Remaining}},
    %% An abandoned download/verification only owns memory. Once a journalled
    %% commit starts it must finish even if the DJ has moved on to another mix.
    case {map_size(Remaining),maps:to_list(maps:with([download,verify],S#st.jobs))} of
        {0,[{K,{Pid,WorkerMon}}]} ->
            exit(Pid,kill), erlang:demonitor(WorkerMon,[flush]), self() ! dispatch,
            S1#st{active=undefined,jobs=maps:remove(K,S#st.jobs)};
        _ -> S1
    end;
caller_down(Mon,S) ->
    Waiting=lists:filtermap(fun({Id,Score,Callers}) ->
        Remaining=maps:remove(Mon,Callers),
        case map_size(Remaining) of
            0 -> false;
            _ -> {true,{Id,Score,Remaining}}
        end
    end,S#st.waiting),
    S#st{waiting=Waiting}.

%% Queue updates and lease releases send dispatch even in a cached session.
%% Keep recovery, eviction and publication dormant until explicit activation.
handle_info(M,S=#st{opts=#{'$cache_only':=true}})
  when M=:=dispatch; M=:=disk_check; M=:=starter; M=:=crawl; M=:=publish; M=:=configured_car ->
    {noreply,S};
handle_info({audio_progress,Pid,_,done}, S=#st{jobs=#{download:={Pid,_}},active=A}) ->
    {noreply,S#st{active=maps:remove(transfer,A)}};
handle_info({audio_progress,Pid,Kind,{N,Total}}, S=#st{jobs=#{download:={Pid,_}},active=A})
  when (Kind=:=archive orelse Kind=:=preview), is_integer(N), N>=0,
       (Total=:=undefined orelse (is_integer(Total) andalso Total>=0)) ->
    {noreply,S#st{active=A#{transfer=>#{kind=>Kind,bytes=>N,total_bytes=>Total}}}};
handle_info({car_progress,Pid,Bytes},S=#st{jobs=#{car_export:={Pid,_}}}) when is_integer(Bytes),Bytes>=0 ->
    {noreply,S#st{car_export=(S#st.car_export)#{bytes=>Bytes}}};
handle_info(configured_car,S) -> {noreply,configured_car(S)};
handle_info(starter,S=#st{starter=#{state:=ready}}) ->
    {noreply,configured_car(S)};
handle_info(starter,S=#st{starter=#{state:=Phase,root:=Root}})
  when Phase=:=pending; Phase=:=retrying ->
    Mod=maps:get(starter_module,S#st.opts,erm_dj_starter), Parent=self(),
    Progress=fun(M) -> Parent!{starter_progress,self(),M}, ok end,
    Opts=(S#st.opts)#{starter_root=>Root,starter_progress=>Progress},
    {noreply,worker(starter,fun()->Mod:load(Root,Opts) end,
                    S#st{starter=(initial_starter(Root))#{state=>loading}})};
handle_info({starter_progress,Pid,M},S=#st{jobs=#{starter:={Pid,_}}}) when is_map(M) ->
    Info=maps:with([pin,releases,total_releases,tracks,recordings],M),
    {noreply,S#st{starter=maps:merge(S#st.starter,Info)}};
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
            [{{release,Id},R,Tag}]=dets:lookup(?DB,{release,Id}),
            dirty=published(Tag),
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
        [] -> {noreply,caller_down(Mon,S)}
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

configured_car(S) ->
    case maps:get(starter_car_path,S#st.opts,undefined) of
        undefined -> S;
        Path when is_map_key(car_export,S#st.jobs) ->
            case maps:get(path,S#st.car_export) of
                Path -> ok;
                _ -> later(configured_car,1000)
            end,
            S;
        Path -> car_export(Path,S)
    end.
car_export(Path,S) ->
    #{root:=Root}=S#st.starter, Parent=self(),
    Progress=fun(Bytes) -> Parent!{car_progress,self(),Bytes}, ok end,
    O=(S#st.opts)#{car_progress=>Progress},
    worker(car_export,fun()->erm_dj_car:ensure(Root,Path,O) end,
           S#st{car_export=#{state=>exporting,root=>Root,path=>Path,bytes=>0}}).

finished(starter,{ok,#{releases:=Rs,audio:=Refs}=Loaded},S) ->
    #{root:=Root}=S#st.starter,
    S1=lists:foldl(fun(R,A)->add_starter_release(R,Root,A) end,S,Rs),
    Info=maps:merge(maps:with([pin],Loaded),#{root=>Root,state=>ready,loaded_from=>ipfs,releases=>length(Rs),
                    total_releases=>length(Rs),tracks=>lists:sum([length(maps:get(tracks,R)) || R<-Rs]),
                    recordings=>map_size(Refs)}),
    %% The durable completion marker follows all release writes. Replaying
    %% after interruption is harmless and never overwrites newer site data.
    ok=dets:sync(?DB), save({starter_snapshot,1,Root,Info,Refs}),
    self() ! publish, self() ! dispatch,
    configured_car(clear_error(starter,S1#st{starter=Info,starter_audio=Refs}));
finished(starter,{error,Why},S) ->
    Delay=retry_ms(S), later(starter,Delay),
    St=(S#st.starter)#{state=>retrying,error=>Why,retry_ms=>Delay},
    record_error(starter,Why,S#st{starter=St});
finished(starter,_,S) -> finished(starter,{error,invalid_snapshot},S);
finished(car_export,{ok,Info},S) -> clear_error(car_export,S#st{car_export=Info#{state=>ready}});
finished(car_export,{error,R},S) ->
    record_error(car_export,R,S#st{car_export=(S#st.car_export)#{state=>error,error=>R}});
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
        [{{release,Id},R,Tag}] ->
            case revision(R)=:=V andalso published(Tag)=:=dirty of
                true -> ok=dets:insert(?DB,{{release,Id},R,set_published(Tag,Cid)}), ets:delete(S#st.dirty,Id);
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
        true -> S1=touch_cached(Id,active_score(S),S),
                reply_ready(maps:get(track,E),S1#st{active=(S#st.active)#{audio_source=>cache}});
        false -> finish_audio({error,metadata_changed},S)
    end;
finished(verify,_,S=#st{active=#{id:=Id}}) ->
    %% Never replace a copy already handed to a player/stream. A reservation
    %% for an incoming selection can repair its copy within this acquisition.
    Entry=(maps:get(Id,S#st.cache))#{version=>invalid},
    save({{cache,Id},Entry}), retry_cached(S#st{cache=(S#st.cache)#{Id=>Entry}});
finished(download,{ok,Bin,Free,Source},S) when is_binary(Bin),byte_size(Bin)>0 ->
    case current(S) of
        true -> admit(Bin,Free,S#st{available=Free,active=(S#st.active)#{audio_source=>Source}});
        false -> finish_audio({error,metadata_changed},S)
    end;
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

published({starter,_,Value}) -> Value;
published(Value) -> Value.
set_published({starter,Root,_},V) -> {starter,Root,V};
set_published(_,V) -> V.

add_starter_release(R=#{id:=Id,tracks:=Ts},Root,S) ->
    case dets:member(?DB,{release,Id}) of
        true -> S;
        false ->
            ok=dets:insert(?DB,{{release,Id},R,{starter,Root,dirty}}),
            ets:insert(S#st.dirty,{Id}), insert_tracks(R,S),
            S#st{releases=S#st.releases+1,indexed=S#st.indexed+length(Ts)}
    end.
index_release(R=#{id:=Id,tracks:=Ts},S) ->
    case dets:lookup(?DB,{release,Id}) of
        [{{release,Id},R,{starter,_,Value}}] ->
            ok=dets:insert(?DB,{{release,Id},R,Value}), S;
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
crawl_state(#st{opts=#{'$cache_only':=true}}) -> cache_only;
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

cached_track(Id,S) ->
    case {ets:lookup(S#st.tracks,Id),maps:find(Id,S#st.cache)} of
        {[{Id,D}],{ok,#{track:=T}}} ->
            case cached_descriptor(Id,D,S) of
                true -> {ok,T}; false -> {error,metadata_changed}
            end;
        _ -> {error,not_cached}
    end.

touch_cached(Id,Score,S) ->
    E=maps:get(Id,S#st.cache),
    E1=E#{last_used=>erlang:system_time(microsecond),score=>Score},
    save({{cache,Id},E1}),
    S#st{cache=(S#st.cache)#{Id=>E1}}.

cached_descriptor(Id,T,S) ->
    case maps:find(Id,S#st.cache) of
        {ok,#{version:=V}} -> not lists:member(Id,S#st.journal) andalso V=:=revision(T);
        error -> false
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
    case maps:is_key(Id,playback_locks(S)) of
        true -> finish_audio({error,protected_cache_changed},S);
        false -> download(S)
    end.

active_fetch(#st{active=#{transfer:=Transfer},jobs=#{download:=_}}) -> Transfer;
active_fetch(_) -> undefined.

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
            Ref=maps:get(Id,S#st.starter_audio,undefined),Root=maps:get(root,S#st.starter),
            Catalog=self(),
            worker(download,fun()->
                Worker=self(),
                Kind=case maps:get(media_kind,D) of full->archive; preview->preview end,
                Notify=fun(Event)->Catalog!{audio_progress,Worker,Kind,Event} end,
                case fetch_audio(Ref,D,Limit,O#{starter_root=>Root,http_progress=>Notify},M) of
                    {ok,Bin,Source} -> case free_bytes(Headroom,Dir) of
                        {ok,Free} -> {ok,Bin,Free,Source}; E -> E end;
                    E -> E
                end
            end,S);
        false -> finish_audio({error,quota_exceeded},S)
    end.

fetch_audio(undefined,D,Limit,O,M) ->
    case M:fetch_track(D,O,Limit) of {ok,Bin}->{ok,Bin,ektoplazm}; E->E end;
fetch_audio(Ref,D,Limit,O,M) ->
    Starter=maps:get(starter_module,O,erm_dj_starter),
    case Starter:audio(D,Ref,Limit,O) of
        {ok,Bin} when byte_size(Bin)=<Limit -> {ok,Bin,starter_ipfs};
        {ok,_} -> {error,quota_exceeded};
        {error,starter_audio_too_large} -> {error,quota_exceeded};
        {error,_} -> fetch_audio(undefined,D,Limit,O,M)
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
    case maps:is_key(Id,S#st.cache) andalso maps:is_key(Id,playback_locks(S)) of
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
    maps:merge(playback_locks(S),
        maps:from_keys(lists:append(maps:values(S#st.reservations)) ++
                       [I || {I,_,_}<-S#st.waiting],true)).
playback_locks(S) ->
    maps:from_keys(lists:append(maps:values(S#st.protected)) ++
                  [I || {_,I}<-maps:values(S#st.leases)],true).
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
record_fetch(T,Source,S) ->
    Last=(maps:with([id,title,ipfs_cid,bytes],T))#{source=>Source},
    clear_error(audio,S#st{last_fetch=Last}).
reply_ready(T,S) ->
    finish_audio({ok,T},record_fetch(T,maps:get(audio_source,S#st.active),S)).
finish_audio(R,S) ->
    reply_all(maps:get(from,S#st.active),R), self() ! dispatch,
    S1=S#st{active=undefined},
    case R of {error,Why}->record_error(audio,Why,S1); _->S1 end.
reply_all(Callers,R) ->
    maps:foreach(fun(Mon,From) ->
        erlang:demonitor(Mon,[flush]), gen_server:reply(From,R)
    end,Callers).
terminate(_,S) ->
    maps:foreach(fun(_,{P,_})->exit(P,kill) end,S#st.jobs), dets:close(?DB).
