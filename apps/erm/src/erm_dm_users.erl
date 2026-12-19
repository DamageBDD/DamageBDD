%%%-------------------------------------------------------------------
%%% Local/NSS user discovery without shell pipelines.
%%%
%%% getent is invoked directly (no shell), so NSS/LDAP/systemd-homed backed
%%% accounts remain visible. Output is presentation data only; greetd/PAM is
%%% authoritative for authentication and account policy.
%%%-------------------------------------------------------------------
-module(erm_dm_users).

-export([list/0, lookup/1]).

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
-endif.

-define(DEFAULT_TIMEOUT, 3000).
-define(HIDDEN_USERS, "/etc/erm/hidden-users").

list() ->
    case run_getent() of
        {ok, Bin} ->
            Users0 = [
                parse_line(Line)
             || Line <- binary:split(Bin, <<"\n">>, [global]), Line =/= <<>>
            ],
            Users = [U || {ok, U} <- Users0, visible(U)],
            {ok, lists:sort(fun by_name/2, filter_hidden(Users, hidden_users()))};
        Error ->
            Error
    end.

lookup(Name0) ->
    Name = to_bin(Name0),
    case list() of
        {ok, Users} ->
            case [U || U <- Users, maps:get(username, U) =:= Name] of
                [User | _] -> {ok, User};
                [] -> {error, unknown_user}
            end;
        Error ->
            Error
    end.

run_getent() ->
    case os:find_executable("getent") of
        false ->
            {error, getent_not_found};
        Exec ->
            collect_port(
                open_port({spawn_executable, Exec}, [
                    binary,
                    exit_status,
                    stderr_to_stdout,
                    {args, ["passwd"]}
                ]),
                <<>>,
                ?DEFAULT_TIMEOUT
            )
    end.

collect_port(Port, Acc, Timeout) ->
    receive
        {Port, {data, Data}} -> collect_port(Port, <<Acc/binary, Data/binary>>, Timeout);
        {Port, {exit_status, 0}} -> {ok, Acc};
        {Port, {exit_status, Status}} -> {error, {getent_failed, Status}}
    after Timeout ->
        _ =
            try
                port_close(Port)
            catch
                _:_ -> ok
            end,
        {error, getent_timeout}
    end.

parse_line(Line) ->
    case binary:split(Line, <<":">>, [global]) of
        [User, _Pass, UidB, GidB, Gecos, Home, Shell] ->
            try
                {ok, #{
                    username => User,
                    display_name => display_name(Gecos, User),
                    uid => binary_to_integer(UidB),
                    gid => binary_to_integer(GidB),
                    home => Home,
                    shell => Shell
                }}
            catch
                _:_ -> {error, malformed_passwd_entry}
            end;
        _ ->
            {error, malformed_passwd_entry}
    end.

visible(User) ->
    UidMin = application:get_env(erm, dm_uid_min, 1000),
    Uid = maps:get(uid, User),
    Shell = filename:basename(maps:get(shell, User)),
    Uid >= UidMin andalso Shell =/= <<"nologin">> andalso Shell =/= <<"false">>.

%% Greeter-only preference. Use one literal login name per line in a
%% root-managed, greeter-readable file. Never change the system account.
hidden_users() ->
    case filelib:is_regular(?HIDDEN_USERS) of
        true ->
            case file:read_file(?HIDDEN_USERS) of
                {ok, Data} -> hidden_names(Data);
                {error, _} -> #{}
            end;
        false -> #{}
    end.

hidden_names(Data) ->
    maps:from_keys([
        Name
     || Line <- binary:split(Data, <<"\n">>, [global]),
        [Name] <- [binary:split(Line, [<<" ">>, <<"\t">>, <<"\r">>], [global, trim_all])],
        binary:first(Name) =/= $#
    ], true).

filter_hidden(Users, Hidden) ->
    %% There is no manual username entry. Keep the original eligible list
    %% if the local hide file would empty the chooser.
    case [U || U <- Users, not maps:is_key(maps:get(username, U), Hidden)] of
        [] -> Users;
        Visible -> Visible
    end.

display_name(<<>>, User) ->
    User;
display_name(Gecos, User) ->
    case binary:split(Gecos, <<",">>, []) of
        [<<>> | _] -> User;
        [Name | _] -> Name
    end.

by_name(A, B) -> maps:get(username, A) =< maps:get(username, B).

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).

-ifdef(TEST).
hide_names_test() ->
    Human = #{username => <<"alice">>},
    Service = #{username => <<"build">>},
    Users = [Human, Service],
    Hidden = hidden_names(<<"# comment\n  build\t\r\nbuild\n\n">>),
    ?assertEqual([Human], filter_hidden(Users, Hidden)),
    ?assertEqual(Users, filter_hidden(Users, hidden_names(<<"ali\nbuild*\n">>))),
    ?assertEqual(Users, filter_hidden(Users, hidden_names(<<"alice\nbuild">>))),
    ?assertEqual([], filter_hidden([], Hidden)).

noninteractive_shell_test() ->
    lists:foreach(fun(Shell) ->
        ?assertNot(visible(#{uid => 45000, shell => Shell}))
    end, [<<"/usr/sbin/nologin">>, <<"/bin/nologin">>, <<"/usr/bin/false">>]).
-endif.
