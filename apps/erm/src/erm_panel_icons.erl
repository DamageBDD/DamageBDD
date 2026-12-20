%%% StatusNotifier images for gtkgs buttons. Keep the whole path in memory,
%%% from the D-Bus pixel array to the GTK stylesheet.
-module(erm_panel_icons).
-export([css/1, css/2, label/1, png/3]).

-spec css([map()]) -> binary().
css(Items) -> css(Items,18).

css(Items,Size) when is_integer(Size),Size>0,Size=<36 ->
    Pixels = integer_to_binary(Size),
    iolist_to_binary([rule(N,source(Item),Pixels) || {N,Item} <- lists:enumerate(Items)]).

-spec label(map()) -> binary().
label(Item) ->
    case source(Item) of
        none -> initials(maps:get(title, Item, <<>>));
        _ -> <<>>
    end.

source(#{pixmap := {W, H, Bytes}}) when
        is_integer(W), W > 0, W =< 512, is_integer(H), H > 0, H =< 512,
        is_binary(Bytes), byte_size(Bytes) =:= W * H * 4 ->
    {pixmap, W, H, Bytes};
source(#{icon := Name}) when is_binary(Name), byte_size(Name) =< 255 ->
    %% Only a theme identifier may cross into CSS. Never give GTK a path or
    %% URL supplied by a client, or add its IconThemePath to the global theme.
    case re:run(Name, <<"\\A[a-zA-Z0-9_][a-zA-Z0-9_.+-]*\\z">>, [{capture, none}]) of
        match -> {theme, Name};
        nomatch -> none
    end;
source(_) -> none.

initials(Title) when is_binary(Title) ->
    case unicode:characters_to_list(Title) of
        Text when is_list(Text) ->
            Words = string:lexemes(Text, " \t\r\n-_./"),
            case [C || [C|_] <- lists:sublist(Words, 2), C >= 32] of
                [] -> <<"?">>;
                Chars -> unicode:characters_to_binary(string:uppercase(Chars))
            end;
        _ -> <<"?">>
    end;
initials(_) -> <<"?">>.

rule(_, none, _) -> [];
rule(N, Source, Pixels) ->
    [".ep button.ep_icon", integer_to_binary(N), " { background-image: ", image(Source),
     "; background-size: ",Pixels,"px ",Pixels,"px; background-repeat: no-repeat; background-position: center; }\n"].

image({theme, Name}) ->
    ["-gtk-icontheme(\"", Name, "\")"];
image({pixmap, W, H, Argb}) ->
    ["url(\"data:image/png;base64,", base64:encode(icon_png(W, H, Argb)), "\")"].

%% SNI stores network-order ARGB. Limit oversized sources to two pixels
%% per logical pixel so even noisy icons fit in the gtkgs stylesheet.
icon_png(W, H, Argb) when W =< 36, H =< 36 ->
    png(W, H, << <<R,G,B,A>> || <<A,R,G,B>> <= Argb >>);
icon_png(W, H, Argb) ->
    Rgba = << <<(sample(Argb, W, H, X, Y))/binary>>
              || Y <- lists:seq(0, 35), X <- lists:seq(0, 35) >>,
    png(36, 36, Rgba).

sample(Argb, W, H, X, Y) ->
    Row = (2*Y+1)*H div 72,
    Col = (2*X+1)*W div 72,
    <<A,R,G,B>> = binary:part(Argb, (Row*W+Col)*4, 4),
    <<R,G,B,A>>.

%% Non-interlaced 8-bit RGBA with PNG filter type 0 on every scanline.
-spec png(pos_integer(), pos_integer(), binary()) -> binary().
png(W, H, Rgba) when is_integer(W), W > 0, is_integer(H), H > 0,
                     is_binary(Rgba), byte_size(Rgba) =:= W * H * 4 ->
    Stride = W * 4,
    Rows = << <<0, Row/binary>> || <<Row:Stride/binary>> <= Rgba >>,
    iolist_to_binary([<<137,80,78,71,13,10,26,10>>,
                      chunk(<<"IHDR">>, <<W:32,H:32,8,6,0,0,0>>),
                      chunk(<<"IDAT">>, zlib:compress(Rows)),
                      chunk(<<"IEND">>, <<>>)]).

chunk(Tag, Data) ->
    [<<(byte_size(Data)):32>>, Tag, Data, <<(erlang:crc32([Tag, Data])):32>>].
