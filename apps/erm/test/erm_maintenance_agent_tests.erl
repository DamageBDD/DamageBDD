-module(erm_maintenance_agent_tests).
-include_lib("eunit/include/eunit.hrl").

id(C) -> binary:copy(<<C>>,64).
request(Package, N) -> #{action=>deploy, request_id=>id(N), workflow_id=><<"workflow-1">>,
    grant_id=><<"owner-local">>,grant_revision=>1,package_id=>Package,artifact_name=><<"damage.tar.gz">>}.

request_and_authentication_test() ->
    R=request(id($a),$1), ?assertEqual(ok,erm_maintenance_agent:validate_request(R)),
    ?assertMatch({error,_},erm_maintenance_agent:validate_request(R#{command=><<"anything">>})),
    ?assertMatch({error,_},erm_maintenance_agent:validate_request(R#{artifact_name=><<"../escape">>})),
    Key=crypto:strong_rand_bytes(32), Payload=term_to_binary(R,[deterministic]),
    E=#{payload=>Payload,mac=>crypto:mac(hmac,sha256,Key,Payload)},
    ?assertMatch({ok,R,_},erm_maintenance_agent:authenticate(E,Key)),
    ?assertMatch({error,_},erm_maintenance_agent:authenticate(E,crypto:strong_rand_bytes(32))),
    Compressed=term_to_binary(R,[compressed]),
    ?assertMatch({error,_},erm_maintenance_agent:authenticate(
      #{payload=>Compressed,mac=>crypto:mac(hmac,sha256,Key,Compressed)},Key)).

archive_escape_and_link_test() ->
    Entry=fun(Name,Type)->{Name,Type,1,0,8#644,0,0} end,
    ?assertEqual(ok,erm_maintenance_agent:validate_entries([Entry("bin/damage",regular)],100,10)),
    ?assertEqual(ok,erm_maintenance_agent:validate_entries([
       {"./",directory,0,0,8#755,0,0},Entry("./bin/damage",regular)],100,10)),
    lists:foreach(fun(E)->?assertMatch({error,_},erm_maintenance_agent:validate_entries([E],100,10)) end,
       [Entry("../escape",regular),Entry("/root/escape",regular),Entry("bin/../escape",regular),
        Entry("evil",symlink),Entry("evil",link),Entry("evil",fifo),Entry("evil",char)]),
    ?assertMatch({error,_},erm_maintenance_agent:validate_entries([
       Entry("bin/file",regular),Entry("./bin/file",regular)],100,10)),
    ?assertMatch({error,_},erm_maintenance_agent:validate_entries([{"suid",regular,1,0,8#4755,0,0}],100,10)),
    ?assertMatch({error,_},erm_maintenance_agent:validate_entries([Entry("large",regular)],0,10)).

activation_rollback_restart_test_() -> {timeout,45,fun activation_rollback_restart/0}.
activation_rollback_restart() ->
    Root=filename:join("/tmp","erm-maintenance-test-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Root),
    {Listener,Server,Port}=http_server(filename:join(Root,"current")),
    try
        {C,Priv}=config(Root,Port),
        {ok,Agent}=erm_maintenance_agent:start_link(C), unlink(Agent),
        Good=package(Root,Priv,$a,$a),
        First=request(Good,$1),
        ?assertMatch({ok,_},erm_maintenance_agent:submit(First,maps:get(key_file,C),maps:get(inbox,C))),
        ?assertMatch(#{status:=healthy,release_id:=Good},await(First,C)),
        {ok,Link}=file:read_link(filename:join(Root,"current")),
        ?assertEqual(filename:join([Root,"releases",binary_to_list(Good)]),Link),
        Bad=package(Root,Priv,$b,$e),
        Second=request(Bad,$2),
        {ok,_}=erm_maintenance_agent:submit(Second,maps:get(key_file,C),maps:get(inbox,C)),
        ?assertMatch(#{status:=rolled_back,release_id:=Good},await(Second,C)),
        ?assertEqual(Good,maps:get(active,erm_maintenance_agent:status())),
        ?assert(maps:is_key(Bad,maps:get(quarantine,erm_maintenance_agent:status()))),
        %% A replay retrieves the durable outcome and does not reactivate the failed tree.
        {ok,_}=erm_maintenance_agent:submit(Second,maps:get(key_file,C),maps:get(inbox,C)),
        ?assertMatch(#{status:=rolled_back},await(Second,C)),
        gen_server:stop(Agent),
        {ok,Restarted}=erm_maintenance_agent:start_link(C),unlink(Restarted),
        ?assertEqual(Good,maps:get(active,erm_maintenance_agent:status())),
        ThirdId=package(Root,Priv,$c,$c), Third=request(ThirdId,$3),
        {ok,_}=erm_maintenance_agent:submit(Third,maps:get(key_file,C),maps:get(inbox,C)),
        ?assertMatch(#{status:=healthy},await(Third,C)),
        Back=(request(Good,$4))#{action=>rollback},
        {ok,_}=erm_maintenance_agent:submit(Back,maps:get(key_file,C),maps:get(inbox,C)),
        ?assertMatch(#{status:=healthy,release_id:=Good},await(Back,C)),
        %% Protected authorization revocation applies to the next action.
        ok=file:write_file(maps:get(authorization_file,C),term_to_binary(#{enabled=>false})),
        Revoked=request(ThirdId,$5),
        {ok,_}=erm_maintenance_agent:submit(Revoked,maps:get(key_file,C),maps:get(inbox,C)),
        ?assertMatch(#{status:=rejected,reason:=maintenance_not_authorized},await(Revoked,C)),
        gen_server:stop(Restarted),
        %% An altered state snapshot cannot hide behind the unchanged event chain.
        File=filename:join([Root,"state","maintenance.dets"]),
        {ok,T}=dets:open_file(maintenance_corruption_test,[{file,File}]),
        [{checkpoint,D}]=dets:lookup(T,checkpoint),
        ok=dets:insert(T,{checkpoint,D#{active=>Bad}}),ok=dets:sync(T),ok=dets:close(T),
        Old=process_flag(trap_exit,true),
        ?assertMatch({error,_},erm_maintenance_agent:start_link(C)),
        receive {'EXIT',_,_}->ok after 50->ok end,
        process_flag(trap_exit,Old)
    after
        case whereis(erm_maintenance_agent) of undefined->ok; Pid->catch gen_server:stop(Pid) end,
        exit(Server,kill),gen_tcp:close(Listener),
        make_writable(Root),file:del_dir_r(Root)
    end.

config(Root,Port) ->
    Dirs=["state","releases","cache","incoming","inbox","outbox"],
    lists:foreach(fun(D)->ok=file:make_dir(filename:join(Root,D)) end,Dirs),
    KeyFile=filename:join(Root,"request.key"),ok=file:write_file(KeyFile,crypto:strong_rand_bytes(32)),
    ok=file:change_mode(KeyFile,8#600), Auth=filename:join(Root,"authorization.term"),
    ok=file:write_file(Auth,term_to_binary(#{enabled=>true,grant_id=><<"owner-local">>,grant_revision=>1,
      expires_at_ms=>erlang:system_time(millisecond)+600000})),
    {Pub,Priv}=crypto:generate_key(eddsa,ed25519),
    Runtime=#{os=><<"linux">>,arch=><<"x86_64">>,otp=><<"28">>,nif_abi=><<"2.17">>,data_schema=>1,config_schema=>1},
    C=#{enabled=>true,state_root=>filename:join(Root,"state"),release_root=>filename:join(Root,"releases"),
        cache_root=>filename:join(Root,"cache"),incoming_root=>filename:join(Root,"incoming"),
        inbox=>filename:join(Root,"inbox"),outbox=>filename:join(Root,"outbox"),
        selector=>filename:join(Root,"current"),key_file=>KeyFile,authorization_file=>Auth,
        systemctl=>"/usr/bin/true",service=><<"damage-test.service">>,trusted_keys=>#{<<"owner-release-key">>=>Pub},
        runtime=>Runtime,allow_initial_install=>true,poll_ms=>20,health_timeout_ms=>250,monitor_window_ms=>0,
        health_checks=>[#{kind=>version,url=>iolist_to_binary(["http://127.0.0.1:",integer_to_list(Port),"/version"])}]},
    {C,Priv}.
package(Root,Priv,ManifestCommit,FileCommit) ->
    Temp=filename:join(Root,"package-"++[ManifestCommit]),ok=file:make_dir(Temp),
    File=filename:join(Temp,"damage.tar.gz"),
    ok=erl_tar:create(File,[{"COMMIT",binary:copy(<<FileCommit>>,40)}, {"bin/damage",<<"fixture bytes">>}],[compressed]),
    {ok,D}=ecai_release_package:digest_file(File), M0=ecai_release_package:example(),
    [A]=maps:get(artifacts,M0),Source=maps:get(source,M0),
    ManualFile=filename:join(Temp,"release-manual.txt"),
    ok=file:write_file(ManualFile,<<"fixture release manual">>),
    {ok,#{sha256:=ManualHash}}=ecai_release_package:digest_file(ManualFile),
    M=M0#{version=><<ManifestCommit>>,source=>Source#{commit=>binary:copy(<<ManifestCommit>>,40)},
          artifacts=>[maps:merge(A,D)], manual=>#{uri=><<"local:release-manual.txt">>,sha256=>ManualHash}},
    {ok,E}=ecai_release_package:create(M),{ok,S}=ecai_release_package:sign(E,<<"owner-release-key">>,Priv),
    {ok,Json}=ecai_release_package:export(S),ok=file:write_file(filename:join(Temp,"release.json"),Json),
    Id=maps:get(release_id,S),ok=file:rename(Temp,filename:join([Root,"incoming",binary_to_list(Id)])),Id.
await(R,C) -> await(R,C,500).
await(_,_,0) -> erlang:error(receipt_timeout);
await(R,C,N) ->
    case erm_maintenance_agent:result(maps:get(request_id,R),maps:get(outbox,C),maps:get(key_file,C)) of
        {ok,Receipt}->Receipt;
        pending->timer:sleep(20),await(R,C,N-1);
        Other->erlang:error({unexpected_receipt,Other})
    end.
http_server(Selector) ->
    {ok,L}=gen_tcp:listen(0,[binary,{active,false},{reuseaddr,true},{ip,{127,0,0,1}}]),
    {ok,{_,Port}}=inet:sockname(L),P=spawn(fun()->http_loop(L,Selector) end),{L,P,Port}.
http_loop(L,Selector) ->
    case gen_tcp:accept(L) of
        {ok,S}->
            _=gen_tcp:recv(S,0,3000),
            Commit=case file:read_file(filename:join(Selector,"COMMIT")) of {ok,B}->B;_-><<"none">> end,
            Body=jsx:encode(#{<<"commit_hash">>=>Commit}),
            _=gen_tcp:send(S,["HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ",
                             integer_to_list(byte_size(Body)),"\r\nConnection: close\r\n\r\n",Body]),
            gen_tcp:close(S),http_loop(L,Selector);
        _->ok
    end.
make_writable(Dir) ->
    _=file:change_mode(Dir,8#755),
    case file:list_dir(Dir) of
        {ok,Ns}->lists:foreach(fun(N)->P=filename:join(Dir,N),case file:read_link_info(P) of
            {ok,Info} when element(3,Info)=:=directory->make_writable(P);
            _->ok end end,Ns);
        _->ok
    end.

interrupted_activation_restores_previous_test_() -> {timeout,30,fun() ->
    Root=filename:join("/tmp","erm-maintenance-interrupt-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Root),{Listener,Server,Port}=http_server(filename:join(Root,"current")),
    try
        {C0,Priv}=config(Root,Port),C=C0#{health_timeout_ms=>5000},
        {ok,Agent}=erm_maintenance_agent:start_link(C),unlink(Agent),
        Good=package(Root,Priv,$a,$a),First=request(Good,$1),
        {ok,_}=erm_maintenance_agent:submit(First,maps:get(key_file,C),maps:get(inbox,C)),
        ?assertMatch(#{status:=healthy},await(First,C)),
        Bad=package(Root,Priv,$b,$e),Second=request(Bad,$2),
        {ok,_}=erm_maintenance_agent:submit(Second,maps:get(key_file,C),maps:get(inbox,C)),
        ok=await_phase(starting,200),
        %% Stop the executor while the candidate is awaiting its health gate.
        gen_server:stop(Agent),
        {ok,New}=erm_maintenance_agent:start_link(C),unlink(New),
        ?assertMatch(#{status:=rolled_back,release_id:=Good},await(Second,C)),
        ?assertEqual(Good,maps:get(active,erm_maintenance_agent:status())),
        gen_server:stop(New),
        %% Outcome persistence precedes publication; missing outbox is regenerated.
        ReceiptFile=filename:join(maps:get(outbox,C),binary_to_list(maps:get(request_id,Second))++".receipt"),
        ok=file:delete(ReceiptFile),
        {ok,Again}=erm_maintenance_agent:start_link(C),unlink(Again),
        ?assertMatch(#{status:=rolled_back},await(Second,C)),
        gen_server:stop(Again)
    after
        case whereis(erm_maintenance_agent) of undefined->ok; Pid->catch gen_server:stop(Pid) end,
        exit(Server,kill),gen_tcp:close(Listener),make_writable(Root),file:del_dir_r(Root)
    end
end}.
await_phase(_,0) -> erlang:error(phase_timeout);
await_phase(Phase,N) ->
    case maps:get(intent,erm_maintenance_agent:status()) of
        #{phase:=Phase}->ok;
        _->timer:sleep(10),await_phase(Phase,N-1)
    end.

queued_and_persisted_revocation_test_() -> {timeout,30,fun() ->
    Root=filename:join("/tmp","erm-maintenance-revoke-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Root),{Listener,Server,Port}=http_server(filename:join(Root,"current")),
    try
        {C,Priv}=config(Root,Port),Good=package(Root,Priv,$a,$a),First=request(Good,$1),
        Key=maps:get(key_file,C),Inbox=maps:get(inbox,C),Outbox=maps:get(outbox,C),
        %% The deploy is queued before revocation; revocations take admission priority.
        {ok,_}=erm_maintenance_agent:submit(First,Key,Inbox),
        {ok,submitted}=erm_maintenance_agent:revoke(<<"owner-local">>,1,Key,Inbox),
        {ok,Agent}=erm_maintenance_agent:start_link(C),unlink(Agent),
        ?assertMatch(#{status:=rejected,reason:=grant_revoked},await(First,C)),
        ?assertMatch({ok,#{grant_revision:=1,status:=revoked}},
           erm_maintenance_agent:revocation_result(<<"owner-local">>,Outbox,Key)),
        gen_server:stop(Agent),
        {ok,Again}=erm_maintenance_agent:start_link(C),unlink(Again),
        Second=request(Good,$2),{ok,_}=erm_maintenance_agent:submit(Second,Key,Inbox),
        ?assertMatch(#{status:=rejected,reason:=grant_revoked},await(Second,C)),
        {ok,submitted}=erm_maintenance_agent:revoke(<<"owner-local">>,2,Key,Inbox),
        ok=await_revocation(2,C,100),
        {ok,submitted}=erm_maintenance_agent:revoke(<<"owner-local">>,1,Key,Inbox),
        timer:sleep(60),
        ?assertMatch({ok,#{grant_revision:=2}},erm_maintenance_agent:revocation_result(<<"owner-local">>,Outbox,Key)),
        %% Increasing authority still needs a protected owner authorization file.
        ok=file:write_file(maps:get(authorization_file,C),term_to_binary(#{enabled=>true,grant_id=><<"owner-local">>,
             grant_revision=>3,expires_at_ms=>erlang:system_time(millisecond)+600000})),
        Third=(request(Good,$3))#{grant_revision=>3},{ok,_}=erm_maintenance_agent:submit(Third,Key,Inbox),
        ?assertMatch(#{status:=healthy},await(Third,C)),
        gen_server:stop(Again)
    after
        case whereis(erm_maintenance_agent) of undefined->ok; Pid->catch gen_server:stop(Pid) end,
        exit(Server,kill),gen_tcp:close(Listener),make_writable(Root),file:del_dir_r(Root)
    end
end}.
await_revocation(_,_,0) -> erlang:error(revocation_timeout);
await_revocation(Rev,C,N) ->
    case erm_maintenance_agent:revocation_result(<<"owner-local">>,maps:get(outbox,C),maps:get(key_file,C)) of
        {ok,#{grant_revision:=Rev}}->ok;
        _->timer:sleep(20),await_revocation(Rev,C,N-1)
    end.
