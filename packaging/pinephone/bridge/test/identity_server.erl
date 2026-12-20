%% Only loaded in the smoke VM. Exercise the real Damage password check.
-module(identity_server).
-export([get_account_by_email/1]).
get_account_by_email(<<"user@example.invalid">>) ->
    {<<"ak_11111111111111111111111111111111273Yts">>,
     secrets:salted_hash(<<"Guest!987">>), <<"fixture-private">>};
get_account_by_email(_) -> notfound.
