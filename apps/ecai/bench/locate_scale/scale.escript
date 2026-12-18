#!/usr/bin/env escript
%%! +S 2:2 +A 2
%% SPDX-License-Identifier: Apache-2.0
-mode(compile).
main([Base0, Helper, Size, Mode, Start]) ->
    true=lists:member(Mode,["physical","generated"]),
    true=lists:member(Size,["100000","1000000","10000000","100000000"]),
    true=lists:member(Start,["fresh","resume"]),
    case Start of
        "fresh" -> ok=file:make_dir(Base0),ok=file:change_mode(Base0,8#700);
        "resume" -> true=filelib:is_dir(Base0)
    end,
    {ok,Cwd}=file:get_cwd(),ok=file:set_cwd(Base0),{ok,Base}=file:get_cwd(),ok=file:set_cwd(Cwd),
    Bin=filename:dirname(filename:absname(escript:script_name())),
    Tree=filename:join(Base,"tree"),
    true=lists:all(fun(T)->string:find(Tree,T)=:=nomatch end,tokens()),
    Dirs=integer_to_list(list_to_integer(Size) div 10000),
    Ep=filename:join(Base,"ep"),
    os:putenv("ECAI_LOCATE_HOME",Ep),
    [os:unsetenv(K)||K<-["LD_PRELOAD","LOCATE_PATH","ECAI_LOCATE_TIMEOUT_MS","SCALE_TREE"]],
    os:putenv("LC_ALL","C"),os:putenv("ECAI_LOCATE_REQUIRE_POSTINGS","1"),
    E=filename:absname(Helper),
    #{<<"postings">>:=1}=json:decode(cmd(E,["--native-info"])),
    Conf=#{dirs=>Dirs,base=>Base,bin=>Bin,tree=>Tree,mode=>Mode,
           size=>list_to_integer(Size),elocate=>E,ep=>Ep,
           shim=>case Mode of "generated"->filename:join(Bin,"entries.so");_->"-" end},
    Versions=[{N,hd(binary:split(cmd(N,["--version"]),<<"\n">>))} ||
              N<-["mlocate","plocate","updatedb.mlocate","updatedb.plocate"]],
    [true=binary:match(V,case lists:suffix("mlocate",N) of true-><<"mlocate">>;_-><<"plocate">> end)=/=nomatch ||{N,V}<-Versions],
    Meta=#{versions=>maps:from_list([{list_to_binary(N),V}||{N,V}<-Versions]),
           sha256=>maps:from_list([{list_to_binary(filename:basename(X)),hash(X)}|| X<-[E|[N||{N,_}<-Versions]]]),
           fixture=>list_to_binary(Mode),paths=>list_to_integer(Size),root=>list_to_binary(Tree),
           otp=>list_to_binary(erlang:system_info(otp_release)),cpu=>erlang:system_info(logical_processors_available),
           kernel=>tuple_to_list(os:version())},
    file_meta(Start,filename:join(Base,"meta.json"),Meta),
    case Start of "fresh" -> fixture(Conf,"create"); _ -> ok end,
    Engines=[elocate,mlocate,plocate],
    [build(Conf,N,"build")||N<-Engines],
    %% Timestamp guards in both updatedb implementations exclude very recent directories.
    marker(Conf,"mutated",fun()->timer:sleep(3100),fixture(Conf,"change"),timer:sleep(3100) end),
    [build(Conf,N,"refresh")||N<-Engines],
    Readers=case Mode of "physical" -> Engines++[live];_->Engines end,
    Cases=lists:zip(["rare","miss","medium","renamed","broad"],tokens()),
    [query(Conf,N,Cache,Case,Round,[T])||
        {I,{Case,T}}<-lists:enumerate(Cases),
        {Cache,Round}<-schedule(Case), N<-rotate(Readers,I+Round)],
    [query(Conf,N,"parallel","mix",R,lists:sublist(tokens(),4))||
        R<-[1,2,3], N<-rotate(Readers,R)],
    io:format("Complete ~s~n",[Base]);
main(_) -> io:format("scale.escript NEW_WORK_DIR ELOCATE_ABS 1000000|10000000|100000000 physical|generated fresh|resume~n"),halt(2).
tokens()->["a0001-0042.dat","a0000-0000.erl","-3489.dat","b0000-",".erl"].
schedule(_)->[{"cold",0},{"warm",1},{"warm",2},{"warm",3},{"cold",1},{"cold",2}].
rotate(L,N)->{H,T}=lists:split(N rem length(L),L),T++H.
hash(Name)->{ok,D}=file:read_file(exe(Name)),binary:encode_hex(crypto:hash(sha256,D),lowercase).
file_meta("fresh",P,M)->ok=file:write_file(P,json:encode(M),[exclusive]);
file_meta("resume",P,M)->{ok,B}=file:read_file(P),true=json:decode(B)=:=json:decode(iolist_to_binary(json:encode(M))).
exe(N)->case os:find_executable(N) of false->error({missing,N});P->P end.
cmd(N,Args)->
    P=open_port({spawn_executable,exe(N)},[binary,exit_status,use_stdio,{args,Args}]),
    collect(P,[]).
collect(P,A)->receive
    {P,{data,D}}->collect(P,[D|A]);
    {P,{exit_status,0}}->iolist_to_binary(lists:reverse(A));
    {P,{exit_status,S}}->error({command_failed,S,A})
end.
fixture(#{tree:=Tree,dirs:=D,mode:=M,bin:=B},Op)->
    io:format("Fixture ~s ~s~n",[M,Op]),cmd(filename:join(B,"fixture"),[Tree,D,Op,M]).
marker(#{base:=B},Name,F)->
    P=filename:join(B,Name),
    case filelib:is_regular(P) of true->ok;false->F(),ok=file:write_file(P,<<>>,[exclusive]) end.
db(#{ep:=Ep},N) when N=:=live;N=:=elocate -> filename:join(Ep,"paths.elp");
db(#{base:=B},N) -> filename:join(B,atom_to_list(N)++".db").
build(C=#{elocate:=E,tree:=T,shim:=S},N,Phase)->
    D=db(C,N),
    Args=case {N,Phase} of
        {elocate,"build"}->[E,"--json","--index",T,"--paths-only"];
        {elocate,_}->[E,"--json","--update"];
        _->["updatedb."++atom_to_list(N),"-U",T,"-o",D,"--prunepaths=","--prunefs=",
            "--prunenames=","--prune-bind-mounts=no","-l","0"]
    end,
    measure(C,N,Phase,Phase,S,Args,[]).
query(C=#{elocate:=E},N,Cache,Case,R,Tokens)->
    Args=case N of
        elocate->[E,"--snapshot","--limit=1000000","-0","--"];
        live->[E,"--limit=1000000","-0","--"];
        _->[atom_to_list(N),"-0","-d",db(C,N),"--"]
    end,
    measure(C,N,Cache,string:join([Cache,Case,integer_to_list(R)],"."),"-",Args,Tokens).
measure(C=#{dirs:=Dirs,base:=B,tree:=Tree,bin:=Bin},N,Phase,Id,Shim,Args,Tokens)->
    Name=atom_to_list(N)++"."++Id,
    P=filename:join(B,Name),
    case file:read_file(P) of
        {ok,Data}->#{<<"wall_ms">>:=_}=json:decode(Data);
        {error,enoent}->
            io:format("~s ",[Name]),
            Data=cmd(filename:join(Bin,"measure"),[Phase,db(C,N),Dirs,Tree,"1",Shim]++Args++["@"]++Tokens),
            #{<<"wall_ms">>:=Ms}=json:decode(Data),
            ok=file:write_file(P,Data,[exclusive]),io:format("~.2f ms~n",[Ms])
    end.
