%% A relay subscription is only a filter. Authenticate the entire NIP-47
%% envelope before using its id, its sender or the encrypted content.
-module(damage_nwc_request_event).
-export([verify/2]).

-spec verify(term(), term()) -> {ok, map()} | {error, invalid_request_event}.
verify(Raw, Wallet) when is_map(Raw), is_binary(Wallet), byte_size(Wallet) =:= 64 ->
    try
        %% The two relay readers decode binary and atom keys respectively.
        %% Reject duplicate aliases and missing fields before normalization
        %% can substitute defaults (notably created_at).
        Event = maps:from_list([
            {K, field(K, Raw)} || K <- [id, pubkey, created_at, kind, tags, content, sig]
        ]),
        #{kind := 23194, tags := Tags, content := Cipher} = Event,
        true = is_binary(Cipher) andalso byte_size(Cipher) > 0,
        true = lists:all(fun(Tag) ->
            is_list(Tag) andalso lists:all(fun is_binary/1, Tag)
        end, Tags),
        [[<<"p">>, Wallet | _]] = [Tag || [<<"p">> | _] = Tag <- Tags],
        {ok, Event} = damage_nostr_event:verify(Event),
        {ok, Event}
    catch
        _:_ -> {error, invalid_request_event}
    end;
verify(_, _) ->
    {error, invalid_request_event}.

field(K, Raw) ->
    case {maps:find(K, Raw), maps:find(atom_to_binary(K, utf8), Raw)} of
        {{ok, V}, error} -> V;
        {error, {ok, V}} -> V;
        _ -> error(invalid_request_field)
    end.
