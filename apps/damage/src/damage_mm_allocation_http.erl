%% Apache-2.0. Node-admin treasury UI; never mounted as an account allocation API.
%% No credential fields, arbitrary destinations, CORS, or generic wallet RPC.
-module(damage_mm_allocation_http).
-export([init/2,trails/0]).
-ifdef(TEST).
-export([decode_allocation/2,decode_action/2,json_value/1]).
-endif.

trails()->
    [trail("/dashboard/node/allocation",page,get),
     trail("/dashboard/node/allocation/:asset",asset,get),
     trail("/api/admin/mm/allocation/status",status,get)] ++
    [trail("/api/admin/mm/allocation/"++atom_to_list(A),A,post)
     ||A<-[balance,preview,prepare,confirm,discard,refresh]] ++
    damage_account_exchange_http:trails().
trail(Path,Action,Method)->
    trails:trail(Path,?MODULE,#{action=>Action},
        #{Method=>#{tags=>["Node treasury"],description=>"Node-admin-only BTC allocation"}}).

init(Req,Opts)->
    Reply=case damage_settings_http:node_admin(Req) of
        true->dispatch(Req,Opts);
        false->case {maps:get(action,Opts,undefined),cowboy_req:method(Req)} of
            {page,<<"GET">>}->access_page(Req);
            _->json(403,#{ok=>false,error=><<"node_admin_required">>},Req)
        end
    end,
    {ok,Reply,Opts}.

dispatch(Req,#{action:=page})->get_only(Req,fun(R)->asset(<<"index.html">>,R) end);
dispatch(Req,#{action:=asset})->get_only(Req,fun(R)->asset(cowboy_req:binding(asset,R),R) end);
dispatch(Req,#{action:=status})->get_only(Req,fun(R)->json(200,#{ok=>true,data=>status_data()},R) end);
dispatch(Req,#{action:=Action})->
    case cowboy_req:method(Req) of
        <<"POST">>->mutation(Req,Action);
        _->json(405,#{ok=>false,error=><<"post_required">>},Req)
    end.
get_only(Req,F)->case cowboy_req:method(Req) of
    <<"GET">>->F(Req);_->json(405,#{ok=>false,error=><<"get_required">>},Req)
end.

mutation(Req,Action)->
    case damage_settings_http:csrf_check(Req) of
        ok->case cowboy_req:header(<<"content-type">>,Req,<<>>) of
            <<"application/json",_/binary>>->read_action(Req,Action);
            _->json(415,#{ok=>false,error=><<"json_required">>},Req)
        end;
        {error,Why}->json(403,#{ok=>false,error=>Why},Req)
    end.
read_action(Req0,Action)->
    case cowboy_req:read_body(Req0,#{length=>16384,period=>5000,timeout=>5000}) of
        {ok,Body,Req} when byte_size(Body)=<16384 ->
            Result=try
                J=jsx:decode(Body,[return_maps]),
                need(is_map(J) andalso map_size(J)=<16,invalid_json_object),
                invoke(Action,decode_action(Action,J))
            catch Class:Reason:Stack->{error,damage_mm_coinstore:safe_exception(Class,Reason,Stack)} end,
            case Result of
                {ok,Data}->json(200,#{ok=>true,data=>Data},Req);
                {error,Why}->json(422,#{ok=>false,error=>error_text(Why),
                                      topup=>topup_status()},Req)
            end;
        {more,_,Req}->json(413,#{ok=>false,error=><<"request_too_large">>},Req);
        {ok,_,Req}->json(413,#{ok=>false,error=><<"request_too_large">>},Req)
    end.

%% The browser may PREPARE, but it cannot bypass review with mode=send.
%% All input keys are explicitly enumerated; no binary_to_atom/1 on input.
decode_action(balance,J)->
    only([<<"reserve_sats">>,<<"max_fee_sats">>,<<"minconf">>],J),
    P=maps:from_list([{K,int(maps:get(atom_to_binary(K,utf8),J,D))}
                     ||{K,D}<-[{reserve_sats,100000},{max_fee_sats,1000},{minconf,1}]]),
    damage_mm_allocation_balance:limits(P);
decode_action(preview,J)->decode_allocation(J,preview);
decode_action(prepare,J)->decode_allocation(J,prepare);
decode_action(confirm,J)->
    only([<<"id">>,<<"approval_hash">>,<<"approved">>],J),
    need(maps:get(<<"approved">>,J,false)=:=true,explicit_transfer_approval_required),
    #{id=>hex_field(maps:get(<<"id">>,J,undefined),32),
      approval_hash=>hex_field(maps:get(<<"approval_hash">>,J,undefined),64)};
decode_action(A,J) when A=:=discard;A=:=refresh ->
    only([<<"id">>],J),#{id=>hex_field(maps:get(<<"id">>,J,undefined),32)};
decode_action(_,_) -> error(unknown_allocation_action).
decode_allocation(J,Mode)->
    only([<<"unit">>,<<"amount">>,<<"request_id">>,<<"reserve_sats">>,<<"max_fee_sats">>,
          <<"max_fee_bps">>,<<"minconf">>,<<"feerate">>],J),
    Amount=maps:get(<<"amount">>,J,undefined),
    Spec=case maps:get(<<"unit">>,J,undefined) of
        <<"sats">>->{sats,int(Amount)};
        <<"btc">>->{btc,Amount};
        <<"percent">>->{percent,Amount};
        _->error(invalid_allocation_unit)
    end,
    Base=#{amount=>Spec,mode=>Mode},
    Limits=lists:foldl(fun(K,Acc)->
        case maps:find(atom_to_binary(K,utf8),J) of
            {ok,V}->Acc#{K=>int(V)};error->Acc
        end
    end,Base,[reserve_sats,max_fee_sats,max_fee_bps,minconf]),
    P=lists:foldl(fun(K,Acc)->case maps:find(atom_to_binary(K,utf8),J) of
        {ok,V}->Acc#{K=>V};error->Acc end
    end,Limits,[request_id,feerate]),
    damage_mm_allocation:options(P).

invoke(balance,P)->{ok,damage_mm_allocation_balance:snapshot(P)};
invoke(A,P) when A=:=preview;A=:=prepare->damage_mm_topup:allocate(P);
invoke(confirm,#{id:=Id,approval_hash:=Hash})->damage_mm_topup:confirm(Id,Hash);
invoke(discard,#{id:=Id})->damage_mm_topup:discard(Id);
invoke(refresh,#{id:=Id})->damage_mm_topup:refresh(Id).

status_data()->
    #{topup=>topup_status(),
      btc_refill=>safe_status(fun damage_mm_funding:status/0),
      damage_maker=>safe_status(fun()->damage_mm:status("DAMAGEUSDT") end),
      monitor=>safe_status(fun damage_mm_topup_monitor:status/0),
      network_route=>routing_status(),
      scope=>node_treasury,observed_ms=>erlang:system_time(millisecond)}.
routing_status()->
    try
        Override=application:get_env(damage,mm_coinstore_proxy,auto),
        Effective=case Override of
            auto->damage_gun:proxy_for_host("api.coinstore.com");
            Other->Other
        end,
        Route=case Effective of
            none->direct;direct->direct;{socks5,_,_}->socks5;_->unknown
        end,
        #{effective=>Route,source=>case Override of auto->inherited;undefined->inherited;_->explicit end}
    catch _:_ -> #{effective=>unknown,source=>unknown} end.
topup_status()->case damage_mm_topup:status() of
    {ok,V}->V;{error,E}->#{state=>unavailable,error=>error_text(E)} end.
safe_status(F)->try F() catch _:_ -> #{state=>unavailable} end.
only(Keys,J)->need(maps:keys(maps:without(Keys,J))=:=[],unknown_request_field).
int(I) when is_integer(I),I>=0->I;
int(B) when is_binary(B),byte_size(B)>0,byte_size(B)=<16->
    need(re:run(B,<<"^[0-9]+$">>,[{capture,none}])=:=match,integer_required),binary_to_integer(B);
int(_)->error(integer_required).
hex_field(B,N) when is_binary(B),byte_size(B)=:=N->
    need(re:run(B,<<"^[0-9a-f]+$">>,[{capture,none}])=:=match,invalid_operation_identifier),B;
hex_field(_,_) -> error(invalid_operation_identifier).
need(true,_)->ok;
need(false,E)->error(E).
error_text(E)->iolist_to_binary(io_lib:format("~0p",[damage_mm_coinstore:safe_error(E)])).

access_page(Req)->
    Path=filename:join([code:priv_dir(damage),"ui","account-exchange","node-access.html"]),
    case file:read_file(Path) of
        {ok,B}->cowboy_req:reply(403,headers(<<"text/html; charset=utf-8">>),B,Req);
        _->json(403,#{ok=>false,error=><<"node_admin_required">>},Req)
    end.

asset(Name,Req)->
    case lists:keyfind(Name,1,[{<<"index.html">>,<<"text/html; charset=utf-8">>},
                               {<<"app.js">>,<<"text/javascript; charset=utf-8">>},
                               {<<"bootstrap.js">>,<<"text/javascript; charset=utf-8">>},
                               {<<"model.js">>,<<"text/javascript; charset=utf-8">>},
                               {<<"styles.css">>,<<"text/css; charset=utf-8">>}]) of
        false->json(404,#{ok=>false,error=><<"not_found">>},Req);
        {_,Type}->
            Path=filename:join([code:priv_dir(damage),"ui","treasury-allocation",binary_to_list(Name)]),
            case file:read_file(Path) of
                {ok,B}->cowboy_req:reply(200,headers(Type),B,Req);
                _->json(503,#{ok=>false,error=><<"allocation_ui_unavailable">>},Req)
            end
    end.
json(Code,Value,Req)->cowboy_req:reply(Code,headers(<<"application/json; charset=utf-8">>),
                                    jsx:encode(json_value(Value)),Req).
json_value(true)->true;
json_value(false)->false;
json_value(null)->null;
json_value(undefined)->null;
json_value(A) when is_atom(A)->atom_to_binary(A,utf8);
json_value(M) when is_map(M)->maps:from_list([{json_value(K),json_value(V)}||{K,V}<-maps:to_list(M)]);
json_value(L) when is_list(L)->[json_value(V)||V<-L];
json_value(T) when is_tuple(T)->json_value(tuple_to_list(T));
json_value(V) when is_binary(V);is_integer(V);is_float(V)->V;
json_value(_)->null.
headers(Type)->#{<<"content-type">>=>Type,<<"cache-control">>=><<"no-store">>,
    <<"x-content-type-options">>=><<"nosniff">>,<<"referrer-policy">>=><<"same-origin">>,
    <<"content-security-policy">>=>
        <<"default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; "
          "img-src 'self' data:; object-src 'none'; base-uri 'none'; frame-ancestors 'self'; form-action 'self'">>}.
