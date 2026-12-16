%% Local presentation of a verified merchant invoice. The CLN adapter owns
%% signature, network, amount, hash and expiry checks. This layer only bounds
%% the transport and rejects ambiguous text before changing case for QR.
-module(erm_shop_qr).
-include_lib("kernel/include/file.hrl").
-export([available/0, render/1, render_demo/1, remove/1, copy/1]).

-define(TIMEOUT_MS, 2500).
-define(MAX_PNG, 262144).

-spec available() -> boolean().
available() ->
    os:find_executable("qrencode") =/= false.

%% Call from the owner of the shop window, only on explicit user action.
-spec copy(binary()) -> ok | {error, atom()}.
copy(Invoice) ->
    case invoice_text(Invoice) of
        false -> {error, invalid_invoice};
        true ->
            try gtkgs:config(erm_shop_window, {clipboard_text, Invoice}) of
                ok -> ok;
                _ -> {error, clipboard_unavailable}
            catch
                _:_ -> {error, clipboard_unavailable}
            end
    end.

-spec render(binary()) -> {ok, binary()} | {error, atom()}.
render(Invoice) ->
    case invoice_text(Invoice) of
        false -> {error, invalid_invoice};
        true ->
            case os:find_executable("qrencode") of
                false -> {error, qrencode_unavailable};
                Exe -> render_private(Exe, string:uppercase(Invoice))
            end
    end.

%% Plain text, never a URI, payment request or wallet credential.
render_demo(<<Id:32/binary>>) ->
    case {re:run(Id, <<"^[0-9a-f]{32}$">>, [{capture,none}]),os:find_executable("qrencode")} of
        {match,Exe} when is_list(Exe) ->
            render_private(Exe, <<"ERM SHOP DEMO - NO PAYMENT - NO ORDER ",Id/binary>>);
        _ -> {error,qrencode_unavailable}
    end.

invoice_text(B) when is_binary(B), byte_size(B) =< 8192 ->
    re:run(B, <<"\\Aln(?:bc|tb|bcrt|tbs)[1-9][0-9]*[munp]?1"
                "[qpzry9x8gf2tvdw0s3jn54khce6mua7l]{117,}\\z">>,
           [caseless, {capture, none}]) =:= match andalso
        (B =:= string:lowercase(B) orelse B =:= string:uppercase(B));
invoice_text(_) -> false.

runtime() ->
    case os:getenv("XDG_RUNTIME_DIR") of
        [$/ | _] = Root -> filename:absname(unicode:characters_to_binary(Root));
        _ -> <<"/tmp">>
    end.

render_private(Exe, Text) ->
    Id = binary:encode_hex(crypto:strong_rand_bytes(16)),
    Dir = filename:join(runtime(), <<"erm-shop-qr-", Id/binary>>),
    Input = filename:join(Dir, <<"request">>),
    Output = filename:join(Dir, <<"invoice.png">>),
    case file:make_dir(Dir) of
        ok ->
            Result = try
                ok = file:change_mode(Dir, 8#700),
                ok = write_private(Input, Text),
                case encode(Exe, Input) of
                    {ok, PNG} ->
                        ok = write_private(Output, PNG),
                        {ok, Output};
                    Error -> Error
                end
            catch
                _:_ -> {error, qr_storage}
            after
                _ = file:delete(Input)
            end,
            case Result of
                {ok, Output} -> Result;
                _ -> remove(Output), Result
            end;
        _ -> {error, qr_storage}
    end.

write_private(Path, Data) ->
    ok = file:write_file(Path, Data, [binary, exclusive]),
    file:change_mode(Path, 8#600).

%% Read a private file so no invoice appears in ps. Capture PNG bytes from
%% stdout to bound output and keep the encoder away from destination paths.
encode(Exe, Input) ->
    Args = ["-t", "PNG", "-l", "M", "-m", "4", "-s", "6", "-r", Input, "-o", "-"],
    try
        Port = open_port({spawn_executable, Exe},
                         [binary, exit_status, use_stdio, stderr_to_stdout, {args, Args}]),
        try collect(Port, erlang:monotonic_time(millisecond) + ?TIMEOUT_MS, <<>>)
        after
            try port_close(Port) catch error:badarg -> ok end
        end
    catch
        _:_ -> {error, qrencode_failed}
    end.

collect(Port, Deadline, Bytes) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Chunk}} when byte_size(Bytes) + byte_size(Chunk) =< ?MAX_PNG ->
            collect(Port, Deadline, <<Bytes/binary, Chunk/binary>>);
        {Port, {exit_status, 0}} ->
            case Bytes of
                <<137, "PNG\r\n", 26, 10, _/binary>> -> {ok, Bytes};
                _ -> {error, qrencode_failed}
            end;
        {Port, _} -> {error, qrencode_failed}
    after Remaining -> {error, qrencode_timeout}
    end.

%% Idempotent, only for this helper's private image paths.
-spec remove(term()) -> ok.
remove(Path) when is_binary(Path) ->
    Dir = filename:dirname(Path),
    Root = runtime(),
    case {filename:dirname(Dir), filename:basename(Dir), filename:basename(Path)} of
        {Root, <<"erm-shop-qr-", _:32/binary>>, <<"invoice.png">>} ->
            case file:read_link_info(Dir) of
                {ok, #file_info{type = directory}} ->
                    _ = file:delete(Path),
                    _ = file:del_dir(Dir),
                    ok;
                _ -> ok
            end;
        _ -> ok
    end;
remove(_) -> ok.
