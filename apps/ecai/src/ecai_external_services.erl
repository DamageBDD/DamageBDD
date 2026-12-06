%% Node-scoped external-service configuration. Only the admin HTTP handler exposes
%% writes. Plaintext credentials are never stored in settings, persistent_term,
%% replies, or process status. The existing DamageBDD scoped vault owns encryption.
-module(ecai_external_services).
-behaviour(gen_server).
-include_lib("kernel/include/file.hrl").
-export([start_link/0,start_link/1,child_specs/0,status/0,update/2,
         flight_config/0,credentials/1,validate_config/1,defaults/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,
         code_change/3,format_status/1]).
-define(ACTIVE,{?MODULE,active}).
-define(SCHEMA,<<"ecai-external-services/v1">>).
-define(PREFIX,<<"ecai-external/opensky/">>).

start_link()->start_link(#{}).
%% Options are an internal startup/test interface, not accepted by HTTP/config.
start_link(Options)->gen_server:start_link({local,?MODULE},?MODULE,Options,[]).
child_specs()->[#{id=>?MODULE,start=>{?MODULE,start_link,[]},restart=>permanent,
    shutdown=>5000,type=>worker,modules=>[?MODULE]}].
status()->case call(status) of
    {ok,S}->{ok,S#{runtime=>runtime_status()}};
    Error->Error end.
update(Body,Actor)->call({update,Body,Actor}).
call(Message)->try gen_server:call(?MODULE,Message,15000)
    catch exit:_->{error,external_services_unavailable} end.

defaults()->#{<<"opensky">>=>#{<<"enabled">>=>false,<<"license_confirmed">>=>false,
    <<"auth_mode">>=><<"oauth2">>,<<"client_id">>=><<>>,<<"credential_ref">>=><<>>,
    <<"poll_seconds">>=>120},<<"flight_demo">>=>#{<<"public_origin">>=><<>>}}.

init(Opts)->
    try
        File=maps:get(file,Opts,filename:join([ecai_paths:state_dir(),"external-services","settings.json"])),
        Vault=maps:get(vault,Opts,secrets),
        Config=deployment(application:get_env(ecai,external_services,#{})),
        Initial=#{schema=>?SCHEMA,revision=>0,source=><<"deployment">>,config=>Config,
                  updated_at=>null,updated_by=>null},
        Snap=load(File,Initial),
        publish(Snap,Vault),
        {ok,#{file=>File,vault=>Vault,snapshot=>Snap}}
    catch _:_->{stop,external_services_configuration_unavailable} end.

handle_call(status,_From,S)->{reply,{ok,redact(maps:get(snapshot,S))},S};
handle_call({update,Body,Actor},_From,S)->
    case prepare(Body,Actor,S) of
        {ok,New,NewRef}->
            case persist(maps:get(file,S),New) of
                ok->publish(New,maps:get(vault,S)),
                    {reply,{ok,redact(New)},S#{snapshot=>New}};
                error->cleanup(NewRef,maps:get(vault,S)),
                    {reply,{error,persistence_failed},S}
            end;
        Error->{reply,Error,S}
    end;
handle_call(_,_,S)->{reply,{error,unsupported_operation},S}.
handle_cast(_,S)->{noreply,S}.
handle_info(_,S)->{noreply,S}.
terminate(_,_) -> persistent_term:erase(?ACTIVE),ok.
code_change(_,S,_)->{ok,S}.
format_status(Status)->maps:map(fun
    (state,_)->redacted;(message,_)->redacted;(reason,_)->redacted;(log,_)->[];
    (_,V)->V end,Status).

%% Internal read-only publication. A dead registry cannot leave an enabled feed
%% behind. Epochs also invalidate results after restarts with the SAME revision.
flight_config()->
    case {whereis(?MODULE),persistent_term:get(?ACTIVE,undefined)} of
        {Pid,#{owner:=Pid,epoch:=_}=C} when is_pid(Pid)->C;
        _->#{epoch=>unavailable,revision=>null,gate=>configuration_unavailable,
             opensky=>maps:get(<<"opensky">>,defaults()),public_origin=>undefined,vault=>secrets}
    end.
credentials(#{epoch:=Epoch,opensky:=O,vault:=Vault})->
    case flight_config() of
        #{epoch:=Epoch,gate:=enabled}->
            case maps:get(<<"auth_mode">>,O) of
                <<"anonymous">>->{ok,anonymous};
                <<"oauth2">>->
                    Id=maps:get(<<"client_id">>,O),Ref=maps:get(<<"credential_ref">>,O),
                    try Vault:retrieve_decrypt(node,Ref) of
                        {ok,Secret} when is_binary(Secret),byte_size(Secret)>0,byte_size(Secret)=<8192->
                            {ok,{oauth2,Id,Secret}};
                        _->{error,credential_store_unavailable}
                    catch _:_->{error,credential_store_unavailable} end
            end;
        _->{error,configuration_changed}
    end.
publish(Snap,Vault)->
    C=maps:get(config,Snap),O=maps:get(<<"opensky">>,C),
    Origin=maps:get(<<"public_origin">>,maps:get(<<"flight_demo">>,C)),
    persistent_term:put(?ACTIVE,#{owner=>self(),epoch=>make_ref(),revision=>maps:get(revision,Snap),
        opensky=>O,gate=>gate(O),vault=>Vault,
        public_origin=>case Origin of <<>>->undefined;_->Origin end}),
    case whereis(ecai_flight_traffic) of
        undefined->ok;_->gen_server:cast(ecai_flight_traffic,reconfigure) end.
gate(#{<<"enabled">>:=false})->disabled;
gate(#{<<"license_confirmed">>:=false})->license_required;
gate(#{<<"auth_mode">>:=<<"oauth2">>,<<"client_id">>:=<<>>})->credentials_required;
gate(#{<<"auth_mode">>:=<<"oauth2">>,<<"credential_ref">>:=<<>>})->credentials_required;
gate(_)->enabled.
redact(Snap)->
    C=maps:get(config,Snap),O=maps:get(<<"opensky">>,C),
    Snap#{config=>C#{<<"opensky">>=>maps:remove(<<"credential_ref">>,O)},
          credential_configured=>maps:get(<<"credential_ref">>,O)=/=<<>>}.
runtime_status()->
    try ecai_flight_traffic:status() of {ok,S}->S;_->#{state=>unavailable}
    catch _:_ ->#{state=>unavailable} end.

prepare(Body,Actor,S)->
    try
        need(is_map(Body),invalid_settings),
        exact(maps:remove(<<"client_secret">>,Body),[<<"revision">>,<<"config">>,<<"secret_action">>]),
        text(Actor,256,false),
        Old=maps:get(snapshot,S),Rev=maps:get(<<"revision">>,Body),
        need(is_integer(Rev) andalso Rev=:=maps:get(revision,Old),stale_revision),
        C0=maps:get(<<"config">>,Body),
        exact(C0,[<<"opensky">>,<<"flight_demo">>]),
        O0=maps:get(<<"opensky">>,C0),
        exact(O0,[<<"enabled">>,<<"license_confirmed">>,<<"auth_mode">>,<<"client_id">>,<<"poll_seconds">>]),
        OldO=maps:get(<<"opensky">>,maps:get(config,Old)),
        Action=maps:get(<<"secret_action">>,Body),Secret=maps:get(<<"client_secret">>,Body,<<>>),
        OldRef=maps:get(<<"credential_ref">>,OldO),
        Ref=case Action of
            <<"keep">>->
                need(Secret=:=<<>>,unexpected_secret),
                need(OldRef=:=<<>> orelse
                     {maps:get(<<"client_id">>,O0),maps:get(<<"auth_mode">>,O0)}=:=
                     {maps:get(<<"client_id">>,OldO),maps:get(<<"auth_mode">>,OldO)},credential_identity_changed),
                OldRef;
            <<"clear">>->need(Secret=:=<<>>,unexpected_secret),<<>>;
            <<"replace">>->text(Secret,8192,false),
                need(maps:get(<<"auth_mode">>,O0)=:=<<"oauth2">>,oauth2_required),
                <<?PREFIX/binary,(binary:encode_hex(crypto:strong_rand_bytes(16)))/binary>>;
            _->throw(invalid_secret_action)
        end,
        C=C0#{<<"opensky">>=>O0#{<<"credential_ref">>=>Ref}},
        ok=validated(C),
        %% An enabled but unlicensed configuration may be saved; the gate denies
        %% every provider request. This makes revoking permission fail closed.
        need(not (maps:get(<<"enabled">>,O0) andalso maps:get(<<"license_confirmed">>,O0))
             orelse gate(maps:get(<<"opensky">>,C))=:=enabled,credentials_required),
        New=Old#{revision=>Rev+1,source=><<"dashboard">>,config=>C,
                 updated_by=>Actor,updated_at=>erlang:system_time(second)},
        case Action of
            <<"replace">>->store(Ref,Secret,maps:get(vault,S)),{ok,New,Ref};
            _->{ok,New,undefined}
        end
    catch
        throw:Why when is_atom(Why)->{error,Why};
        _:_ ->{error,invalid_settings}
    end.
store(Ref,Secret,Vault)->
    try
        ok=Vault:encrypt_store(node,Ref,Secret),ok=Vault:sync()
    catch _:_ ->cleanup(Ref,Vault),throw(credential_store_unavailable) end.
cleanup(undefined,_)->ok;
cleanup(Ref,Vault)->try Vault:delete_secret(node,Ref),Vault:sync(),ok catch _:_ ->ok end.

validate_config(C)->try validated(C),ok
    catch throw:Why when is_atom(Why)->{error,Why};_:_->{error,invalid_settings} end.
validated(C)->
    exact(C,[<<"opensky">>,<<"flight_demo">>]),O=maps:get(<<"opensky">>,C),
    exact(O,[<<"enabled">>,<<"license_confirmed">>,<<"auth_mode">>,<<"client_id">>,<<"credential_ref">>,<<"poll_seconds">>]),
    bool(maps:get(<<"enabled">>,O)),bool(maps:get(<<"license_confirmed">>,O)),
    Mode=maps:get(<<"auth_mode">>,O),need(lists:member(Mode,[<<"oauth2">>,<<"anonymous">>]),invalid_auth_mode),
    Id=maps:get(<<"client_id">>,O),Ref=maps:get(<<"credential_ref">>,O),
    text(Id,256,true),text(Ref,160,true),
    need(Ref=:=<<>> orelse re:run(Ref,<<"^ecai-external/opensky/[A-Za-z0-9_-]{1,96}$">>,[{capture,none}])=:=match,
         invalid_credential_reference),
    need(Ref=:=<<>> orelse Id=/=<<>>,client_id_required),
    need(Mode=/=<<"anonymous">> orelse {Id,Ref}=:={<<>>,<<>>},anonymous_credentials_forbidden),
    Min=case Mode of <<"anonymous">>->900;_->120 end,
    N=maps:get(<<"poll_seconds">>,O),need(is_integer(N) andalso N>=Min andalso N=<86400,invalid_poll_interval),
    F=maps:get(<<"flight_demo">>,C),exact(F,[<<"public_origin">>]),
    Origin=maps:get(<<"public_origin">>,F),text(Origin,2048,true),
    need(Origin=:=<<>> orelse ecai_flight_origin:origin_key(Origin)=/=error,invalid_public_origin),ok.

%% Only this trusted deployment path accepts vault references. The browser can
%% retain, replace or unlink a credential; it cannot select arbitrary vault keys.
deployment(Input)->
    M=binary_keys(Input),need(lists:all(fun(K)->lists:member(K,[<<"opensky">>,<<"flight_demo">>]) end,maps:keys(M)),unexpected_fields),
    D=defaults(),C=maps:map(fun(K,V)->maps:merge(V,binary_keys(maps:get(K,M,#{}))) end,D),
    O=maps:get(<<"opensky">>,C),O1=case maps:get(<<"auth_mode">>,O) of
        oauth2->O#{<<"auth_mode">>=><<"oauth2">>};anonymous->O#{<<"auth_mode">>=><<"anonymous">>};_->O end,
    Final=C#{<<"opensky">>=>O1},ok=validated(Final),Final.
binary_keys(M) when is_map(M)->
    Pairs=[{key(K),V} || {K,V}<-maps:to_list(M)],
    need(length(lists:usort([K || {K,_}<-Pairs]))=:=length(Pairs),duplicate_configuration_key),
    maps:from_list(Pairs);
binary_keys(_)->throw(invalid_settings).
key(K) when is_atom(K)->atom_to_binary(K,utf8);
key(K) when is_binary(K)->K;
key(_)->throw(invalid_settings).

load(File,Initial)->
    case file:read_link_info(File) of
        {error,enoent}->Initial;
        {ok,#file_info{type=regular,size=N}} when N=<65536->
            {ok,Bytes}=file:read_file(File),J=jsx:decode(Bytes,[return_maps]),
            exact(J,[<<"schema">>,<<"revision">>,<<"source">>,<<"config">>,<<"updated_at">>,<<"updated_by">>]),
            ?SCHEMA=maps:get(<<"schema">>,J),Rev=maps:get(<<"revision">>,J),
            need(is_integer(Rev) andalso Rev>=1,invalid_revision),
            <<"dashboard">>=maps:get(<<"source">>,J),
            Config=maps:get(<<"config">>,J),ok=validated(Config),
            UpdatedAt=maps:get(<<"updated_at">>,J),need(is_integer(UpdatedAt) andalso UpdatedAt>0,invalid_timestamp),
            Actor=maps:get(<<"updated_by">>,J),text(Actor,256,false),
            #{schema=>?SCHEMA,revision=>Rev,source=><<"dashboard">>,config=>Config,
              updated_at=>UpdatedAt,updated_by=>Actor};
        _->throw(invalid_saved_settings)
    end.
persist(File,Snap)->
    Tmp=File++"."++integer_to_list(erlang:unique_integer([positive]))++".tmp",
    try
        ok=filelib:ensure_dir(File),
        {ok,#file_info{type=directory}}=file:read_link_info(filename:dirname(File)),
        ok=file:change_mode(filename:dirname(File),8#700),
        case file:read_link_info(File) of
            {error,enoent}->ok;{ok,#file_info{type=regular}}->ok;_->throw(unsafe_settings_path) end,
        {ok,Io}=file:open(Tmp,[write,binary,raw,exclusive]),
        try ok=file:change_mode(Tmp,8#600),ok=file:write(Io,jsx:encode(Snap)),ok=file:sync(Io)
        after file:close(Io) end,
        ok=file:rename(Tmp,File),ok
    catch _:_ ->error
    after file:delete(Tmp) end.
exact(M,Keys)->need(is_map(M) andalso lists:sort(maps:keys(M))=:=lists:sort(Keys),unexpected_fields).
need(true,_)->ok;need(false,E)->throw(E).
bool(V)->need(V=:=true orelse V=:=false,boolean_required).
text(V,Max,Empty)->
    need(is_binary(V) andalso byte_size(V)=<Max andalso (Empty orelse byte_size(V)>0),invalid_text),
    need(re:run(V,<<"[\\x00-\\x1f\\x7f]">>,[{capture,none}])=:=nomatch,invalid_text),
    need(unicode:characters_to_binary(V,utf8,utf8)=:=V,invalid_text),ok.
