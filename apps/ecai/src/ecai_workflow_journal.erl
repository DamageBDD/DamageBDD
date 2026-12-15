%% Append-only local workflow evidence. The global sequence and previous hash
%% link workflows together; payload atoms are normalized to UTF-8 binaries so
%% replay never creates atoms or requires candidate modules to be loaded.
%% Hashes detect modification relative to a trusted checkpoint, not completeness
%% or truth. checkpoint/0 optionally signs the current head with a configured key.
-module(ecai_workflow_journal).
-behaviour(gen_server).
-export([start_link/0, start_link/1, append/2, events/1, workflows/0, status/0,
    export/1, verify/1, verify_checkpoint/2, checkpoint/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-define(ZERO, <<"0000000000000000000000000000000000000000000000000000000000000000">>).
-define(MAX_FRAME, 262144).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local,?MODULE},?MODULE,Opts,[]).
append(Workflow,Event) -> gen_server:call(?MODULE,{append,Workflow,Event},30000).
events(Workflow) -> gen_server:call(?MODULE,{events,Workflow},30000).
workflows() -> gen_server:call(?MODULE,workflows).
status() -> gen_server:call(?MODULE,status).
export(Workflow) -> gen_server:call(?MODULE,{export,Workflow},30000).
checkpoint() -> gen_server:call(?MODULE,checkpoint,30000).

init(Opts) ->
    case journal_key(Opts) of
        {ok,Key,KeyId} -> init_store(Opts,Key,KeyId);
        Error -> {stop,Error}
    end.

init_store(Opts,Key,KeyId) ->
    case ecai_autonomy_store:root(Opts) of
        {ok,Root} ->
            File=filename:join(Root,"workflows.log"),
            case replay(File,head) of
                {ok,_,Seq,Head} ->
                    case file:open(File,[append,binary,raw]) of
                        {ok,Io} ->
                            case file:change_mode(File,8#600) of
                                ok -> {ok,#{file=>File,io=>Io,sequence=>Seq,head=>Head,
                                    key=>Key,key_id=>KeyId}};
                                Error -> file:close(Io), {stop,Error}
                            end;
                        Error -> {stop,Error}
                    end;
                Error -> {stop,Error}
            end;
        Error -> {stop,Error}
    end.

journal_key(Opts) ->
    Raw=maps:get(signing_key,Opts,application:get_env(ecai,autonomy_journal_signing_key,undefined)),
    File=maps:get(signing_key_file,Opts,application:get_env(ecai,autonomy_journal_signing_key_file,undefined)),
    KeyId=maps:get(key_id,Opts,application:get_env(ecai,autonomy_journal_key_id,undefined)),
    Result=case {Raw,File} of
        {undefined,undefined} -> {ok,undefined};
        {Key,undefined} when is_binary(Key),byte_size(Key)=:=32 -> {ok,Key};
        {undefined,Path} when is_binary(Path);is_list(Path) ->
            case filename:pathtype(Path)=:=absolute andalso ecai_autonomy_store:private_file(Path)=:=ok of
                true -> case file:read_file(Path) of
                    {ok,Key} when byte_size(Key)=:=32 -> {ok,Key};
                    _ -> {error,invalid_journal_key_file}
                end;
                false -> {error,unsafe_journal_key_file}
            end;
        _ -> {error,invalid_journal_key_configuration}
    end,
    case Result of
        {ok,undefined} -> {ok,undefined,KeyId};
        {ok,K} when is_binary(KeyId),byte_size(KeyId)>0,byte_size(KeyId)=<2048 -> {ok,K,KeyId};
        {ok,_} -> {error,journal_key_id_required};
        Error -> Error
    end.

handle_call({append,Workflow,Payload0},_From,S) ->
    case valid_input(Workflow,Payload0) of
        {ok,Payload} ->
            Body=#{schema=>1,sequence=>maps:get(sequence,S)+1,
                workflow_id=>Workflow,previous_hash=>maps:get(head,S),
                recorded_at_ms=>erlang:system_time(millisecond),
                recorded_node=>atom_to_binary(node(),utf8),event=>Payload},
            Hash=ecai_autonomy_store:digest(Body),
            Event=Body#{event_id=>Hash},
            Bytes=ecai_autonomy_store:encode(Event),
            Frame = <<(byte_size(Bytes)):32/unsigned-big,Bytes/binary>>,
            case file:write(maps:get(io,S),Frame) of
                ok -> case file:sync(maps:get(io,S)) of
                    ok -> {reply,{ok,Event},S#{sequence=>maps:get(sequence,Event),head=>Hash}};
                    Error -> {stop,{journal_sync_failed,Error},{error,journal_persistence_failed},S}
                end;
                Error -> {stop,{journal_write_failed,Error},{error,journal_persistence_failed},S}
            end;
        Error -> {reply,Error,S}
    end;
handle_call({events,Workflow},_From,S) ->
    Reply=case all_events(S) of
        {ok,Events} -> {ok,select(Workflow,Events)};
        Error -> Error
    end,
    {reply,Reply,S};
handle_call(workflows,_From,S) ->
    Reply=case all_events(S) of
        {ok,Events} -> {ok,lists:usort([maps:get(workflow_id,E)||E<-Events])};
        Error -> Error
    end,
    {reply,Reply,S};
handle_call(status,_From,S) ->
    {reply,#{sequence=>maps:get(sequence,S),head=>maps:get(head,S),
        signing_enabled=>is_binary(maps:get(key,S)),encoding=><<"erlang-etf-deterministic-v1">>},S};
handle_call({export,Workflow},_From,S) ->
    %% Export the entire chain, marking the selected workflow. A filtered chain
    %% cannot independently validate links crossing other workflows.
    Reply=case {all_events(S),make_checkpoint(S)} of
        {{ok,Events},{ok,Checkpoint}} -> {ok,#{schema=>1,encoding=><<"erlang-etf-deterministic-v1">>,
            selected_workflow=>Workflow,events=>Events,
            selected_events=>select(Workflow,Events),checkpoint=>Checkpoint}};
        {{error,_}=Error,_} -> Error;
        {_,Error} -> Error
    end,
    {reply,Reply,S};
handle_call(checkpoint,_From,S) -> {reply,make_checkpoint(S),S};
handle_call(_,_,S) -> {reply,{error,unsupported_call},S}.
handle_cast(_,S) -> {noreply,S}.
handle_info(_,S) -> {noreply,S}.
terminate(_,S) -> _=file:close(maps:get(io,S)),ok.
code_change(_,S,_) -> {ok,S}.

select(Workflow,Events) -> [E||E<-Events,maps:get(workflow_id,E)=:=Workflow].
all_events(S) ->
    case replay(maps:get(file,S),collect) of
        {ok,Events,Seq,Head} ->
            case Seq=:=maps:get(sequence,S) andalso Head=:=maps:get(head,S) of
                true -> {ok,lists:reverse(Events)};
                false -> {error,journal_changed_outside_writer}
            end;
        Error -> Error
    end.

valid_input(Workflow,Payload) when is_binary(Workflow),byte_size(Workflow)>0,
        byte_size(Workflow)=<2048,is_map(Payload),map_size(Payload)=<256 ->
    try
        true=ecai_autonomy_store:safe(Payload),
        true=no_secrets(Payload),
        Normal=normalize(Payload),
        true=byte_size(ecai_autonomy_store:encode(Normal))=<(?MAX_FRAME-8192),
        {ok,Normal}
    catch _:_ -> {error,invalid_or_sensitive_event} end;
valid_input(_,_) -> {error,invalid_journal_event}.

normalize(M) when is_map(M) ->
    Pairs=[{key(K),normalize(V)}||{K,V}<-maps:to_list(M)],
    Result=maps:from_list(Pairs),
    true=map_size(Result)=:=map_size(M),
    Result;
normalize(L) when is_list(L) -> [normalize(V)||V<-L];
normalize(true) -> true;
normalize(false) -> false;
normalize(null) -> null;
normalize(A) when is_atom(A) -> atom_to_binary(A,utf8);
normalize(V) when is_binary(V);is_integer(V) -> V.
key(K) when is_atom(K) -> atom_to_binary(K,utf8);
key(K) when is_binary(K) -> K;
key(K) when is_integer(K) -> integer_to_binary(K).

no_secrets(M) when is_map(M) -> lists:all(fun({K,V}) ->
    not sensitive(key(K)) andalso no_secrets(V) end,maps:to_list(M));
no_secrets(L) when is_list(L) -> lists:all(fun no_secrets/1,L);
no_secrets(_) -> true.
sensitive(K) ->
    Lower=string:lowercase(K),
    lists:member(Lower,[<<"password">>,<<"secret">>,<<"secrets">>,<<"private_key">>,
        <<"signing_key">>,<<"owner_token">>,<<"owner_proof">>,<<"token">>,<<"api_key">>,
        <<"authorization">>,<<"auth">>,<<"cookie">>,<<"receipt_token">>,<<"environment">>,
        <<"env">>,<<"prompt">>,<<"response_body">>]).

replay(File,Mode) ->
    case ecai_autonomy_store:private_file(File) of
        ok ->
            case file:open(File,[read,binary,raw]) of
                {error,enoent} -> {ok,[],0,?ZERO};
                {ok,Io} ->
                    try decode_stream(Io,Mode,[],0,?ZERO)
                    after file:close(Io) end;
                Error -> Error
            end;
        Error -> Error
    end.

decode_stream(Io,Mode,Acc,Seq,Head) ->
    case file:read(Io,4) of
        eof -> {ok,Acc,Seq,Head};
        {ok,<<Length:32/unsigned-big>>} when Length>0,Length=< ?MAX_FRAME ->
            case file:read(Io,Length) of
                {ok,Bytes} when byte_size(Bytes)=:=Length ->
                    try
                        Event=binary_to_term(Bytes,[safe]),
                        ok=verify_event(Event,Seq+1,Head),
                        Next=case Mode of collect -> [Event|Acc]; head -> Acc end,
                        decode_stream(Io,Mode,Next,Seq+1,maps:get(event_id,Event))
                    catch _:_ -> {error,corrupt_workflow_journal} end;
                _ -> {error,truncated_workflow_journal}
            end;
        _ -> {error,truncated_workflow_journal}
    end.

verify(#{events:=Events,checkpoint:=Checkpoint}) ->
    try
        ok=verify(Events),
        {Seq,Head}=case lists:reverse(Events) of
            [] -> {0,?ZERO};
            [Last|_] -> {maps:get(sequence,Last),maps:get(event_id,Last)}
        end,
        Seq=maps:get(sequence,Checkpoint), Head=maps:get(head,Checkpoint),
        ok
    catch _:_ -> {error,invalid_workflow_chain} end;
verify(#{events:=Events}) -> verify(Events);
verify(Events) when is_list(Events) ->
    try verify_events(Events,0,?ZERO),ok catch _:_ -> {error,invalid_workflow_chain} end;
verify(_) -> {error,invalid_workflow_chain}.

verify_checkpoint(#{schema:=1,domain:= <<"ecai-workflow-checkpoint-v1">>,
        algorithm:= <<"Ed25519">>,signature:=Signature,key_id:=_}=Checkpoint,PublicKey)
        when is_binary(PublicKey),byte_size(PublicKey)=:=32 ->
    try
        Body=maps:without([algorithm,signature,key_id],Checkpoint),
        true=crypto:verify(eddsa,none,ecai_autonomy_store:encode(Body),Signature,[PublicKey,ed25519]),
        ok
    catch _:_ -> {error,invalid_checkpoint_signature} end;
verify_checkpoint(_,_) -> {error,signed_checkpoint_required}.
verify_events([],_,_) -> ok;
verify_events([E|Rest],Seq,Head) ->
    ok=verify_event(E,Seq+1,Head),verify_events(Rest,Seq+1,maps:get(event_id,E)).
verify_event(#{schema:=1,sequence:=Seq,previous_hash:=Head,event_id:=Hash}=Event,Seq,Head) ->
    true=ecai_autonomy_store:safe(Event),
    Hash=ecai_autonomy_store:digest(maps:remove(event_id,Event)),
    true=is_binary(maps:get(workflow_id,Event)),
    true=is_map(maps:get(event,Event)),
    ok.

make_checkpoint(S) ->
    Body=#{schema=>1,domain=><<"ecai-workflow-checkpoint-v1">>,
        sequence=>maps:get(sequence,S),head=>maps:get(head,S),
        recorded_node=>atom_to_binary(node(),utf8)},
    case {maps:get(key,S),maps:get(key_id,S)} of
        {Key,KeyId} when is_binary(Key),byte_size(Key)=:=32,is_binary(KeyId) ->
            try
                Signature=crypto:sign(eddsa,none,ecai_autonomy_store:encode(Body),[Key,ed25519]),
                {ok,Body#{algorithm=><<"Ed25519">>,key_id=>KeyId,signature=>Signature}}
            catch _:_ -> {error,checkpoint_signing_failed} end;
        {undefined,_} -> {ok,Body#{algorithm=><<"unsigned">>}};
        _ -> {error,invalid_checkpoint_key}
    end.
