-module(damage_inventory_test_nwc).
-export([info/2,balance/2,pay/3,lookup/3]).
info(_,_) -> #{network => <<"mainnet">>,methods => [<<"get_balance">>,<<"pay_invoice">>,<<"lookup_invoice">>]}.
balance(_,_) -> <<"100000000">>.
pay(_,_,_) -> put(test_nwc_paid,true),#{<<"preimage">> => binary:copy(<<"0">>,64),<<"fees_paid">> => 100}.
lookup(_,_,Hash) -> (pay(null,null,null))#{<<"payment_hash">> => Hash,<<"type">> => <<"outgoing">>,<<"state">> => <<"settled">>}.
