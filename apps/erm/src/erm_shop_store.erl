%% One immutable record per change. Sync data and directory before acknowledging.
%% Publishing via link rather than rename prevents two VMs from overwriting the
%% same sequence number. A losing writer has to reopen and replay the journal.
-module(erm_shop_store).
-include_lib("kernel/include/file.hrl").
-export([open/1, append/3, export/2]).

-define(MAX_RECORD, 131072).

open(Mode) when Mode =:= preview; Mode =:= live; Mode =:= woolworths ->
    try
        Root = case os:getenv("XDG_STATE_HOME") of
            [$/|_] = Path -> Path;
            _ -> filename:join([os:getenv("HOME"), ".local", "state"])
        end,
        Dir = filename:join([Root, "erm", "shop", atom_to_list(Mode)]),
        true = filename:pathtype(Dir) =:= absolute,
        ok = filelib:ensure_dir(filename:join(Dir, "record")),
        {ok, #file_info{uid = Uid}} = file:read_file_info("/proc/self"),
        {ok, #file_info{type = directory, uid = Uid}} = file:read_link_info(Dir),
        ok = file:change_mode(Dir, 8#700),
        {ok, Files} = file:list_dir(Dir),
        Records = lists:sort([F || F <- Files, filename:extension(F) =:= ".evt"]),
        Start = #{dir => Dir, seq => 0, head => <<0:256>>, mode => Mode},
        {S, M} = lists:foldl(fun replay/2, {Start, erm_shop_model:new()}, Records),
        {ok, S, M}
    catch _:_ -> {error, shop_journal_unavailable} end.

record_name(Seq) -> lists:flatten(io_lib:format("~12..0B.evt", [Seq])).

replay(File, {#{dir := Dir, seq := Prev, head := Head, mode := Mode} = S, Model}) ->
    Seq = Prev + 1,
    File = record_name(Seq),
    Path = filename:join(Dir, File),
    {ok, #file_info{type = regular, size = Size}} = file:read_link_info(Path),
    true = Size =< ?MAX_RECORD,
    {ok, <<Hash:32/binary, Data/binary>>} = file:read_file(Path),
    Hash = crypto:hash(sha256, Data),
    <<131,104,_/binary>> = Data, %% uncompressed ETF small tuple
    {erm_shop_v1, Mode, Seq, Head, Event} = binary_to_term(Data, [safe]),
    {S#{seq := Seq, head := Hash}, transition(Mode, Model, Event)}.

transition(woolworths, M, E) -> erm_shop_model:apply_demo(M,E);
transition(preview, M, {basket,_,_} = E) -> erm_shop_model:apply_event(M,E);
transition(live, M, E) -> erm_shop_model:apply_event(M,E).

append(#{dir := Dir, seq := Prev, head := Head, mode := Mode} = S, Model, Event) ->
    try
        Next = transition(Mode, Model, Event),
        Seq = Prev + 1,
        Data = term_to_binary({erm_shop_v1, Mode, Seq, Head, Event}),
        true = byte_size(Data) + 32 =< ?MAX_RECORD,
        Hash = crypto:hash(sha256, Data),
        ok = publish(Dir, record_name(Seq), [Hash, Data]),
        {ok, S#{seq := Seq, head := Hash}, Next}
    catch _:_ -> {error, journal_write_failed} end.

publish(Dir, File, Data) ->
    Id = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    Temp = filename:join(Dir, ".pending-" ++ Id),
    {ok, F} = file:open(Temp, [raw, binary, write, exclusive]),
    try
        ok = file:change_mode(Temp, 8#600),
        ok = file:write(F, Data),
        ok = file:sync(F),
        ok = file:close(F),
        ok = file:make_link(Temp, filename:join(Dir, File)),
        {ok, D} = file:open(Dir, [raw, read, directory]),
        try file:sync(D) after file:close(D) end
    after
        _ = file:close(F),
        _ = file:delete(Temp)
    end.

%% Deliberately export only fixed enums, numbers and hex identifiers. No
%% merchant-supplied spreadsheet formulas, request strings or CLN secrets.
export(#{mode := woolworths}, _) -> {error,demo_only};
export(#{dir := Dir, seq := Seq}, #{orders := Orders}) ->
    Name = "journal-" ++ integer_to_list(Seq) ++ "-" ++
        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(4))) ++ ".csv",
    Header = "order_id,network,paid_at_unix,payment_hash,status,account,debit_msat,credit_msat\r\n",
    Rows = [io_lib:format("~s,~s,~B,~s,~s,~s,~B,~B\r\n",
          [Id, Network, maps:get(paid_at,I), maps:get(payment_hash,I), Outcome, Account, Dr, Cr])
        || #{id := Id, network := Network, invoice := I, outcome := Outcome} = O
               <- lists:reverse(Orders),
           {Account, Dr, Cr} <- erm_shop_model:journal(O)],
    try
        ok = publish(Dir, Name, [Header, Rows]),
        {ok, unicode:characters_to_binary(filename:join(Dir,Name))}
    catch _:_ -> {error, export_failed} end.
