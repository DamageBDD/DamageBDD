-module(damage_apitor_protocol).
-export([auth/1,motor/3,stop/0,led/1,notification/1]).
%% Wire format: github.com/kaxpur/apitor-ble/blob/main/docs/PROTOCOL.md
auth(j) -> <<16#55,16#aa,16#11,16#20,"Cn5AtgZLJvqr8cDz">>;
auth(_) -> error(unsupported_model).
motor(M,D,S) when (M =:= 1 orelse M =:= 2), (D =:= 1 orelse D =:= 2),
                  is_integer(S), S >= 1, S =< 3 ->
    <<16#55,16#aa,3,(5+M),D,S>>;
motor(_,_,_) -> error(unsafe_motor).
stop() -> <<16#55,16#aa,3,16#10,0,0>>.
led(C) -> <<16#55,16#aa,4,4,(color(C)),0,0>>.
color(off)->0; color(red)->1; color(yellow)->3; color(green)->4; color(blue)->6.
notification(<<16#55,16#aa,5,16#80,_:3/binary,Flag,Rest/binary>>) ->
    #{kind=>sensor,low_power=>Flag=:=2,uninterpreted=>Rest};
notification(B) when is_binary(B) -> #{kind=>unknown,raw=>B}.
