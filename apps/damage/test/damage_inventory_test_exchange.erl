%% Offline adapter used only by EUnit. Not selectable through the HTTP API.
-module(damage_inventory_test_exchange).
-export([snapshot/1,market/2,active/2,place/2,order/2,cancel/2,deposit_address/2,deposits/1]).
snapshot(_) -> #{uid => <<"42">>,balances => #{
    <<"BTC">> => #{available => <<"1">>,frozen => <<"0">>},
    <<"USDT">> => #{available => <<"0">>,frozen => <<"0">>},
    <<"DAMAGE">> => #{available => <<"1000">>,frozen => <<"0">>}}}.
market(_,Symbol) ->
    Now = erlang:system_time(millisecond),
    #{symbol => Symbol,base => <<"BTC">>,quote => <<"USDT">>,bid => <<"50000">>,ask => <<"50010">>,
      maker_fee => <<"0.001">>,min_quantity => <<"0.00000001">>,min_price => <<"0.01">>,
      fetched_at => Now,request_started_at => Now,exchange_timestamp_verified => false}.
active(_,_) -> case get(test_active) of undefined -> [];V -> V end.
place(_,_) ->
    N = case get(test_place_count) of undefined -> 0;X -> X end,put(test_place_count,N+1),
    case get(test_before_place) of F when is_function(F,0) -> F();_ -> ok end,
    case get(test_timeout) of true -> throw({inventory,exchange_transport_error});
        _ -> #{order_id => <<"18446744073709551615">>} end.
order(_,_) -> case get(test_order) of undefined -> null;R -> R end.
cancel(_,_) -> put(test_cancel_called,true),#{}.
deposit_address(_,_) -> #{<<"address">> => <<"bc1q-test-only">>,<<"tag">> => <<>>}.
deposits(_) -> case get(test_deposits) of undefined -> [];R -> R end.
