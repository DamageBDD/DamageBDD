%% Adapter for ejabberd >= 25.08, API v2. No generic command endpoint is exposed.
%% Suspension requires mod_private. Unknown replies NEVER become success/absence.
-module(damage_ejabberd).
-export([exists/1, password_matches/2, register/2, ban_details/1, ban/2, unban/1,
         kick/1, sessions/1, issue_token/2, revoke_token/1, normalize/3]).

exists(User) -> command(check_account, args(User)).
password_matches(User, Password) -> command(check_password, (args(User))#{password => Password}).
register(User, Password) -> command(register, (args(User))#{password => Password}).
ban_details(User) -> command(get_ban_details, args(User)).
ban(User, Reason) -> command(ban_account, (args(User))#{reason => Reason}).
unban(User) -> command(unban_account, args(User)).
kick(User) -> command(kick_user, args(User)).
sessions(User) -> command(user_sessions_info, args(User)).
issue_token(User, TTL) ->
    JID = <<User/binary, "@", (damage_jabber:get(domain, <<>>))/binary>>,
    command(oauth_issue_token, #{jid => JID, ttl => TTL, scopes => [<<"sasl_auth">>]}).
revoke_token(Token) -> command(oauth_revoke_token, #{token => Token}).
args(User) -> #{user => User, host => damage_jabber:get(domain, <<>>)}.

command(Command, Args) ->
    C = damage_jabber:get(ejabberd, #{}),
    case damage_jabber_net:request(C, post, <<"/", (atom_to_binary(Command))/binary>>, Args) of
        {ok, Status, Body} -> normalize(Command, Status, Body);
        {error, _} = Error -> Error
    end.

normalize(C, 200, V) when C =:= check_account; C =:= check_password ->
    case V of 0 -> {ok, true}; <<>> -> {ok, true}; 1 -> {ok, false};
              _ -> {error, ejabberd_bad_reply} end;
normalize(check_account, 400, #{<<"error">> := <<"account_doesnt_exist">>}) -> {ok, false};
normalize(check_password, 400, #{<<"error">> := <<"incorrect_password">>}) -> {ok, false};
normalize(get_ban_details, 200, Items) when is_list(Items) ->
    case lists:all(fun(I) -> is_map(I) andalso maps:is_key(<<"name">>, I)
                                         andalso maps:is_key(<<"value">>, I) end, Items) of
        true -> {ok, maps:from_list([{maps:get(<<"name">>, I), maps:get(<<"value">>, I)} || I <- Items])};
        false -> {error, ejabberd_bad_reply}
    end;
normalize(user_sessions_info, 200, L) when is_list(L) -> {ok, L};
normalize(oauth_issue_token, 200, #{<<"token">> := T, <<"scopes">> := [<<"sasl_auth">>]})
  when is_binary(T), byte_size(T) > 0, byte_size(T) =< 4096 -> {ok, T};
normalize(kick_user, 200, <<"Kicked sessions: ", _/binary>>) -> ok;
normalize(oauth_revoke_token, 200, <<"Success">>) -> ok;
normalize(C, 200, V) when C =:= register; C =:= ban_account; C =:= unban_account ->
    case V of 0 -> ok; <<>> -> ok; _ -> {error, ejabberd_bad_reply} end;
normalize(_, Status, _) when Status =:= 401; Status =:= 403 -> {error, ejabberd_forbidden};
normalize(_, _, _) -> {error, ejabberd_bad_reply}.
