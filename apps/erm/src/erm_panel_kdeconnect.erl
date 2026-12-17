%% One asynchronous session-bus client for all ERM docks. kdeconnectd owns
%% discovery, trust, the clipboard and file transfers. Never poll a CLI.
-module(erm_panel_kdeconnect).
-behaviour(gen_server).
-export([start_link/0, subscribe/0, status/0, action/1, action/2, empty/0, display_name/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-ifdef(TEST).
-export([snapshot/2, eligible/3]).
-endif.

-define(BUS, <<"org.freedesktop.DBus">>).
-define(SERVICE, <<"org.kde.kdeconnect">>).
-define(ROOT, <<"/modules/kdeconnect">>).
-define(DAEMON, <<"org.kde.kdeconnect.daemon">>).
-define(DEVICE, <<"org.kde.kdeconnect.device">>).
-define(PROPS, <<"org.freedesktop.DBus.Properties">>).

-record(state, {bus, owner, subscribers = #{}, view, query, dirty = false,
                picker, pairing, notice_timer}).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
subscribe() -> gen_server:call(?MODULE,subscribe).
status() -> gen_server:call(?MODULE,status).
action(Action) -> action(current,Action).
action(Version,Action) -> gen_server:cast(?MODULE,{action,Version,Action}).

empty() -> #{state=>offline,connected=>0,available=>0,devices=>[],version=>undefined}.

init([]) ->
    process_flag(trap_exit,true),
    self() ! connect,
    erlang:send_after(30000,self(),repair),
    {ok,#state{view=empty()}}.

handle_call(status,_,S) -> {reply,S#state.view,S};
handle_call(subscribe,{Pid,_},#state{subscribers=Subs,view=View}=S) ->
    Pid ! {panel_kdeconnect,View},
    case is_map_key(Pid,Subs) of
        true -> {reply,ok,S};
        false -> {reply,ok,S#state{subscribers=Subs#{Pid=>monitor(process,Pid)}}}
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_cast({action,V,Action},#state{view=#{version:=Version}}=S)
  when V=:=Version; V=:=current ->
    {noreply,perform(Action,S)};
handle_cast(_,S) -> {noreply,S}.

handle_info(connect,#state{bus=undefined}=S) ->
    case erm_panel_dbus:open_link(self()) of
        {ok,Pid} -> {noreply,S#state{bus=Pid}};
        _ -> {noreply,reconnect(S)}
    end;
handle_info({dbus_ready,Pid,_},#state{bus=Pid}=S) ->
    [bus(S,<<"AddMatch">>,<<"s">>,[Rule],ignore) || Rule <- [
        <<"type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',"
          "member='NameOwnerChanged',arg0='org.kde.kdeconnect'">>,
        <<"type='signal',sender='org.kde.kdeconnect',path='/modules/kdeconnect',"
          "interface='org.kde.kdeconnect.daemon',member='deviceListChanged'">>,
        <<"type='signal',sender='org.kde.kdeconnect',interface='org.kde.kdeconnect.device',"
          "member='nameChanged'">>]],
    lookup(S),
    {noreply,S};
handle_info(repair,S) ->
    erlang:send_after(30000,self(),repair),
    case S#state.bus of undefined -> ok; _ -> lookup(S) end,
    {noreply,S};
handle_info({dbus,Pid,#{type:=signal,sender:=?BUS,interface:=?BUS,member:=<<"NameOwnerChanged">>,
                        args:=[?SERVICE,_,New]}},#state{bus=Pid}=S) ->
    {noreply,owner(New,S)};
handle_info({dbus,Pid,#{type:=signal,sender:=Owner,interface:=I,member:=M}},
            #state{bus=Pid,owner=Owner}=S)
  when I=:=?DAEMON,M=:=<<"deviceListChanged">>; I=:=?DEVICE,M=:=<<"nameChanged">> ->
    {noreply,schedule(S)};
handle_info({dbus_reply,{Pid,Owner,Tag},Reply},#state{bus=Pid,owner=Owner}=S) ->
    {noreply,result(Tag,Reply,S)};
handle_info({timeout,Ref,refresh},#state{query=Ref}=S) ->
    {noreply,scan(S#state{query=undefined})};
handle_info({timeout,Ref,clear},#state{notice_timer=Ref,view=View}=S) ->
    {noreply,publish(maps:without([notice,alert],View),S#state{notice_timer=undefined,pairing=undefined})};
handle_info({'EXIT',Pid,_},#state{bus=Pid}=S) -> {noreply,reconnect(S)};
handle_info({'DOWN',Ref,process,_,Why},#state{picker={_,Ref,Id}}=S) ->
    Next = S#state{picker=undefined},
    case Why of
        {selected,{ok,Uri}} -> {noreply,check_send(Id,{file,Uri},Next)};
        {selected,cancelled} -> {noreply,notice(<<"Cancelled">>,Next)};
        {selected,{error,invalid_file}} -> {noreply,failure(<<"Choose a local file">>,Next)};
        _ -> {noreply,failure(<<"File chooser unavailable">>,Next)}
    end;
handle_info({'DOWN',_,process,Pid,_},#state{subscribers=Subs}=S) ->
    {noreply,S#state{subscribers=maps:remove(Pid,Subs)}};
handle_info(_,S) -> {noreply,S}.

terminate(_,S) ->
    cancel_picker(S),
    case S#state.bus of undefined -> ok; Pid -> exit(Pid,shutdown) end.

reconnect(S) ->
    erlang:send_after(5000,self(),connect),
    reset(S#state{bus=undefined}).

reset(S) ->
    cancel_picker(S),
    publish(empty(),S#state{owner=undefined,query=undefined,dirty=false,picker=undefined,pairing=undefined}).

cancel_picker(#state{picker={Pid,_,_}}) -> Pid ! cancel;
cancel_picker(_) -> ok.

%% Bind requests and responses to the unique bus owner. Losing the name
%% invalidates even a still-open file chooser and any queued row clicks.
call(#state{bus=Pid,owner=Owner},Dest,Path,I,M,Sig,Args,Tag) ->
    erm_panel_dbus:call(Pid,Dest,Path,I,M,Sig,Args,{Pid,Owner,Tag}).
bus(S,M,Sig,Args,Tag) ->
    call(S,?BUS,<<"/org/freedesktop/DBus">>,?BUS,M,Sig,Args,Tag).
daemon(S,M,Sig,Args,Tag) -> call(S,S#state.owner,?ROOT,?DAEMON,M,Sig,Args,Tag).
lookup(S) -> bus(S,<<"GetNameOwner">>,<<"s">>,[?SERVICE],owner).

owner(<<$:, _/binary>>=Who,#state{owner=Who}=S) -> schedule(S);
owner(<<$:, _/binary>>=Who,S) ->
    Next = (reset(S))#state{owner=Who},
    scan(publish((empty())#{state=>loading},Next));
owner(_,S) -> reset(S).

%% Collapse signal bursts. Publish the two filtered replies as a single view,
%% irrespective of arrival order. There is at most one pending follow-up.
schedule(#state{owner=undefined}=S) -> S;
schedule(#state{query=undefined}=S) ->
    S#state{query=erlang:start_timer(75,self(),refresh)};
schedule(#state{query=Ref}=S) when is_reference(Ref) -> S;
schedule(S) -> S#state{dirty=true}.

scan(S) ->
    Ref = make_ref(),
    daemon(S,<<"deviceNames">>,<<"bb">>,[true,false],{scan,Ref,names}),
    daemon(S,<<"devices">>,<<"bb">>,[true,true],{scan,Ref,paired}),
    S#state{query={Ref,#{}}}.

result(owner,{ok,[Who]},S) -> owner(Who,S);
result(owner,_,S) -> reset(S);
result(start,{ok,_},S) -> lookup(S),S;
result(start,_,S) -> failure(<<"Could not start KDE Connect">>,S);
result({scan,Ref,Key},Reply,#state{query={Ref,Parts}}=S) ->
    case Parts#{Key=>Reply} of
        #{names:={ok,[Names]},paired:={ok,[Paired]}} when is_map(Names),is_list(Paired) ->
            complete(snapshot(Names,Paired),S);
        #{names:=_,paired:=_} -> complete((empty())#{state=>error},S);
        More -> S#state{query={Ref,More}}
    end;
result({verify,V,Id,What},{ok,[Ids]},#state{view=#{version:=V}}=S) when is_list(Ids) ->
    case lists:member(Id,Ids) andalso eligible(Id,connected,S#state.view) of
        true -> transfer(Id,What,S);
        false -> failure(<<"Device disconnected">>,schedule(S))
    end;
result({verify,_,_,_},_,S) -> failure(<<"Could not verify device">>,schedule(S));
result(refresh,{ok,_},S) -> schedule(notice(<<"Discovery requested">>,S));
result(refresh,_,S) -> schedule(failure(<<"Refresh failed">>,S));
result({pair,Ref},{ok,_},#state{pairing={Id,Ref}}=S) ->
    call(S,S#state.owner,path(Id),?PROPS,<<"Get">>,<<"ss">>,[?DEVICE,<<"verificationKey">>],{key,Ref}),
    S;
result({pair,Ref},_,#state{pairing={_,Ref}}=S) -> failure(<<"Pairing request failed">>,S);
result({key,Ref},Reply,#state{pairing={Id,Ref}}=S) -> verification(Id,Reply,S);
result({sent,Kind},{ok,_},S) ->
    Text = case Kind of
        ping -> <<"Ping requested">>;
        clipboard -> <<"Clipboard send requested">>;
        file -> <<"File transfer requested">>
    end,
    notice(Text,S);
result({sent,_},{error,timeout},S) -> failure(<<"No reply. Check the device.">>,S);
result({sent,_},_,S) -> failure(<<"Request failed. Check device plugins.">>,S);
result(_,_,S) -> S.

complete(#{state:=State,devices:=Rows}=Data,#state{view=View,dirty=Dirty}=S) ->
    Version = case View of
        #{state:=State,devices:=Rows,version:=V} -> V;
        _ -> make_ref()
    end,
    %% A warning about a lost connection must not survive a reconnect.
    Keep = case View of
        #{version:=Version} -> [notice,alert];
        #{alert:=true} -> [];
        _ -> [notice]
    end,
    New = maps:merge(maps:with(Keep,View),Data#{version=>Version}),
    Next = reconcile(New,S#state{query=undefined,dirty=false}),
    case Dirty of true -> schedule(Next); false -> Next end.

%% Cancel an outstanding choice if trust or reachability is lost, even if
%% a peer later reappears with the same ID. Retire obsolete pairing codes.
reconcile(View,#state{picker={_,_,Id}}=S) ->
    case eligible(Id,connected,View) of
        true -> paired_view(View,S);
        false ->
            cancel_picker(S),
            failure(<<"Device disconnected">>,S#state{view=maps:remove(notice,View),picker=undefined})
    end;
reconcile(View,S) -> paired_view(View,S).

paired_view(View,#state{pairing={Id,_}}=S) ->
    case eligible(Id,available,View) of
        true -> publish(View,S);
        false -> publish(maps:remove(notice,View),S#state{pairing=undefined})
    end;
paired_view(View,S) -> publish(View,S).

snapshot(Names,Paired) ->
    Trusted = maps:from_keys(Paired,true),
    Rows = [{not maps:is_key(Id,Trusted),name(Text,Id),Id} ||
        {Id,Text} <- maps:to_list(Names), valid_id(Id), is_binary(Text)],
    Groups = maps:groups_from_list(fun({_,Name,_}) -> Name end,Rows),
    Devices = [#{id=>Id,name=>Name,duplicate=>tl(maps:get(Name,Groups))=/=[],
                 status=>case Unpaired of true -> available; false -> connected end}
               || {Unpaired,Name,Id} <- lists:sort(Rows)],
    N = length([ok || {false,_,_} <- Rows]),
    #{state=>ready,connected=>N,available=>length(Rows)-N,devices=>Devices}.

valid_id(Id) when is_binary(Id),byte_size(Id)=<128 ->
    match=:=re:run(Id,<<"^[a-zA-Z0-9_]+\\z">>,[{capture,none}]);
valid_id(_) -> false.

name(Text,Id) when byte_size(Text)=<1024 ->
    %% Device names are untrusted UTF-8. Never display bidi overrides or
    %% let a device inject a line that could look like another row.
    case unicode:characters_to_binary(Text) of
        Text ->
            Clean = re:replace(Text,"[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]"," ",
                               [unicode,global,{return,binary}]),
            case string:trim(Clean) of <<>> -> Id; Value -> Value end;
        _ -> Id
    end;
name(_,Id) -> Id.

%% Truncated and identical names get a visible ID suffix. Routing always
%% uses the full daemon ID and never a displayed label or list position.
display_name(#{name:=Name,id:=Id}=Device,Limit) ->
    case maps:get(duplicate,Device,false) orelse string:length(Name)>Limit of
        false -> Name;
        true ->
            N = min(byte_size(Id),6),
            Suffix = binary:part(Id,byte_size(Id)-N,N),
            Short = string:slice(Name,0,max(1,Limit-N-2)),
            <<Short/binary," ·"/utf8,Suffix/binary>>
    end.

eligible(Id,Status,#{state:=ready,devices:=Rows}) ->
    lists:any(fun(#{id:=I,status:=K}) -> I=:=Id andalso K=:=Status end,Rows);
eligible(_,_,_) -> false.

publish(View,#state{view=View}=S) -> S;
publish(View,#state{subscribers=Subs}=S) ->
    maps:foreach(fun(Pid,_) -> Pid ! {panel_kdeconnect,View} end,Subs),
    S#state{view=View}.

notice(Text,S) -> feedback(Text,false,S).
failure(Text,S) -> feedback(Text,true,S).
feedback(Text,Alert,#state{view=View,notice_timer=Old}=S) ->
    case Old of undefined -> ok; _ -> erlang:cancel_timer(Old) end,
    Ref = erlang:start_timer(12000,self(),clear),
    publish(View#{notice=>Text,alert=>Alert},S#state{notice_timer=Ref,pairing=undefined}).

verification(Id,{ok,[{<<"s">>,Key}]},S) when is_binary(Key),byte_size(Key)=<16 ->
    case eligible(Id,available,S#state.view) andalso
         re:run(Key,<<"^[0-9A-Fa-f ]+\\z">>,[{capture,none}])=:=match of
        true ->
            [Device] = [D || #{id:=I}=D <- maps:get(devices,S#state.view), I=:=Id],
            Name = display_name(Device,22),
            Text = <<"Compare ",Key/binary,"  ·  "/utf8,Name/binary>>,
            (notice(Text,S))#state{pairing=S#state.pairing};
        false -> S
    end;
verification(_,_,S) -> S.

perform(refresh,#state{bus=undefined}=S) -> failure(<<"Session bus unavailable">>,S);
perform(refresh,#state{owner=undefined}=S) ->
    bus(S,<<"StartServiceByName">>,<<"su">>,[?SERVICE,0],start),S;
perform(refresh,S) -> daemon(S,<<"forceOnNetworkChange">>,<<>>,[],refresh),S;
perform({file,Id,Path},S) -> perform({{file,Path},Id},S);
perform({What,Id},S) ->
    Required = case What of pair -> available; _ -> connected end,
    case eligible(Id,Required,S#state.view) of
        true -> device(What,Id,S);
        false -> S
    end;
perform(_,S) -> S.

path(Id) -> <<"/modules/kdeconnect/devices/",Id/binary>>.

device(pair,Id,S) ->
    Ref = make_ref(),
    call(S,S#state.owner,path(Id),?DEVICE,<<"requestPairing">>,<<>>,[],{pair,Ref}),
    (notice(<<"Pairing requested">>,S))#state{pairing={Id,Ref}};
device(ping,Id,S) ->
    call(S,S#state.owner,<<(path(Id))/binary,"/ping">>,<<"org.kde.kdeconnect.device.ping">>,
         <<"sendPing">>,<<>>,[],{sent,ping}),S;
device(clipboard,Id,S) -> check_send(Id,clipboard,S);
device(file,Id,S) -> pick(file,Id,S);
device({file,_}=What,Id,S) -> pick(What,Id,S);
device(_,_,S) -> S.

pick(What,Id,#state{picker=undefined,view=#{devices:=Rows}}=S) ->
    [Name] = [display_name(D,64) || #{id:=I}=D <- Rows,I=:=Id],
    {Pid,Ref} = spawn_opt(fun() ->
        Result = case What of
            file -> erm_panel_file:choose(Name);
            {file,File} -> erm_panel_file:local_uri(File)
        end,
        exit({selected,Result})
    end,[link,monitor]),
    S#state{picker={Pid,Ref,Id}};
pick(_,_,S) -> failure(<<"A file chooser is already open">>,S).

%% Recheck trust and reachability immediately before sending. In particular
%% the chooser can be open for minutes. Never queue or retry a transfer.
check_send(Id,What,S) ->
    case eligible(Id,connected,S#state.view) of
        true -> daemon(S,<<"devices">>,<<"bb">>,[true,true],{verify,maps:get(version,S#state.view),Id,What}),S;
        false -> failure(<<"Device disconnected">>,S)
    end.

transfer(Id,clipboard,S) ->
    call(S,S#state.owner,<<(path(Id))/binary,"/clipboard">>,
         <<"org.kde.kdeconnect.device.clipboard">>,<<"sendClipboard">>,<<>>,[],{sent,clipboard}),S;
transfer(Id,{file,Uri},S) ->
    call(S,S#state.owner,<<(path(Id))/binary,"/share">>,
         <<"org.kde.kdeconnect.device.share">>,<<"shareUrls">>,<<"as">>,[[Uri]],{sent,file}),S.
