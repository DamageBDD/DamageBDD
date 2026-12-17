%% One list for URI construction, subscriptions and the operator dashboard.
-module(damage_nwc_relay_policy).
-export([allowlist/0, check_mint/2]).

allowlist() ->
    [
        <<"wss://nos.lol">>,
        <<"wss://offchain.pub">>,
        <<"wss://relay.primal.net">>,
        <<"wss://relay.damus.io">>,
        <<"wss://nostr-01.yakihonne.com">>
    ].

%% The listener can be healthy on relays that the requested URI omits.
%% Check distinct live subscriptions on the actual issued set instead.
check_mint(#{stopped := false, health_status := healthy,
             min_connected_relays := Min, connected_relays := Connected}, Issued)
        when is_integer(Min), Min > 0, is_list(Connected), is_list(Issued) ->
    Allowed = allowlist(),
    URLs = [U || #{url := U} <- Issued, lists:member(U, Allowed)],
    Live = lists:usort([U || #{url := U, subscribed := true, conn_pid := P} <- Connected,
                             is_pid(P), node(P) =:= node(), is_process_alive(P),
                             lists:member(U, URLs)]),
    case length(Live) of
        0 -> {error, no_subscribed_mint_relay};
        N when N < Min -> {error, insufficient_subscribed_mint_relays};
        _ -> ok
    end;
check_mint(_, _) ->
    {error, wallet_listener_unavailable}.
