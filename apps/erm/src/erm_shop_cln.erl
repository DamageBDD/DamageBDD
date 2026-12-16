%% Merchant-side BOLT11 checkout. Only a matching listinvoices record can
%% settle an order. Never forward raw CLN rows, preimages or transport errors.
-module(erm_shop_cln).

-export([preflight/1, preflight/2, sync/2, sync/3]).

%% Check connectivity before locking the cart. This never creates an invoice.
-spec preflight(map()) -> {ok, binary()} | {error, atom()}.
preflight(Config) ->
    preflight(Config, transport(Config)).

preflight(#{mode := live, network := Network}, Cln) when Cln =/= invalid_config ->
    try
        _ = currency(Network),
        {ok, merchant_node(Cln, Network)}
    catch
        throw:Reason -> {error, Reason};
        _:_ -> {error, cln_unavailable}
    end;
preflight(_, _) ->
    {error, invalid_config}.

transport(Config) when is_map(Config) ->
    case maps:get(transport, Config, embedded) of
        embedded -> damage_cln;
        rest -> erm_shop_rest;
        _ -> invalid_config
    end;
transport(_) -> invalid_config.

-spec sync(map(), map()) -> {ok, map()} | {error, atom()}.
sync(Order, Config) ->
    case transport(Config) of
        invalid_config -> {error, invalid_config};
        Cln -> sync(Order, Config, Cln)
    end.

%% The injected module is only selected by the caller, never by order data.
sync(_, #{mode := preview}, _) ->
    {error, preview};
sync(#{id := Id, label := Label, total_msat := Amount, invoice := Prior} = Order,
     #{merchant := Merchant, network := Network} = Config, Cln)
  when is_binary(Id), byte_size(Id) =:= 32, Label =:= <<"erm-shop-", Id/binary>>,
       is_integer(Amount), Amount > 0, (Prior =:= undefined orelse is_map(Prior)),
       is_binary(Merchant), byte_size(Merchant) > 0, is_atom(Cln) ->
    try
        require(re:run(Id, <<"^[a-f0-9]{32}$">>, [{capture, none}]) =:= match, invalid_order),
        HRP = currency(Network),
        Expiry = maps:get(expiry_seconds, Order, maps:get(expiry_seconds, Config, 900)),
        require(is_integer(Expiry) andalso Expiry > 0, invalid_config),
        %% Keep product details and the full internal reference off the QR.
        Memo = <<Merchant/binary, " order ", (binary:part(Id, 0, 8))/binary>>,
        require(byte_size(Memo) =< 600, invalid_config),
        Found = lookup(Cln, Label),
        {Row, Payee} = case Prior of
            undefined ->
                Node = merchant_node(Cln, Network),
                require(maps:get(node_id,Order,Node) =:= Node, wrong_node),
                {ensure_invoice(Found, Cln, Order, Memo, Expiry), Node};
            _ when Found =:= missing ->
                throw(invoice_missing);
            _ ->
                {Found, undefined}
        end,
        Identity = identity(Row, Label, Amount, HRP),
        Deadline = case Prior of
            undefined -> verify_bolt11(Cln, Identity, HRP, Payee, Memo, Expiry);
            _ ->
                %% The exact signed string has already been checked. Polling
                %% needs only one RPC, even after a process restart.
                Identity = maps:with(maps:keys(Identity), Prior),
                maps:get(expires_at, Prior)
        end,
        %% CLN signs before it persists, sometimes across a second boundary.
        %% Use the earlier deadline and never extend it on a later poll.
        Expires = min(positive(Deadline), positive(field(expires_at, Row))),
        {ok, settlement(Row, Identity#{expires_at => Expires})}
    catch
        throw:Reason -> {error, Reason};
        _:_ -> {error, invalid_invoice}
    end;
sync(_, _, _) ->
    {error, invalid_order}.

currency(bitcoin) -> <<"bc">>;
currency(testnet) -> <<"tb">>;
currency(regtest) -> <<"bcrt">>;
currency(signet) -> <<"tbs">>;
currency(_) -> throw(invalid_config).

merchant_node(Cln, Network) ->
    Info = rpc(fun Cln:getinfo/0),
    require(field(network, Info) =:= atom_to_binary(Network, utf8), wrong_network),
    <<Prefix, _:32/binary>> = binary:decode_hex(field(id, Info)),
    true = Prefix =:= 2 orelse Prefix =:= 3,
    field(id, Info).

lookup(Cln, Label) ->
    Result = rpc(fun() -> Cln:list_invoices_by_label(Label) end),
    case field(invoices, Result) of
        [] -> missing;
        [Row] when is_map(Row) -> Row;
        _ -> throw(invalid_invoice)
    end.

ensure_invoice(missing, Cln, #{label := Label, total_msat := Amount}, Memo, Expiry) ->
    %% A timeout or duplicate-label error may still mean the invoice exists.
    %% Re-read the same unique label even if creation returned no response.
    try Cln:create_invoice(Amount, Memo, Expiry, Label)
    catch _:_ -> unavailable end,
    case lookup(Cln, Label) of
        missing -> throw(cln_unavailable);
        Row -> Row
    end;
ensure_invoice(Row, _, _, _, _) ->
    Row.

identity(Row, Label, Amount, HRP) ->
    Label = field(label, Row),
    Amount = msat(field(amount_msat, Row)),
    Bolt = field(bolt11, Row),
    true = is_binary(Bolt) andalso byte_size(Bolt) =< 8192,
    %% Check the actual QR payload as well as the decoded network. Require
    %% digits after the prefix so testnet cannot accidentally accept signet.
    Pattern = <<"^ln", HRP/binary, "[1-9][0-9]*[munp]?1[ac-hj-np-z02-9]{117,}\\z">>,
    match = re:run(Bolt, Pattern, [{capture, none}]),
    #{label => Label, amount_msat => Amount, bolt11 => Bolt, payment_hash => hash(Row)}.

verify_bolt11(Cln, #{bolt11 := Bolt, amount_msat := Amount, payment_hash := Hash},
              HRP, Payee, Memo, Expiry) ->
    Decoded = rpc(fun() -> Cln:decode_invoice(Bolt) end),
    true = field(valid, Decoded),
    <<"bolt11 invoice">> = field(type, Decoded),
    HRP = field(currency, Decoded),
    Payee = field(payee, Decoded),
    Hash = hash(Decoded),
    Amount = msat(field(amount_msat, Decoded)),
    Memo = field(description, Decoded),
    Expiry = field(expiry, Decoded),
    positive(field(created_at, Decoded)) + Expiry.

settlement(Row, Invoice) ->
    case field(status, Row) of
        <<"paid">> ->
            %% Keep the actual integer receipt, including any discrepancy.
            Invoice#{
                status => paid,
                received_msat => msat(field(amount_received_msat, Row)),
                paid_at => positive(field(paid_at, Row))
            };
        <<"unpaid">> -> Invoice#{status => unpaid};
        <<"expired">> -> Invoice#{status => expired}
    end.

rpc(Fun) ->
    case try Fun() catch _:_ -> unavailable end of
        {ok, Map} when is_map(Map) -> Map;
        Map when is_map(Map) -> Map;
        _ -> throw(cln_unavailable)
    end.

%% damage_cln and REST return atom and binary JSON keys respectively.
field(Key, Row) ->
    case maps:find(Key, Row) of
        {ok, Value} -> Value;
        error -> maps:get(atom_to_binary(Key, utf8), Row)
    end.

hash(Row) ->
    <<Bin:32/binary>> = binary:decode_hex(field(payment_hash, Row)),
    binary:encode_hex(Bin, lowercase).

msat(N) when is_integer(N), N >= 0 -> N;
msat(B) when is_binary(B), byte_size(B) =< 24 ->
    {match, [Digits]} = re:run(B, <<"^([0-9]+)(?:msat)?\\z">>, [{capture, [1], binary}]),
    binary_to_integer(Digits).

positive(N) when is_integer(N), N > 0 -> N.

require(true, _) -> ok;
require(false, Reason) -> throw(Reason).
