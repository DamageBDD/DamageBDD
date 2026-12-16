%% A wallet login is proof of identity, NOT authority to use a custodial key.
-module(damage_wallet_policy).
-export([allowed/3, capabilities/1, rejection/0]).

allowed(_Method, _Path, Mode) when Mode =/= wallet -> true;
allowed(<<"GET">>, <<"/accounts/wallet/receipt/", Id:64/binary>>, wallet) ->
    re:run(Id, <<"^[0-9a-f]{64}$">>, [{capture, none}]) =:= match;
allowed(<<"GET">>, Path, wallet) ->
    lists:member(trim(Path), [
        <<"/">>,
        <<"/accounts/session">>,
        <<"/api/account/exchanges/coinstore/status">>,
        <<"/accounts/balance">>,
        <<"/accounts/wallet">>,
        <<"/ai/bdd/catalog">>,
        <<"/ai/bdd/routing">>,
        <<"/version">>,
        <<"/ecai/auth/session">>,
        <<"/api/themes/order">>
    ]);
allowed(<<"POST">>, Path, wallet) ->
    lists:member(trim(Path), [
        <<"/accounts/wallet/quote">>,
        <<"/accounts/wallet/execute">>,
        <<"/ai/bdd/generate">>,
        <<"/ai/bdd/validate">>,
        <<"/ai/bdd/cancel">>,
        <<"/accounts/session/logout">>,
        %% Only user-supplied exchange connections; no trade/node-wallet authority.
        <<"/api/account/exchanges/coinstore/connect">>,
        <<"/api/account/exchanges/coinstore/disconnect">>,
        <<"/accounts/logout">>,
        <<"/api/themes/buy/sats">>,
        <<"/api/themes/buy/damage">>,
        <<"/api/themes/order/settle">>
    ]);
allowed(_, _, wallet) ->
    false.
trim(<<"/">>) -> <<"/">>;
trim(Path) -> string:trim(Path, trailing, "/").

capabilities(wallet) ->
    #{
        author_features => true,
        generate_bdd => true,
        validate_bdd => true,
        read_balances => true,
        exchange_connections => true,
        receive_tokens => true,
        execute => false,
        signed_verification => damage_wallet_verification:enabled(),
        transfer => false,
        schedules => false,
        account_context => false,
        nwc => false,
        billing => false,
        reason =>
            <<"Wallet sign-in alone cannot pay for a run. For locally signed agent verification, see https://damagebdd.com/agents. Transfers, schedules, account-context and NWC changes remain restricted.">>
    };
capabilities(_) ->
    %% These indicate the authentication path, not balance, entitlement or node readiness.
    #{
        author_features => true,
        generate_bdd => true,
        validate_bdd => true,
        read_balances => true,
        exchange_connections => true,
        receive_tokens => true,
        execute => true,
        transfer => true,
        schedules => true,
        account_context => true,
        nwc => true,
        billing => true,
        reason => <<"Managed operations remain subject to balance, role and service checks.">>
    }.
rejection() ->
    #{
        status => <<"unavailable">>,
        error => <<"wallet_operation_unavailable">>,
        message => maps:get(reason, capabilities(wallet))
    }.
