%%% Small X11 core-protocol transport for the panel. Only local X displays
%%% are supported. Use the host byte order throughout the X11 connection.
%%% Xorg can refuse swapped clients before checking their credentials.
-module(erm_panel_x11_wire).

-export([open/0,close/1,send/4,ask/4,intern/2]).
-ifdef(TEST).
-export([display/1,cookie/3,setup_request/2]).
-endif.

-define(TIMEOUT, 1500).
-define(COOKIE, <<"MIT-MAGIC-COOKIE-1">>).

%% Keep the authenticated socket owned by the panel. A linked passive reader
%% separates event packets from replies without changing socket mode or
%% blocking a gen_server on a pending event. Only the owner issues requests.
open() ->
    {Transport,Number,Screen} = display(os:getenv("DISPLAY", "")),
    {Name,Secret} = auth(Number),
    Socket = connect(Transport, Number),
    try
        ok = gen_tcp:send(Socket, setup_request(Name,Secret)),
        case recv(Socket, 8) of
            <<1,_,11:16/native,_:16,N:16/native>> when N > 0 ->
                Info = setup(recv(Socket, N*4), Screen),
                Owner = self(),
                Reader = spawn_link(fun() -> read_packets(Socket, Owner) end),
                Info#{socket=>Socket, reader=>Reader, seq=>atomics:new(1, [])};
            %% SetupFailed has a one-byte reason length. Read just the
            %% diagnostic, never include the request or auth data in errors.
            <<0,Len,_:32,Words:16/native>> when Len > 0, Len =< Words*4 ->
                error({x11_setup_failed,recv(Socket,Len)});
            <<2,_/binary>> -> error(x11_authentication_required);
            _ -> error(invalid_x11_setup_reply)
        end
    catch C:R:Stack ->
        gen_tcp:close(Socket),
        erlang:raise(C,R,Stack)
    end.

setup_request(Name,Secret) ->
    Order = case erlang:system_info(endian) of little -> $l; big -> $B end,
    [<<Order,0,11:16/native,0:16,(byte_size(Name)):16/native,
       (byte_size(Secret)):16/native,0:16>>, padded(Name),padded(Secret)].

close(#{socket:=Socket}) -> gen_tcp:close(Socket).

display(Display) ->
    case re:run(Display, "^(|unix|unix/|127\\.0\\.0\\.1|localhost):([0-9]{1,5})(?:\\.([0-9]{1,3}))?$",
                [{capture,[1,2,3],list}]) of
        {match,[Host,DisplayNo,Suffix]} ->
            Transport = case Host of
                "127.0.0.1" -> loopback;
                "localhost" -> loopback;
                _ -> unix
            end,
            Screen = case Suffix of [] -> 0; _ -> list_to_integer(Suffix) end,
            {Transport,list_to_integer(DisplayNo),Screen};
        _ -> error(invalid_local_display)
    end.

connect(Transport, Number) ->
    Options = [binary,{packet,raw},{active,false},{send_timeout,?TIMEOUT},
               {send_timeout_close,true}],
    Result = case Transport of
        unix ->
            Path = "/tmp/.X11-unix/X" ++ integer_to_list(Number),
            case gen_tcp:connect({local,Path},0,Options,?TIMEOUT) of
                {error,_} -> gen_tcp:connect({local,[0 | Path]},0,Options,?TIMEOUT);
                Connected -> Connected
            end;
        loopback when Number =< 59535 ->
            gen_tcp:connect({127,0,0,1},6000+Number,[{nodelay,true}|Options],?TIMEOUT);
        _ -> {error,invalid_display_number}
    end,
    case Result of
        {ok,S} -> S;
        {error,Why} -> error({x11_connect,Why})
    end.

auth(Number) ->
    Path = os:getenv("XAUTHORITY", filename:join(os:getenv("HOME", ""), ".Xauthority")),
    {ok,Hostname} = inet:gethostname(),
    Host = os:getenv("XAUTHLOCALHOSTNAME",Hostname),
    case file:open(Path,[raw,binary,read]) of
        {ok,File} ->
            Contents = try file:read(File, 1024*1024+1) after file:close(File) end,
            case Contents of
                eof -> {<<>>,<<>>};
                {ok,Bin} when byte_size(Bin) =< 1024*1024 ->
                    cookie(Bin, list_to_binary(Host), integer_to_binary(Number));
                _ -> error(invalid_xauthority)
            end;
        {error,enoent} -> {<<>>,<<>>};
        {error,Why} -> error({xauthority,Why})
    end.

%% Xauthority records are always big endian. Never substitute a cookie for
%% another X server (even another login owned by the same uid).
cookie(<<Family:16,Al:16,Addr:Al/binary,Nl:16,No:Nl/binary,
         Kl:16,Kind:Kl/binary,Sl:16,Secret:Sl/binary,Rest/binary>>, Host, Display) ->
    Local = case Family of
        256 -> Addr =:= Host orelse Addr =:= <<>>;
        0 -> Addr =:= <<127,0,0,1>>;
        6 -> Addr =:= <<1:128>>;
        65535 -> true;
        _ -> false
    end,
    case Local andalso (No =:= Display orelse No =:= <<>>) andalso
         Kind =:= ?COOKIE andalso Sl =:= 16 of
        true -> {?COOKIE,Secret};
        false -> cookie(Rest,Host,Display)
    end;
cookie(<<>>,_,_) -> {<<>>,<<>>};
cookie(_,_,_) -> error(invalid_xauthority).

padded(B) -> [B, <<0:(((-byte_size(B)) band 3)*8)>>].

setup(<<_:32,Base:32/native,Mask:32/native,_:32,Vendor:16/native,_:16,
        Roots,Formats,Order,_:24,Min,Max,_:32,Data/binary>>, N)
  when N < Roots ->
    Skip = (Vendor + 3) band -4,
    <<_:Skip/binary,Fmts:(Formats*8)/binary,Root/binary>> = Data,
    Info = root(Root,N),
    %% ZPixmap byte order belongs to the server, unlike protocol fields.
    Info#{base=>Base,mask=>Mask,screen=>N,keycodes=>{Min,Max},
          image_order=>case Order of 0 -> little; 1 -> big end,
          formats=>[{D,Bpp,Pad} || <<D,Bpp,Pad,_:40>> <= Fmts]};
setup(_,_) -> error(no_such_x11_screen).

root(<<Id:32/native,_:224,Visual:32/native,_:16,Depth,Depths,Data/binary>>, N) ->
    case N of
        0 -> #{root=>Id,visual=>Visual,depth=>Depth,
               root_format=>visual_format(Data,Depths,Visual)};
        _ -> root(skip_depths(Data,Depths),N-1)
    end.

visual_format(_,0,_) -> undefined;
visual_format(<<_:16,Count:16/native,_:32,Entries:(Count*24)/binary,Tail/binary>>,N,Visual) ->
    case [{Class,R,G,B} || <<Id:32/native,Class,_:24,R:32/native,G:32/native,
                               B:32/native,_:32>> <= Entries, Id =:= Visual] of
        [Format|_] -> Format;
        [] -> visual_format(Tail,N-1,Visual)
    end.

skip_depths(Bin,0) -> Bin;
skip_depths(<<_:16,Count:16/native,_:32,_:(Count*24)/binary,Tail/binary>>, N) ->
    skip_depths(Tail,N-1).

recv(S,N) ->
    case gen_tcp:recv(S,N,?TIMEOUT) of
        {ok,B} -> B;
        {error,Why} -> error({x11_read,Why})
    end.

read_packets(Socket,Owner) ->
    case gen_tcp:recv(Socket,32) of
        {ok,<<Code,_,Seq:16/native,N:32/native,_/binary>>=Header} ->
            %% Only replies and GenericEvents can have a payload.
            Packet = case Code band 127 of
                Type when Type =:= 1; Type =:= 35 ->
                    case N of
                        0 -> Header;
                        _ when N =< 65536 -> <<Header/binary,(recv(Socket,N*4))/binary>>;
                        _ -> error(x11_oversized_reply)
                    end;
                _ -> Header
            end,
            case Code of
                0 -> Owner ! {x11_error,Socket,Seq,binary:at(Header,1)};
                1 -> Owner ! {x11_reply,Socket,Seq,Packet};
                _ -> Owner ! {x11_event,Socket,Packet}
            end,
            read_packets(Socket,Owner);
        {error,Why} -> Owner ! {x11_closed,Socket,Why}
    end.

%% X11 core protocol request numbers. Extension opcodes are assigned by
%% the server and returned by QueryExtension.
opcode(create_window) -> 1;
opcode(change_window_attributes) -> 2;
opcode(get_window_attributes) -> 3;
opcode(destroy_window) -> 4;
opcode(change_save_set) -> 6;
opcode(reparent_window) -> 7;
opcode(map_window) -> 8;
opcode(unmap_window) -> 10;
opcode(configure_window) -> 12;
opcode(get_geometry) -> 14;
opcode(query_tree) -> 15;
opcode(intern_atom) -> 16;
opcode(change_property) -> 18;
opcode(delete_property) -> 19;
opcode(get_property) -> 20;
opcode(set_selection_owner) -> 22;
opcode(get_selection_owner) -> 23;
opcode(send_event) -> 25;
opcode(grab_button) -> 28;
opcode(ungrab_keyboard) -> 32;
opcode(grab_key) -> 33;
opcode(grab_server) -> 36;
opcode(ungrab_server) -> 37;
opcode(query_pointer) -> 38;
opcode(set_input_focus) -> 42;
opcode(get_input_focus) -> 43;
opcode(query_extension) -> 98;
opcode(get_keyboard_mapping) -> 101;
opcode(N) when is_integer(N) -> N.

send(#{socket:=Socket,seq:=Seq}, Request, Arg, Body) ->
    Opcode = opcode(Request),
    Words = 1 + byte_size(Body) div 4,
    ok = gen_tcp:send(Socket, <<Opcode,Arg,Words:16/native,Body/binary>>),
    atomics:add_get(Seq,1,1) band 16#ffff.

ask(#{socket:=Socket}=C, Opcode, Arg, Body) ->
    Seq = send(C,Opcode,Arg,Body),
    receive
        {x11_reply,Socket,Seq,Packet} -> Packet;
        {x11_error,Socket,Seq,Error} -> {error,Error};
        {x11_closed,Socket,Reason} -> exit({x11_closed,Reason})
    after ?TIMEOUT -> exit({x11_timeout,Opcode})
    end.

intern(C,Name) ->
    Size = byte_size(Name),
    Body = iolist_to_binary([<<Size:16/native,0:16>>,padded(Name)]),
    <<_:64,Id:32/native,_/binary>> = ask(C,intern_atom,0,Body),
    Id.
