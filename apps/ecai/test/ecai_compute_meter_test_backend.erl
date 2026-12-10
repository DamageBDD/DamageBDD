-module(ecai_compute_meter_test_backend).
-export([available/0, charge/4]).
available() -> true.
charge(Owner, Units, _Receipt, _Fingerprint) ->
    ets:update_counter(?MODULE, calls, 1),
    case ets:lookup(?MODULE, mode) of
        [{_, uncertain}] -> {uncertain, <<"th_test_unknown">>};
        [{_, crash}] -> exit(self(), kill);
        _ ->
            case ets:lookup(?MODULE, Owner) of
                [{_, Balance}] when Balance >= Units ->
                    ets:insert(?MODULE, {Owner, Balance - Units}),
                    {ok, #{tx_hash => <<"th_test_confirmed">>, amount_units => Units}};
                _ -> {error, insufficient_damage}
            end
    end.
