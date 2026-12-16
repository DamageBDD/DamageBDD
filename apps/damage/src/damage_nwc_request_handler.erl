-module(damage_nwc_request_handler).

-author("Steven Joseph <steven@stevenjoseph.in>").
-license("Apache-2.0").

-export([handle_nip47_request/1, supported_methods/0]).

%% One read-only allowlist for both relay subscribers and the info event.
%% No node payment is safe until durable reservation, settlement and replay
%% checks cover the entire operation. Invoice creation also needs a working
%% client-specific credit path. External L402 settlement is independent.
supported_methods() ->
    [<<"get_info">>, <<"get_balance">>, <<"lookup_invoice">>, <<"list_transactions">>].

handle_nip47_request(#{<<"method">> := <<"get_info">>}) ->
    {ok, #{
        alias => <<"DamageBDD">>,
        color => <<"#f7931a">>,
        pubkey => damage_nostr:public_key_hex(),
        network => <<"bitcoin">>,
        block_height => 0,
        methods => supported_methods()
    }};
handle_nip47_request(#{<<"method">> := Method} = Req) ->
    case lists:member(Method, supported_methods()) of
        true ->
            try read(Method, Req, maps:get(<<"params">>, Req, #{}))
            catch _:_ -> {error, nwc_error(<<"INTERNAL">>, <<"Wallet read failed">>)} end;
        false ->
            {error, nwc_error(<<"RESTRICTED">>, <<"Wallet is read-only">>)}
    end;
handle_nip47_request(_) ->
    {error, nwc_error(<<"BAD_REQUEST">>, <<"Missing method">>)}.

read(<<"get_balance">>, Req, _) ->
    case resolve_request_session(Req) of
        {ok, Owner, Ct, Client} ->
            case damage_nwc_wallet:ledger_balance_msat(Owner, Ct, Client) of
                {ok, B} when is_integer(B), B >= 0 -> {ok, #{balance => B}};
                _ -> {error, nwc_error(<<"LEDGER_BALANCE_FAILED">>, <<"Balance unavailable">>)}
            end;
        {error, Code, Message} -> {error, nwc_error(Code, Message)}
    end;
read(<<"list_transactions">>, Req, Params) when is_map(Params) ->
    handle_list_transactions(Req, Params);
read(<<"lookup_invoice">>, Req, Params) when is_map(Params) ->
    %% Never pass a caller-supplied label to the node-wide CLN invoice list.
    %% Only return a matching entry in the authenticated client's history.
    case resolve_request_session(Req) of
        {ok, Owner, Ct, Client} -> lookup(Owner, Ct, Client, invoice_hash(Params));
        {error, Code, Message} -> {error, nwc_error(Code, Message)}
    end;
read(_, _, _) ->
    {error, nwc_error(<<"BAD_REQUEST">>, <<"Invalid parameters">>)}.

invoice_hash(#{<<"payment_hash">> := Hash}) -> Hash;
invoice_hash(#{<<"invoice">> := Bolt}) when is_binary(Bolt), byte_size(Bolt) > 0,
                                         byte_size(Bolt) =< 8192 ->
    case damage_cln:decode_invoice(Bolt) of
        #{payment_hash := Hash} -> Hash;
        #{<<"payment_hash">> := Hash} -> Hash;
        _ -> undefined
    end;
invoice_hash(_) -> undefined.

lookup(Owner, Ct, Client, Hash) when is_binary(Hash), byte_size(Hash) =:= 64 ->
    case damage_nwc_wallet:ledger_transactions(Owner, Ct, Client, 100, 0) of
        {ok, Txs} when is_list(Txs) ->
            case [Tx || #{ref := Ref} = Tx <- Txs, Ref =:= Hash] of
                [Tx] -> {ok, ledger_tx_to_nwc(Tx)};
                _ -> {error, nwc_error(<<"NOT_FOUND">>, <<"No match in recent wallet history">>)}
            end;
        _ -> {error, nwc_error(<<"INTERNAL">>, <<"Wallet history unavailable">>)}
    end;
lookup(_, _, _, _) ->
    {error, nwc_error(<<"BAD_REQUEST">>, <<"Invalid payment hash or invoice">>)}.

handle_list_transactions(Req, Params) ->
    case resolve_request_session(Req) of
        {ok, Owner, LedgerCt, ClientPubHex} ->
            Limit = clamp_int(read_int(Params, [<<"limit">>, limit], 10), 1, 100),
            Offset = clamp_int(read_int(Params, [<<"offset">>, offset], 0), 0, 1000000),
            try
                damage_nwc_wallet:ledger_transactions(
                    Owner, LedgerCt, ClientPubHex, Limit + Offset + 50, 0
                )
            of
                {ok, LedgerTxs} ->
                    Filtered = [
                        ledger_tx_to_nwc(Tx)
                     || Tx <- LedgerTxs,
                        transaction_matches(Params, ledger_tx_to_nwc(Tx))
                    ],
                    {ok, #{transactions => take(Limit, drop(Offset, Filtered))}};
                _ ->
                    {error, nwc_error(<<"INTERNAL">>, <<"Wallet history unavailable">>)}
            catch
                _:_ ->
                    {error, nwc_error(<<"INTERNAL">>, <<"Wallet history unavailable">>)}
            end;
        {error, Code, Message} ->
            {error, nwc_error(Code, Message)}
    end.

request_pubkey(#{<<"client_pubkey">> := WalletPubKey}) ->
    WalletPubKey;
request_pubkey(#{client_pubkey := WalletPubKey}) ->
    WalletPubKey;
request_pubkey(_) ->
    undefined.

resolve_request_session(Req) ->
    case request_pubkey(Req) of
        undefined ->
            {error, <<"UNAUTHORIZED">>, <<"NIP-47 request missing client pubkey">>};
        ClientPub0 ->
            ClientPubHex = normalize_client_pubkey(ClientPub0),
            case damage_nwc_wallet:resolve_owner_and_ledger_by_client_pubkey(ClientPubHex) of
                {ok, Owner, LedgerCt} ->
                    {ok, Owner, LedgerCt, ClientPubHex};
                {error, _} ->
                    {error, <<"UNAUTHORIZED">>, <<"Wallet session unavailable">>}
            end
    end.

nwc_error(Code, Message) ->
    #{
        error => #{
            code => Code,
            message => to_bin(Message)
        }
    }.

read_int(Map, [K | Ks], Default) ->
    case maps:get(K, Map, undefined) of
        undefined ->
            read_int(Map, Ks, Default);
        V when is_integer(V) -> V;
        V when is_binary(V); is_list(V) -> integer_or_default(V, Default);
        _ ->
            Default
    end;
read_int(_Map, [], Default) ->
    Default.

read_optional_bin(Map, [K | Ks]) ->
    case maps:get(K, Map, undefined) of
        undefined -> read_optional_bin(Map, Ks);
        V -> to_bin(V)
    end;
read_optional_bin(_Map, []) ->
    undefined.

msat_to_int(V) ->
    integer_or_default(V, 0).

integer_or_default(V, _Default) when is_integer(V) ->
    V;
integer_or_default(V, Default) when is_binary(V) ->
    try binary_to_integer(V) of
        I -> I
    catch
        _:_ -> Default
    end;
integer_or_default(V, Default) when is_list(V) ->
    try list_to_integer(V) of
        I -> I
    catch
        _:_ -> Default
    end;
integer_or_default(_V, Default) ->
    Default.

ledger_tx_to_nwc(Tx) ->
    Kind = to_bin(maps:get(kind, Tx, <<>>)),
    Type = ledger_kind_to_nwc_type(Kind),
    AmountMsat = msat_to_int(maps:get(amount_msat, Tx, 0)),
    Ref = to_bin(maps:get(ref, Tx, <<>>)),
    Height = maps:get(height, Tx, 0),
    MetaHash = to_bin(maps:get(meta_sha256, Tx, <<>>)),
    Ts = maps:get(block_time, Tx, 0),
    #{
        type => Type,
        invoice => <<>>,
        description => <<>>,
        description_hash => <<>>,
        preimage => <<>>,
        payment_hash => Ref,
        amount => AmountMsat,
        fees_paid => 0,
        created_at => Ts,
        expires_at => 0,
        settled_at => Ts,
        metadata => #{
            source => <<"damage_nwc_ledger_events">>,
            ledger_kind => Kind,
            ledger_ref => Ref,
            ledger_height => Height,
            ledger_meta_sha256 => MetaHash
        }
    }.

ledger_kind_to_nwc_type(<<"credit">>) -> <<"incoming">>;
ledger_kind_to_nwc_type(<<"debit">>) -> <<"outgoing">>;
ledger_kind_to_nwc_type(_) -> <<"unknown">>.

transaction_matches(Params, Tx) ->
    matches_type(Params, Tx) andalso matches_time_window(Params, Tx).

matches_type(Params, Tx) ->
    case read_optional_bin(Params, [<<"type">>, type]) of
        undefined -> true;
        <<>> -> true;
        Wanted0 -> normalize_tx_type(Wanted0) =:= maps:get(type, Tx, <<>>)
    end.

matches_time_window(Params, Tx) ->
    Ts = first_positive_int([maps:get(settled_at, Tx, 0), maps:get(created_at, Tx, 0)]),
    case Ts of
        0 ->
            true;
        _ ->
            FromOk =
                case read_optional_int(Params, [<<"from">>, from]) of
                    undefined -> true;
                    From -> Ts >= From
                end,
            UntilOk =
                case read_optional_int(Params, [<<"until">>, until]) of
                    undefined -> true;
                    Until -> Ts =< Until
                end,
            FromOk andalso UntilOk
    end.

normalize_tx_type(<<"credit">>) -> <<"incoming">>;
normalize_tx_type(<<"debit">>) -> <<"outgoing">>;
normalize_tx_type(Type) -> to_bin(Type).

read_optional_int(Map, Keys) ->
    case read_optional_bin(Map, Keys) of
        undefined -> undefined;
        Bin -> msat_to_int(Bin)
    end.

first_positive_int([H | T]) ->
    case msat_to_int(H) of
        I when I > 0 -> I;
        _ -> first_positive_int(T)
    end;
first_positive_int([]) ->
    0.

clamp_int(I, Min, _Max) when is_integer(I), I < Min -> Min;
clamp_int(I, _Min, Max) when is_integer(I), I > Max -> Max;
clamp_int(I, _Min, _Max) when is_integer(I) -> I;
clamp_int(_, Min, _Max) -> Min.

drop(N, List) when N =< 0 -> List;
drop(_N, []) -> [];
drop(N, [_ | T]) -> drop(N - 1, T).

take(N, _List) when N =< 0 -> [];
take(_N, []) -> [];
take(N, [H | T]) -> [H | take(N - 1, T)].

normalize_client_pubkey(undefined) ->
    <<>>;
normalize_client_pubkey(Key0) ->
    Key = to_bin(Key0),
    Lower = list_to_binary(string:lowercase(binary_to_list(Key))),
    case re:run(Lower, <<"^[0-9a-f]{64}$">>, [{capture, none}]) of
        match -> Lower;
        nomatch -> lower_hex(Key)
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(Other) -> iolist_to_binary(io_lib:format("~p", [Other])).

lower_hex(Bin) when is_binary(Bin) ->
    list_to_binary(string:lowercase(binary_to_list(binary:encode_hex(Bin)))).
