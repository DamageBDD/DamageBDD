-module(ecai_receipt_cursor_tests).
-include_lib("eunit/include/eunit.hrl").

-record(state, {nodes=#{}, leases=#{}, seq=0, health_interval_ms=30000,
    health_timeout_ms=5000, failure_threshold=2, last_probe_at=undefined,
    receipt_tab=undefined, receipt_file=undefined, probe_timer=undefined,
    config_revision=0, receipt_counts=#{}, lease_started=#{}, probes=#{}, receipt_cursors=#{}}).
-define(TAB, ecai_cursor_test_dets).

opaque_handles_bind_filters_and_do_not_expose_dets_state_test()->with_store(fun(S0,_)->
    {#{continuation:=Cursor,receipts:=Rows},S1}=page(start,[uncertain,sent],S0),
    ?assertMatch({ecai_receipt_cursor,1,_},Cursor),
    ?assertEqual(nomatch,binary:match(term_to_binary(Cursor),<<"dets_cont">>)),
    ?assertEqual(nomatch,binary:match(term_to_binary(Rows),<<"secret">>)),
    ?assertMatch({reply,{error,invalid_or_expired_receipt_cursor},S1},
        call(Cursor,[completed],S1)),
    {#{receipts:=More},S2}=page(Cursor,[sent,uncertain],S1),
    ?assertEqual(1,length(More)),
    %% A used cursor cannot replay an old continuation under another query.
    ?assertMatch({reply,{error,invalid_or_expired_receipt_cursor},S2},
        call(Cursor,[sent,uncertain],S2))
end).

raw_foreign_dets_cursor_is_rejected_before_any_message_is_sent_test()->with_store(fun(S,_)->
    {_,Raw}=dets:select(?TAB,[{'_',[],['$_']}],1),
    Parent=self(),Trap=spawn(fun Loop()->receive stop->ok;M->Parent!{unexpected_dets_message,M},Loop() end end),
    Foreign=replace_pid(Raw,dets:info(?TAB,owner),Trap),
    try
        ?assertMatch({reply,{error,invalid_or_expired_receipt_cursor},S},call(Raw,[uncertain],S)),
        ?assertMatch({reply,{error,invalid_or_expired_receipt_cursor},S},call(Foreign,[uncertain],S)),
        ?assertMatch({reply,{error,invalid_or_expired_receipt_cursor},S},call({ecai_receipt_cursor,1,make_ref()},[uncertain],S)),
        receive {unexpected_dets_message,M}->error({cursor_dispatched_to_foreign_pid,M}) after 25->ok end
    after Trap!stop end
end).

table_reopen_invalidates_cached_continuation_test()->with_store(fun(S0,File)->
    {#{continuation:=Cursor},S1}=page(start,[uncertain],S0),
    Owner=dets:info(?TAB,owner),ok=dets:close(?TAB),
    {ok,?TAB}=dets:open_file(?TAB,[{file,File},{type,set}]),
    ?assertNotEqual(Owner,dets:info(?TAB,owner)),
    ?assertMatch({reply,{error,invalid_or_expired_receipt_cursor},S1},call(Cursor,[uncertain],S1)),
    {#{receipts:=Rows},_}=page(start,[uncertain],S1),?assertEqual(1,length(Rows)),
    ?assertEqual(6,dets:info(?TAB,size))
end).

abandoned_cursor_cache_is_bounded_test()->with_store(fun(S0,_)->
    {#{continuation:=Old},S1}=page(start,[uncertain],S0),
    S2=lists:foldl(fun(_,S)->{_,Next}=page(start,[uncertain],S),Next end,S1,lists:seq(1,140)),
    ?assertEqual(128,map_size(S2#state.receipt_cursors)),
    ?assertMatch({reply,{error,invalid_or_expired_receipt_cursor},S2},call(Old,[uncertain],S2)),
    ?assertEqual(6,dets:info(?TAB,size))
end).

pool_restart_expires_persisted_handle_without_changing_receipts_test()->
    Root=tmp("ecai-cursor-pool-"),Opts=#{state_root=>Root,nodes=>[]},
    {ok,P0}=ecai_ollama_pool:start_link(Opts),unlink(P0),
    try
        seed(ecai_inference_receipts_dets),
        {ok,#{continuation:=Cursor}}=ecai_ollama_pool:inference_receipts(#{limit=>1,statuses=>[uncertain]}),
        Persisted=binary_to_term(term_to_binary(Cursor)),
        ok=gen_server:stop(P0),
        {ok,P1}=ecai_ollama_pool:start_link(Opts),unlink(P1),
        ?assertEqual({error,invalid_or_expired_receipt_cursor},
            ecai_ollama_pool:inference_receipts(#{limit=>1,statuses=>[uncertain],continuation=>Persisted})),
        ?assertMatch({ok,#{receipts:=[_]}},ecai_ollama_pool:inference_receipts(#{limit=>1,statuses=>[uncertain]})),
        ?assertEqual(#{uncertain=>6},maps:get(statuses,maps:get(inference_receipts,ecai_ollama_pool:status()))),
        ?assertMatch({ok,#{status:=uncertain,attempt:=1}},ecai_ollama_pool:inference_receipt(id(1)))
    after
        case whereis(ecai_ollama_pool) of undefined->ok;P->gen_server:stop(P) end,
        file:del_dir_r(Root)
    end.

upgrade_keeps_previous_state_and_starts_with_no_cursors_test()->
    S=#state{seq=12,receipt_counts=#{uncertain=>6},leases=#{make_ref()=>fixture}},
    Old=list_to_tuple(lists:droplast(tuple_to_list(S))),
    ?assertEqual({ok,S},ecai_ollama_pool:code_change(previous,Old,[])),
    ?assertEqual({ok,S},ecai_ollama_pool:code_change(current,S,[])).

with_store(F)->
    Root=tmp("ecai-cursor-store-"),File=filename:join(Root,"receipts.dets"),
    ok=filelib:ensure_dir(File),{ok,?TAB}=dets:open_file(?TAB,[{file,File},{type,set}]),
    try seed(?TAB),F(#state{receipt_tab=?TAB,receipt_file=File},File)
    after dets:close(?TAB),file:del_dir_r(Root) end.
seed(Tab)->
    [ok=dets:insert(Tab,{{inference_receipt,id(N)},#{request_id=>id(N),status=>uncertain,
        node_id=><<"ollama_pro">>,role=>audit,provider=>ollama,model=><<"fixture">>,attempt=>1,
        uncertain_at=><<"2026-12-10T00:03:00Z">>,prompt=><<"secret prompt">>,value=><<"secret result">>}})
        ||N<-lists:seq(1,6)],ok=dets:sync(Tab).
id(N)->list_to_binary(io_lib:format("~64.16.0b",[N])).
tmp(Prefix)->filename:join("/tmp",Prefix++integer_to_list(erlang:unique_integer([positive]))).
call(Cursor,Statuses,S)->ecai_ollama_pool:handle_call(
    {inference_receipts,#{limit=>1,statuses=>Statuses,continuation=>Cursor}},{self(),make_ref()},S).
page(Cursor,Statuses,S)->{reply,{ok,Page},Next}=call(Cursor,Statuses,S),{Page,Next}.
replace_pid(P,Old,New) when P=:=Old->New;
replace_pid(T,Old,New) when is_tuple(T)->list_to_tuple([replace_pid(X,Old,New)||X<-tuple_to_list(T)]);
replace_pid(L,Old,New) when is_list(L)->[replace_pid(X,Old,New)||X<-L];
replace_pid(V,_,_)->V.
