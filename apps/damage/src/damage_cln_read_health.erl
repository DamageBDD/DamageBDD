%% Read-source diagnostics. Never promote a read call to a spending credential.
-module(damage_cln_read_health).
-export([issues/1, issue/2, reason/1, code/1]).

issues(Sources) when is_map(Sources) ->
    [issue(Name, Probe) || {Name, Probe} <- lists:sort(maps:to_list(Sources)),
        value(ok, Probe, false) =/= true].

issue(Name0, Probe) ->
    Name = name(Name0),
    Code = code(Probe),
    Kind = case Code of
        1502 -> permission_denied;
        _ -> case value(kind, Probe, transport) of
            invalid_response -> invalid_response;
            rpc -> rpc_error;
            _ -> transport
        end
    end,
    Message = case Kind of
        permission_denied -> <<"CLN denied ", Name/binary, " (1502): the configured read rune does not permit this call.">>;
        invalid_response -> <<"CLN returned an invalid ", Name/binary, " response; it is not an empty result.">>;
        rpc_error -> <<"CLN rejected the ", Name/binary, " read request.">>;
        transport -> <<"The ", Name/binary, " read did not complete. Check the CLN REST service and transport timeouts.">>
    end,
    Action = case Kind of
        permission_denied -> <<"Create a new restricted read rune allowing ", Name/binary,
            "; replace cln_readonly_rune and reload the CLN backend. An existing rune cannot be broadened. Do not use the spending rune.">>;
        invalid_response -> <<"Inspect the source response and check the deployed CLN/API version.">>;
        _ -> <<"Test this method through the same REST endpoint and read rune used by DamageBDD. A local lightning-cli call alone does not test REST permissions.">>
    end,
    #{source => Name, code => Kind, rpc_code => Code, severity => warning,
        message => Message, impact => impact(Name), action => Action}.

reason([]) -> null;
reason(Issues) ->
    iolist_to_binary(lists:join(<<" ">>,
        [[maps:get(message, I), <<" ">>, maps:get(impact, I)] || I <- Issues])).

impact(<<"feerates">>) -> <<"Live fee estimates are unavailable; this failure does not invalidate successful balance and channel reads.">>;
impact(<<"listfunds">>) -> <<"On-chain balances are unknown and on-chain funding must remain blocked.">>;
impact(<<"listpeerchannels">>) -> <<"Existing channels and Lightning liquidity are unknown; channel funding must remain blocked.">>;
impact(<<"getinfo">>) -> <<"Node identity and readiness are unavailable.">>;
impact(<<"listchannels">>) -> <<"Peer discovery cannot inspect the local gossip graph.">>;
impact(<<"listnodes">>) -> <<"Peer aliases are unavailable; node-ID candidates may still be shown.">>;
impact(_) -> <<"This source is unavailable, not empty.">>.

%% Only traverse known error-envelope fields, never print arbitrary Erlang terms.
code(Value) -> code(Value, 0).
code(_, Depth) when Depth > 5 -> null;
code(Map, Depth) when is_map(Map) ->
    case value(code, Map, null) of
        N when is_integer(N) -> N;
        _ -> first_code([code(value(K, Map, null), Depth + 1) || K <- [error, response]])
    end;
code(_, _) -> null.
first_code([]) -> null;
first_code([null | Rest]) -> first_code(Rest);
first_code([N | _]) -> N.

name(A) when is_atom(A) -> atom_to_binary(A, utf8);
name(B) when is_binary(B) -> B.
value(K, M, Default) when is_map(M) ->
    maps:get(K, M, maps:get(atom_to_binary(K, utf8), M, Default));
value(_, _, Default) -> Default.
