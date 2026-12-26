-module(erm_panel_wifi_ui_tests).
-include_lib("eunit/include/eunit.hrl").

row() ->
    #{id=><<"/ap/1">>,raw=><<"Test">>,ssid=><<"Test">>,bssid=><<"00:01:02:03:04:05">>,
      strength=>84,security=>wpa_psk,active=>false,saved=>undefined}.

%% Use the public GTKGS calls with an isolated renderer that records
%% widget options. Never open the system bus or change a real connection.
renderer(Masked,Widgets) ->
    receive
        {'$gen_call',From,Request} ->
            {Reply,Next} = case Request of
                {create,_,_,_,_,Opts} ->
                    Ref = {gtkgs_ref,self(),make_ref()},
                    {Ref,Widgets#{Ref=>maps:from_list(Opts)}};
                {config,_,Ref,Opts} ->
                    {ok,Widgets#{Ref=>maps:merge(maps:get(Ref,Widgets,#{}),maps:from_list(Opts))}};
                {destroy,_,_} -> {ok,Widgets};
                {read,_,_,secret} -> {Masked,Widgets};
                {read,_,_,text} -> {<<"bad">>,Widgets};
                {read,_,Ref,options} -> {maps:get(Ref,Widgets),Widgets}
            end,
            gen_server:reply(From,Reply),
            renderer(Masked,Next);
        stop -> ok
    end.

picker(Masked,Fun) ->
    Server = spawn_link(fun() -> renderer(Masked,#{}) end),
    try
        Sheet = {gtkgs_ref,Server,sheet},
        P = #{kind=>wifi,meta=>{gtkgs_ref,Server,meta}},
        V = #{state=>disconnected,device=><<"/device">>,rows=>[row()]},
        List = erm_panel_wifi_ui:open(Sheet,P,V),
        S = #{popup=>List,wifi=>V,bars=>[]},
        T = maps:get(wifi_token,List),
        ?assertEqual(S,erm_panel_wifi_ui:click(T,{select,<<"/missing">>},S)),
        Fun(T,erm_panel_wifi_ui:click(T,{select,<<"/ap/1">>},S))
    after Server ! stop end.

masked_form_test() ->
    picker(true,fun(Old,#{popup:=P}=S) ->
        #{password:=Field,wifi_token:=T,remember:=false,error_label:=Error} = P,
        ?assertMatch(#{secret:=true,change_events:=false,enable:=true,
                       input_purpose:=password,data:={wifi,T,connect}},gtkgs:read(Field,options)),
        ?assertEqual(S,erm_panel_wifi_ui:click(Old,back,S)),
        ?assertEqual(P,erm_panel_wifi_ui:update(P,#{state=>off})),
        ?assertEqual(S,erm_panel_wifi_ui:click(T,connect,S)),
        ?assertMatch(#{label:= <<"Enter 8",_/binary>>},gtkgs:read(Error,options)),
        #{popup:=#{remember:=true}}=Saved=erm_panel_wifi_ui:click(T,remember,S),
        #{popup:=Back}=erm_panel_wifi_ui:click(T,back,Saved),
        ?assertNot(maps:is_key(selected,Back)),
        ?assertMatch(#{text:= <<>>},gtkgs:read(Field,options))
    end).

unmasked_renderer_test() ->
    picker(false,fun(_,#{popup:=P}) ->
        ?assertNot(maps:is_key(password,P)),
        ?assertNot(maps:is_key(remember_button,P))
    end).

paging_and_profiles_test() ->
    ?assertEqual({2,2,[9]},erm_panel_wifi_ui:page(lists:seq(1,9),4)),
    ?assertEqual({1,1,[]},erm_panel_wifi_ui:page([],0)),
    R = row(),
    ?assert(erm_panel_wifi_ui:needs_password(R)),
    ?assert(erm_panel_wifi_ui:needs_password(R#{security=>sae})),
    ?assertNot(erm_panel_wifi_ui:needs_password(R#{security=>open})),
    ?assertNot(erm_panel_wifi_ui:needs_password(R#{active=>true})),
    Saved = R#{saved=><<"/settings/1">>},
    ?assertNot(erm_panel_wifi_ui:needs_password(Saved)),
    ?assertMatch(<<"Test\nSaved ",_/binary>>,erm_panel_wifi_ui:caption(Saved)).

passwords_test() ->
    Valid = fun erm_panel_wifi_nm:valid_password/2,
    ?assertNot(Valid(wpa_psk,<<"1234567">>)),
    ?assert(Valid(wpa_psk,<<"12345678">>)),
    ?assertNot(Valid(wpa_psk,<<"12345678",0>>)),
    ?assert(Valid(wpa_psk,binary:copy(<<"a">>,64))),
    ?assertNot(Valid(wpa_psk,binary:copy(<<"g">>,64))),
    ?assert(Valid(sae,<<"a">>)),
    ?assertNot(Valid(sae,<<>>)),
    ?assert(Valid(owe,<<>>)),
    ?assertNot(Valid(open,<<"unused">>)),
    Profile = fun(Sec) -> erm_panel_wifi_nm:profile((row())#{remember=>false,security=>Sec},
                                                    <<>>,<<"test">>) end,
    ?assertNot(maps:is_key(<<"802-11-wireless-security">>,Profile(open))),
    ?assertMatch(#{<<"802-11-wireless-security">>:=#{<<"key-mgmt">>:={_,<<"owe">>}}},
                 Profile(owe)).

scan_completion_test() ->
    Goal = {scanning,device,123},
    ?assertNot(erm_panel_wifi:confirmed(Goal,#{device=>device,last_scan=>123})),
    ?assertNot(erm_panel_wifi:confirmed(Goal,#{device=>device,last_scan=>undefined})),
    ?assertNot(erm_panel_wifi:confirmed(Goal,#{device=>other,last_scan=>456})),
    ?assert(erm_panel_wifi:confirmed(Goal,#{device=>device,last_scan=>456})).

confirmation_test() ->
    Goal = {joined,device,<<"Test">>,wpa_psk},
    V = #{device=>device,state=>connected,active_raw=><<"Test">>,active_security=>wpa_psk},
    ?assert(erm_panel_wifi:confirmed(Goal,V)),
    ?assertNot(erm_panel_wifi:confirmed(Goal,V#{state=>connecting})),
    ?assertNot(erm_panel_wifi:confirmed(Goal,V#{active_security=>open})),
    ?assertNot(erm_panel_wifi:confirmed(Goal,V#{active_raw=><<"Other">>})),
    ?assertNot(erm_panel_wifi:confirmed(Goal,V#{device=>other})),
    S = #{wifi=>V#{rows=>[row()]},wifi_job=>{self(),summary},popup=>#{kind=>wifi},bars=>[]},
    ?assertEqual(S,erm_panel_wifi:finish(S,other,V)),
    ?assertEqual(maps:remove(wifi_job,S),erm_panel_wifi:finish(S,self(),V#{strength=>42})).

phone_picker_test() ->
    ?assertEqual(wifi,erm_panel_hlwm:event(<<"erm_panel\twifi">>)),
    B = #{rect=>{0,0,320,48},monitor=>#{rect=>{0,0,320,640}},phone=>true},
    {"Wi-Fi",Size,[]} = erm_panel_flyout:spec(wifi,B),
    ?assertEqual({4,48,312,582},erm_panel_flyout:geometry(B,Size,top)).
