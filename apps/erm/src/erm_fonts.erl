-module(erm_fonts).

-export([get_font/3]).

%% Return a description, without allocating a native font. A newly created
%% GTK widget has no allocation until its first layout pass.
get_font(Frame, Min, Max) when is_integer(Min), is_integer(Max), Min > 0, Max > 0 ->
    Width = case gtkgs:read(Frame, allocated_width) of
        N when is_integer(N), N > 0 -> N;
        _ ->
            case gtkgs:read(Frame, options) of
                #{width := N} when is_integer(N) -> N;
                _ -> 0
            end
    end,
    Size = max(min(Min, Max), min(max(Min, Max), Width div 10)),
    (erm_theme:font(title, erm_theme:current()))#{size := Size}.
