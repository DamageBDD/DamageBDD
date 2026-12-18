%% Apache-2.0. Mainnet Superhero V2. All reads use unsigned, pinned dry runs.
%% Never call damage_ae:contract_query here: its fallback can broadcast.
-module(damage_mm_aedex_chain).

-export([contracts/0, snapshot/2, run/2, receipt/2, inspect/2, contract/1]).
-ifdef(TEST).
-export([build/3,decode/4,parse_receipt/3,position/10,asset/2]).
-endif.
-define(TIMEOUT, 20000).
-define(DAMAGE, <<"ct_m3Cty31JxWHmJFMGuFCTpedDHuMLCit2Qup57qawmEWmcJnCk">>).
-define(WAE, <<"ct_J3zBY8xxjsRr3QojETNw48Eb38fjvEuJKkQ6KzECvubvEcvCa">>).
-define(FACTORY, <<"ct_2mfj3FoZxnhkSw5RZMcP8BfPoB1QR4QiYGNCdkAvLZ1zfF6paW">>).
-define(ROUTER, <<"ct_azbNZ1XrPjXfqBqbAh1ffLNTQ1sbnuUDFvJrXjYz7JQA1saQ3">>).

contracts() ->
    #{network => <<"ae_mainnet">>, damage => ?DAMAGE, wae => ?WAE,
      router => ?ROUTER, factory => ?FACTORY}.

get_json(S, Path) ->
    case damage_ae_node_pool:get(S, Path, ?TIMEOUT) of
        {ok, #{status := 200, body := B}} -> json(B);
        _ -> error(aedex_node_unavailable)
    end.

json(B) when is_binary(B), byte_size(B) =< 2097152 ->
    jsx:decode(B, [return_maps, strict]).

network(S) ->
    #{<<"network_id">> := Network} = get_json(S, "v3/status"),
    true = Network =:= <<"ae_mainnet">> andalso
        iolist_to_binary(vanillae:network_id()) =:= Network orelse error(wrong_network),
    ok.

%% Only a separately reviewed asset may enter the V2 router. Never infer
%% identity from symbol. Keep the V1 and migration settings separate.
inspect(S, <<"ct_",_/binary>>=Id) ->
    ok = network(S),
    _ = raw(Id),
    #{<<"bytecode">> := Code} = get_json(S, <<"v3/contracts/",Id/binary,"/code">>),
    {contract_bytearray, Bytes} = aeser_api_encoder:decode(Code),
    true = byte_size(Bytes)>0,
    #{contract => Id, code_sha256 => binary:encode_hex(crypto:hash(sha256,Bytes),lowercase)}.

asset(S) ->
    asset(application:get_env(damage, aedex_token, legacy),fun(Id) -> inspect(S,Id) end).

asset(Setting,Inspect) ->
    case Setting of
        legacy -> #{mode=>legacy,contract=>?DAMAGE,symbol=><<"DAMAGE">>};
        #{contract:= <<"ct_",_/binary>>=Token,mode:=migrated,code_sha256:=Digest}=Config
          when map_size(Config)=:=3, is_binary(Digest), byte_size(Digest)=:=64,
               Token=/=?DAMAGE, Token=/=?WAE,
               Token=/=?ROUTER, Token=/=?FACTORY ->
            #{contract:=Token,code_sha256:=Actual} = Inspect(Token),
            true = Digest=:=Actual orelse error(aedex_code_mismatch),
            Config#{symbol=><<"DAMAGE">>};
        _ -> error(invalid_aedex_token)
    end.

snapshot(S, Owner) ->
    ok = network(S),
    #{contract:=Token,symbol:=Symbol}=Asset = asset(S),
    #{<<"hash">> := Top, <<"height">> := Height, <<"time">> := Time} =
        get_json(S, "v3/headers/top"),
    true = is_integer(Height) andalso Height > 0 andalso is_integer(Time),
    Age = erlang:system_time(millisecond) - Time,
    true = Age >= -30000 andalso Age < 900000 orelse error(stale_chain_head),
    match = re:run(Top, <<"^[km]h_[a-zA-Z0-9]{40,60}\\z">>, [{capture,none}]),
    _ = raw(Owner),
    #{<<"id">> := Owner, <<"balance">> := AE, <<"nonce">> := Nonce} =
        get_json(S, <<"v3/accounts/",Owner/binary,"/hash/",Top/binary>>),
    C = #{asset => Asset, session => S, owner => Owner, top => Top, height => Height,
          nonce => nat(Nonce)+1, ttl => Height+3, gas_price => damage_ae:gas_price(),
          ae_balance => nat(AE)},
    {[Factory,Wae,Meta,Pair,Damage,Allowance],_} = run(C, [
        {?ROUTER,factory,[],0}, {?ROUTER,wae,[],0}, {Token,meta_info,[],0},
        {?FACTORY,get_pair,[{ct,Token},{ct,?WAE}],0},
        balance(Token, Owner), allowance(Token, Owner)]),
    ?FACTORY = contract(Factory),
    ?WAE = contract(Wae),
    {tuple,{_,Symbol,8}} = Meta,
    Pool = case Pair of
        {variant,[0,1],0,{}} -> absent;
        {variant,[0,1],1,{Id}} -> pool(C, contract(Id))
    end,
    case Asset of
        #{mode:=migrated} ->
            {[Legacy],_} = run(C,[{Token,legacy_token,[],0}]),
            ?DAMAGE = contract(Legacy);
        _ -> ok
    end,
    C#{damage_balance => quantity(Damage), allowance => opt(Allowance), pool => Pool}.

pool(#{owner := Owner, asset:=#{contract:=Token}}=C, Id) ->
    {[Factory,T0,T1,Reserves,Supply,LP,Allowance,D,A,Held],_} = run(C, [
        {Id,factory,[],0}, {Id,token0,[],0}, {Id,token1,[],0},
        {Id,get_reserves,[],0}, {Id,total_supply,[],0},
        balance(Id, Owner), allowance(Id, Owner), balance(Token,Id),
        balance(?WAE,Id), balance(Id,Id)]),
    ?FACTORY = contract(Factory),
    position(Token,Id,T0,T1,Reserves,Supply,LP,Allowance,{D,A},Held).

position(Token,Id,T0,T1,Reserves,Supply,LP,Allowance,{D,A},Held) ->
    {tuple,{X,Y,_}} = Reserves,
    {RD,RA} = case {contract(T0),contract(T1)} of
        {Token,?WAE} -> {X,Y};
        {?WAE,Token} -> {Y,X};
        _ -> error(wrong_pool_tokens)
    end,
    #{id => Id, damage => nat(RD), ae => nat(RA), supply => nat(Supply),
      lp => quantity(LP), allowance => opt(Allowance),
      synchronized => quantity(D) =:= RD andalso quantity(A) =:= RA,
      held_lp => quantity(Held)}.

balance(Token, Account) -> {Token,balance,[{ak,Account}],0}.
allowance(Token, Owner) -> {Token,allowance,[{allowance,Owner,?ROUTER}],0}.

nat(N) when is_integer(N), N >= 0, N < 1 bsl 256 -> N.
opt({variant,[0,1],0,{}}) -> none;
opt({variant,[0,1],1,{N}}) -> nat(N).
quantity(V) -> case opt(V) of none -> 0; N -> N end.

raw(<<"ct_",_/binary>>=Id) ->
    {contract_pubkey, <<Bytes:32/binary>>} = aeser_api_encoder:decode(Id),
    Id = aeser_api_encoder:encode(contract_pubkey, Bytes), Bytes;
raw(<<"ak_",_/binary>>=Id) ->
    {account_pubkey, <<Bytes:32/binary>>} = aeser_api_encoder:decode(Id),
    Id = aeser_api_encoder:encode(account_pubkey, Bytes), Bytes.

contract({contract, <<Bytes:32/binary>>}) ->
    aeser_api_encoder:encode(contract_pubkey, Bytes).

arg({ct,C}) -> {contract,raw(C)};
arg({ak,A}) -> {address,raw(A)};
arg({allowance,Owner,Spender}) -> {tuple,{{address,raw(Owner)},{address,raw(Spender)}}};
arg({some,I}) -> {variant,[0,1],1,{I}};
arg(I) when is_integer(I) -> I.

%% Each list is one sequential simulation in transient state. Only the first
%% transaction is eligible for review. A simulated approval never gives the
%% following simulated operations authority to be signed.
run(#{session := S, top := Top, nonce := N}=C, Calls) ->
    Built = [build(C,Call,Nonce) ||
             {Call,Nonce} <- lists:zip(Calls,lists:seq(N,N+length(Calls)-1))],
    Body = #{top => Top, accounts => [], txs => [#{tx=>maps:get(tx,B)} || B <- Built]},
    Reply = case damage_ae_node_pool:post_json(S,"v3/dry-run",Body,?TIMEOUT) of
        {ok,#{status := 200, body := Response}} -> json(Response);
        _ -> error(aedex_dry_run_unavailable)
    end,
    #{<<"results">> := Results} = Reply,
    Values = [decode(R,Call,C,Nonce) ||
        {R,Call,Nonce} <- lists:zip3(Results,Calls,lists:seq(N,N+length(Calls)-1))],
    {Values, hd(Built)}.

build(#{owner:=Owner,gas_price:=Price,ttl:=TTL}, {Target,F,Args,Amount}, Nonce) ->
    {ok,Data} = aeb_fate_abi:create_calldata(atom_to_list(F),[arg(A) || A <- Args]),
    Gas = case F of
        add_liquidity_ae -> 2400000;
        remove_liquidity_ae -> 850000;
        _ -> 100000
    end,
    {ok,#{tx:=Tx, fee:=Fee, gas_limit:=Limit}} =
        damage_ae:prepare_fate_call(Owner,Target,Data,Amount,Nonce,Gas,Price,TTL),
    #{tx=>Tx, max_fee=>Fee+Limit*Price}.

decode(#{<<"result">> := <<"ok">>, <<"call_obj">> :=
         #{<<"return_type">> := <<"ok">>, <<"return_value">> := Encoded,
           <<"caller_id">> := Owner, <<"caller_nonce">> := Nonce,
           <<"contract_id">> := Target}}, {Target,_,_,_}, #{owner:=Owner}, Nonce) ->
    {ok,Value} = vanillae:decode_bytearray_fate(Encoded),
    Value;
decode(_, {_,F,_,_}, _, _) -> error({simulation_failed,F}).

%% Resolve only the previously checkpointed signed-envelope hash. Never
%% infer execution from a nonce move, an HTTP acknowledgement or a timeout.
receipt(S, #{tx_hash:=Hash,ttl:=TTL}=Pending) ->
    ok = network(S),
    {tx_hash, <<_:256>>} = aeser_api_encoder:decode(Hash),
    Path = <<"v3/transactions/",Hash/binary>>,
    case damage_ae_node_pool:get(S,Path,?TIMEOUT) of
        {ok,#{status:=200,body:=Body}} ->
            Tx = json(Body),
            Info = get_json(S, <<Path/binary,"/info">>),
            parse_receipt(Pending,Tx,Info);
        {ok,#{status:=404}} ->
            #{<<"height">>:=H} = get_json(S,"v3/headers/top"),
            case is_integer(H) andalso H>TTL of
                true -> {unresolved,missing_after_ttl};
                false -> {unresolved,not_seen}
            end;
        _ -> error(aedex_node_unavailable)
    end.

parse_receipt(#{tx_hash:=Hash,owner:=Owner,nonce:=N,contract:=Target},Tx,Info) ->
    #{<<"hash">> := Hash, <<"block_height">> := Height, <<"tx">> :=
      #{<<"caller_id">> := Owner, <<"contract_id">> := Target, <<"nonce">> := N}} =
        Tx,
    true = is_integer(Height) andalso Height > 0,
    #{<<"call_info">> := #{<<"caller_id">> := Owner, <<"contract_id">> := Target,
      <<"caller_nonce">> := N, <<"height">> := Height, <<"return_type">> := Type}=Call} =
        Info,
    case Type of
        <<"ok">> ->
            {ok,V} = vanillae:decode_bytearray_fate(maps:get(<<"return_value">>,Call)),
            {ok,Height,V};
        <<"revert">> -> {rejected,Height};
        <<"error">> -> {rejected,Height}
    end.
