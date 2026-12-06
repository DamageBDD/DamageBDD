%% Owner/corpus/policy checks are shared by browser and future authenticated XMPP ingress.
%% This module has NO test-execution, payment, shell, account-mutation or tool-call path.
-module(damage_chat_gateway).
-export([capabilities/1, create/3, conversation/2, message/4, request/2,
         execute/1, finish/2, claim/0, recover_running/0, sources/2]).

principal(O, Mode) ->
    A = damage_jabber:account(O),
    case maps:get(chain_fresh, A) of true -> ok; false -> damage_jabber:fail(chain_stale) end,
    D = maps:get(desired, A),
    Required = case Mode of
        <<"knowledge">> -> [knowledge]; <<"chat">> -> [chat]; <<"hybrid">> -> [knowledge, chat];
        _ -> damage_jabber:fail(bad_request)
    end,
    case lists:all(fun(C) -> damage_jabber:allowed(D, C) end, Required) of
        true -> #{owner => O, revision => maps:get(revision, D),
                  auth_epoch => maps:get(auth_epoch, D)};
        false -> damage_jabber:fail(forbidden)
    end.
backend() -> damage_jabber:get(ecai_module, damage_ecai_http_backend).
backend_caps(P) ->
    Caps = damage_jabber:need(damage_jabber:call(backend(), capabilities, [P])),
    #{<<"knowledge_available">> := K, <<"conversation_available">> := C,
      <<"allowed_index_ids">> := Is} = Caps,
    true = is_boolean(K) andalso is_boolean(C),
    true = is_list(Is) andalso length(Is) =< 64,
    true = lists:all(fun(I) -> is_binary(I) andalso byte_size(I) > 0 andalso byte_size(I) =< 128 end, Is),
    Caps.

capabilities(O) ->
    Base = #{owner => O, modes => [], knowledge_available => false,
             conversation_available => false, allowed_index_ids => [],
             actions_enabled => false, remote_processing_allowed => damage_jabber:get(allow_remote, false)},
    try
        A = damage_jabber:account(O),
        D = maps:get(desired, A),
        true = maps:get(chain_fresh, A),
        P = #{owner => O, revision => maps:get(revision, D), auth_epoch => maps:get(auth_epoch, D)},
        C = backend_caps(P),
        K = damage_jabber:allowed(D, knowledge) andalso maps:get(<<"knowledge_available">>, C),
        Chat = damage_jabber:allowed(D, chat) andalso maps:get(<<"conversation_available">>, C),
        Modes = [M || {M, Allowed} <- [{<<"knowledge">>, K}, {<<"chat">>, Chat},
                                     {<<"hybrid">>, K andalso Chat}], Allowed],
        Base#{modes := Modes, knowledge_available := K, conversation_available := Chat,
              allowed_index_ids := case K of true -> maps:get(<<"allowed_index_ids">>, C); false -> [] end}
    catch _:_ -> Base
    end.

scope(P, Mode, Indexes) ->
    Caps = backend_caps(P),
    Allowed = maps:get(<<"allowed_index_ids">>, Caps),
    true = is_list(Indexes) andalso length(Indexes) =< 64,
    case lists:all(fun(I) -> lists:member(I, Allowed) end, Indexes) of
        true -> ok; false -> damage_jabber:fail(index_forbidden)
    end,
    case Mode of
        <<"knowledge">> -> available(maps:get(<<"knowledge_available">>, Caps));
        <<"chat">> -> available(maps:get(<<"conversation_available">>, Caps));
        <<"hybrid">> -> available(maps:get(<<"knowledge_available">>, Caps) andalso
                                  maps:get(<<"conversation_available">>, Caps))
    end,
    Indexes.
available(true) -> ok;
available(false) -> damage_jabber:fail(ecai_unavailable).

create(O, Json, Key0) ->
    damage_jabber_registry:fields(Json, [<<"mode">>, <<"title">>, <<"index_ids">>]),
    Mode = damage_jabber_registry:text(Json, <<"mode">>, 20),
    P = principal(O, Mode),
    Is = maps:get(<<"index_ids">>, Json, []),
    _ = scope(P, Mode, Is),
    Title = maps:get(<<"title">>, Json, <<"New conversation">>),
    true = is_binary(Title) andalso byte_size(Title) =< 200,
    Key = damage_jabber_registry:idempotency_key(Key0),
    Hash = crypto:hash(sha256, term_to_binary({Mode, Is, Title})),
    C = damage_jabber:need(damage_jabber_store:update(fun(S) ->
        Idem = maps:get(idempotency, S),
        Scope = {O, conversation, Key},
        Cs = maps:get(conversations, S),
        case maps:find(Scope, Idem) of
            {ok, {Hash, ID}} -> {{ok, damage_jabber_registry:owned(O, ID, Cs)}, S};
            {ok, _} -> damage_jabber:fail(idempotency_conflict);
            error ->
                true = map_size(Cs) < damage_jabber:get(max_records, 10000),
                ID = damage_jabber:id(),
                New = #{id => ID, owner => O, mode => Mode, index_ids => Is, title => Title,
                        created_at => damage_jabber:now(), messages => []},
                {{ok, New}, S#{conversations := Cs#{ID => New},
                               idempotency := Idem#{Scope => {Hash, ID}}}}
        end
    end)),
    public_conversation(C).

load_conversation(O, ID) ->
    damage_jabber:need(damage_jabber_store:read(fun(S) ->
        {ok, damage_jabber_registry:owned(O, ID, maps:get(conversations, S))} end)).
conversation(O, ID) ->
    C = load_conversation(O, ID),
    P = principal(O, maps:get(mode, C)),
    _ = scope(P, maps:get(mode, C), maps:get(index_ids, C)),
    public_conversation(C).
public_conversation(C) ->
    (maps:with([mode, title, index_ids], C))#{conversation_id => maps:get(id, C),
        created_at => list_to_binary(calendar:system_time_to_rfc3339(maps:get(created_at, C),
                                           [{unit, second}, {offset, "Z"}]))}.

message(O, CID, Json, Key0) ->
    damage_jabber_registry:fields(Json, [<<"text">>, <<"allow_remote">>]),
    Text = damage_jabber_registry:text(Json, <<"text">>, 8192),
    Remote = maps:get(<<"allow_remote">>, Json, false),
    true = is_boolean(Remote),
    C = load_conversation(O, CID),
    Mode = maps:get(mode, C),
    P = principal(O, Mode),
    _ = scope(P, Mode, maps:get(index_ids, C)),
    consent(Remote),
    Key = damage_jabber_registry:idempotency_key(Key0),
    Hash = crypto:hash(sha256, term_to_binary({CID, Text, Remote})),
    R = damage_jabber:need(damage_jabber_store:update(fun(S) ->
        Cs = maps:get(conversations, S),
        Conv = damage_jabber_registry:owned(O, CID, Cs),
        Rs = maps:get(requests, S),
        Idem = maps:get(idempotency, S),
        Scope = {O, chat_message, Key},
        case maps:find(Scope, Idem) of
            {ok, {Hash, Previous}} -> {{ok, damage_jabber_registry:owned(O, Previous, Rs)}, S};
            {ok, _} -> damage_jabber:fail(idempotency_conflict);
            error ->
                true = map_size(Rs) < damage_jabber:get(max_records, 10000),
                Busy = lists:any(fun(X) -> maps:get(conversation_id, X) =:= CID andalso
                    lists:member(maps:get(status, X), [<<"pending">>, <<"running">>]) end, maps:values(Rs)),
                case Busy of true -> damage_jabber:fail(conversation_busy); false -> ok end,
                case length(maps:get(messages, Conv)) < 80 of
                    true -> ok; false -> damage_jabber:fail(conversation_limit)
                end,
                ID = damage_jabber:id(),
                New = #{id => ID, owner => O, conversation_id => CID, text => Text,
                        mode => Mode, index_ids => maps:get(index_ids, Conv),
                        revision => maps:get(revision, P), allow_remote => Remote,
                        status => <<"pending">>, created_at => damage_jabber:now()},
                {{ok, New}, S#{requests := Rs#{ID => New}, idempotency := Idem#{Scope => {Hash, ID}}}}
        end
    end)),
    damage_chat_worker:wake(),
    public_request(R).
consent(Remote) ->
    case damage_jabber:get(ecai_remote, true) of
        false -> ok;
        true ->
            case Remote andalso damage_jabber:get(allow_remote, false) of
                true -> ok; false -> damage_jabber:fail(remote_consent_required)
            end
    end.

request(O, ID) ->
    R = damage_jabber:need(damage_jabber_store:read(fun(S) ->
        {ok, damage_jabber_registry:owned(O, ID, maps:get(requests, S))} end)),
    P = principal(O, maps:get(mode, R)),
    _ = scope(P, maps:get(mode, R), maps:get(index_ids, R)),
    %% Old answers are withheld after any account-policy revision until resubmitted.
    case maps:get(revision, P) =:= maps:get(revision, R) of
        true -> ok; false -> damage_jabber:fail(policy_changed)
    end,
    public_request(R).
public_request(R) ->
    (maps:with([conversation_id, status, result, error], R))#{request_id => maps:get(id, R)}.

recover_running() ->
    damage_jabber_store:update(fun(S) ->
        Rs = maps:map(fun(_, R) ->
            case maps:get(status, R) of
                <<"running">> -> R#{status := <<"unknown">>, error => #{code => <<"WORKER_INTERRUPTED">>}};
                _ -> R
            end
        end, maps:get(requests, S)),
        {ok, S#{requests := Rs}}
    end).
claim() ->
    damage_jabber_store:update(fun(S) ->
        Rs = maps:get(requests, S),
        Pending = lists:sort([{maps:get(created_at, R), ID, R} || {ID, R} <- maps:to_list(Rs),
                               maps:get(status, R) =:= <<"pending">>]),
        case Pending of
            [] -> {{ok, none}, S};
            [{_, ID, R0} | _] ->
                R = R0#{status := <<"running">>},
                {{ok, R}, S#{requests := Rs#{ID := R}}}
        end
    end).
execute(R) ->
    O = maps:get(owner, R),
    Mode = maps:get(mode, R),
    P = principal(O, Mode),
    case maps:get(revision, P) =:= maps:get(revision, R) of
        true -> ok; false -> damage_jabber:fail(policy_changed)
    end,
    Is = scope(P, Mode, maps:get(index_ids, R)),
    consent(maps:get(allow_remote, R)),
    Text = maps:get(text, R),
    Options = #{index_ids => Is, max_sources => 8, max_tokens => damage_jabber:get(max_tokens, 1024),
                allow_remote => maps:get(allow_remote, R), request_id => maps:get(id, R)},
    Sources = case Mode of
        <<"chat">> -> [];
        _ when Is =:= [] -> [];
        _ -> sources(damage_jabber:need(damage_jabber:call(backend(), retrieve, [P, Text, Options])), Is)
    end,
    case {Mode, Sources} of
        {M, []} when M =:= <<"knowledge">>; M =:= <<"hybrid">> ->
            #{mode => Mode, answer_type => <<"abstention">>,
              text => <<"No authorised knowledge sources matched this question.">>, sources => []};
        {<<"knowledge">>, _} ->
            #{mode => Mode, answer_type => <<"retrieval">>,
              text => iolist_to_binary(lists:join(<<"\n\n">>, [maps:get(<<"excerpt">>, X) || X <- Sources])),
              sources => Sources};
        _ ->
            C = load_conversation(O, maps:get(conversation_id, R)),
            History = maps:get(messages, C) ++ [#{role => <<"user">>, content => Text}],
            Result = damage_jabber:need(damage_jabber:call(backend(), converse, [P, History, Sources, Options])),
            Answer = damage_jabber_registry:text(Result, <<"text">>, 32768),
            #{mode => Mode, answer_type => case Mode of <<"chat">> -> <<"generated">>;
                                                       _ -> <<"retrieval_augmented">> end,
              text => Answer, sources => Sources}
    end.

sources(L, Allowed) when is_list(L), length(L) =< 8 ->
    [begin
        Index = damage_jabber_registry:text(X, <<"index_id">>, 128),
        case lists:member(Index, Allowed) of true -> ok; false -> damage_jabber:fail(index_forbidden) end,
        ID = damage_jabber_registry:text(X, <<"source_id">>, 128),
        Excerpt = damage_jabber_registry:text(X, <<"excerpt">>, 6000),
        Title = damage_jabber_registry:text(X, <<"title">>, 300),
        %% Do not promote a retriever's unverifiable "checked" flag to a proof.
        #{<<"index_id">> => Index, <<"source_id">> => ID, <<"excerpt">> => Excerpt,
          <<"title">> => Title, <<"source_integrity">> => <<"not_checked">>}
     end || X <- L];
sources(_, _) -> damage_jabber:fail(invalid_sources).

finish(R, Outcome0) ->
    %% Reauthorise publication. Do not store/publish a result from an obsolete grant.
    Outcome = try
        P = principal(maps:get(owner, R), maps:get(mode, R)),
        _ = scope(P, maps:get(mode, R), maps:get(index_ids, R)),
        true = maps:get(revision, P) =:= maps:get(revision, R),
        Outcome0
    catch _:_ -> {error, policy_changed} end,
    ID = maps:get(id, R),
    damage_jabber_store:update(fun(S) ->
        Rs = maps:get(requests, S),
        Current = maps:get(ID, Rs),
        case maps:get(status, Current) of
            <<"running">> ->
                {Next, Cs} = case Outcome of
                    {ok, Result} ->
                        CID = maps:get(conversation_id, R),
                        Conv = maps:get(CID, maps:get(conversations, S)),
                        Messages = maps:get(messages, Conv) ++
                            [#{role => <<"user">>, content => maps:get(text, R)},
                             #{role => <<"assistant">>, content => maps:get(text, Result)}],
                        {Current#{status := <<"completed">>, result => Result},
                         (maps:get(conversations, S))#{CID := Conv#{messages := Messages}}};
                    {error, Code} ->
                        Status = case Code of backend_timeout -> <<"unknown">>; _ -> <<"failed">> end,
                        {Current#{status := Status, error => #{code => string:uppercase(atom_to_binary(Code))}},
                         maps:get(conversations, S)}
                end,
                {ok, S#{requests := Rs#{ID := Next}, conversations := Cs}};
            _ -> {ok, S}
        end
    end).
