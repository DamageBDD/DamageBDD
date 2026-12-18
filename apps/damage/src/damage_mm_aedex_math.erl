%% Apache-2.0. All liquidity arithmetic is on token base units.
-module(damage_mm_aedex_math).
-export([atoms/2, text/2, quote/4]).
-import(damage_mm_math, [ceil_div/2]).

-define(LOCKED_LP, 1000).
-define(BPS, 10000).

%% Convert between the market maker's 18 decimal places and chain units.
factor(damage) -> 10000000000;
factor(ae) -> 1;
factor(lp) -> 1;
factor(_) -> error(invalid_aedex_asset).

atoms(Asset, Decimal) when is_binary(Decimal), byte_size(Decimal) =< 80 ->
    Factor = factor(Asset),
    %% Reject whitespace, exponents and surplus nonzero precision. Never
    %% truncate even when converting from 18 decimal places to DAMAGE's 8.
    try
        match = re:run(Decimal, <<"^[0-9]+(\\.[0-9]+)?\\z">>, [{capture, none}]),
        Scaled = damage_mm_math:dec(Decimal),
        0 = Scaled rem Factor,
        Raw = Scaled div Factor,
        true = Raw > 0 andalso Raw < (1 bsl 256),
        Raw
    catch
        error:_ -> error(invalid_aedex_amount)
    end;
atoms(_, _) -> error(invalid_aedex_amount).

text(Asset, Raw) when is_integer(Raw), Raw >= 0 ->
    damage_mm_math:fmt(Raw * factor(Asset));
text(_, _) -> error(invalid_aedex_amount).

quote(Action, _, _, Bps) when not is_integer(Bps); Bps < 0; Bps > 100;
                             Action =:= create, Bps =/= 0 ->
    error(invalid_aedex_slippage);
quote(create, Input, absent, 0) ->
    {D, A} = deposit(Input),
    Supply = isqrt(D * A),
    Minted = Supply - ?LOCKED_LP,
    %% Reject deposits too small to burn for any proceeds on either side.
    require(Minted > 0 andalso Minted * D >= Supply andalso Minted * A >= Supply,
            aedex_liquidity_dust),
    (amounts(D, A, Minted, 0))#{max_damage => D, max_ae => A};
quote(create, _, Pool, _) when is_map(Pool) -> error(aedex_pool_exists);
quote(Action, _, absent, _) when Action =:= add; Action =:= remove ->
    error(aedex_pool_missing);
quote(add, Input, Pool, Bps) ->
    {MaxD, MaxA} = deposit(Input),
    {RD, RA, Supply} = reserves(Pool),
    %% Compare AE/DAMAGE by cross multiplication before the router truncates
    %% its counter-amount to a whole number of token base units.
    check_ratio(MaxD, MaxA, RD, RA),
    OptimalA = MaxD * RA div RD,
    {D, A} = case OptimalA =< MaxA of
        true -> {MaxD, OptimalA};
        false -> {MaxA * RD div RA, MaxA}
    end,
    Minted = min(D * Supply div RD, A * Supply div RA),
    Quote = amounts(D, A, Minted, Bps),
    check_ratio(D, A, RD, RA),
    Quote#{max_damage => MaxD, max_ae => MaxA};
quote(remove, #{lp := Amount} = Input, Pool, Bps) when map_size(Input) =:= 1 ->
    L = atoms(lp, Amount),
    {D, A, Supply} = reserves(Pool),
    require(L =< Supply, aedex_lp_exceeds_supply),
    amounts(D * L div Supply, A * L div Supply, L, Bps);
quote(_, _, _, _) -> error(invalid_aedex_request).

deposit(#{damage := D, ae := A} = Input) when map_size(Input) =:= 2 ->
    {atoms(damage, D), atoms(ae, A)};
deposit(_) -> error(invalid_aedex_request).

reserves(#{damage := D, ae := A, supply := S})
  when is_integer(D), D > 0, is_integer(A), A > 0, is_integer(S), S > 0 ->
    {D, A, S};
reserves(_) -> error(invalid_aedex_pool).

check_ratio(D, A, RD, RA) ->
    require(abs(A * RD - D * RA) * 100 =< D * RA, aedex_ratio_mismatch).

amounts(D, A, L, Bps) ->
    require(D > 0 andalso A > 0 andalso L > 0, aedex_liquidity_dust),
    #{damage => D, ae => A, lp => L,
      min_damage => ceil_div(D * (?BPS - Bps), ?BPS),
      min_ae => ceil_div(A * (?BPS - Bps), ?BPS)}.

%% Integer Newton iteration from a power-of-two upper bound.
isqrt(N) ->
    Bytes = byte_size(binary:encode_unsigned(N)),
    isqrt(N, 1 bsl (4 * Bytes)).

isqrt(N, X) ->
    Next = (X + N div X) div 2,
    case Next >= X of
        true -> X;
        false -> isqrt(N, Next)
    end.

require(true, _) -> ok;
require(false, Failure) -> error(Failure).
