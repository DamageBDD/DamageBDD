%% Apache-2.0. Operator shell for one mainnet DAMAGE V2 / native AE pool.
%% Neither starts a market maker nor changes billing or token migration state.
-module(damage_mm_aedex).
-export([contracts/0, inspect/1, status/0, estimate_create/2,
         create_preview/2, add_preview/3, remove_preview/2, revoke_preview/1,
         confirm/2, journal/0, reconcile/0]).
-ifdef(TEST).
-export([review/4, verify/3, submit/4, settle/2]).
-endif.
-define(CHAIN, damage_mm_aedex_chain).
-define(PLAN, damage_mm_aedex_plan).
-define(WINDOW, 120000).
-import(damage_mm_aedex_math, [text/2]).

contracts() ->
    (?CHAIN:contracts())#{legacy_pool_blocked=>legacy_origin_transfer,
                          configured_mode=>case application:get_env(damage,aedex_token,legacy) of
                              legacy -> legacy;
                              #{mode:=migrated} -> migrated;
                              _ -> invalid
                          end}.

inspect(Id) -> safe(fun() -> {ok,?CHAIN:inspect(session(),Id)} end).

status() ->
    safe(fun() ->
        #{asset:=Asset,owner:=Owner,top:=Top,height:=H,damage_balance:=D,
          ae_balance:=A,allowance:=Allowance,pool:=Pool} = ?CHAIN:snapshot(session(),owner()),
        J = read(),
        Checks = [{legacy_origin_transfer,maps:get(mode,Asset)=:=legacy},
                  {pending_transaction,maps:get(pending,J)=/=none},
                  {unsynchronized_reserves,is_map(Pool) andalso not maps:get(synchronized,Pool)},
                  {pair_holds_lp,is_map(Pool) andalso maps:get(held_lp,Pool)>0}],
        {ok,#{mode=>read_only,network=><<"ae_mainnet">>,asset=>Asset,owner=>Owner,
              height=>H,top=>Top,pool=>?PLAN:pool_view(Pool),
              damage_balance=>text(damage,D),ae_balance=>text(ae,A),
              damage_allowance=>case Allowance of none -> none; _ -> text(damage,Allowance) end,
              pool_blockers=>[K || {K,true} <- Checks],pending=>maps:get(pending,J)}}
    end).

%% Arithmetic only. Has no confirmation, account or price-feed authority.
estimate_create(Damage,AE) ->
    safe(fun() ->
        Q = damage_mm_aedex_math:quote(create,#{damage=>Damage,ae=>AE},absent,0),
        #{damage:=D,ae:=A} = Q,
        {ok,#{mode=>arithmetic_only,amounts=>?PLAN:amounts(Q),
              initial_ae_per_damage=>?PLAN:price(D,A),locked_lp_atoms=>1000}}
    end).

create_preview(Damage,AE) -> preview({create,#{damage=>Damage,ae=>AE},0}).
add_preview(Damage,AE,Bps) -> preview({add,#{damage=>Damage,ae=>AE},Bps}).
remove_preview(LP,Bps) -> preview({remove,#{lp=>LP},Bps}).
revoke_preview(Asset) when Asset=:=damage; Asset=:=lp -> preview({revoke,Asset});
revoke_preview(_) -> {error,invalid_allowance_asset}.

preview(Request) ->
    safe(fun() ->
        case {application:get_env(damage,aedex_token,legacy),Request} of
            {legacy,{revoke,_}} -> ok;
            {legacy,_} -> error(legacy_origin_transfer);
            _ -> ok
        end,
        clear_pending(),
        C = ?CHAIN:snapshot(session(),owner()),
        {P,_} = review(C,Request,now_ms()+?WINDOW,fun ?CHAIN:run/2),
        fresh(P,now_ms()),
        {ok,P}
    end).

review(#{pool:=#{lp:=L}}=C,{remove,#{lp:=all},Bps},End,Sim) ->
    review(C,{remove,#{lp=>text(lp,L)},Bps},End,Sim);
review(C,Request,End,Sim) ->
    ?PLAN:prepare(C,Request,End,Sim).

confirm(P,Approval) ->
    safe(fun() ->
        verify(P,Approval,now_ms()),
        #{owner:=O,request:=Req,expires_ms:=End,ttl:=TTL} = P,
        require(O=:=owner(),wallet_changed),
        locked(O,fun(S,Send) ->
            clear_pending(),
            fresh(P,now_ms()),
            C = ?CHAIN:snapshot(S,O),
            H = maps:get(height,C),
            require(is_integer(TTL) andalso TTL>H andalso TTL=<H+3,expired_block_ttl),
            {Current,Tx} = review(C#{ttl:=TTL},Req,End,fun ?CHAIN:run/2),
            require(Current=:=P,preview_changed),
            submit(P,Tx,Send,fun(Pending) -> ?CHAIN:receipt(S,Pending) end)
        end)
    end).

verify(#{mode:=review_only,confirmation:=Digest}=P,{confirm_aedex,Digest},Now)
  when is_binary(Digest),byte_size(Digest)=:=64 ->
    Expected = binary:encode_hex(crypto:hash(sha256,
        term_to_binary(maps:remove(confirmation,P),[deterministic])),lowercase),
    require(Digest=:=Expected,preview_changed),
    fresh(P,Now);
verify(_,_,_) -> error(explicit_confirmation_required).

fresh(#{expires_ms:=End},Now) ->
    require(is_integer(End) andalso End>Now andalso End=<Now+?WINDOW,expired_preview).

%% Every new transaction has its own explicit approval. Persist only public
%% details and the local hash before posting. Even a lost POST cannot authorize
%% a second attempt. Nonces prevent replay across otherwise identical reviews.
submit(#{tx_sha256:=Digest}=P,Tx,Send,ReadReceipt) ->
    require(Digest=:=binary:encode_hex(crypto:hash(sha256,Tx),lowercase),preview_changed),
    fresh(P,now_ms()),
    unused(P,clear_journal()),
    Save = fun(<<"th_",_/binary>>=Hash) ->
        fresh(P,now_ms()),
        J = clear_journal(),
        unused(P,J),
        Pending = maps:with([owner,nonce,contract,step,ttl,asset,amounts,confirmation,
                             tx_sha256,requires_new_preview],P),
        save(J#{pending:=Pending#{tx_hash=>Hash}})
    end,
    Result = try Send(Tx,Save) catch _:_ -> unknown end,
    case read() of
        #{pending:=none} ->
            case Result of
                {not_submitted,R} when is_atom(R) -> {error,R};
                _ -> {error,operation_interrupted_check_journal}
            end;
        #{pending:=Record} -> settle(Record,ReadReceipt)
    end.

unused(#{owner:=O,nonce:=N},#{history:=History}) ->
    require(not lists:any(fun(#{owner:=Account,nonce:=Used}) ->
        Account=:=O andalso Used>=N
    end,History),nonce_already_mined).

journal() -> safe(fun() -> {ok,read()} end).

reconcile() ->
    safe(fun() ->
        case read() of
            #{pending:=none} -> {ok,none};
            #{pending:=#{owner:=O}} ->
                locked(O,fun(S,_) ->
                    case read() of
                        #{pending:=none} -> {ok,none};
                        #{pending:=#{owner:=O}=Record} ->
                            settle(Record,fun(Pending) -> ?CHAIN:receipt(S,Pending) end)
                    end
                end)
        end
    end).

settle(#{tx_hash:=Hash}=Record,Lookup) ->
    try
        #{pending:=Record,history:=History}=J = read(),
        Terminal = case Lookup(Record) of
            {ok,H,Value} when is_integer(H), H>0 ->
                try ?PLAN:receipt(Record,Value) of
                    Verified -> Record#{status=>mined,height=>H,result=>Verified}
                catch _:_ -> throw({unresolved,mined_result_mismatch}) end;
            {rejected,H} when is_integer(H), H>0 ->
                Record#{status=>rejected,height=>H};
            {unresolved,Reason} -> throw({unresolved,Reason})
        end,
        ok = save(J#{pending:=none,history:=lists:sublist([Terminal|History],32)}),
        case maps:get(status,Terminal) of
            rejected -> {error,Terminal};
            mined -> {ok,Terminal}
        end
    catch
        throw:{unresolved,R} when R=:=mined_result_mismatch; R=:=missing_after_ttl ->
            {error,#{status=>pending,tx_hash=>Hash,reason=>R,action=>manual_review}};
        _:_ -> {error,#{status=>pending,tx_hash=>Hash,action=>reconcile}}
    end.

locked(O,Fun) ->
    case damage_ae:with_ae_account_session(O,Fun) of
        {ok,_}=Ok -> Ok;
        {error,R}=Error when is_atom(R) -> Error;
        {error,#{status:=_}}=Error -> Error;
        _ -> {error,account_session_unavailable}
    end.
session() ->
    case damage_ae_node_pool:checkout() of
        {ok,S} -> S;
        _ -> error(aedex_node_unavailable)
    end.
owner() ->
    case secrets:node_wallet_address() of
        {ok,<<"ak_",_/binary>>=O} -> O;
        _ -> error(node_wallet_unavailable)
    end.

now_ms() -> erlang:system_time(millisecond).
path() -> filename:join(damage_mm_disk:root(),"aedex-mainnet.v1").
save(J) -> damage_mm_disk:write(path(),J).
read() ->
    %% Register all atoms used by the [safe] decoder before a cold read.
    {module,?PLAN}=code:ensure_loaded(?PLAN),
    {module,?CHAIN}=code:ensure_loaded(?CHAIN),
    case damage_mm_disk:read(path(),#{version=>1,pending=>none,history=>[]}) of
        #{version:=1,pending:=Pending,history:=History}=J
          when is_list(History), (Pending=:=none orelse is_map(Pending)) -> J;
        _ -> error(corrupt_market_maker_state)
    end.
clear_pending() -> _ = clear_journal(), ok.
clear_journal() ->
    case read() of
        #{pending:=none}=J -> J;
        _ -> error(pending_transaction)
    end.

require(true,_) -> ok;
require(false,R) -> error(R).
safe(F) ->
    try F() catch
        error:{simulation_failed,Step} when is_atom(Step) -> {error,{simulation_failed,Step}};
        error:{badmatch,_} -> {error,aedex_response_mismatch};
        error:R when is_atom(R) -> {error,R};
        _:_ -> {error,aedex_unavailable}
    end.
