%% Account-owned inference connectors. Node configuration is never copied here.
%% The settings store contains only owner-scoped vault references, never keys.
-module(ecai_account_compute).
-behaviour(gen_server).
-export([start_link/0, start_link/1, snapshot/1, update/2, checkout/1, release/1, probe/3, models/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2,
         code_change/3, format_status/1]).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).
snapshot(Owner) -> gen_server:call(?MODULE, {snapshot, Owner}).
update(Owner, Body) -> gen_server:call(?MODULE, {update, Owner, Body}, 30000).
checkout(Owner) -> gen_server:call(?MODULE, {checkout, Owner}, 30000).
release(Lease) -> gen_server:call(?MODULE, {release, Lease}).
%% Discovery only. No generation, billing or change to the selected route.
probe(Owner, Id, Revision) ->
    gen_server:call(?MODULE, {probe, Owner, Id, Revision}, 15000).
%% Discover a draft connector with an optional transient key. Nothing is saved.
models(Owner, Body) ->
    gen_server:call(?MODULE, {models, Owner, Body}, 15000).

init(Opts) ->
    process_flag(sensitive, true),
    Path = maps:get(path, Opts, application:get_env(ecai, account_compute_path,
        filename:join(ecai_paths:index_state_dir(), "account_compute.dets"))),
    ok = ecai_paths:ensure_parent(Path),
    case dets:open_file(ecai_account_compute_dets,
            [{file, ecai_paths:normalize(Path)}, {type, set}, {auto_save, 1000}]) of
        {ok, Tab} ->
            ok = file:change_mode(ecai_paths:normalize(Path), 8#600),
            {ok, #{table => Tab, vault => maps:get(vault_module, Opts, secrets), leases => #{},
                   probe_client => maps:get(probe_client_module, Opts, ecai_ollama_client),
                   probes => #{}, last_probes => #{}}};
        {error, Why} -> {stop, {account_compute_store_failed, Why}}
    end.

handle_call({snapshot, Owner}, _From, S) ->
    {reply, safe(fun() -> owner(Owner), {ok, public(account(S, Owner))} end), S};
handle_call({update, Owner, Body}, _From, S) ->
    Result = safe(fun() ->
        owner(Owner), Old = account(S, Owner),
        Config = validate(Body, Old),
        Stored = store_keys(Owner, Config, Old, maps:get(vault, S)),
        New = Stored#{<<"revision">> := maps:get(<<"revision">>, Old) + 1},
        Tab = maps:get(table, S),
        need(dets:insert(Tab, {Owner, New}) =:= ok, settings_store_unavailable),
        case dets:sync(Tab) of
            ok -> {ok, public(New)};
            _ -> dets:insert(Tab, {Owner, Old}), throw(settings_store_unavailable)
        end
    end),
    {reply, Result, S};
handle_call({probe, Owner, Id, Revision}, From, S) ->
    case safe(fun() -> prepare_probe(Owner, Id, Revision, S) end) of
        {ok, Opts, Model} -> start_probe(Owner, Id, Revision, Opts, Model, saved, From, S);
        Error -> {reply, Error, S}
    end;
handle_call({models, Owner, Body}, From, S) ->
    case safe(fun() -> prepare_models(Owner, Body, S) end) of
        {ok, Id, Revision, Opts, Guard} ->
            start_probe(Owner, Id, Revision, Opts, undefined, Guard, From, S);
        Error -> {reply, Error, S}
    end;
handle_call({checkout, Owner}, {Pid, _}, S) ->
    case safe(fun() -> checkout_options(Owner, S) end) of
        {ok, node} -> {reply, {ok, node}, S};
        {ok, Opts, Meta} ->
            Leases = maps:get(leases, S),
            Count = inflight(Owner, S),
            Cap = capacity(),
            case Count < Cap of
                true ->
                    Ref = make_ref(), Monitor = monitor(process, Pid),
                    Lease = #{owner => Owner, pid => Pid, monitor => Monitor},
                    {reply, {ok, Ref, Opts, Meta}, S#{leases := Leases#{Ref => Lease}}};
                false -> {reply, {error, account_compute_busy}, S}
            end;
        Error -> {reply, Error, S}
    end;
handle_call({release, Ref}, {Pid, _}, S) ->
    Leases = maps:get(leases, S),
    case maps:find(Ref, Leases) of
        {ok, #{pid := Pid, monitor := M}} ->
            demonitor(M, [flush]),
            {reply, ok, S#{leases := maps:remove(Ref, Leases)}};
        error -> {reply, ok, S};
        _ -> {reply, {error, lease_not_owned}, S}
    end;
handle_call(_, _, S) -> {reply, {error, unsupported_operation}, S}.
handle_cast(_, S) -> {noreply, S}.
handle_info({probe_result, Ref, Result}, S) -> finish_probe(Ref, Result, S);
handle_info({probe_timeout, Ref}, S) -> finish_probe(Ref, {error, connection_timeout}, S);
handle_info({'DOWN', M, process, _, _}, S) ->
    S1 = S#{leases := maps:filter(fun(_, L) -> maps:get(monitor, L) =/= M end,
                                  maps:get(leases, S))},
    case [{Ref, P} || {Ref, P} <- maps:to_list(maps:get(probes, S1)),
                     maps:get(caller_monitor, P) =:= M orelse maps:get(monitor, P) =:= M] of
        [{Ref, #{caller_monitor := M}}] ->
            {_, S2} = take_probe(Ref, S1), {noreply, S2};
        [{Ref, _}] -> finish_probe(Ref, {error, connection_test_failed}, S1);
        [] -> {noreply, S1}
    end;
handle_info(_, S) -> {noreply, S}.
terminate(_, S) ->
    maps:foreach(fun(_, P) -> exit(maps:get(pid, P), kill) end, maps:get(probes, S)),
    dets:close(maps:get(table, S)), ok.
code_change(_, S, _) ->
    {ok, maps:merge(#{probe_client => ecai_ollama_client, probes => #{}, last_probes => #{}}, S)}.
format_status(Status) -> maps:map(fun
    (state, _) -> redacted; (message, _) -> redacted; (reason, _) -> redacted;
    (log, _) -> []; (_, V) -> V end, Status).

safe(Fun) ->
    try Fun() catch throw:Why when is_atom(Why) -> {error, Why};
                   _:_ -> {error, account_compute_unavailable} end.
owner(O) -> need(is_binary(O) andalso byte_size(O) > 0 andalso byte_size(O) =< 256
    andalso not lists:member(O, [<<"anonymous">>, <<"authenticated">>, <<"guest">>]), authenticated_account_required).
account(S, Owner) ->
    case dets:lookup(maps:get(table, S), Owner) of
        [] -> #{<<"revision">> => 0, <<"mode">> => <<"node">>,
                <<"selected_connector">> => <<>>, <<"connectors">> => []};
        [{Owner, A}] -> A
    end.
public(A) -> A#{<<"connectors">> := [
    (maps:remove(credential_ref, C))#{<<"has_credential">> => maps:is_key(credential_ref, C)}
    || C <- maps:get(<<"connectors">>, A)]}.

validate(Body, Old) ->
    need(is_map(Body), invalid_compute_settings),
    exact(Body, [<<"revision">>, <<"mode">>, <<"selected_connector">>, <<"connectors">>]),
    need(maps:get(<<"revision">>, Body) =:= maps:get(<<"revision">>, Old), stale_revision),
    Mode = maps:get(<<"mode">>, Body),
    need(lists:member(Mode, [<<"node">>, <<"account">>]), invalid_compute_mode),
    Cs = maps:get(<<"connectors">>, Body),
    need(is_list(Cs) andalso length(Cs) =< 16, invalid_connectors),
    Valid = [connector(C) || C <- Cs],
    Ids = [maps:get(<<"id">>, C) || C <- Valid],
    need(length(lists:usort(Ids)) =:= length(Ids), duplicate_connector_id),
    Selected = maps:get(<<"selected_connector">>, Body),
    need(is_binary(Selected) andalso (Selected =:= <<>> orelse lists:member(Selected, Ids)),
         invalid_selected_connector),
    case Mode of
        <<"node">> -> ok;
        <<"account">> ->
            need(lists:any(fun(C) -> maps:get(<<"id">>, C) =:= Selected andalso
                maps:get(<<"enabled">>, C) end, Valid), selected_connector_unavailable)
    end,
    Body#{<<"connectors">> := Valid}.

connector(C) ->
    need(is_map(C), invalid_connector),
    Required = [<<"id">>, <<"provider">>, <<"model">>, <<"enabled">>],
    Allowed = Required ++ [<<"host">>, <<"port">>, <<"transport">>, <<"api_key">>,
                            <<"max_output_tokens">>, <<"has_credential">>],
    need(lists:all(fun(K) -> maps:is_key(K, C) end, Required) andalso
         lists:all(fun(K) -> lists:member(K, Allowed) end, maps:keys(C)), unexpected_connector_fields),
    Id = maps:get(<<"id">>, C), text(Id, 64),
    need(re:run(Id, <<"^[A-Za-z0-9_-]+$">>, [{capture, none}]) =:= match, invalid_connector_id),
    Provider = maps:get(<<"provider">>, C), P = provider(Provider),
    Model = maps:get(<<"model">>, C), text(Model, 256),
    Enabled = maps:get(<<"enabled">>, C),
    need(is_boolean(Enabled), invalid_connector_enabled),
    Host = maps:get(<<"host">>, C, default_host(P)), text(Host, 253),
    Port = maps:get(<<"port">>, C, 443),
    Transport = maps:get(<<"transport">>, C, <<"tls">>),
    need(is_integer(Port) andalso Port >= 1 andalso Port =< 65535, invalid_connector_port),
    need(lists:member(Transport, [<<"tls">>, <<"tcp">>]), invalid_connector_transport),
    NeedKey = endpoint(P, Host, Port, Transport),
    MaxTokens = maps:get(<<"max_output_tokens">>, C, 4096),
    need(is_integer(MaxTokens) andalso MaxTokens >= 1 andalso MaxTokens =< 32768,
         invalid_output_token_limit),
    Key = maps:get(<<"api_key">>, C, <<>>),
    need(is_binary(Key), invalid_api_key),
    case Key of <<>> -> ok; _ -> text(Key, 8192), need(byte_size(Key) >= 10, invalid_api_key) end,
    (maps:without([<<"has_credential">>], C))#{<<"host">> => Host, <<"port">> => Port,
        <<"transport">> => Transport, <<"max_output_tokens">> => MaxTokens,
        <<"api_key">> => Key, needs_key => NeedKey}.

provider(<<"openai">>) -> openai;
provider(<<"anthropic">>) -> anthropic;
provider(<<"gemini">>) -> gemini;
provider(<<"ollama">>) -> ollama;
provider(_) -> throw(unsupported_compute_provider).
default_host(openai) -> <<"api.openai.com">>;
default_host(anthropic) -> <<"api.anthropic.com">>;
default_host(gemini) -> <<"generativelanguage.googleapis.com">>;
default_host(ollama) -> <<"ollama.com">>.
endpoint(openai, <<"api.openai.com">>, 443, <<"tls">>) -> true;
endpoint(anthropic, <<"api.anthropic.com">>, 443, <<"tls">>) -> true;
endpoint(gemini, <<"generativelanguage.googleapis.com">>, 443, <<"tls">>) -> true;
endpoint(ollama, <<"ollama.com">>, 443, <<"tls">>) -> true;
endpoint(ollama, Host, Port, Transport) ->
    Allowed = application:get_env(ecai, account_compute_ollama_endpoints, []),
    Matching = [E || E <- Allowed, is_map(E), maps:get(host, E, undefined) =:= Host,
        maps:get(port, E, undefined) =:= Port,
        maps:get(transport, E, undefined) =:= transport(Transport)],
    case Matching of
        [E | _] -> maps:get(requires_key, E, true) =/= false;
        [] -> throw(account_endpoint_not_allowed)
    end;
endpoint(_, _, _, _) -> throw(account_endpoint_not_allowed).
transport(<<"tls">>) -> tls;
transport(<<"tcp">>) -> tcp.

store_keys(Owner, Config, Old, Vault) ->
    OldCs = maps:get(<<"connectors">>, Old),
    Cs = [begin
        Previous = case [P || P <- OldCs, maps:get(<<"id">>, P) =:= maps:get(<<"id">>, C)] of
            [P] -> P; [] -> #{} end,
        Key = maps:get(<<"api_key">>, C),
        Clean = maps:without([<<"api_key">>, needs_key], C),
        WithKey = case Key of
            <<>> ->
                case maps:find(credential_ref, Previous) of
                    {ok, Ref} ->
                        Fields = [<<"id">>, <<"provider">>, <<"host">>, <<"port">>, <<"transport">>],
                        need(maps:with(Fields, C) =:= maps:with(Fields, Previous),
                             credential_destination_changed),
                        Clean#{credential_ref => Ref};
                    error -> Clean
                end;
            _ ->
                Ref = <<"ecai-account-compute/", (binary:encode_hex(crypto:strong_rand_bytes(16)))/binary>>,
                need(Vault:encrypt_store({agent, Owner, <<"compute">>}, Ref, Key) =:= ok,
                     credential_store_unavailable),
                need(Vault:sync() =:= ok, credential_store_unavailable),
                Clean#{credential_ref => Ref}
        end,
        need(not maps:get(<<"enabled">>, C) orelse not maps:get(needs_key, C) orelse
             maps:is_key(credential_ref, WithKey), credential_required),
        WithKey
    end || C <- maps:get(<<"connectors">>, Config)],
    Config#{<<"connectors">> := Cs}.

checkout_options(Owner, S) ->
    owner(Owner), A = account(S, Owner),
    case maps:get(<<"mode">>, A) of
        <<"node">> -> {ok, node};
        <<"account">> ->
            Selected = maps:get(<<"selected_connector">>, A),
            Matches = [C || C <- maps:get(<<"connectors">>, A),
                           maps:get(<<"id">>, C) =:= Selected, maps:get(<<"enabled">>, C)],
            need(length(Matches) =:= 1, selected_connector_unavailable),
            [C] = Matches,
            {Opts, Model} = connection_options(Owner, C, S),
            P = maps:get(provider, Opts),
            {ok, Opts, #{scope => account, connector_id => Selected, provider => P,
                        model => Model, revision => maps:get(<<"revision">>, A)}}
    end.

connection_options(Owner, C, S) ->
            P = provider(maps:get(<<"provider">>, C)),
            NeedKey = endpoint(P, maps:get(<<"host">>, C), maps:get(<<"port">>, C),
                               maps:get(<<"transport">>, C)),
            Auth = saved_auth(Owner, C, NeedKey, S),
            Model = maps:get(<<"model">>, C),
            Opts = #{provider => P, host => binary_to_list(maps:get(<<"host">>, C)),
                port => maps:get(<<"port">>, C), transport => transport(maps:get(<<"transport">>, C)),
                proxy => direct, auth => Auth, model => Model, store => false,
                max_output_tokens => maps:get(<<"max_output_tokens">>, C),
                timeout => 180000, connect_timeout => 5000,
                max_response_bytes => 8388608, response_decode => json_binary},
            {Opts, Model}.

saved_auth(Owner, C, NeedKey, S) ->
    Vault = maps:get(vault, S),
    case maps:find(credential_ref, C) of
        error -> need(not NeedKey, credential_required), none;
        {ok, Ref} ->
            case Vault:retrieve_decrypt({agent, Owner, <<"compute">>}, Ref) of
                {ok, Key} when is_binary(Key), byte_size(Key) >= 10 ->
                    #{type => bearer, token => Key};
                _ -> throw(account_credential_unavailable)
            end
    end.

capacity() ->
    case application:get_env(ecai, account_compute_max_inflight, 4) of
        N when is_integer(N), N > 0, N =< 64 -> N; _ -> 4
    end.
inflight(Owner, S) ->
    length([ok || {_, #{owner := O}} <- maps:to_list(maps:get(leases, S)), O =:= Owner]) +
    length([ok || {_, #{owner := O}} <- maps:to_list(maps:get(probes, S)), O =:= Owner]).

prepare_probe(Owner, Id, Revision, S) ->
    owner(Owner), text(Id, 64),
    need(is_integer(Revision) andalso Revision >= 0, invalid_probe),
    A = account(S, Owner),
    need(Revision =:= maps:get(<<"revision">>, A), stale_revision),
    Matches = [C || C <- maps:get(<<"connectors">>, A), maps:get(<<"id">>, C) =:= Id],
    need(length(Matches) =:= 1, connector_not_found),
    [C] = Matches,
    %% Testing a saved disabled connector is useful before activating it.
    {Opts, Model} = connection_options(Owner, C, S),
    {ok, probe_options(Opts), Model}.

prepare_models(Owner, Body, S) ->
    owner(Owner), need(is_map(Body), invalid_model_discovery),
    exact(Body, [<<"revision">>, <<"connector">>]),
    Revision = maps:get(<<"revision">>, Body),
    need(is_integer(Revision) andalso Revision >= 0, invalid_model_discovery),
    A = account(S, Owner),
    need(Revision =:= maps:get(<<"revision">>, A), stale_revision),
    C = maps:get(<<"connector">>, Body),
    need(is_map(C), invalid_connector),
    Fields = [<<"id">>, <<"provider">>, <<"host">>, <<"port">>, <<"transport">>],
    need(lists:all(fun(K) -> maps:is_key(K, C) end, Fields) andalso
         lists:all(fun(K) -> lists:member(K, Fields ++ [<<"api_key">>]) end,
                   maps:keys(C)), unexpected_connector_fields),
    Id = maps:get(<<"id">>, C), text(Id, 64),
    need(re:run(Id, <<"^[A-Za-z0-9_-]+$">>, [{capture, none}]) =:= match, invalid_connector_id),
    P = provider(maps:get(<<"provider">>, C)),
    Host = maps:get(<<"host">>, C), text(Host, 253),
    Port = maps:get(<<"port">>, C),
    need(is_integer(Port) andalso Port >= 1 andalso Port =< 65535, invalid_connector_port),
    Transport = maps:get(<<"transport">>, C),
    need(lists:member(Transport, [<<"tls">>, <<"tcp">>]), invalid_connector_transport),
    NeedKey = endpoint(P, Host, Port, Transport),
    Key = maps:get(<<"api_key">>, C, <<>>),
    need(is_binary(Key), invalid_api_key),
    Destination = maps:with(Fields, C),
    {Auth, Source} = case Key of
        <<>> ->
            Saved = saved_destination(Destination, A),
            {saved_auth(Owner, Saved, NeedKey, S),
             case maps:is_key(credential_ref, Saved) of true -> saved; false -> none end};
        _ ->
            text(Key, 8192), need(byte_size(Key) >= 10, invalid_api_key),
            {#{type => bearer, token => Key}, supplied}
    end,
    Opts = probe_options(#{provider => P, host => binary_to_list(Host), port => Port,
        transport => transport(Transport), proxy => direct, auth => Auth, store => false}),
    %% Only this nonsecret guard survives in the registry while the worker runs.
    Guard = #{destination => Destination, credential_source => Source},
    {ok, Id, Revision, Opts, Guard}.

saved_destination(Destination, A) ->
    Id = maps:get(<<"id">>, Destination),
    case [C || C <- maps:get(<<"connectors">>, A), maps:get(<<"id">>, C) =:= Id] of
        [] -> #{};
        [C] ->
            case maps:is_key(credential_ref, C) of
                false -> #{};
                true ->
                    need(maps:with(maps:keys(Destination), C) =:= Destination,
                         credential_destination_changed),
                    C
            end
    end.

probe_options(Opts) ->
    Opts#{timeout => 8000, health_timeout => 8000, connect_timeout => 3000,
          max_response_bytes => 1048576, response_decode => json_binary}.

start_probe(Owner, Id, Revision, Opts, Model, Guard, From = {Caller, _}, S) ->
    Probes = maps:get(probes, S), Now = erlang:monotonic_time(millisecond),
    Recent = maps:filter(fun(_, At) -> Now - At < 1000 end, maps:get(last_probes, S)),
    Busy = lists:any(fun(P) -> maps:get(owner, P) =:= Owner end, maps:values(Probes)),
    case {Busy orelse inflight(Owner, S) >= capacity() orelse map_size(Probes) >= 8,
          maps:is_key(Owner, Recent)} of
        {true, _} -> {reply, {error, account_compute_busy}, S};
        {false, true} -> {reply, {error, connection_test_rate_limited}, S};
        {false, false} ->
            Ref = make_ref(), Parent = self(), Client = maps:get(probe_client, S),
            {Pid, Monitor} = spawn_monitor(fun() ->
                process_flag(sensitive, true),
                %% Do not forward provider errors, raw bodies or credential maps.
                Result = try summarize_probe(Client:probe(Opts), Id, Revision, Model, Now)
                         catch _:_ -> {error, connection_test_failed} end,
                Parent ! {probe_result, Ref, Result}
            end),
            Timer = erlang:send_after(11000, self(), {probe_timeout, Ref}),
            P = #{pid => Pid, monitor => Monitor, caller_monitor => monitor(process, Caller),
                  timer => Timer, owner => Owner, id => Id, revision => Revision, from => From,
                  guard => Guard},
            {noreply, S#{probes := Probes#{Ref => P}, last_probes := Recent#{Owner => Now}}}
    end.

summarize_probe({ok, #{models := Models}}, Id, Revision, Model, Started) when is_map(Models) ->
    %% Return only bounded model IDs, never arbitrary catalog metadata.
    Names = lists:sort([N || N <- maps:keys(Models), is_binary(N),
                            byte_size(N) > 0, byte_size(N) =< 256]),
    need(length(Names) =< 4096, invalid_probe_response),
    Data = #{id => Id, revision => Revision, models => Names, generation_tested => false,
             elapsed_ms => max(0, erlang:monotonic_time(millisecond) - Started)},
    {ok, case Model of
        undefined -> Data;
        _ -> Data#{default_model_available => lists:member(Model, Names)}
    end};
summarize_probe({error, Reason}, _, _, _, _) -> {error, probe_error(Reason)};
summarize_probe(_, _, _, _, _) -> {error, connection_test_failed}.

probe_error({Tag, Status, _}) when Tag =:= openai_http_status; Tag =:= ollama_http_status ->
    probe_http_error(Status);
probe_error({anthropic_http_status, Status}) -> probe_http_error(Status);
probe_error({gemini_http_status, Status}) -> probe_http_error(Status);
probe_error({Tag, Reason}) when Tag =:= openai_request_failed; Tag =:= ollama_request_failed;
                                      Tag =:= anthropic_request_failed;
                                      Tag =:= gemini_request_failed -> transport_error(Reason);
probe_error(anthropic_model_list_incomplete) -> connection_catalog_incomplete;
probe_error(gemini_model_list_incomplete) -> connection_catalog_incomplete;
probe_error(_) -> connection_test_failed.
probe_http_error(Status) when Status =:= 401; Status =:= 403 -> connection_auth_failed;
probe_http_error(429) -> provider_rate_limited;
probe_http_error(_) -> connection_test_failed.
transport_error(timeout) -> connection_timeout;
transport_error({timeout, _}) -> connection_timeout;
transport_error(_) -> connection_unreachable.

finish_probe(Ref, Result, S) ->
    case take_probe(Ref, S) of
        {undefined, S1} -> {noreply, S1};
        {P, S1} ->
            %% Results belong only to the account revision and approved endpoint tested.
            Current = safe(fun() -> revalidate_probe(P, S1) end),
            Reply = case Current of ok -> Result; Error -> Error end,
            gen_server:reply(maps:get(from, P), Reply),
            {noreply, S1}
    end.

revalidate_probe(#{owner := Owner, id := Id, revision := Revision} = P, S) ->
    case maps:get(guard, P, saved) of
        saved ->
            {ok, _, _} = prepare_probe(Owner, Id, Revision, S), ok;
        #{destination := C, credential_source := Source} ->
            owner(Owner), A = account(S, Owner),
            need(Revision =:= maps:get(<<"revision">>, A), stale_revision),
            NeedKey = endpoint(provider(maps:get(<<"provider">>, C)),
                maps:get(<<"host">>, C), maps:get(<<"port">>, C), maps:get(<<"transport">>, C)),
            case Source of
                supplied -> ok;
                saved -> _ = saved_auth(Owner, saved_destination(C, A), NeedKey, S), ok;
                none -> need(not NeedKey, credential_required)
            end
    end.

take_probe(Ref, S) ->
    case maps:take(Ref, maps:get(probes, S)) of
        error -> {undefined, S};
        {P, Rest} ->
            erlang:cancel_timer(maps:get(timer, P)),
            demonitor(maps:get(monitor, P), [flush]),
            demonitor(maps:get(caller_monitor, P), [flush]),
            exit(maps:get(pid, P), kill),
            {P, S#{probes := Rest}}
    end.

exact(M, Keys) -> need(lists:sort(maps:keys(M)) =:= lists:sort(Keys), unexpected_fields).
text(V, Max) -> need(is_binary(V) andalso byte_size(V) > 0 andalso byte_size(V) =< Max
    andalso binary:match(V, [<<0>>, <<10>>, <<13>>]) =:= nomatch, invalid_text).
need(true, _) -> ok;
need(false, Why) -> throw(Why).
