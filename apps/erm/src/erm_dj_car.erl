%% Export a bounded UnixFS starter CARv1 through the same local Kubo node.
%% Validate every block and the complete reachable DAG before publishing a name.
-module(erm_dj_car).
-export([ensure/3]).
-include_lib("kernel/include/file.hrl").

-define(MIB,1048576).
-define(MAX_BLOCK,4*?MIB).
-define(MAX_BLOCKS,100000).
-define(MAX_LINKS,1000000).

ensure(Root0, Path0, Opts) ->
    try
        Root=unicode:characters_to_binary(Root0),
        check(erm_dj_ipfs:valid_cid(Root),invalid_ipfs_cid),
        Path=unicode:characters_to_list(Path0),
        check(is_list(Path) andalso filename:pathtype(Path)=:=absolute andalso
              not lists:member("..",filename:split(Path)),invalid_car_path),
        Cap=limit(starter_car_max_bytes,Opts,128*?MIB,1024*?MIB),
        Timeout=limit(starter_car_timeout_ms,Opts,120000,600000),
        Deadline=erlang:monotonic_time(millisecond)+Timeout,
        ensure_dir(filename:dirname(Path)),
        case file:read_link_info(Path) of
            {error,enoent}->create(Root,Path,Cap,Deadline,Opts);
            {ok,#file_info{type=regular}}->inspect(Root,Path,Cap,Deadline,existing);
            {ok,_}->fail(unsafe_car_path);
            {error,Why}->fail({car_path,Why})
        end
    catch
        throw:{car,Reason}->{error,Reason};
        throw:{dj_ipfs,Reason}->{error,Reason};
        error:Reason->{error,{car_failed,Reason}}
    end.

limit(Key,Opts,Default,Max) ->
    N=maps:get(Key,Opts,Default),
    check(is_integer(N) andalso N>0 andalso N=<Max,{invalid_option,Key}),N.

ensure_dir("/") -> ok;
ensure_dir(Dir) ->
    ensure_dir(filename:dirname(Dir)),
    case file:read_link_info(Dir) of
        {ok,#file_info{type=directory}}->ok;
        {ok,_}->fail(unsafe_car_directory);
        {error,enoent}->
            case file:make_dir(Dir) of
                ok->require(file:change_mode(Dir,8#700));
                {error,eexist}->ensure_dir(Dir);
                {error,E}->fail({car_directory,E})
            end;
        {error,E}->fail({car_directory,E})
    end.

create(Root,Path,Cap,Deadline,Opts) ->
    Reserve=maps:get(min_free_bytes,Opts,512*?MIB),
    check(is_integer(Reserve) andalso Reserve>=0,{invalid_option,min_free_bytes}),
    Budget=disk_budget(filename:dirname(Path),Reserve,Cap),
    Temp=Path++".part-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    Fd=require(file:open(Temp,[write,binary,raw,exclusive])),
    Owner=self(),
    Cleaner=spawn(fun()->
        Ref=monitor(process,Owner),
        receive done->demonitor(Ref,[flush]); {'DOWN',Ref,process,Owner,_}->file:delete(Temp) end
    end),
    try
        try
            require(file:change_mode(Temp,8#600)),
            download(Root,Opts,Fd,Budget,Deadline),
            require(file:sync(Fd)),
            _=disk_budget(filename:dirname(Path),Reserve,0)
        after file:close(Fd) end,
        {ok,Info}=inspect(Root,Temp,Cap,Deadline,created),
        %% The final link cannot replace a concurrent writer's file or link.
        case file:make_link(Temp,Path) of
            ok->{ok,Info#{path=>Path}};
            {error,eexist}->inspect(Root,Path,Cap,Deadline,existing);
            {error,E}->fail({car_publish,E})
        end
    after file:delete(Temp), Cleaner!done end.

disk_budget(_,0,Cap)->Cap;
disk_budget(Dir,Reserve,Cap)->
    Available=require(erm_dj_disk:available(Dir)),
    check(Available>=Reserve andalso (Cap=:=0 orelse Available>Reserve),insufficient_disk_space),
    min(Cap,Available-Reserve).

download(Root,Opts,Fd,Cap,Deadline) ->
    Profile=erm_dj_ipfs:http_profile(),
    Ms=remaining(Deadline),
    Query=uri_string:compose_query([{"arg",binary_to_list(Root)},{"timeout",integer_to_list(Ms)++"ms"}]),
    Url=erm_dj_ipfs:api(Opts)++"/api/v0/dag/export?"++Query,
    H=[{timeout,Ms},{connect_timeout,min(Ms,3000)},{autoredirect,false}],
    %% OTP stores response limits on the connection handler. A per-request
    %% socket option forces a fresh handler for this large bounded stream.
    ReqOpts=[{sync,false},{stream,{self,once}},{socket_opts,[{nodelay,true}]},{body_format,binary},{max_body_size,Cap},
             {max_header_size,16384}],
    Id=require(httpc:request(post,{Url,[{"connection","close"},{"accept-encoding","identity"}],"application/octet-stream",<<>>},H,ReqOpts,Profile)),
    try
        receive
            {http,{Id,stream_start,Headers,Handler}}->
                check(not lists:keymember("content-range",1,Headers),partial_car_response),
                Progress=maps:get(car_progress,Opts,fun(_Bytes)->ok end),
                httpc:stream_next(Handler), stream(Id,Handler,Fd,0,Cap,Deadline,Progress);
            {http,{Id,{{_,Code,_},_,_}}}->fail({car_http_status,Code});
            {http,{Id,{error,E}}}->fail({car_http,E})
        after remaining(Deadline)->fail(car_timeout) end
    after httpc:cancel_request(Id,Profile) end.

stream(Id,Handler,Fd,N,Cap,Deadline,Progress) ->
    receive
        {http,{Id,stream,B}}->
            Next=N+byte_size(B),check(Next=<Cap,car_too_large),
            require(file:write(Fd,B)),
            case Next div ?MIB > N div ?MIB of true->Progress(Next); false->ok end,
            httpc:stream_next(Handler),stream(Id,Handler,Fd,Next,Cap,Deadline,Progress);
        {http,{Id,stream_end,Headers}}->
            check(not lists:keymember("x-stream-error",1,Headers),car_export_incomplete),
            Progress(N);
        {http,{Id,{error,E}}}->fail({car_http,E})
    after remaining(Deadline)->fail(car_timeout) end.

%% Already complete snapshots can be reused while Kubo is offline. The CAR
%% format permits many serializations for a DAG; identity is its root CID.
inspect(Root,Path,Cap,Deadline,Status) ->
    #file_info{type=T,size=Size,inode=Inode,major_device=Device}=require(file:read_link_info(Path)),
    check(T=:=regular,unsafe_car_path), check(Size=<Cap,car_too_large),
    Fd=require(file:open(Path,[read,raw,binary,read_ahead])),
    try
        #file_info{type=regular,inode=Inode,major_device=Device}=require(file:read_file_info(Fd)),
        {HeaderLen,HeaderPrefix}=case prefix(Fd) of
            eof->fail(invalid_car_header); Header->Header end,
        check(HeaderLen=<128,invalid_car_header),
        H=exact(Fd,HeaderLen),RootCID=header_root(H),
        check(cid_text(RootCID)=:=Root,car_root_mismatch),
        Hash=crypto:hash_update(crypto:hash_init(sha256),[HeaderPrefix,H]),
        {N,Graph,Digest}=blocks(Fd,byte_size(HeaderPrefix)+HeaderLen,Cap,Deadline,#{},0,Hash),
        check(N=:=Size,car_file_changed),
        Seen=reachable([RootCID],Graph,#{},Deadline),
        check(map_size(Seen)=:=map_size(Graph),unreachable_car_blocks),
        #file_info{type=regular,inode=Inode,major_device=Device,size=N}=require(file:read_link_info(Path)),
        {ok,#{root=>Root,path=>Path,bytes=>N,sha256=>binary:encode_hex(Digest,lowercase),status=>Status}}
    after file:close(Fd) end.

header_root(<<16#a2,16#65,"roots",16#81,16#d8,42,16#58,Len,0,Bin/binary>>) when Len>1 ->
    N=Len-1,
    case Bin of <<Cid:N/binary,16#67,"version",1>> -> Cid; _->fail(invalid_car_header) end;
header_root(<<16#a2,16#67,"version",1,16#65,"roots",16#81,16#d8,42,16#58,Len,0,Cid/binary>>)
  when byte_size(Cid)+1=:=Len -> Cid;
header_root(_)->fail(invalid_car_header).

cid_text(<<18,32,_:32/binary>>=Cid) ->
    alphabet(binary:decode_unsigned(Cid),58,<<"123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz">>,[]);
cid_text(<<1,Codec,18,32,_:32/binary>>=Cid) when Codec=:=16#55; Codec=:=16#70 ->
    Pad=(5-(bit_size(Cid) rem 5)) rem 5,
    Digits = <<Cid/binary,0:Pad>>, A = <<"abcdefghijklmnopqrstuvwxyz234567">>,
    <<$b, << <<(binary:at(A,I))>> || <<I:5>> <= Digits >>/binary>>;
cid_text(_)->fail(unsupported_car_cid).

alphabet(0,_,_,Digits)->list_to_binary(Digits);
alphabet(N,Base,A,Digits)->alphabet(N div Base,Base,A,[binary:at(A,N rem Base)|Digits]).

blocks(Fd,N,Cap,Deadline,Graph,Edges,Hash) ->
    _=remaining(Deadline),
    case prefix(Fd) of
        eof->{N,Graph,crypto:hash_final(Hash)};
        {Sz,P}->
            Next=N+byte_size(P)+Sz,
            check(Sz>0 andalso Sz=< ?MAX_BLOCK andalso Next=<Cap,invalid_car_block_size),
            B=exact(Fd,Sz), {Cid,Codec,Digest,Data}=split_cid(B),
            check(crypto:hash(sha256,Data)=:=Digest,car_block_hash_mismatch),
            check(not is_map_key(Cid,Graph) andalso map_size(Graph) < ?MAX_BLOCKS,invalid_car_block_set),
            Links=case Codec of raw->[]; pb->node_links(Data,[],min(65536,?MAX_LINKS-Edges)) end,
            blocks(Fd,Next,Cap,Deadline,Graph#{binary:copy(Cid)=>Links},Edges+length(Links),
                   crypto:hash_update(Hash,[P,B]))
    end.

split_cid(<<18,32,D:32/binary,Data/binary>>=B)->{binary:part(B,0,34),pb,D,Data};
split_cid(<<1,16#70,18,32,D:32/binary,Data/binary>>=B)->{binary:part(B,0,36),pb,D,Data};
split_cid(<<1,16#55,18,32,D:32/binary,Data/binary>>=B)->{binary:part(B,0,36),raw,D,Data};
split_cid(_)->fail(unsupported_car_cid).

%% DAG-PB PBNode links (field 2) carry a CID in PBLink.Hash (field 1).
node_links(<<>>,Acc,_)->Acc;
node_links(B,Acc,Left)->
    {K,V,Tail}=field(B),
    case K of
        18 when Left>0->node_links(Tail,[link_cid(V,undefined)|Acc],Left-1);
        18->fail(too_many_car_links);
        10->node_links(Tail,Acc,Left);
        _->fail(invalid_dag_pb)
    end.

link_cid(<<>>,undefined)->fail(missing_car_link);
link_cid(<<>>,Cid)->Cid;
link_cid(B,Cid)->
    {K,V,Tail}=field(B),
    case K of
        10 when Cid=:=undefined->
            {Ref,_,_,<<>>}=split_cid(V),link_cid(Tail,binary:copy(Ref));
        18->link_cid(Tail,Cid);
        24->link_cid(Tail,Cid);
        _->fail(invalid_car_link)
    end.

field(B) ->
    {K,Rest}=varint(B,0,0),
    case K band 7 of
        0->{V,Tail}=varint(Rest,0,0),{K,V,Tail};
        2->{N,Bytes}=varint(Rest,0,0),
          case Bytes of <<V:N/binary,Tail/binary>>->{K,V,Tail}; _->fail(invalid_dag_pb) end;
        _->fail(invalid_dag_pb)
    end.

varint(<<C,Rest/binary>>,Shift,Value) when Shift=<63 ->
    V=Value bor ((C band 127) bsl Shift),
    case C band 128 of 0->{V,Rest}; _->varint(Rest,Shift+7,V) end;
varint(_,_,_)->fail(invalid_varint).

prefix(Fd)->prefix(Fd,0,0,<<>>).
prefix(Fd,Shift,Value,Prefix) when Shift=<28 ->
    case file:read(Fd,1) of
        {ok,<<C>>}->
            V=Value bor ((C band 127) bsl Shift),P = <<Prefix/binary,C>>,
            case C band 128 of 0->{V,P}; _->prefix(Fd,Shift+7,V,P) end;
        eof when Shift=:=0->eof;
        _->fail(invalid_car_length)
    end;
prefix(_,_,_,_)->fail(invalid_car_length).

exact(Fd,N) ->
    case file:read(Fd,N) of
        {ok,B} when byte_size(B)=:=N->B;
        _->fail(truncated_car)
    end.

reachable([],_,Seen,_)->Seen;
reachable([Id|Tail],Graph,Seen,Deadline) ->
    _=remaining(Deadline),
    case maps:is_key(Id,Seen) of
        true->reachable(Tail,Graph,Seen,Deadline);
        false->case maps:find(Id,Graph) of
            {ok,Links}->reachable(Links++Tail,Graph,Seen#{Id=>true},Deadline);
            error->fail(incomplete_car)
        end
    end.

remaining(Deadline)->
    Left=Deadline-erlang:monotonic_time(millisecond),
    check(Left>0,car_timeout),Left.
check(true,_)->ok;
check(false,R)->fail(R).
require(ok)->ok;
require({ok,V})->V;
require({error,R})->fail(R).
fail(R)->throw({car,R}).
