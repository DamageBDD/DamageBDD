-module(damage_inventory_test_invoice).
-export([decode/2]).
decode(_,Payee) -> #{payment_hash => damage_inventory_util:hex(crypto:hash(sha256,<<0:256>>)),
    amount_msat => <<"500000">>,payee => Payee,expires_at => erlang:system_time(millisecond)+3600000}.
