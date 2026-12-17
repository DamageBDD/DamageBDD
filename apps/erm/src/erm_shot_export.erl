%% Export only the selected part of the annotated pixmap. No overlay, raw
%% desktop capture, alpha channel or edit history is included in the PNG.
-module(erm_shot_export).
-export([run/4]).
-ifdef(TEST).
-export([png/4, write_png/2]).
-endif.

run(#{image_order := Order}=C, Pixmap, {X,Y,W,H}, Action)
  when X >= 0, Y >= 0, W > 0, H > 0, X+W =< 32768, Y+H =< 32768 ->
    Read = fun(Offset, Rows) -> pixels(C, Pixmap, X, Y+Offset, W, Rows) end,
    try png(W, H, Order, Read) of
        Data when Action =:= save -> save(Data);
        Data when Action =:= copy -> copy(Data)
    catch
        error:_ -> {error,"Cannot read the selected image"}
    end;
run(_, _, _, _) ->
    {error,"Invalid screenshot area or display format"}.

pixels(C, Pixmap, X, Y, W, H) ->
    %% X11 GetImage, ZPixmap. The caller verifies the root visual and format.
    Request = <<Pixmap:32/native,X:16/native,Y:16/native,W:16/native,H:16/native,16#ffffffff:32>>,
    Size = W*H*4,
    case erm_panel_x11_wire:ask(C, 73, 2, Request) of
        <<1,24,_:240,Bytes:Size/binary>> -> Bytes;
        _ -> error(get_image_failed)
    end.

%% Keep each reply below the wire reader's 65536-word limit and compress
%% each strip immediately to avoid a second full-screen buffer in BEAM.
png(W, H, Order, Read) ->
    Z = zlib:open(),
    try
        ok = zlib:deflateInit(Z, best_speed),
        Rows = 65535 div W,
        Strips = [begin
            Data = Read(Y, min(Rows,H-Y)),
            Stride = W*4,
            Scanlines = [[0, rgb(Row,Order)] || <<Row:Stride/binary>> <= Data],
            zlib:deflate(Z, Scanlines)
        end || Y <- lists:seq(0,H-1,Rows)],
        Compressed = [Strips,zlib:deflate(Z, [], finish)],
        ok = zlib:deflateEnd(Z),
        [<<137,80,78,71,13,10,26,10>>,
         chunk(<<"IHDR">>, <<W:32,H:32,8,2,0,0,0>>),
         chunk(<<"IDAT">>, Compressed),
         chunk(<<"IEND">>, <<>>)]
    after zlib:close(Z) end.

rgb(Row, little) -> << <<R,G,B>> || <<B,G,R,_>> <= Row >>;
rgb(Row, big)    -> << <<R,G,B>> || <<_,R,G,B>> <= Row >>.

chunk(Tag, Data) ->
    [<<(iolist_size(Data)):32>>, Tag, Data, <<(erlang:crc32([Tag,Data])):32>>].

save(Data) ->
    Pictures = os:getenv("XDG_PICTURES_DIR", filename:join(os:getenv("HOME",""), "Pictures")),
    Dir = os:getenv("ERM_SHOT_DIR", filename:join(Pictures,"Screenshots")),
    {{Y,M,D},{H,I,S}} = calendar:local_time(),
    Name = io_lib:format("ERM-~4..0B-~2..0B-~2..0B-~2..0B~2..0B~2..0B-~6..0B.png",
                          [Y,M,D,H,I,S,erlang:system_time(microsecond) rem 1000000]),
    case filename:pathtype(Dir) of
        absolute -> write_png(filename:join(Dir,Name), Data);
        _ -> {error,"Set ERM_SHOT_DIR to an absolute path"}
    end.

write_png(Path, Data) ->
    try
        ok = filelib:ensure_dir(Path),
        {ok,F} = file:open(Path, [raw,binary,write,exclusive]),
        try
            ok = file:change_mode(Path, 8#600),
            ok = file:write(F, Data),
            ok = file:close(F),
            {ok,Path}
        catch error:Why ->
            file:close(F),
            file:delete(Path),
            error(Why)
        end
    catch error:{badmatch,{error,Reason}} ->
        {error,"Cannot save PNG. " ++ file:format_error(Reason)}
    end.

copy(Data) ->
    case os:find_executable("xclip") of
        false -> {error,"Install xclip to copy, or save the PNG"};
        Path ->
            %% An Erlang port cannot half-close stdin. Read an exact byte
            %% count to deliver EOF to xclip, whose fork keeps the selection
            %% after this VM exits. No file or image data in command arguments.
            Script = "head -c \"$1\" | \"$2\" -selection clipboard -t image/png -i >/dev/null 2>&1",
            Args = ["-o","pipefail","-c",Script,"erm-shot",integer_to_list(iolist_size(Data)),Path],
            try
                P = open_port({spawn_executable,"/bin/bash"},
                              [binary,exit_status,{args,Args},{env,[{"BASH_ENV",false},{"ENV",false}]}]),
                true = port_command(P, Data),
                receive
                    {P,{exit_status,0}} -> {ok,clipboard};
                    {P,{exit_status,_}} -> {error,"xclip failed. Check DISPLAY"}
                after 5000 ->
                    port_close(P),
                    {error,"Clipboard timed out"}
                end
            catch error:_ -> {error,"Cannot start clipboard helper"} end
    end.
