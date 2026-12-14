%% Subsonic transport only. Authentication, catalogue identity and media
%% admission belong to erm_subsonic; no HTTP parameter becomes a file path.
-module(erm_subsonic_http).
-include_lib("kernel/include/file.hrl").
-export([start_listener/1, stop_listener/0, init/2, encode/2, range/2]).
-ifdef(TEST).
-export([decode_params/1, action_name/1]).
-endif.

-define(LISTENER, erm_subsonic_listener).
-define(MAX_QUERY, 32768).
-define(MAX_BODY, 65536).
-define(MAX_PARAMS, 512).
-define(CHUNK, 65536).

start_listener(Config) when is_map(Config) ->
    try
        {ok, _} = application:ensure_all_started(cowboy),
        Bind = maps:get(bind, Config, {127,0,0,1}),
        Port = maps:get(port, Config, 8484),
        Connections = maps:get(max_connections, Config, 64),
        true = is_tuple(Bind) andalso inet:ntoa(Bind) =/= {error,einval},
        true = is_integer(Port) andalso Port >= 0 andalso Port =< 65535,
        true = is_integer(Connections) andalso Connections > 0 andalso Connections =< 1024,
        Dispatch = cowboy_router:compile([{'_', [
            {"/rest/:action", ?MODULE, #{}},
            {"/rest/:action/", ?MODULE, #{}}
        ]}]),
        Transport = #{socket_opts => [{ip, Bind}, {port, Port}],
                      num_acceptors => min(4, Connections), max_connections => Connections},
        Protocol = #{env => #{dispatch => Dispatch},
                     request_timeout => 15000, idle_timeout => 180000,
                     max_request_line_length => ?MAX_QUERY + 1024,
                     max_header_value_length => ?MAX_QUERY + 1024,
                     max_connection_buffer_size => 1048576,
                     max_stream_buffer_size => 262144,
                     max_concurrent_streams => 16},
        case maps:get(tls, Config, undefined) of
            TLS when TLS =:= undefined; TLS =:= false ->
                cowboy:start_clear(?LISTENER, Transport, Protocol);
            #{certfile := Cert, keyfile := Key} ->
                TLSOpts = [{certfile, filename(Cert)}, {keyfile, filename(Key)},
                           {versions, ['tlsv1.3','tlsv1.2']}],
                cowboy:start_tls(?LISTENER,
                    Transport#{socket_opts => TLSOpts ++ maps:get(socket_opts,Transport)}, Protocol);
            _ -> {error, invalid_tls_options}
        end
    catch
        error:{badmatch, {error, _}} -> {error, http_dependencies_unavailable};
        _:_ -> {error, invalid_listener_options}
    end;
start_listener(_) -> {error, invalid_listener_options}.

stop_listener() ->
    try cowboy:stop_listener(?LISTENER) of
        {error,not_found} -> ok;
        Result -> Result
    catch _:_ -> ok end.

filename(Value) when is_list(Value); is_binary(Value) ->
    Path = unicode:characters_to_list(Value),
    true = is_list(Path) andalso Path =/= [],
    Path.

init(Req0, State) ->
    Method = cowboy_req:method(Req0),
    Action = action_name(cowboy_req:binding(action, Req0, <<>>)),
    Req = case allowed_method(Method, Action) of
        false ->
            Allow = case media_action(Action) of
                true -> <<"GET, POST, HEAD">>;
                false -> <<"GET, POST">>
            end,
            Headers = (common_headers())#{<<"allow">> => Allow,
                        <<"content-type">> => <<"text/xml; charset=utf-8">>},
            cowboy_req:reply(405, Headers,
                encode(xml,{error,0,<<"HTTP method is not supported">>}), Req0);
        true -> handle_request(Method, Action, Req0)
    end,
    {ok, Req, State}.

allowed_method(<<"GET">>, _) -> true;
allowed_method(<<"POST">>, _) -> true;
allowed_method(<<"HEAD">>, Action) -> media_action(Action);
allowed_method(_, _) -> false.

media_action(<<"stream">>) -> true;
media_action(<<"download">>) -> true;
media_action(<<"getCoverArt">>) -> true;
media_action(_) -> false.

action_name(Name) when is_binary(Name), byte_size(Name) =< 128 ->
    Size = byte_size(Name),
    case Size >= 5 andalso binary:part(Name, Size - 5, 5) =:= <<".view">> of
        true -> binary:part(Name, 0, Size - 5);
        false -> Name
    end;
action_name(_) -> <<>>.

handle_request(Method, Action, Req0) ->
    case parameters(Method, Req0) of
        {error, HTTPStatus, Message, Req1} ->
            metadata_reply(HTTPStatus, xml, {error,10,Message}, Req1);
        {ok, Params, Req1} ->
            case response_format(Params) of
                {error, Message} -> metadata_reply(200,xml,{error,0,Message},Req1);
                {ok, Format} ->
                    %% No query strings, credential values or backend exceptions
                    %% are copied into a Cowboy crash report or API response.
                    Result = try erm_subsonic:request(Action, Params)
                             catch _:_ -> {error,0,<<"ERM music service is unavailable">>} end,
                    respond(Result, Format, Action, Method, Req1)
            end
    end.

parameters(Method, Req0) ->
    Query = cowboy_req:qs(Req0),
    case byte_size(Query) =< ?MAX_QUERY of
        false -> {error,414,<<"Request query is too large">>,Req0};
        true ->
            case decode_params(Query) of
                {error,_} -> {error,200,<<"Invalid URL encoded parameters">>,Req0};
                {ok, Params} when Method =/= <<"POST">> -> {ok, Params, Req0};
                {ok, Params} -> post_parameters(Params, Req0)
            end
    end.

post_parameters(QueryParams, Req0) ->
    ContentType = cowboy_req:header(<<"content-type">>,Req0,<<>>),
    [MediaType|_] = binary:split(ContentType,<<";">>,[global]),
    %% HTTP field values can contain non-UTF8 octets. Treat an invalid media
    %% type as unsupported instead of allowing Unicode helpers to crash the
    %% handler and copy its credential-bearing Req into a crash report.
    IsForm = try string:lowercase(string:trim(MediaType)) =:=
                     <<"application/x-www-form-urlencoded">>
             catch _:_ -> false end,
    %% Legacy clients also send POST with all arguments in the URL and no body.
    case {IsForm, cowboy_req:has_body(Req0)} of
        {false, true} -> {error,415,<<"Expected application/x-www-form-urlencoded">>,Req0};
        {false, false} -> {ok,QueryParams,Req0};
        {true, _} ->
            case cowboy_req:body_length(Req0) of
                N when is_integer(N), N > ?MAX_BODY ->
                    {error,413,<<"Request body is too large">>,Req0};
                _ ->
                    Deadline = erlang:monotonic_time(millisecond) + 15000,
                    case read_body(Req0, Deadline, 0, []) of
                        {error,_,_,_} = Error -> Error;
                        {ok, Body, Req1} ->
                            case decode_params(Body) of
                                {ok, BodyParams} when length(QueryParams) + length(BodyParams) =< ?MAX_PARAMS ->
                                    {ok, QueryParams ++ BodyParams, Req1};
                                _ -> {error,200,<<"Invalid URL encoded parameters">>,Req1}
                            end
                    end
            end
    end.

read_body(Req, Deadline, Size, Parts) ->
    case erlang:monotonic_time(millisecond) < Deadline of
        false -> {error,408,<<"Request body timed out">>,Req};
        true ->
            try cowboy_req:read_body(Req,#{length => min(8192,?MAX_BODY-Size+1),
                                          period => 1000,timeout => 2000}) of
                {_, Bytes, Req1} when Size + byte_size(Bytes) > ?MAX_BODY ->
                    {error,413,<<"Request body is too large">>,Req1};
                {ok, Bytes, Req1} ->
                    {ok,iolist_to_binary(lists:reverse([Bytes|Parts])),Req1};
                {more, Bytes, Req1} ->
                    read_body(Req1,Deadline,Size+byte_size(Bytes),[Bytes|Parts])
            catch _:_ -> {error,408,<<"Request body timed out">>,Req} end
    end.

decode_params(Bytes) when is_binary(Bytes), byte_size(Bytes) =< ?MAX_BODY ->
    try
        Parts = [P || P <- binary:split(Bytes,<<"&">>,[global]), P =/= <<>>],
        true = length(Parts) =< ?MAX_PARAMS,
        {ok,[decode_param(P) || P <- Parts]}
    catch _:_ -> {error,invalid_parameters} end;
decode_params(_) -> {error,invalid_parameters}.

decode_param(Part) ->
    {Name0,Value0} = case binary:split(Part,<<"=">>) of
        [K,V] -> {K,V};
        [K] -> {K,<<>>}
    end,
    Name = form_decode(Name0), Value = form_decode(Value0),
    true = byte_size(Name) > 0 andalso byte_size(Name) =< 128,
    true = byte_size(Value) =< ?MAX_QUERY,
    {Name,Value}.

form_decode(Bin) ->
    Decoded = iolist_to_binary(lists:reverse(form_decode(Bin,[]))),
    Decoded = unicode:characters_to_binary(Decoded,utf8,utf8),
    nomatch = binary:match(Decoded,<<0>>),
    Decoded.
form_decode(<<>>, Acc) -> Acc;
form_decode(<<$%,A,B,Rest/binary>>, Acc) ->
    form_decode(Rest,[(hex_digit(A) bsl 4) bor hex_digit(B)|Acc]);
form_decode(<<$%,_/binary>>, _) -> error(invalid_percent_encoding);
form_decode(<<$+,Rest/binary>>, Acc) -> form_decode(Rest,[$\s|Acc]);
form_decode(<<Byte,Rest/binary>>, Acc) -> form_decode(Rest,[Byte|Acc]).
hex_digit(C) when C >= $0, C =< $9 -> C-$0;
hex_digit(C) when C >= $A, C =< $F -> C-$A+10;
hex_digit(C) when C >= $a, C =< $f -> C-$a+10;
hex_digit(_) -> error(invalid_percent_encoding).

response_format(Params) ->
    case proplists:get_all_values(<<"f">>,Params) of
        [] -> {ok,xml};
        [<<"xml">>] -> {ok,xml};
        [<<"json">>] -> {ok,json};
        [_] -> {error,<<"Supported response formats are xml and json">>};
        _ -> {error,<<"Response format must occur only once">>}
    end.

respond({file, Path, Mime, Cleanup}, _Format, _Action, Method, Req)
  when is_function(Cleanup,0) ->
    try send_file(Path,Mime,Method,Req)
    after try Cleanup() catch _:_ -> ok end end;
respond({file, Path, Mime}, _Format, _Action, Method, Req) ->
    send_file(Path,Mime,Method,Req);
respond({bytes, Bytes, Mime}, _Format, _Action, _Method, Req) when is_binary(Bytes) ->
    send_bytes(Bytes,Mime,Req);
respond({ok,Payload}=Result, Format, _Action, _Method, Req) when is_map(Payload) ->
    metadata_reply(200,Format,Result,Req);
respond({error,Code,Message}=Result, Format, Action, _Method, Req)
  when is_integer(Code),is_binary(Message) ->
    ErrorFormat = case media_action(Action) of true -> xml; false -> Format end,
    metadata_reply(200,ErrorFormat,Result,Req);
respond(_, Format, Action, Method, Req) ->
    respond({error,0,<<"ERM music service is unavailable">>},Format,Action,Method,Req).

metadata_reply(Status, Format0, Result, Req) ->
    {Format,Body} = try {Format0,encode(Format0,Result)}
        catch _:_ -> {xml,encode(xml,{error,0,<<"Unable to encode music metadata">>})} end,
    Mime = case Format of
        json -> <<"application/json; charset=utf-8">>;
        xml -> <<"text/xml; charset=utf-8">>
    end,
    cowboy_req:reply(Status,(common_headers())#{<<"content-type">> => Mime},Body,Req).

common_headers() ->
    #{<<"cache-control">> => <<"no-store">>,
      <<"x-content-type-options">> => <<"nosniff">>,
      <<"referrer-policy">> => <<"no-referrer">>}.

send_file(Path, Mime, Method, Req0) ->
    case file:open(Path,[read,binary,raw]) of
        {ok, Fd} ->
            try
                case file:read_file_info(Fd) of
                    {ok,#file_info{type=regular,size=Size}} ->
                        send_open_file(Fd,Size,Mime,Method,Req0);
                    _ -> metadata_reply(200,xml,{error,70,<<"Audio is unavailable">>},Req0)
                end
            after file:close(Fd) end;
        {error,_} -> metadata_reply(200,xml,{error,70,<<"Audio is unavailable">>},Req0)
    end.

send_open_file(Fd, Size, Mime, Method, Req0) ->
    case range(request_range(Req0),Size) of
        {error,_} -> range_error(Size,Req0);
        {ok,Status,Offset,Length} ->
            Headers = media_headers(Status,Offset,Length,Size,Mime),
            %% stream_reply preserves Content-Length on HEAD; reply/4 would
            %% replace it with the size of an empty body in Cowboy 2.x.
            Req = cowboy_req:stream_reply(Status,Headers,Req0),
            case Method of
                <<"HEAD">> -> ok;
                _ ->
                    %% The open descriptor survives cache eviction unlinking.
                    %% An interrupted local file yields a truncated response,
                    %% never a successful short Content-Length or another body.
                    try stream_file(Fd,Offset,Length,Req) catch _:_ -> ok end
            end,
            Req
    end.

stream_file(_, _, 0, Req) -> cowboy_req:stream_body(<<>>,fin,Req);
stream_file(Fd, Offset, Remaining, Req) ->
    N = min(?CHUNK,Remaining),
    case file:pread(Fd,Offset,N) of
        {ok,Bytes} when byte_size(Bytes) =:= N ->
            case Remaining =:= N of
                true -> cowboy_req:stream_body(Bytes,fin,Req);
                false ->
                    ok = cowboy_req:stream_body(Bytes,nofin,Req),
                    stream_file(Fd,Offset+N,Remaining-N,Req)
            end;
        _ -> error(audio_read_interrupted)
    end.

send_bytes(Bytes,Mime,Req) ->
    Size = byte_size(Bytes),
    case range(request_range(Req),Size) of
        {error,_} -> range_error(Size,Req);
        {ok,Status,Offset,Length} ->
            cowboy_req:reply(Status,media_headers(Status,Offset,Length,Size,Mime),
                             binary:part(Bytes,Offset,Length),Req)
    end.

request_range(Req) ->
    %% No validator is advertised for mutable local recordings. A client's
    %% If-Range therefore cannot match and must fall back to a full response.
    case cowboy_req:header(<<"if-range">>,Req) of
        undefined -> cowboy_req:header(<<"range">>,Req);
        _ -> undefined
    end.

media_headers(Status,Offset,Length,Size,Mime) ->
    Headers = (common_headers())#{<<"content-type">> => Mime,
        <<"content-length">> => integer_to_binary(Length),
        <<"accept-ranges">> => <<"bytes">>},
    case Status of
        206 -> Headers#{<<"content-range">> => iolist_to_binary([
            <<"bytes ">>,integer_to_binary(Offset),<<"-">>,integer_to_binary(Offset+Length-1),
            <<"/">>,integer_to_binary(Size)])};
        _ -> Headers
    end.

range_error(Size,Req) ->
    Headers = (common_headers())#{<<"content-range">> =>
        <<"bytes */",(integer_to_binary(Size))/binary>>,<<"accept-ranges">> => <<"bytes">>},
    cowboy_req:reply(416,Headers,<<>>,Req).

%% Byte ranges are evaluated without reading the file. We serve one range;
%% valid multipart ranges are deliberately ignored (RFC 9110 section 14.2).
range(undefined,Size) when is_integer(Size),Size >= 0 -> {ok,200,0,Size};
range(Header,Size) when is_binary(Header),byte_size(Header) =< 4096,
                        is_integer(Size),Size >= 0 ->
    try
        <<"bytes=",Spec/binary>> = string:trim(Header),
        Parts = binary:split(Spec,<<",">>,[global]),
        Parsed = [range_part(string:trim(Part)) || Part <- Parts],
        case Parsed of
            [One] -> byte_range(One,Size);
            [_|_] -> {ok,200,0,Size}
        end
    catch _:_ -> {error,range_not_satisfiable} end;
range(_,_) -> {error,range_not_satisfiable}.

range_part(Part) ->
    case binary:split(Part,<<"-">>,[global]) of
        [<<>>,Suffix] ->
            N = unsigned(Suffix), true = N > 0, {suffix,N};
        [Start,<<>>] -> {open,unsigned(Start)};
        [Start,End] ->
            First = unsigned(Start), Last = unsigned(End),
            true = First =< Last, {closed,First,Last};
        _ -> error(invalid_range)
    end.

unsigned(Bin) when byte_size(Bin)>0,byte_size(Bin)=<20 ->
    true = lists:all(fun(C)->C >= $0 andalso C =< $9 end,binary_to_list(Bin)),
    N = binary_to_integer(Bin),
    true = N =< 16#7fffffffffffffff,
    N.

byte_range({suffix,N},Size) when Size>0 ->
    Length=min(N,Size), {ok,206,Size-Length,Length};
byte_range({open,First},Size) when First<Size -> {ok,206,First,Size-First};
byte_range({closed,First,Last},Size) when First<Size ->
    {ok,206,First,min(Last,Size-1)-First+1};
byte_range(_,_) -> {error,range_not_satisfiable}.

encode(json,Result) -> jsx:encode(#{<<"subsonic-response">> => envelope(Result)});
encode(xml,Result) ->
    Root = (envelope(Result))#{<<"xmlns">> => <<"http://subsonic.org/restapi">>},
    iolist_to_binary([<<"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n">>,
                      xml_element(<<"subsonic-response">>,Root)]).

envelope({ok,Payload}) when is_map(Payload) ->
    maps:merge(Payload,(envelope_base())#{<<"status">> => <<"ok">>});
envelope({error,Code,Message}) ->
    (envelope_base())#{<<"status">> => <<"failed">>,
        <<"error">> => #{<<"code">> => Code,<<"message">> => Message}}.

envelope_base() ->
    #{<<"version">> => <<"1.16.1">>,<<"type">> => <<"ERM">>,
      <<"serverVersion">> => <<"0.1.0">>,<<"openSubsonic">> => true}.

xml_element(Name0,Map) when is_map(Map) ->
    Name=field_name(Name0),
    Pairs=[{field_name(K),V} || {K,V} <- maps:to_list(Map), V=/=undefined,V=/=null],
    {Attrs,Children}=lists:partition(fun({K,V}) ->
        scalar(V) andalso K=/=<<"value">> andalso not scalar_element(Name,K)
    end,Pairs),
    AttributeBytes=[[<<" ">>,K,<<"=\"">>,xml_escape(value(V)),<<"\"">>] || {K,V} <- lists:sort(Attrs)],
    Text=case lists:keyfind(<<"value">>,1,Children) of
        {_,V} -> xml_escape(value(V)); false -> <<>> end,
    Elements=[{K,V} || {K,V} <- Children,K=/=<<"value">>],
    ChildBytes=[xml_child(K,V) || {K,V} <- order_children(Name,Elements)],
    case {Text,lists:all(fun({_K,V})->V=:=[] end,Elements)} of
        {<<>>,true} -> [<<"<">>,Name,AttributeBytes,<<"/>">>];
        _ -> [<<"<">>,Name,AttributeBytes,<<">">>,Text,ChildBytes,<<"</">>,Name,<<">\n">>]
    end;
xml_element(Name0,V) ->
    Name=field_name(Name0),[<<"<">>,Name,<<">">>,xml_escape(value(V)),<<"</">>,Name,<<">\n">>].

xml_child(Name,Values) when is_list(Values) -> [xml_element(Name,V) || V <- Values];
xml_child(Name,Value) -> xml_element(Name,Value).

scalar(V) -> is_binary(V) orelse is_number(V) orelse V=:=true orelse V=:=false.
value(V) when is_binary(V) -> V;
value(V) when is_integer(V) -> integer_to_binary(V);
value(V) when is_float(V) -> float_to_binary(V,[short]);
value(true) -> <<"true">>;
value(false) -> <<"false">>.

field_name(K) when is_atom(K) -> field_name(atom_to_binary(K,utf8));
field_name(<<First,Rest/binary>>=K)
  when (First >= $A andalso First =< $Z) orelse
       (First >= $a andalso First =< $z) orelse First =:= $_ ->
    true=lists:all(fun(C)->(C >= $A andalso C =< $Z) orelse
                          (C >= $a andalso C =< $z) orelse
                          (C >= $0 andalso C =< $9) orelse
                          lists:member(C,"_:-.") end,binary_to_list(Rest)),K.

scalar_element(<<"artistInfo">>,_) -> true;
scalar_element(<<"artistInfo2">>,_) -> true;
scalar_element(<<"albumInfo">>,_) -> true;
scalar_element(<<"albumInfo2">>,_) -> true;
scalar_element(_,_) -> false.

order_children(Name,Pairs) ->
    Order=case Name of
        N when N=:=<<"searchResult2">>;N=:=<<"searchResult3">>;
               N=:=<<"starred">>;N=:=<<"starred2">> ->
            [<<"artist">>,<<"album">>,<<"song">>];
        N when N=:=<<"artistInfo">>;N=:=<<"artistInfo2">> ->
            [<<"biography">>,<<"musicBrainzId">>,<<"lastFmUrl">>,<<"smallImageUrl">>,
             <<"mediumImageUrl">>,<<"largeImageUrl">>,<<"similarArtist">>];
        N when N=:=<<"albumInfo">>;N=:=<<"albumInfo2">> ->
            [<<"notes">>,<<"musicBrainzId">>,<<"lastFmUrl">>,<<"smallImageUrl">>,
             <<"mediumImageUrl">>,<<"largeImageUrl">>];
        _ -> []
    end,
    Priorities=maps:from_list(lists:zip(Order,lists:seq(1,length(Order)))),
    lists:sort(fun({A,_},{B,_})->
        {maps:get(A,Priorities,100),A} =< {maps:get(B,Priorities,100),B}
    end,Pairs).

xml_escape(Binary) -> xml_escape(Binary,[]).
xml_escape(<<>>,Acc) -> lists:reverse(Acc);
xml_escape(<<C/utf8,Rest/binary>>,Acc) ->
    Escaped=case C of
        $& -> <<"&amp;">>; $< -> <<"&lt;">>; $> -> <<"&gt;">>;
        $" -> <<"&quot;">>; $' -> <<"&apos;">>;
        9 -> <<"&#9;">>; 10 -> <<"&#10;">>; 13 -> <<"&#13;">>;
        _ when C>=32,C=<16#D7ff; C>=16#E000,C=<16#FFFD;
               C>=16#10000,C=<16#10FFFF -> <<C/utf8>>;
        _ -> <<16#FFFD/utf8>>
    end,
    xml_escape(Rest,[Escaped|Acc]);
xml_escape(<<_,Rest/binary>>,Acc) -> xml_escape(Rest,[<<16#FFFD/utf8>>|Acc]).
