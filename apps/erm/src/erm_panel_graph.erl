%% One minute of panel activity. History is newest first. Keep the time
%% axis fixed from the first reading, leaving gaps in unobserved intervals.
-module(erm_panel_graph).
-export([css/1]).

-define(W, 160).
-define(H, 38).
-define(STEP, ((?W - 5) / 59)).

-spec css([map()]) -> binary().
css(History) ->
    H = lists:sublist(History, 60),
    iolist_to_binary([chart("cpu", values(cpu, H), [], 100),
                      chart("memory", [], values(memory, H), 100),
                      rates("network", values(rx, H), values(tx, H)),
                      rates("disk", values(read, H), values(write, H))]).

values(Key, H) -> [maps:get(Key, S, undefined) || S <- H].

rates(Name, A, B) ->
    Peak = lists:max([1 | [N || N <- A ++ B, is_number(N)]]),
    chart(Name, A, B, Peak).

chart(Name, A, B, Peak) ->
    Mint = segments(A, Peak),
    Blue = segments(B, Peak),
    Columns = [{column(X, Mint), column(X, Blue)} || X <- lists:seq(0, ?W-1)],
    Pixels = << <<(pixel(Y, alpha(Y, M, 0), alpha(Y, D, 0)))/binary>>
                || Y <- lists:seq(0, ?H-1), {M,D} <- Columns >>,
    Png = erm_panel_icons:png(?W, ?H, Pixels),
    [".ep .ep_", Name, " { background-image: url(\"data:image/png;base64,",
     base64:encode(Png), "\"); background-size: 160px 38px; ",
     "background-position: center; background-repeat: no-repeat; }\n"].

segments(Values, Peak) ->
    Points = [case is_number(V) of
                  true -> {157 - I * ?STEP, 35 - 33 * min(Peak, max(0, V)) / Peak};
                  false -> undefined
              end || {I,V} <- lists:enumerate(0, Values)],
    segments(Points ++ [undefined], undefined, []).

segments([_], _, Acc) -> Acc;
segments([undefined | Rest], _, Acc) -> segments(Rest, undefined, Acc);
segments([{X,Y}=P, Q | Tail], Prev, Acc) ->
    Next = case Q of
        undefined -> Acc;
        {Left, Top} -> [{Left, Top, X, Y} | Acc]
    end,
    %% A round cap marks the current value even on a cold start.
    case X == 157 orelse (Q =:= undefined andalso Prev =:= undefined) of
        true -> segments([Q|Tail], P, [{X,Y,X,Y} | Next]);
        false -> segments([Q|Tail], P, Next)
    end.

%% Cull once per column so a pixel only visits the adjacent line segments.
column(X, Segments) ->
    [slice(X-X0, Y0, X1-X0, Y1-Y0) || {X0,Y0,X1,Y1} <- Segments,
                                     X >= X0-2, X =< X1+2].

slice(U, Y, DX, _) when DX == 0 -> {dot, U, Y};
slice(U, Y, DX, DY) ->
    Fill = case U >= 0 andalso U =< DX of
        true -> Y + U * DY / DX;
        false -> 36
    end,
    {U, Y, DX, DY, 1 / (DX*DX + DY*DY), Fill,
     min(Y, Y+DY) - 1.23, max(Y, Y+DY) + 1.23}.

%% Project onto each segment, including its endpoints. A one-pixel fade at
%% the stroke edge antialiases even steep throughput spikes. Fade the area
%% beneath the stroke towards the baseline.
alpha(_, [], A) -> A;
alpha(Y, [{dot, U, Y0} | Rest], A) ->
    V = Y-Y0,
    alpha(Y, Rest, max(A, coverage(U, V, 2.35)));
alpha(Y, [{U, Y0, DX, DY, Inv, Top, Low, High} | Rest], A) ->
    Line = case Y >= Low andalso Y =< High of
        true ->
            V = Y-Y0,
            T = min(1, max(0, (U*DX + V*DY) * Inv)),
            coverage(U-T*DX, V-T*DY, 1.23);
        false -> 0
    end,
    Fill = case Y > Top andalso Y =< 35 of
        true -> 8 + round(48 * (35-Y) / (35-Top));
        false -> 0
    end,
    alpha(Y, Rest, max(A, max(Line, Fill))).

coverage(U, V, R) ->
    D2 = U*U + V*V,
    case D2 < R*R of
        true -> min(255, round(255 * (R - math:sqrt(D2))));
        false -> 0
    end.

pixel(Y, 0, 0) -> <<188,211,237,(guide(Y))>>;
pixel(Y, M, 0) -> <<96,229,196,(min(255, M + guide(Y)))>>;
pixel(Y, 0, B) -> <<124,186,255,(min(255, B + guide(Y)))>>;
pixel(Y, M, B) ->
    A = min(255, max(M,B) + guide(Y)),
    Total = M+B,
    <<((96*M + 124*B) div Total), ((229*M + 186*B) div Total),
      ((196*M + 255*B) div Total), A>>.

guide(Y) when Y rem 11 =:= 2 -> 24;
guide(_) -> 0.
