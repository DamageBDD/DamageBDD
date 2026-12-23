%% Display only. The original Git diff remains the source of review evidence.
-module(erm_work_patch_view).
-export([number/1]).

%% Limit extra work in the GTK process, including diffs of mostly empty lines.
%% On an unsupported format or incomplete hunk, show all the original bytes.
number(Diff) when is_binary(Diff), byte_size(Diff) =< 8 bsl 20 ->
    case binary:match(Diff, <<"@@ -">>) =/= nomatch andalso
         binary:match(Diff, <<0>>) =:= nomatch andalso
         is_binary(unicode:characters_to_binary(Diff)) of
        false -> Diff;
        true ->
            {ok, Header} = re:compile(
                <<"^@@ -([0-9]{1,10})(?:,([0-9]{1,10}))? "
                  "\\+([0-9]{1,10})(?:,([0-9]{1,10}))? @@(?=[ \\t\\r\\n]|$)">>),
            try lines(Diff, Header, metadata, 200000, <<>>)
            catch throw:invalid_diff -> Diff end
    end;
number(Diff) -> Diff.

%% Retain the original line endings, including an absent final newline.
lines(<<>>, _, State, _, Out) when State =:= metadata; State =:= done -> Out;
lines(<<>>, _, _, _, _) -> throw(invalid_diff);
lines(_, _, _, 0, _) -> throw(invalid_diff);
lines(Text, Header, State, Left, Out) ->
    N = case binary:match(Text, <<"\n">>) of
        {Index, 1} -> Index + 1;
        nomatch -> byte_size(Text)
    end,
    <<Line:N/binary, Rest/binary>> = Text,
    {Prefix, Next} = row(Line, State, Header),
    lines(Rest, Header, Next, Left - 1, <<Out/binary, Prefix/binary, Line/binary>>).

row(<<"\\ No newline at end of file", _/binary>>, State, _) -> {<<>>, State};
row(<<Sign, _/binary>>, {Old, A, New, B, Width}, _) ->
    case Sign of
        $- when A > 0 -> {gutter(Old, 0, Width), next(Old+1, A-1, New, B, Width)};
        $+ when B > 0 -> {gutter(0, New, Width), next(Old, A, New+1, B-1, Width)};
        $\s when A > 0, B > 0 ->
            {gutter(Old, New, Width), next(Old+1, A-1, New+1, B-1, Width)};
        _ -> throw(invalid_diff)
    end;
row(<<"@@", _/binary>> = Line, _, Header) ->
    case re:run(Line, Header, [{capture, [1,2,3,4], binary}]) of
        {match, [L, LC, R, RC]} ->
            {Old, A} = range(L, LC),
            {New, B} = range(R, RC),
            Last = max(Old + A, New + B) - 1,
            Width = max(5, byte_size(integer_to_binary(Last))),
            {<<>>, next(Old, A, New, B, Width)};
        nomatch -> throw(invalid_diff)
    end;
row(<<"--- ", _/binary>>, done, _) -> {<<>>, metadata};
row(<<C, _/binary>>, done, _) when C =:= $+; C =:= $-; C =:= $\s -> throw(invalid_diff);
row(_, _, _) -> {<<>>, metadata}.

range(Start, Count) ->
    N = binary_to_integer(Start),
    Size = case Count of <<>> -> 1; _ -> binary_to_integer(Count) end,
    case N =:= 0 andalso Size > 0 of
        true -> throw(invalid_diff);
        false -> {N, Size}
    end.

next(_, 0, _, 0, _) -> done;
next(Old, A, New, B, Width) -> {Old, A, New, B, Width}.

gutter(Old, New, W) ->
    <<(column(Old,W))/binary, " ", (column(New,W))/binary, " ">>.

column(0, W) -> binary:copy(<<" ">>, W);
column(N, W) ->
    Digits = integer_to_binary(N),
    Pad = binary:copy(<<" ">>, W - byte_size(Digits)),
    <<Pad/binary, Digits/binary>>.
