%% Canonical, confirmed, fully paginated snapshots. No bounded-log replay.
%% Uses the existing vanillae compiler/transaction builder but never signs a read.
-module(damage_jabber_chain).
-export([snapshot/0, prepare/4, submit/2, verify_signed/2, decode_account/1]).

api(Method, Path, Body) ->
    C = damage_jabber:get(ae_api, #{}),
    case damage_jabber_net:request(C, Method, Path, Body) of
        {ok, 200, V} -> V;
        {ok, 404, _} -> damage_jabber:fail(chain_not_found);
        _ -> damage_jabber:fail(chain_unavailable)
    end.
source() -> damage_ae:contract_path("contracts/jabber_registry.aes").
registry() -> damage_jabber:get(registry_contract, <<>>).

prepare(Owner, Function, Args, DeadlineSeconds) ->
    Network = damage_jabber:bin(vanillae:network_id()),
    case Network =:= damage_jabber:get(network_id, <<>>) of
        true -> ok;
        false -> damage_jabber:fail(network_mismatch)
    end,
    EncodedArgs = Args ++ [integer_to_list(DeadlineSeconds * 1000)],
    Tx = damage_ae:contract_call_prepare_tx(#{public_key => Owner}, registry(), source(),
                                          Function, EncodedArgs),
    {ok, damage_jabber:bin(Tx)}.

%% Only a one-signature ordinary account transaction is supported in v1.
%% Compare the exact inner bytes, verify the owner/network signature, then broadcast.
verify_signed(Intent, Signed) ->
    try
        {transaction, UnsignedBin} = aeser_api_encoder:decode(maps:get(unsigned_tx, Intent)),
        {transaction, SignedBin} = aeser_api_encoder:decode(Signed),
        [<<11>>, <<1>>, [Signature], UnsignedBin] = aeser_rlp:decode(SignedBin),
        true = byte_size(Signature) =:= 64,
        {account_pubkey, Pub} = aeser_api_encoder:decode(maps:get(owner, Intent)),
        Network = maps:get(network_id, Intent),
        RawOK = crypto:verify(eddsa, none, <<Network/binary, UnsignedBin/binary>>,
                              Signature, [Pub, ed25519]),
        %% Lima permits both full bytes and BLAKE2b-256 signing. Not truncated BLAKE2b-512.
        true = RawOK orelse crypto:verify(eddsa, none,
            <<Network/binary, (enacl:generichash(32, UnsignedBin))/binary>>, Signature, [Pub, ed25519]),
        ok
    catch _:_ -> {error, invalid_signed_transaction}
    end.
submit(Intent, Signed) ->
    ok = damage_jabber:need(verify_signed(Intent, Signed)),
    case damage_jabber_net:request(damage_jabber:get(ae_api, #{}), post,
                                   <<"/transactions">>, #{tx => Signed}) of
        {ok, 200, #{<<"tx_hash">> := Hash}} -> {ok, Hash};
        {ok, 400, _} -> {error, transaction_rejected};
        _ -> {error, broadcast_unknown}
    end.

snapshot() ->
    C = damage_jabber:config(),
    #{<<"network_id">> := Network} = api(get, <<"/status">>, undefined),
    true = Network =:= maps:get(network_id, C),
    #{<<"height">> := Tip, <<"time">> := TipTime} = api(get, <<"/key-blocks/current">>, undefined),
    Age = erlang:system_time(millisecond) - TipTime,
    true = Age >= -60000 andalso Age =< maps:get(max_tip_age_ms, C, 1800000),
    Height = Tip - maps:get(confirmations, C, 3),
    true = Height >= 0,
    AnchorPath = <<"/key-blocks/height/", (integer_to_binary(Height))/binary>>,
    #{<<"hash">> := Hash} = api(get, AnchorPath, undefined),
    Reader = maps:get(reader_account, C),
    Nonce = reader_nonce(Reader, Hash),
    {ok, ACI} = vanillae:prepare_contract(source()),
    Read = fun(F, A) -> dry_read(Reader, Nonce, Hash, ACI, F, A) end,
    1 = Read("schema_version", []),
    Domain = Read("domain", []),
    true = Domain =:= maps:get(domain, C),
    Count = Read("account_count", []),
    true = is_integer(Count) andalso Count >= 0,
    case Count =< maps:get(max_accounts, C, 1000) of
        true -> ok;
        false -> damage_jabber:fail(snapshot_capacity)
    end,
    Rows = pages(Read, 0, Count, []),
    true = length(Rows) =:= Count,
    Accounts = maps:from_list([{maps:get(owner, A), A} || A <- Rows]),
    Names = lists:usort([maps:get(localpart, A) || A <- Rows]),
    true = map_size(Accounts) =:= Count andalso length(Names) =:= Count,
    %% Abort the whole snapshot if the canonical anchor changed during pagination.
    #{<<"hash">> := Hash} = api(get, AnchorPath, undefined),
    {ok, #{accounts => Accounts, height => Height, block_hash => Hash,
           checked_at => damage_jabber:now()}}.

reader_nonce(Reader, Hash) ->
    P = <<"/accounts/", Reader/binary, "/hash/", Hash/binary>>,
    case damage_jabber_net:request(damage_jabber:get(ae_api, #{}), get, P, undefined) of
        {ok, 200, #{<<"nonce">> := N}} when is_integer(N) -> N + 1;
        {ok, 404, _} -> 1;
        _ -> damage_jabber:fail(chain_unavailable)
    end.

dry_read(Reader, Nonce, Hash, ACI, F, Args) ->
    {ok, Tx} = vanillae:contract_call(Reader, Nonce, 1000000, vanillae:min_gas_price(),
                                    vanillae:min_fee(), 0, ACI, registry(), F, Args),
    Body = #{top => Hash, accounts => [#{pub_key => Reader, amount => 1000000000000000000000000}],
             txs => [#{tx => Tx}]},
    #{<<"results">> := [#{<<"result">> := <<"ok">>, <<"call_obj">> := Call}]} =
        api(post, <<"/dry-run">>, Body),
    #{<<"return_type">> := <<"ok">>, <<"return_value">> := Encoded} = Call,
    {ok, Value} = vanillae:decode_bytearray_fate(Encoded),
    Value.

pages(_Read, Offset, Count, Acc) when Offset >= Count -> lists:reverse(Acc);
pages(Read, Offset, Count, Acc) ->
    Size = min(50, Count - Offset),
    Values = Read("accounts_page", [integer_to_list(Offset), integer_to_list(Size)]),
    true = is_list(Values) andalso length(Values) =:= Size,
    Rows = [decode_account(V) || V <- Values],
    pages(Read, Offset + Size, Count, lists:reverse(Rows, Acc)).

decode_account({tuple, T}) -> decode_account(T);
decode_account({{address, Pub}, Name, Revoked, Enabled, Blocked, Caps, Epoch, Rev})
  when is_boolean(Revoked), is_boolean(Enabled), is_boolean(Blocked),
       is_integer(Caps), Caps >= 0, Caps =< 7, is_integer(Epoch), Epoch > 0,
       is_integer(Rev), Rev > 0 ->
    #{owner => damage_jabber:bin(aeser_api_encoder:encode(account_pubkey, Pub)),
      localpart => damage_jabber:localpart(Name), revoked => Revoked,
      owner_enabled => Enabled, operator_blocked => Blocked,
      capabilities => Caps, auth_epoch => Epoch, revision => Rev};
decode_account(_) -> damage_jabber:fail(invalid_chain_record).
