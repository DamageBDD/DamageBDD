-module(erm_shop_qr_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

%% Deliberately unsigned transport fixture. Never pay a test request.
invoice() ->
    <<"lnbc50n1", (binary:copy(<<"qpzry9x8gf2tvdw0s3jn54khce6mua7l">>, 10))/binary>>.

reject_ambiguous_payloads_test() ->
    B = invoice(),
    lists:foreach(fun(Bad) ->
        ?assertEqual({error, invalid_invoice}, erm_shop_qr:render(Bad)),
        ?assertEqual({error, invalid_invoice}, erm_shop_qr:copy(Bad))
    end, [undefined, <<>>, <<"lnbc">>, <<"lightning:", B/binary>>,
          <<B/binary, "A">>, <<B/binary, "\n">>, <<B/binary, 0>>,
          <<B/binary, (binary:copy(<<"q">>, 8192))/binary>>]).

copy_preserves_request_test() ->
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake}),
    unlink(Sup),
    try
        ok = gtknode4:await_ready(1000),
        ?assertEqual({error, clipboard_unavailable}, erm_shop_qr:copy(invoice())),
        W = gtkgs:create(window, erm_shop_window, gtkgs:server(), []),
        ?assertEqual(ok, erm_shop_qr:copy(invoice())),
        ?assertEqual(invoice(), maps:get(clipboard_text, gtkgs:read(W, options)))
    after
        gen_server:stop(Sup)
    end.

encoder_absent_test() ->
    with_env("PATH", "/nonexistent", fun() ->
        ?assertNot(erm_shop_qr:available()),
        ?assertEqual({error, qrencode_unavailable}, erm_shop_qr:render(invoice()))
    end).

%% Optional integration check. The rest of the suite runs without qrencode.
local_encoder_test_() ->
    case erm_shop_qr:available() of
        false -> [];
        true -> fun local_encoder/0
    end.

local_encoder() ->
    Root = filename:join("/tmp", "erm qr test " ++
                         binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok = file:make_dir(Root),
    try
        with_env("XDG_RUNTIME_DIR", Root, fun() ->
            {ok, Path} = erm_shop_qr:render(invoice()),
            try
                ?assertEqual(absolute, filename:pathtype(Path)),
                Dir = filename:dirname(Path),
                ?assertEqual(8#700, mode(Dir)),
                ?assertEqual(8#600, mode(Path)),
                ?assertEqual({ok, ["invoice.png"]}, file:list_dir(Dir)),
                {ok, PNG} = file:read_file(Path),
                ?assertMatch(<<137, "PNG\r\n", 26, 10, _/binary>>, PNG),
                {ok, Other} = erm_shop_qr:render(string:uppercase(invoice())),
                try
                    ?assertNotEqual(Path, Other),
                    ?assertEqual({ok, PNG}, file:read_file(Other))
                after
                    ok = erm_shop_qr:remove(Other)
                end
            after
                ok = erm_shop_qr:remove(Path),
                ok = erm_shop_qr:remove(Path)
            end,
            TooDense = <<"lnbc50n1", (binary:copy(<<"q">>, 5000))/binary>>,
            ?assertEqual({error, qrencode_failed}, erm_shop_qr:render(TooDense)),
            ?assertEqual({ok, []}, file:list_dir(Root))
        end)
    after
        file:del_dir_r(Root)
    end.

mode(Path) ->
    {ok, #file_info{mode = Mode}} = file:read_file_info(Path),
    Mode band 8#777.

with_env(Key, Value, Run) ->
    Old = os:getenv(Key),
    true = os:putenv(Key, Value),
    try Run()
    after
        case Old of
            false -> os:unsetenv(Key);
            _ -> os:putenv(Key, Old)
        end
    end.
