#!/usr/bin/env escript
%% coding: utf-8
%%! +S 2:2
%% SPDX-License-Identifier: Apache-2.0
-mode(compile).
main([Out,"--json",Source]) ->
    {ok,Data}=file:read_file(Source),
    emit(Out,[#{meta=>getk(R,meta),results=>getk(R,results),audits=>getk(R,audits)} || R<-json:decode(Data)]);
main([Out|Dirs]) when Dirs=/=[] -> emit(Out,[load(D)||D<-Dirs]);
main(_) -> io:put_chars("report.escript OUTPUT_PREFIX WORK_DIR ... or OUTPUT_PREFIX --json RESULTS.json\n"),halt(2).
emit(Out,L) ->
    ok=file:write_file(Out++".json",[json:encode(L),"\n"]),
    ok=file:write_file(Out++".csv",["paths,fixture,engine,phase,term,run,",string:join([atom_to_list(K)||K<-fields()],","),"\n",
            [csv(D)||D<-L]]),
    ok=file:write_file(Out++".html",unicode:characters_to_binary([header(),overview(L),[section(D)||D<-L],footer()])),
    [print(D)||D<-L].
fields()->[wall_ms,user_ms,sys_ms,cpu_pct,max_rss_kib,wave_sum_peak_kib,minflt,majflt,inblock,workers,processes,qps,hits,bytes,resident,pages].
getk(M,K)->maps:get(atom_to_binary(K),M).
read(D,F)->{ok,B}=file:read_file(filename:join(D,F)),json:decode(B).
engines()->["elocate","mlocate","plocate"].
queries()->["rare","miss","medium","renamed","broad"].
readers(<<"physical">>)->engines()++["live"];
readers(_)->engines().
samples("parallel",_)->[1,2,3];
samples("cold",_)->[0,1,2];
samples("warm",_)->[1,2,3];
samples(_,_)->[1].
key(E,P,"",_)->E++"."++P;
key(E,P,Q,I)->string:join([E,P,Q,integer_to_list(I)],".").
load(Base)->
    M=read(Base,"meta.json"),Mode=getk(M,fixture),N=getk(M,paths),
    Specs=[{E,P,"",1}||E<-engines(),P<-["build","refresh"]]++
        [{E,P,Q,I}||E<-readers(Mode),{P,Q}<-lists:append([[{A,B}||A<-["cold","warm"],B<-queries()],[{"parallel","mix"}]]), I<-samples(P,Q)],
    Data=maps:from_list([begin
        K=key(E,P,Q,I),V=read(Base,K), valid(P,Q,V,N),
        {list_to_binary(K),V} end||{E,P,Q,I}<-Specs]),
    Audit=maps:from_list([{list_to_binary(E),begin
        A=read(Base,E++".audit"),N=getk(A,verified),A end}||E<-engines()]),
    #{meta=>M,results=>Data,audits=>Audit}.
valid(_, "", _,_)->ok;
valid(P,Q,V,N)->
    Expected=case Q of "rare"->1;"miss"->0;"medium"->N div 10000;
        "renamed"->1000;"broad"->N div 100;"mix"->1001+N div 10000 end,
    Expected=getk(V,hits),
    Pages=case P of "cold"->0;_->getk(V,pages) end,
    Pages=getk(V,resident),
    W=case P of "parallel"->4;_->1 end,W=getk(V,workers),ok.
csv(#{meta:=M,results:=Data})->
    [begin
        [E,P|Rest]=binary:split(K,<<".">>,[global]),
        [Q,I]=case Rest of []->[<<"">>,<<"1">>];_->Rest end,
        [integer_to_list(getk(M,paths)),",",getk(M,fixture),",",E,",",P,",",Q,",",I,
          [[",",json:encode(getk(V,F))]||F<-fields()],"\n"]
     end||{K,V}<-lists:sort(maps:to_list(Data))].
row(#{results:=Data},E,P,Q)->
    [maps:get(list_to_binary(key(E,P,Q,I)),Data)||I<-samples(P,Q)].
median(L)->lists:nth((length(L)+1) div 2,lists:sort(L)).
med(R,K)->median([getk(V,K)||V<-R]).
cpu(R)->median([getk(V,user_ms)+getk(V,sys_ms)||V<-R]).
rss(R)->lists:max([getk(V,max_rss_kib)||V<-R])/1024.
f(X) when X<10 -> io_lib:format("~.3f",[X*1.0]);
f(X)->io_lib:format("~.2f",[X*1.0]).
label("elocate")->"ECAI snapshot";
label("live")->"ECAI live";
label(S)->S.
name("rare")->"One hit";
name("miss")->"Old name";
name("medium")->"Suffix";
name("renamed")->"New prefix";
name("broad")->"All .erl".
table(Titles,Rows)->["<div class=wrap><table><thead><tr>",[["<th>",T,"</th>"]||T<-Titles],
    "</tr></thead><tbody>",[["<tr>",[["<td>",C,"</td>"]||C<-Cells],"</tr>"]||Cells<-Rows],"</tbody></table></div>"].
section(D=#{meta:=M,audits:=A})->
    N=getk(M,paths),Mode=getk(M,fixture),Readers=readers(Mode),
    Probe=median(getk(maps:get(<<"elocate">>,A),warm_open_ms)),
    ["<section><h2>",integer_to_list(N div 1000000),"M paths <span>",escape(Mode),"</span></h2>",
     "<p>",integer_to_list(N div 10000)," directories · ",integer_to_list(N div 100)," names changed · all three databases checked path by path</p>",
     "<h3>Query latency · ms</h3>",
     table(["Case","Hits","Pages"]++[label(E)||E<-Readers],
        [begin
            Times=[med(row(D,E,P,Q),wall_ms)||E<-Readers],
            [name(Q),integer_to_list(med(row(D,"elocate",P,Q),hits)),P]++
              [case T==lists:min(Times) of true->["<strong>",f(T),"</strong>"];false->f(T) end||T<-Times]
        end||Q<-queries(),P<-["cold","warm"]]),
     "<p>Opening and validating the ECAI index alone took <b>",f(Probe)," ms</b> warm, median of five direct calls. The CLI repeats this work at startup.</p>",
     "<h3>Build and 1% rename refresh</h3>",
     table(["Engine","Phase","Wall s","CPU s","Peak MiB","Index MiB"],
        [begin R=row(D,E,P,""),[label(E),P,f(med(R,wall_ms)/1000),f(cpu(R)/1000),f(rss(R)),f(med(R,bytes)/1048576)] end
         ||E<-engines(),P<-["build","refresh"]]),
     "<h3>Four simultaneous queries · warm</h3>",
     table(["Engine","Wall ms","CPU ms","CPU %","Max child MiB","Queries/s","vs serial"],
        [begin R=row(D,E,"parallel","mix"),
           Serial=lists:sum([med(row(D,E,"warm",Q),wall_ms)||Q<-lists:sublist(queries(),4)]),
           [label(E),f(med(R,wall_ms)),f(cpu(R)),f(med(R,cpu_pct)),f(rss(R)),f(med(R,qps)),[f(Serial/med(R,wall_ms)),"×"]]
         end||E<-Readers]),
     "<details><summary>CPU time, peak memory and major page faults per query</summary>",
     table(["Engine","Query","Pages","CPU ms","Peak MiB","Major faults"],
        [begin R=row(D,E,P,Q),[label(E),name(Q),P,f(cpu(R)),f(rss(R)),integer_to_list(med(R,majflt))] end
          ||Q<-queries(),P<-["cold","warm"],E<-Readers]),
     "</details></section>"].
print(D=#{meta:=M,audits:=A})->
    io:format("~p ~s open ~p ms~n",[getk(M,paths),getk(M,fixture),median(getk(maps:get(<<"elocate">>,A),warm_open_ms))]),
    [begin R=row(D,E,"parallel","mix"),
        io:format("~s [rare miss suffix renamed broad] ~p ~p mixed ~p qps peak ~p MiB~n",[E,
        [med(row(D,E,P,Q),wall_ms)||Q<-queries()],P,med(R,qps),rss(R)])
    end|| E<-readers(getk(M,fixture)),P<-["cold","warm"]].
header()->"<!doctype html><html lang=en><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>
<title>ECAI Locate • Scaling study</title><style>
*{box-sizing:border-box}body{margin:0;color:#193941;background:#f4f6f3;font:16px/1.55 system-ui,sans-serif}
main{max-width:950px;margin:auto;padding:32px 20px 65px}header{border-top:6px solid #087963}
h1,h2{letter-spacing:-.04em;line-height:1.12}h1{font-size:clamp(32px,5vw,52px);margin:15px 0 12px}
h2{font-size:32px}span,h3,header div{color:#166b5a;font-size:14px;text-transform:uppercase;letter-spacing:.07em;font-weight:700}
header div{margin-top:20px}span{vertical-align:middle;background:#d8ece2;padding:5px 10px}p{max-width:85ch}
section{margin-top:36px;border-top:1px solid #9bb5af}strong{color:#006343;background:#d5f4e4;padding:3px 6px}
h3{margin:24px 0 8px}.wrap{overflow:auto}table{width:100%;border-collapse:collapse;background:white;font-size:15px;font-variant-numeric:tabular-nums}
td,th{text-align:right;white-space:nowrap;border-bottom:1px solid #dce4e3;padding:8px 10px}th{color:white;background:#173840}
td:first-child,th:first-child{text-align:left}tr:nth-child(even){background:#edf2f1}details{margin-top:18px}
summary{font-weight:600;cursor:pointer;padding:12px;background:#dfece9}header p{font-size:17px}
@media print{body{background:white}main{max-width:none;padding:0}.wrap{overflow:visible}table{font-size:12px}td,th{padding:4px}section{break-before:page}}
</style><main><header><div>DamageBDD &nbsp; / &nbsp; ECAI Locate &nbsp; / &nbsp; Scale test</div>
<h1>What happens as the index grows?</h1>
<p>Three Linux command-line tools, the same indexed names and a 1% rename workload. Green marks the lowest observed wall time in each row. Lower is better for latency. Higher is better for throughput.</p></header>
<p><b>Physical</b> uses regular files. <b>Generated</b> uses real directories and synthetic directory entries at build time. All searches read the real databases. Only the physical run can check current files. Snapshot and live share a compact ECAI index.</p>
<p>Each cold observation starts with zero resident database pages. Each warm observation starts with all pages resident. Query and burst times are medians of three. Builds and refreshes are single measurements. Treat small differences cautiously.</p>".
footer()->"<section><h2>How to read the results</h2>
<p>Queries use a unique filename, its removed counterpart in another directory, a suffix common to every directory, a newly renamed prefix and the .erl extension. Each concurrent wave launches the first four together. The serial reference sums the four warm medians. Queries/s is burst throughput including process launch and output capture.</p>
<p>Wall time includes launching a process and writing NUL-separated paths to a temporary file. Validation is outside the timer. CPU time adds user and kernel time across children. CPU percentages may exceed 100% with parallel work. Peak memory is the largest individual process RSS, including mapped pages. It excludes the filesystem cache outside the process. Shared pages make adding peaks misleading.</p>
<p>Cold refers to Linux database pages only. Executables, libraries, directory caches and storage hardware remain uncontrolled. The two updatedb tools use private databases and visibility checks disabled. Builds and refreshes are single observations. ECAI regenerates the compact posting file even when only 1% of names change. No file hashing or history storage is included.</p></section></main></html>".

overview(L)->
    #{meta:=M}=hd(L),
    [A,B,C]=getk(M,kernel),
    V=getk(M,versions),
    ["<p>Linux ",io_lib:format("~B.~B.~B",[A,B,C])," · ",integer_to_list(getk(M,cpu)),
     " visible logical CPUs · OTP ",escape(getk(M,otp))," · ",escape(getk(V,mlocate))," · ",escape(getk(V,plocate)),"</p>",
     "<h3>Warm search across sizes</h3>",
     table(["Paths","Case","ECAI ms","mlocate ms","plocate ms","Best time"],
       [begin Values=[{med(row(D,E,"warm",Q),wall_ms),E}||E<-engines()],
              {_,Winner}=lists:min(Values),
              [integer_to_list(getk(maps:get(meta,D),paths)),name(Q)]++
              [f(T)||{T,_}<-Values]++[label(Winner)] end||D<-L,Q<-["rare","broad"]]),
     "<p>One hit returns a unique name. All .erl returns 1% of the tree. The table compares stored names. Expand each section for CPU time, RSS and faults.</p>"].
escape(Bin)->
    [case C of $<->"&lt;";$>->"&gt;";$&->"&amp;";_->C end || C<-unicode:characters_to_list(Bin)].
