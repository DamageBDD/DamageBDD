%% Durable, idempotent release NFT publication. Submission never means confirmed.
%% Exact signed transactions are persisted before broadcast and can be rebroadcast
%% without minting another token or reserving another fee allowance.
-module(ecai_release_nft).
-behaviour(gen_server).
-export([start_link/0,publish/4,anchor_package/4,reconcile/1,get/1,status/0,operation_id/1,
         verify_receipt/2,contract_path/0,deploy/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).
-define(TAB,ecai_release_nft_dets).
-define(PROTOCOL,<<"ecai-release-nft/1">>).

start_link()->gen_server:start_link({local,?MODULE},?MODULE,[],[]).
publish(Envelope,URI,Grant,W)->gen_server:call(?MODULE,{publish,Envelope,URI,Grant,W},180000).
anchor_package(E,Dir,G,W)->guarded(fun()->
    require(maps:get(publish_public,maps:get(nft,G,#{}),false)=:=true,public_package_publication_not_authorized),
    {ok,_}=unwrap(ecai_release_package:verify(E,application:get_env(ecai,autonomy_trusted_release_keys,#{}))),
    {ok,Bytes}=unwrap(ecai_release_package:export(E)),
    File=filename:join(Dir,"release.json"),
    {ok,Bytes}=file:read_file(File),
    %% Reserve public disclosure before sending any metadata to Kubo.
    Context=#{node=>atom_to_binary(node(),utf8),workflow_id=>W,incident_id=>maps:get(release_id,E),
              action_id=><<"publish-manifest:",(maps:get(release_id,E))/binary>>,
              release_id=>maps:get(release_id,E)},
    {ok,_}=unwrap(ecai_autonomy_policy:reserve(maps:get(id,G),maps:get(revision,G),publish_package,Context)),
    {ok,_}=unwrap(ecai_workflow_journal:append(W,Context#{type=>release_manifest_publication,status=>intent})),
    {ok,CID}=unwrap(ecai_release_package:publish_file(File)),
    {ok,_}=unwrap(ecai_workflow_journal:append(W,Context#{type=>release_manifest_publication,status=>succeeded,cid=>CID})),
    publish(E,<<"ipfs://",CID/binary>>,G,W)
end).
reconcile(Id)->gen_server:call(?MODULE,{reconcile,id(Id)},180000).
get(Id)->gen_server:call(?MODULE,{get,id(Id)}).
status()->gen_server:call(?MODULE,status).
contract_path()->ecai_release_ae_chain:contract_path().
%% Explicit operator-only bootstrap helper. The controller never deploys a new
%% contract: a contract change requires a new standing grant.
deploy()->damage_ae:contract_deploy(contract_path(),
    [<<"ECAI Releases">>,<<"ECR">>,ecai_release_ae_chain:issuer()]).

init([])->
    case ecai_autonomy_store:root(#{}) of
        {ok,Root}->
            File=application:get_env(ecai,release_nft_state_file,filename:join(Root,"release_nft.dets")),
            ok=filelib:ensure_dir(File),
            ok=ecai_autonomy_store:private_file(File),
            case dets:open_file(?TAB,[{file,File},{type,set},{repair,false}]) of
                {ok,?TAB}->file:change_mode(File,8#600),
                    erlang:send_after(30000,self(),reconcile_tick),{ok,#{tab=>?TAB,cursor=>0}};
                Error->{stop,Error}
            end;
        Error->{stop,Error}
    end.

handle_call({publish,E,URI,G,W},_,S)->
    {reply,guarded(fun()->do_publish(E,URI,G,W,maps:get(tab,S)) end),S};
handle_call({reconcile,Id},_,S)->
    {reply,guarded(fun()->A=load(Id,maps:get(tab,S)),refresh(A,maps:get(tab,S)) end),S};
handle_call({get,Id},_,S)->
    {reply,guarded(fun()->{ok,public(load(Id,maps:get(tab,S)))} end),S};
handle_call(status,_,S)->
    Records=dets:foldl(fun({_,A},Acc)->[public(A)|Acc] end,[],maps:get(tab,S)),
    {reply,#{enabled=>maps:get(enabled,config(),false),anchors=>Records},S};
handle_call(_,_,S)->{reply,{error,unsupported_call},S}.
handle_cast(_,S)->{noreply,S}.
handle_info(reconcile_tick,S)->
    erlang:send_after(30000,self(),reconcile_tick),
    Ids=lists:sort(dets:foldl(fun({Id,_},Acc)->[Id|Acc] end,[],maps:get(tab,S))),
    case Ids of
        []->{noreply,S};
        _->Index=maps:get(cursor,S,0) rem length(Ids),Id=lists:nth(Index+1,Ids),
           Tab=maps:get(tab,S),A=load(Id,Tab),
           case guarded(fun()->continue(A,Tab) end) of
               {error,Reason}->_=guarded(fun()->record_receipt(A,reconcile_required,#{reason=>Reason},Tab) end);
               _->ok
           end,
           {noreply,S#{cursor=>Index+1}}
    end;
handle_info(_,S)->{noreply,S}.
terminate(_,S)->dets:close(maps:get(tab,S)),ok.
code_change(_,S,_)->{ok,S}.

do_publish(E,URI,G,W,Tab)->
    C=config(),require(maps:get(enabled,C,false)=:=true,nft_not_configured),
    {ok,_}=unwrap(ecai_release_package:verify(E,application:get_env(ecai,autonomy_trusted_release_keys,#{}))),
    {ok,Encoded}=unwrap(ecai_release_package:export(E)),
    {ok,Envelope}=unwrap(ecai_release_package:import(Encoded)),
    B=binding(maps:get(release_id,Envelope),URI,C,G,W),Id=maps:get(operation_id,B),
    case dets:lookup(Tab,Id) of
        []->
            check(B),
            A=B#{status=>prepared,broadcast_attempts=>0,created_at=>timestamp()},
            event(A,prepared),save(A,Tab),
            prepare_or_reconcile(A,Tab);
        [{Id,A}]->
            require(maps:with(binding_keys(),A)=:=maps:with(binding_keys(),B),publication_binding_conflict),
            continue(A,Tab)
    end.

binding(Release,URI,C,G,W)->
    require(is_binary(URI) andalso byte_size(URI)>0 andalso byte_size(URI)=<2048,invalid_manifest_uri),
    require(binary:match(URI,<<"ipfs://">>)=:={0,7} orelse binary:match(URI,<<"https://">>)=:={0,8},
            public_manifest_uri_required),
    Confirmations=maps:get(confirmations,C),
    require(is_integer(Confirmations) andalso Confirmations>=1 andalso Confirmations=<100,invalid_confirmation_policy),
    Cap=maps:get(max_fee_aettos,maps:get(nft,G,#{}),0),require(is_integer(Cap) andalso Cap>0,missing_fee_cap),
    B0=#{release_id=>Release,manifest_uri=>URI,network_id=>maps:get(network_id,C),
         contract_id=>maps:get(contract_id,C),recipient=>maps:get(recipient,C),issuer=>maps:get(issuer,C),
         required_confirmations=>Confirmations,fee_max_aettos=>Cap,
         grant_id=>maps:get(id,G),grant_revision=>maps:get(revision,G),workflow_id=>W,
         node=>atom_to_binary(node(),utf8),config=>C},
    B=B0#{operation_id=>operation_id(B0)},
    lists:foreach(fun(K)->V=maps:get(K,B),require(is_binary(V) andalso byte_size(V)>0,invalid_binding) end,
                  [network_id,contract_id,recipient,issuer]),B.

binding_keys()->[release_id,manifest_uri,network_id,contract_id,recipient,issuer,required_confirmations,
                fee_max_aettos,grant_id,grant_revision,workflow_id,node,config,operation_id].

%% URI and recipient remain immutable binding fields, but deliberately do not
%% change the idempotency key: a conflicting retry must fail, not mint again.
operation_id(B)->hex(crypto:hash(sha256,ecai_release_package:canonical(
    #{<<"domain">>=><<"ecai-release-mint/v1">>,<<"network">>=>maps:get(network_id,B),
      <<"contract">>=>maps:get(contract_id,B),<<"issuer">>=>maps:get(issuer,B),
      <<"release_id">>=>maps:get(release_id,B)}))).

prepare_or_reconcile(A,Tab)->
    require(maps:get(enabled,config(),false)=:=true,nft_not_configured),
    case chain_receipt(A) of
        not_found->
            reserve(A),
            Mod=chain_module(),
            {ok,Prepared}=unwrap(Mod:prepare(A,maps:get(config,A))),
            require(maps:get(fee_max_aettos,Prepared)=<maps:get(fee_max_aettos,A),fee_cap_exceeded),
            require(is_binary(maps:get(signed_tx,Prepared)) andalso byte_size(maps:get(signed_tx,Prepared))=<1048576,
                    invalid_prepared_transaction),
            require(is_binary(maps:get(tx_hash,Prepared)),missing_transaction_hash),
            A1=A#{transaction=>Prepared,tx_hash=>maps:get(tx_hash,Prepared)},
            %% Save the signed bytes and their hash BEFORE any broadcast.
            event(A1,prepared),save(A1,Tab),broadcast(A1,Tab);
        {Status,Receipt}->record_receipt(A,Status,Receipt,Tab)
    end.

continue(A,Tab)->
    case chain_receipt(A) of
        not_found->
            case {maps:get(status,A),maps:is_key(transaction,A)} of
                {confirmed,_}->record_receipt(A,reconcile_required,#{reason=>receipt_no_longer_canonical},Tab);
                {prepared,false}->prepare_or_reconcile(A,Tab);
                {_,true}->
                    %% Fixed bytes/nonce/hash only. Never build a replacement
                    %% transaction after an ambiguous post response.
                    Due=erlang:system_time(second)-maps:get(last_broadcast_at,A,0)>=60,
                    case Due andalso maps:get(broadcast_attempts,A,0)<3 of
                        true->broadcast(A,Tab);
                        false->record_receipt(A,reconcile_required,#{reason=>chain_receipt_not_found},Tab)
                    end;
                _->record_receipt(A,reconcile_required,#{reason=>chain_receipt_not_found},Tab)
            end;
        {Status,R}->record_receipt(A,Status,R,Tab)
    end.

broadcast(A,Tab)->
    require(maps:get(enabled,config(),false)=:=true,nft_not_configured),
    check(A),
    A1=A#{status=>submitted,broadcast_attempts=>maps:get(broadcast_attempts,A,0)+1,
          last_broadcast_at=>erlang:system_time(second)},
    event(A1,submitted),save(A1,Tab),
    Mod=chain_module(),
    %% Any exception is ambiguous; the original signed bytes stay pinned.
    _=try Mod:submit(maps:get(transaction,A1)) catch _:_ -> ambiguous end,
    refresh(A1,Tab).

refresh(A,Tab)->
    try chain_receipt(A) of
        not_found->record_receipt(A,reconcile_required,#{reason=>chain_receipt_not_found},Tab);
        {Status,R}->record_receipt(A,Status,R,Tab)
    catch throw:{release_nft,R}->record_receipt(A,reconcile_required,#{reason=>R},Tab);
          _:_ ->record_receipt(A,reconcile_required,#{reason=>chain_read_failed},Tab)
    end.

chain_receipt(A)->
    Mod=chain_module(),C=maps:get(config,A),
    require(Mod:network_id()=:=maps:get(network_id,A),network_mismatch),
    require(Mod:issuer()=:=maps:get(issuer,A),issuer_mismatch),
    require(normalize(Mod:read(C,"protocol_version",[]))=:=?PROTOCOL,incompatible_contract),
    require(address(normalize(Mod:read(C,"minter",[])))=:=address(maps:get(issuer,A)),signer_is_not_minter),
    case normalize(Mod:read(C,"receipt_for_release",[binary:decode_hex(maps:get(operation_id,A))])) of
        none->not_found;
        {some,V}->unwrap_receipt(verify_receipt(tuple_value(V),A));
        _->fail(invalid_chain_response)
    end.

verify_receipt({Token,Hash,URI,Issuer,Recipient,Height,Top},A)->guarded(fun()->
    require(is_integer(Token) andalso Token>0 andalso is_integer(Height) andalso Height>=0 andalso
            is_integer(Top) andalso Top>=Height,invalid_chain_response),
    require(hash_value(Hash)=:=binary:decode_hex(maps:get(release_id,A)) andalso
            URI=:=maps:get(manifest_uri,A) andalso address(Issuer)=:=address(maps:get(issuer,A)) andalso
            address(Recipient)=:=address(maps:get(recipient,A)),receipt_binding_conflict),
    N=Top-Height+1,Required=maps:get(required_confirmations,A),
    R=#{token_id=>Token,minted_height=>Height,observed_height=>Top,confirmations=>N,
        required_confirmations=>Required,release_id=>maps:get(release_id,A),
        contract_id=>maps:get(contract_id,A),network_id=>maps:get(network_id,A)},
    case N>=Required of true->{ok,R};false->{pending,R} end
end);
verify_receipt(_,_) ->{error,invalid_chain_response}.

unwrap_receipt({ok,R})->{confirmed,R};
unwrap_receipt({pending,R})->{awaiting_confirmations,R};
unwrap_receipt({error,R})->fail(R).

record_receipt(A,Status,R,Tab)->
    Next=A#{status=>Status,receipt=>R,checked_at=>timestamp()},
    %% Keep polling canonical state, but do not append the same confirmed/error
    %% observation forever. A status/binding change always gets a new event.
    OldReceipt=maps:without([observed_height,confirmations],maps:get(receipt,A,#{})),
    NewReceipt=maps:without([observed_height,confirmations],R),
    case maps:get(status,A)=:=Status andalso OldReceipt=:=NewReceipt of
        true->ok;
        false->event(Next,Status)
    end,
    save(Next,Tab),
    case Status of confirmed->{ok,public(Next)};_->{pending,public(Next)} end.

context(A)->#{node=>maps:get(node,A),workflow_id=>maps:get(workflow_id,A),
    incident_id=>maps:get(release_id,A),action_id=>maps:get(operation_id,A),
    network_id=>maps:get(network_id,A),contract_id=>maps:get(contract_id,A),
    recipient=>maps:get(recipient,A),issuer=>maps:get(issuer,A),release_id=>maps:get(release_id,A),
    manifest_uri=>maps:get(manifest_uri,A),fee_max_aettos=>maps:get(fee_max_aettos,A)}.
check(A)->{ok,_}=unwrap(ecai_autonomy_policy:check(maps:get(grant_id,A),maps:get(grant_revision,A),mint_release,context(A))),ok.
reserve(A)->{ok,_}=unwrap(ecai_autonomy_policy:reserve(maps:get(grant_id,A),maps:get(grant_revision,A),mint_release,context(A))),ok.
event(A,Status)->
    E=maps:with([operation_id,release_id,manifest_uri,network_id,contract_id,recipient,issuer,
                 tx_hash,grant_id,grant_revision,receipt],A),
    {ok,_}=unwrap(ecai_workflow_journal:append(maps:get(workflow_id,A),
        E#{action_id=>maps:get(operation_id,A),type=>release_nft,status=>Status})),ok.
save(A,Tab)->ok=dets:insert(Tab,{maps:get(operation_id,A),A}),ok=dets:sync(Tab),ok.
load(Id,Tab)->case dets:lookup(Tab,Id) of [{Id,A}]->A;[]->fail(anchor_not_found) end.
public(A)->maps:without([transaction,config],A).
config()->application:get_env(ecai,release_nft,#{enabled=>false}).
chain_module()->application:get_env(ecai,release_nft_chain_module,ecai_release_ae_chain).
id(#{operation_id:=Id})->Id;id(Id)->Id.
timestamp()->list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second),[{unit,second},{offset,"Z"}])).
hex(B)->string:lowercase(binary:encode_hex(B)).
unwrap({ok,_}=R)->R;unwrap({error,R})->fail(R);unwrap(_)->fail(unexpected_dependency_response).
require(true,_)->ok;require(false,R)->fail(R).
fail(R)->throw({release_nft,R}).
guarded(F)->try F() catch throw:{release_nft,R}->{error,R};error:{badkey,_}->{error,incomplete_nft_configuration};
    error:{badmatch,{error,R}}->{error,R};error:undef->{error,chain_dependency_unavailable};_:_->{error,nft_operation_failed} end.

normalize({ok,V})->normalize(V);
normalize({error,_})->fail(chain_read_failed);
normalize(#{"return_type":="ok","return_value":=V})->normalize(V);
normalize(#{<<"return_type">>:=<<"ok">>,<<"return_value">>:=V})->normalize(V);
normalize(#{return_type:=ok,return_value:=V})->normalize(V);
normalize(#{"return_type":=_})->fail(chain_read_reverted);
normalize(#{<<"return_type">>:=_})->fail(chain_read_reverted);
normalize(#{return_type:=_})->fail(chain_read_reverted);
normalize(#{decoded_result:=V})->normalize(V);
normalize({variant,[0,1],0,{}})->none;
normalize({variant,[0,1],1,{V}})->{some,V};
normalize({some,V})->{some,V};normalize({'Some',V})->{some,V};
normalize(#{<<"Some">>:=[V]})->{some,V};normalize({none})->none;
normalize('None')->none;normalize(#{<<"None">>:=[]})->none;
normalize(V)->V.
tuple_value({tuple,V})->tuple_value(V);
tuple_value(T) when is_tuple(T)->T;
tuple_value(L) when is_list(L)->list_to_tuple(L);
tuple_value(_)->fail(invalid_chain_response).
hash_value({bytes,<<_:256>>=B})->B;hash_value(<<_:256>>=B)->B;
hash_value(<<"#",B/binary>>)->binary:decode_hex(B);
hash_value(<<"0x",B/binary>>)->binary:decode_hex(B);
hash_value(B)->binary:decode_hex(B).
address({address,<<_:256>>=B})->B;address(<<_:256>>=B)->B;
address(V)->case aeser_api_encoder:safe_decode(account_pubkey,V) of {ok,<<_:256>>=B}->B;_->fail(invalid_address) end.
