-module(erm_shop_store_tests).
-include_lib("kernel/include/file.hrl").
-include_lib("eunit/include/eunit.hrl").

with_state(Fun) ->
    Prev = os:getenv("XDG_STATE_HOME"),
    Suffix = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    Root = filename:absname(filename:join(os:getenv("TMPDIR", "/tmp"), "erm-shop-" ++ Suffix)),
    ok = file:make_dir(Root),
    try
        ok = file:change_mode(Root, 8#700),
        true = os:putenv("XDG_STATE_HOME", Root),
        Fun()
    after
        case Prev of
            false -> os:unsetenv("XDG_STATE_HOME");
            _ -> os:putenv("XDG_STATE_HOME", Prev)
        end,
        ok = file:del_dir_r(Root)
    end.

config() ->
    {ok, C} = erm_shop_model:config(#{mode => live, network => regtest,
        merchant => <<"Fixture">>, pickup => <<"Counter">>,
        products => [#{id => <<"x">>, name => <<"=PRIVATE_PRODUCT">>, sats => 2}]}),
    C.

session(Mode) ->
    {ok, S, M} = erm_shop_store:open(Mode),
    {S, M}.

append({S, M}, Event) ->
    {ok, Next, NextM} = erm_shop_store:append(S, M, Event),
    {Next, NextM}.

basket() -> {basket, #{<<"x">> => 1}, [<<"x">>]}.

checkout(Initial) ->
    {_, M} = Session = append(Initial, basket()),
    {ok, Event} = erm_shop_model:checkout(M, config()),
    append(Session, Event).

%% Normalized provider responses only. No node, keys or payable requests.
invoice({_, #{active := #{label := Label, created_at := At}}}) ->
    #{label => Label, amount_msat => 2000, expires_at => At + 900, status => unpaid,
      bolt11 => <<"not-payable">>, payment_hash => binary:encode_hex(crypto:hash(sha256, Label), lowercase)}.

finish(Session, Amount) ->
    I = invoice(Session),
    Final = case Amount of
        expired -> I#{status := expired};
        N -> I#{status := paid, paid_at => maps:get(expires_at, I) - 890, received_msat => N}
    end,
    append(Session, {invoice, Final}).

mode(Path) ->
    {ok, #file_info{mode = Mode}} = file:read_link_info(Path),
    Mode band 8#777.

cold_restart_test_() ->
    {timeout, 20, fun() -> with_state(fun() ->
        Opened = checkout(session(live)),
        {#{dir := Dir}, _} = Waiting = append(Opened, {invoice, invoice(Opened)}),
        ?assertEqual(8#700, mode(Dir)),
        check_fresh_vm(Waiting),
        ?assertEqual(Waiting, session(live)),
        Paid = finish(session(live), 2000),
        check_fresh_vm(Paid),
        ?assertEqual(Paid, session(live)),
        {ok, Files} = file:list_dir(Dir),
        ?assertEqual(4, length(Files)),
        lists:foreach(fun(F) ->
            ?assertEqual(".evt", filename:extension(F)),
            ?assertEqual(8#600, mode(filename:join(Dir, F)))
        end, Files)
    end) end}.

%% A second VM catches unsafe assumptions that all atoms in a saved order
%% already exist before binary_to_term/2 runs during journal replay.
check_fresh_vm({S, M}) ->
    Fingerprint = binary:encode_hex(crypto:hash(sha256, term_to_binary({ok,S,M}, [deterministic]))),
    Eval = "R = erm_shop_store:open(live), "
           "H = binary:encode_hex(crypto:hash(sha256, term_to_binary(R, [deterministic]))), "
           "halt(case binary_to_list(H) =:= os:getenv(\"SHOP_EXPECTED\") of true -> 0; false -> 1 end).",
    Root = os:getenv("XDG_STATE_HOME"),
    Ebin = filename:dirname(code:which(erm_shop_store)),
    Port = open_port({spawn_executable, os:find_executable("erl")},
        [exit_status, binary, use_stdio, stderr_to_stdout,
         {env, [{"HOME",Root}, {"XDG_STATE_HOME", Root}, {"SHOP_EXPECTED",binary_to_list(Fingerprint)},
                {"ERL_FLAGS",false}, {"ERL_AFLAGS",false}, {"ERL_ZFLAGS",false}, {"ERL_LIBS",false}]},
         {args, ["+S","2:2","-noshell","-noinput","-pa",Ebin,"-eval",Eval]}]),
    receive
        {Port, {exit_status, Code}} -> ?assertEqual(0, Code)
    after 8000 -> port_close(Port), error(cold_restart_timeout)
    end.

competing_writers_cannot_overwrite_a_record_test() ->
    with_state(fun() ->
        Parent = self(),
        Spawn = fun({S, M}, Qty) ->
            spawn_monitor(fun() ->
                receive write -> ok end,
                Parent ! {self(), erm_shop_store:append(S, M, {basket, #{<<"x">> => Qty}, []})}
            end)
        end,
        Writers = [Spawn(session(live), Qty) || Qty <- [1,2]],
        [Pid ! write || {Pid,_} <- Writers],
        Replies = [receive
                       {Pid, Result} -> erlang:demonitor(Ref, [flush]), Result;
                       {'DOWN', Ref, process, Pid, Why} -> error({writer_failed, Why})
                   after 2000 -> error(writer_timeout)
                   end || {Pid,Ref} <- Writers],
        [Winner] = [R || {ok,_,_} = R <- Replies],
        ?assertEqual([{error, journal_write_failed}], Replies -- [Winner]),
        ?assertEqual(Winner, erm_shop_store:open(live)),
        {ok, #{dir := Dir}, _} = Winner,
        ?assertEqual({ok, ["000000000001.evt"]}, file:list_dir(Dir))
    end).

corruption_gap_and_rewritten_history_fail_closed_test() ->
    with_state(fun() ->
        First = append(session(live), basket()),
        {#{dir := Dir}, _} = Final = append(First, {basket, #{<<"x">> => 2}, []}),
        Path = filename:join(Dir, "000000000001.evt"),
        {ok, <<Byte, Rest/binary>> = Original} = file:read_file(Path),
        ok = file:write_file(Path, <<(Byte bxor 1), Rest/binary>>),
        ?assertEqual({error, shop_journal_unavailable}, erm_shop_store:open(live)),
        %% Even a valid replacement record with a matching checksum has a
        %% different identity from the predecessor referenced in record two.
        Data = term_to_binary({erm_shop_v1, live, 1, <<0:256>>, {basket, #{}, []}}),
        ok = file:write_file(Path, [crypto:hash(sha256, Data), Data]),
        ?assertEqual({error, shop_journal_unavailable}, erm_shop_store:open(live)),
        ok = file:delete(Path),
        ?assertEqual({error, shop_journal_unavailable}, erm_shop_store:open(live)),
        ok = file:write_file(Path, Original),
        ok = file:change_mode(Path, 8#600),
        ?assertEqual(Final, session(live))
    end).

interrupted_writes_are_ignored_and_record_symlinks_rejected_test() ->
    with_state(fun() ->
        {#{dir := Dir}, _} = First = append(session(live), basket()),
        Pending = filename:join(Dir, ".pending-interrupted"),
        ok = file:write_file(Pending, <<"unfinished">>),
        ?assertEqual(First, session(live)),
        Path = filename:join(Dir, "000000000001.evt"),
        Real = filename:join(Dir, "copy"),
        ok = file:rename(Path, Real),
        ok = file:make_symlink(Real, Path),
        ?assertEqual({error, shop_journal_unavailable}, erm_shop_store:open(live)),
        ok = file:delete(Path),
        ok = file:rename(Real, Path),
        ?assertEqual(First, session(live))
    end).

preview_cannot_record_a_live_order_test() ->
    with_state(fun() ->
        {#{dir := PreviewDir} = S, M} = Preview = append(session(preview), basket()),
        {ok, Open} = erm_shop_model:checkout(M, config()),
        ?assertEqual({error, journal_write_failed}, erm_shop_store:append(S, M, Open)),
        {#{dir := LiveDir, seq := 0}, Initial} = session(live),
        ?assertEqual(erm_shop_model:new(), Initial),
        ?assertNotEqual(PreviewDir, LiveDir),
        _ = checkout(session(live)),
        ?assertEqual(Preview, session(preview)),
        Name = "000000000001.evt",
        {ok, _} = file:copy(filename:join(PreviewDir, Name), filename:join(LiveDir, Name)),
        ?assertEqual({error, shop_journal_unavailable}, erm_shop_store:open(live))
    end).

export_is_private_balanced_and_excludes_unsettled_orders_test() ->
    with_state(fun() ->
        Paid = finish(checkout(session(live)), 2000),
        Expired = finish(checkout(Paid), expired),
        {S, #{orders := [Review, _, Deposit]} = M} = Final = finish(checkout(Expired), 1999),
        {ok, Path} = erm_shop_store:export(S, M),
        ?assertEqual(8#600, mode(Path)),
        ?assertEqual(unicode:characters_to_binary(maps:get(dir, S)), filename:dirname(Path)),
        {ok, CSV} = file:read_file(Path),
        Header = <<"order_id,network,paid_at_unix,payment_hash,status,account,debit_msat,credit_msat\r\n">>,
        Expected = iolist_to_binary([Header,
            row_prefix(Deposit), "paid,lightning,2000,0\r\n",
            row_prefix(Deposit), "paid,customer_deposits,0,2000\r\n",
            row_prefix(Review), "review,lightning,1999,0\r\n",
            row_prefix(Review), "review,suspense,0,1999\r\n"]),
        ?assertEqual(Expected, CSV),
        {ok, Other} = erm_shop_store:export(S, M),
        ?assertNotEqual(Path, Other),
        ?assertEqual({ok, Expected}, file:read_file(Other)),
        ?assertEqual(Final, session(live))
    end).

row_prefix(#{id := Id, invoice := #{payment_hash := Hash, paid_at := At}}) ->
    [Id, ",regtest,", integer_to_binary(At), ",", Hash, ","].
