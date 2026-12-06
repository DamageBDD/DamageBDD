%% Apache-2.0. Explicit, two-phase CLN on-chain -> Coinstore BTC deposit.
%% No automatic spend, no withdraw(all), no channel closing, no blind retry.
%% Call only from an operator shell / future separately authorized admin API.
%% Local single-node serialization; not a multi-host wallet spending lease.
-module(damage_mm_topup).
-export([deposit_info/0,prepare/1,confirm/2,discard/1,status/0,status/1,refresh/1,
         allocate/1,allocate/2]).
-ifdef(TEST).
-export([prepare_with/3,confirm_with/4,discard_with/3,refresh_with/3,select_inputs/4,
         approval/1,verified_deposit/2,allocate_with/3]).
-endif.
-import(damage_mm_math,[field/3,dec/1,hex/1]).

deposit_info()->run(fun()->
    A=damage_mm_coinstore,C=A:credentials(),Uid=verified_uid(A,C),
    (A:btc_deposit(C))#{exchange_uid=>Uid,asset=><<"BTC">>,wallet=>cln_onchain}
end).
prepare(P)->locked(fun()->prepare_with(P,damage_mm_coinstore,damage_mm_topup_wallet) end).
confirm(Id,Digest)->locked(fun()->confirm_with(Id,Digest,damage_mm_coinstore,damage_mm_topup_wallet) end).
discard(Id)->locked(fun()->discard_with(Id,damage_mm_coinstore,damage_mm_topup_wallet) end).
refresh(Id)->locked(fun()->refresh_with(Id,damage_mm_coinstore,damage_mm_topup_wallet) end).
status()->run(fun()->case current() of none->#{state=>idle};Id->public(load(Id)) end end).
status(Id)->run(fun()->public(load(Id)) end).
run(F)->try {ok,F()} catch C:R:S->{error,damage_mm_coinstore:safe_exception(C,R,S)} end.
locked(F)->
    case global:trans({{?MODULE,node()},self()},fun()->run(F) end,[node()],0) of
        aborted->{error,topup_operation_busy}; R->R
    end.

prepare_with(P0,A,W)->prepare_internal(P0,A,W,#{}).

prepare_internal(P0,A,W,Meta)->
    P=request(P0),ensure_idle(),
    C=A:credentials(),Uid=verified_uid(A,C),D=A:btc_deposit(C),
    Address=maps:get(expected_address,P),
    require(Address=:=maps:get(address,D),deposit_address_changed),
    Amount=maps:get(amount_sats,P),
    require(Amount*10000000000>=dec(maps:get(deposit_min_btc,D)),below_exchange_deposit_minimum),
    Script=W:address(Address),_=damage_mm_topup_tx:unhex(Script),
    Info=W:info(),ensure_mainnet(Info),
    check_allocation_identity(Meta,Uid,Info),
    Select=case maps:is_key(allocation,Meta) of
        true->fun damage_mm_allocation:select_inputs/4;
        false->fun select_inputs/4
    end,
    Selected=Select(maps:get(outputs,Info),Amount+maps:get(max_fee_sats,P),
                    maps:get(reserve_sats,P),maps:get(minconf,P)),
    Id=maps:get(id,Meta,hex(crypto:strong_rand_bytes(16))),Now=erlang:system_time(millisecond),
    require(not filelib:is_regular(path(Id)),topup_id_already_exists),
    Intent=maps:merge(maps:merge(P,Meta),#{id=>Id,state=>preparing,exchange_uid=>Uid,
        wallet=>cln_onchain,wallet_node_id=>maps:get(node_id,Info),network=><<"bitcoin">>,
        address=>Address,chain=><<"BTC">>,script=>Script,selected=>Selected,
        deposit_min_btc=>maps:get(deposit_min_btc,D),created_ms=>Now,expires_ms=>Now+600000}),
    save(Intent),damage_mm_disk:write(index_path(),#{current=>Id}),
    allocation_mark_preparing(Meta),
    %% Persist the attempt BEFORE reserving UTXOs. A timeout leaves a blocker,
    %% not permission to create another transaction with another set of coins.
    try
        Reply=W:prepare(Intent),Txid=valid_txid(field(txid,Reply,undefined)),
        Unsigned=field(unsigned_tx,Reply,undefined),
        Known=Intent#{txid=>Txid,unsigned_tx=>Unsigned,state=>prepared_unverified},save(Known),
        Tx=damage_mm_topup_tx:decode(Unsigned),
        require(maps:get(txid,Tx)=:=Txid,wallet_transaction_id_mismatch),
        V=damage_mm_topup_tx:verify(Tx,Selected,Script,Amount),
        Prepared=maps:merge(Known,V),save(Prepared),
        %% Retain the verified fee even when it exceeds the cap, for inspection
        %% and discard. This state cannot be approved or sent.
        require(maps:get(fee_sats,V)=<maps:get(max_fee_sats,P),wallet_fee_cap_exceeded),
        Ready=Prepared#{state=>prepared,approval_hash=>approval(Prepared)},save(Ready),public(Ready)
    catch Class:Reason:Stack ->
        Failed=load(Id),
        Phase=case maps:is_key(txid,Failed) of true->prepared_unverified;false->prepare_unknown end,
        save(Failed#{state=>Phase,last_error=>damage_mm_coinstore:safe_exception(Class,Reason,Stack)}),
        erlang:raise(Class,Reason,Stack)
    end.

confirm_with(Id,Digest,A,W)->
    P=load(Id),
    require(maps:get(state,P)=:=prepared,topup_not_ready_or_already_attempted),
    require(current()=:=Id,topup_is_not_current),
    require(is_binary(Digest) andalso Digest=:=maps:get(approval_hash,P) andalso
            Digest=:=approval(P),exact_topup_approval_required),
    Now=erlang:system_time(millisecond),
    require(Now>=maps:get(created_ms,P) andalso Now=<maps:get(expires_ms,P),topup_approval_expired),
    C=A:credentials(),Uid=verified_uid(A,C),require(Uid=:=maps:get(exchange_uid,P),exchange_account_identity_changed),
    D=A:btc_deposit(C),require(maps:get(address,D)=:=maps:get(address,P),deposit_address_changed),
    require(maps:get(amount_sats,P)*10000000000>=dec(maps:get(deposit_min_btc,D)),below_exchange_deposit_minimum),
    Info=W:info(),ensure_mainnet(Info),
    require(maps:get(node_id,Info)=:=maps:get(wallet_node_id,P),node_wallet_identity_changed),
    Outputs=maps:get(outputs,Info),Spent=maps:get(spent_inputs,P),
    lists:foreach(fun(Key)->
        Matches=[U||U<-Outputs,maps:get(outpoint,U)=:=Key],
        require(length(Matches)=:=1,prepared_input_missing),U=hd(Matches),
        require(maps:get(reserved,U)=:=true andalso maps:get(confirmations,U)>=maps:get(minconf,P),
                prepared_inputs_no_longer_reserved)
    end,Spent),
    Free=lists:sum([maps:get(sats,U)||U<-Outputs,maps:get(reserved,U)=:=false,
                  maps:get(confirmations,U)>=maps:get(minconf,P)]),
    require(Free>=maps:get(reserve_sats,P),node_wallet_reserve_changed),
    Pending=P#{state=>broadcast_pending,broadcast_attempt_ms=>Now},save(Pending),
    try
        Reply=W:send(maps:get(txid,P)),
        require(valid_txid(field(txid,Reply,undefined))=:=maps:get(txid,P),wallet_transaction_id_mismatch),
        Done=Pending#{state=>awaiting_exchange_deposit},save(Done),public(Done)
    catch Class:Reason:Stack ->
        save(Pending#{state=>broadcast_unknown,last_error=>damage_mm_coinstore:safe_exception(Class,Reason,Stack)}),
        erlang:raise(Class,Reason,Stack)
    end.

discard_with(Id,_A,W)->
    P=load(Id),
    require(lists:member(maps:get(state,P),[prepared,prepared_unverified,discard_pending]),
            topup_cannot_discard_after_broadcast_attempt),
    Txid=maps:get(txid,P),Info=W:info(),ensure_mainnet(Info),
    require(maps:get(node_id,Info)=:=maps:get(wallet_node_id,P),node_wallet_identity_changed),
    Pending=P#{state=>discard_pending},save(Pending),
    R=W:discard(Txid),require(valid_txid(field(txid,R,undefined))=:=Txid,wallet_transaction_id_mismatch),
    Done=Pending#{state=>discarded},save(Done),public(Done).

refresh_with(Id,A,W)->
    P=load(Id),
    case maps:get(state,P) of
        credited -> public(P);
        Phase when Phase=:=broadcast_pending;Phase=:=broadcast_unknown;Phase=:=awaiting_exchange_deposit ->
            C=A:credentials(),Uid=verified_uid(A,C),
            require(Uid=:=maps:get(exchange_uid,P),exchange_account_identity_changed),
            Rows=A:btc_deposits(C),
            case verified_deposit(P,Rows) of
                {ok,D}->
                    %% The real authenticated exchange record, not a node
                    %% broadcast or a wallet payment, marks this as credited.
                    Done=P#{state=>credited,deposit_id=>field(id,D,undefined),
                            credited_ms=>erlang:system_time(millisecond)},save(Done),public(Done);
                pending ->
                    Seen=try lists:any(fun(T)->field(hash,T,undefined)=:=maps:get(txid,P) end,W:transactions())
                         catch _:_ -> false end,
                    Updated=P#{wallet_transaction_seen=>Seen,last_checked_ms=>erlang:system_time(millisecond)},
                    save(Updated),public(Updated)
            end;
        _ -> public(P)
    end.
verified_deposit(P,Rows) when is_list(Rows),length(Rows)=<1000 ->
    Matches=[D||D<-Rows,is_map(D),tx_matches(field(txId,D,undefined),P)],
    case Matches of
        []->pending;
        [D]->
            require(upper(field(symbol,D,undefined))=:= <<"BTC">> andalso
                    upper(field(chainName,D,undefined))=:= <<"BTC">>,deposit_identity_mismatch),
            require(lists:member(field(internalType,D,undefined),[0,<<"0">>]),deposit_identity_mismatch),
            case lists:member(field(status,D,undefined),[1,<<"1">>]) andalso field(lockAccount,D,true)=:=false of
                false->pending;
                true->
                    require(dec(field(amount,D,undefined))=:=maps:get(amount_sats,P)*10000000000,
                            deposit_amount_mismatch),{ok,D}
            end;
        _->error(ambiguous_deposit_records)
    end.
tx_matches(B,P) when is_binary(B) ->
    case binary:split(string:lowercase(B),<<":">>) of
        [Id]->Id=:=maps:get(txid,P);
        [Id,N]->Id=:=maps:get(txid,P) andalso N=:=integer_to_binary(maps:get(deposit_vout,P));
        _->false
    end;
tx_matches(_,_) -> false.

request(P) when is_map(P)->
    require(maps:keys(maps:without([amount_sats,max_fee_sats,reserve_sats,minconf,feerate,expected_address],P))=:=[],
            invalid_topup_request),
    M=maps:merge(#{minconf=>1,feerate=><<"normal">>},P),
    lists:foreach(fun({K,Lo,Hi})->V=maps:get(K,M),
        require(is_integer(V) andalso V>=Lo andalso V=<Hi,invalid_topup_limit)
    end,[{amount_sats,1,2100000000000000},{max_fee_sats,1,10000000},
         {reserve_sats,0,2100000000000000},{minconf,1,10000}]),
    Address=maps:get(expected_address,M),require(is_binary(Address) andalso byte_size(Address)>0 andalso byte_size(Address)=<128,
                                               invalid_deposit_address),
    Rate=maps:get(feerate,M),
    require(lists:member(Rate,[<<"normal">>,<<"slow">>]) orelse valid_rate(Rate),invalid_topup_feerate),M.
valid_rate(B) when is_binary(B),byte_size(B)=<16 ->
    re:run(B,<<"^[1-9][0-9]{0,7}perkw$">>,[{capture,none}])=:=match;
valid_rate(_)->false.
select_inputs(Outputs,Need,Reserve,MinConf)->
    Free=[U||U<-Outputs,maps:get(reserved,U)=:=false,maps:get(confirmations,U)>=MinConf],
    Total=lists:sum([maps:get(sats,U)||U<-Free]),
    Candidates=lists:sort(fun(A,B)->maps:get(sats,A)=<maps:get(sats,B) end,
                         [U||U<-Free,maps:get(native_segwit,U)=:=true]),
    Selected=select(Candidates,Need,0,[]),
    require(Total-lists:sum([maps:get(sats,U)||U<-Selected])>=Reserve,
            insufficient_untouched_node_wallet_reserve),Selected.
select(_,Need,Total,Acc) when Total>=Need -> lists:reverse(Acc);
select([U|Rest],Need,Total,Acc) when length(Acc)<100 -> select(Rest,Need,Total+maps:get(sats,U),[U|Acc]);
select(_,_,_,_) -> error(insufficient_confirmed_native_segwit_funds).

verified_uid(A,C)->
    #{uid:=Uid}=A:snapshot(C),
    Expected=lists:usort([U||S<-[<<"DAMAGEUSDT">>,<<"BTCUSDT">>],
        U<-[maps:get(expected_uid,damage_mm_config:load(S))],U=/=undefined]),
    require(Expected=:=[Uid],topup_requires_matching_pinned_exchange_account),Uid.
ensure_mainnet(#{network:= <<"bitcoin">>,node_id:=Id}) when is_binary(Id),byte_size(Id)>0 -> ok;
ensure_mainnet(_)->error(node_wallet_not_bitcoin_mainnet).
ensure_idle()->case current() of
    none->ok;
    Id->P=load(Id),require(lists:member(maps:get(state,P),[credited,discarded]),unresolved_node_topup)
end.
approval(P)->hex(crypto:hash(sha256,term_to_binary(maps:with(
    [id,request_id,allocation_request_hash,allocation,exchange_uid,wallet_node_id,network,address,chain,amount_sats,fee_sats,max_fee_sats,
     reserve_sats,minconf,feerate,created_ms,expires_ms,txid,deposit_vout,spent_inputs],P),[deterministic]))).
public(P)->maps:with([id,request_id,allocation,state,wallet,exchange_uid,wallet_node_id,network,address,chain,
    amount_sats,fee_sats,max_fee_sats,reserve_sats,minconf,feerate,deposit_min_btc,
    created_ms,expires_ms,txid,deposit_vout,approval_hash,broadcast_attempt_ms,
    deposit_id,credited_ms,wallet_transaction_seen,last_checked_ms,last_error],P).
current()->maps:get(current,damage_mm_disk:read(index_path(),#{current=>none})).
index_path()->filename:join([damage_mm_disk:root(),"node-btc-topups","index.state"]).
path(Id)->
    require(is_binary(Id) andalso byte_size(Id)=:=32,invalid_topup_id),
    require(re:run(Id,<<"^[0-9a-f]{32}$">>,[{capture,none}])=:=match,invalid_topup_id),
    filename:join([damage_mm_disk:root(),"node-btc-topups",binary_to_list(Id)++".state"]).
load(Id)->
    P=damage_mm_disk:read(path(Id),#{}),require(maps:get(id,P,undefined)=:=Id,topup_not_found),P.
save(P)->damage_mm_disk:write(path(maps:get(id,P)),P).
valid_txid(B) when is_binary(B),byte_size(B)=:=64 ->
    _=damage_mm_topup_tx:unhex(B),string:lowercase(B);
valid_txid(_)->error(invalid_wallet_transaction_id).
upper(B) when is_binary(B)->string:uppercase(B);
upper(_)->undefined.
require(true,_)->ok;
require(false,R)->error(R).

%% One-shot operator allocation. mode=send is explicit authority to prepare
%% and broadcast ONCE within the supplied limits to the authenticated, pinned
%% Coinstore account. No timer calls this function. The default is read-only.
allocate(Amount,Options) when is_map(Options)->allocate(Options#{amount=>Amount});
allocate(_,_) -> {error,invalid_allocation_request}.
allocate(Options)->locked(fun()->allocate_with(Options,damage_mm_coinstore,damage_mm_topup_wallet) end).

allocate_with(Options,A,W)->
    P=damage_mm_allocation:options(Options),
    case maps:get(mode,P) of
        preview->allocation_plan(P,A,W);
        _->allocation_once(P,A,W)
    end.

allocation_plan(P,A,W)->
    C=A:credentials(),Uid=verified_uid(A,C),D=A:btc_deposit(C),
    Address=maps:get(address,D),Script=W:address(Address),_=damage_mm_topup_tx:unhex(Script),
    Info=W:info(),ensure_mainnet(Info),Size=damage_mm_allocation:size(P,Info),
    N=maps:get(amount_sats,Size),
    require(N*10000000000>=dec(maps:get(deposit_min_btc,D)),below_exchange_deposit_minimum),
    _=damage_mm_allocation:select_inputs(maps:get(outputs,Info),N+maps:get(max_fee_sats,Size),
                    maps:get(reserve_sats,P),maps:get(minconf,P)),
    Size#{mode=>preview_only,wallet=>cln_onchain,network=><<"bitcoin">>,chain=><<"BTC">>,
          exchange_uid=>Uid,wallet_node_id=>maps:get(node_id,Info),address=>Address,
          deposit_min_btc=>maps:get(deposit_min_btc,D),fee_sats=>null,
          minconf=>maps:get(minconf,P),feerate=>maps:get(feerate,P),
          fee_note=>fee_is_verified_after_preparation,
          request_id=>maps:get(request_id,P,undefined)}.

allocation_once(P,A,W)->
    Key=maps:get(request_id,P),Hash=damage_mm_allocation:request_hash(P),
    ReceiptPath=allocation_path(Key),
    case damage_mm_disk:read(ReceiptPath,#{}) of
        #{id:=Id,request_hash:=Hash,request_id:=Key}=Receipt->
            case filelib:is_regular(path(Id)) of
                true->
                    %% Never recompute a percentage or build a second tx on a
                    %% retry, including after restart or after exchange credit.
                    Stored=load(Id),
                    case {maps:get(mode,P),maps:get(state,Stored)} of
                        {send,prepared}->confirm_allocation(Id,A,W);
                        _->(public(Stored))#{replayed=>true}
                    end;
                false->
                    %% A preflight/auth failure before the wallet attempt is
                    %% retryable, using the ORIGINAL bound amount/address.
                    %% A missing journal after an attempt is never retryable.
                    require(maps:get(stage,Receipt,undefined)=:=not_started,
                            unresolved_allocation_request),
                    allocation_start(P,Receipt,A,W)
            end;
        Empty when map_size(Empty)=:=0 ->
            ensure_idle(),Plan=allocation_plan(P,A,W),
            Id=hex(crypto:strong_rand_bytes(16)),
            Meta=#{id=>Id,request_id=>Key,allocation_request_hash=>Hash,
                   allocation=>maps:without([mode,fee_sats,fee_note],Plan)},
            Raw=#{amount_sats=>maps:get(amount_sats,Plan),
                  max_fee_sats=>maps:get(max_fee_sats,Plan),
                  reserve_sats=>maps:get(reserve_sats,P),minconf=>maps:get(minconf,P),
                  feerate=>maps:get(feerate,P),expected_address=>maps:get(address,Plan)},
            %% Durable request binding precedes any wallet mutation.
            Receipt=#{id=>Id,request_id=>Key,request_hash=>Hash,stage=>not_started,
                      request=>Raw,meta=>Meta},
            damage_mm_disk:write(ReceiptPath,Receipt),
            allocation_start(P,Receipt,A,W);
        _->error(allocation_request_id_conflict)
    end.
allocation_start(P,Receipt,A,W)->
    Id=maps:get(id,Receipt),
    Ready=prepare_internal(maps:get(request,Receipt),A,W,maps:get(meta,Receipt)),
    case maps:get(mode,P) of
        prepare->Ready;
        send->confirm_allocation(Id,A,W)
    end.
allocation_mark_preparing(#{request_id:=Key,id:=Id,allocation_request_hash:=Hash})->
    Path=allocation_path(Key),
    R=damage_mm_disk:read(Path,#{}),
    require(maps:get(id,R,undefined)=:=Id andalso maps:get(request_hash,R,undefined)=:=Hash,
            allocation_request_id_conflict),
    damage_mm_disk:write(Path,R#{stage=>preparing});
allocation_mark_preparing(_)->ok.

confirm_allocation(Id,A,W)->
    Stored=load(Id),
    confirm_with(Id,maps:get(approval_hash,Stored),A,W).
check_allocation_identity(#{allocation:=Plan},Uid,Info)->
    require(maps:get(exchange_uid,Plan)=:=Uid,exchange_account_identity_changed),
    require(maps:get(wallet_node_id,Plan)=:=maps:get(node_id,Info),node_wallet_identity_changed);
check_allocation_identity(_,_,_)->ok.
allocation_path(Key)->
    %% The caller validates bounded opaque IDs. Hash before constructing paths.
    Hash=hex(crypto:hash(sha256,Key)),
    filename:join([damage_mm_disk:root(),"node-btc-topups","requests",binary_to_list(Hash)++".state"]).
