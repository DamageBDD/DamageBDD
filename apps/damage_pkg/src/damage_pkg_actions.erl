%% The VM can only search and preview. No port in this module invokes sudo,
%% the desktop URI handler, a password dialog, or a pacman write operation.
-module(damage_pkg_actions).
-export([holds/0, search/1, plan/4]).

-ifndef(ERM_HOLDS).
-define(ERM_HOLDS, "/etc/pacman.d/erm-holds.conf").
-endif.

holds() ->
    case file:read_file(?ERM_HOLDS) of
        {error, enoent} -> [];
        {ok, <<"# Managed by ERM\n", Rows/binary>>} when byte_size(Rows) =< 1048576 ->
            Names = lists:usort([N || <<"IgnorePkg = ", N/binary>> <- binary:split(Rows, <<"\n">>, [global]),
                                     damage_pkg_arch:valid_name(N)]),
            case iolist_to_binary([["IgnorePkg = ", N, "\n"] || N <- Names]) of
                Rows -> Names;
                _ -> throw(invalid_holds)
            end;
        _ -> throw(invalid_holds)
    end.

search(Q) when is_binary(Q), byte_size(Q) >= 2, byte_size(Q) =< 80 ->
    case re:run(Q, <<"^[A-Za-z0-9_+.@-]+$">>, [{capture, none}, dollar_endonly]) of
        match -> damage_pkg_arch:repository(string:lowercase(Q));
        _ -> {error, invalid_request}
    end;
search(_) -> {error, invalid_request}.

plan(Id, Action, Name, #{summary := #{snapshot := Id}, packages := P, updates := U, holds := H}) ->
    case allowed(Action, Name) of
        false -> {error, invalid_request};
        true ->
            try
                Hash = fingerprint(P, U, H),
                {Code, Data} = damage_pkg_arch:read_plan(Action, Name, Hash),
                plan_result(Code, Data, Id, Action, Name)
            catch
                throw:timeout -> failed(Action, Name, timeout, <<"planner timed out">>);
                Class:Reason when is_atom(Reason) ->
                    failed(Action, Name, plan_failed, io_lib:format("~p ~p", [Class,Reason]));
                _:_ -> failed(Action, Name, plan_failed, <<"planner startup failed">>)
            end
    end;
plan(_, _, _, _) -> {error, snapshot_changed}.

%% Keep local diagnostics out of HTTP replies and remote UI results. Never
%% dump the port buffer or exception values, which can contain review tickets.
plan_result(Code, Data, Id, Action, Name) ->
    try
        Reply = decode(Data),
        case parse(Code, Reply, Id, Action, Name) of
            {error, plan_failed} ->
                Detail = maps:get(<<"diagnostic">>, Reply, <<"unrecognised response">>),
                failed(Action, Name, plan_failed, Detail);
            Other -> Other
        end
    catch _:_ ->
        failed(Action, Name, plan_failed,
            io_lib:format("invalid planner reply exit=~p bytes=~p", [Code, byte_size(Data)]))
    end.

failed(Action, Name, Reason, Detail) ->
    Meta = case logger:get_handler_config(application:get_env(erm, log_handler, erm_file)) of
        {ok, _} -> #{domain => [erm, packages]};
        _ -> #{}
    end,
    Line = re:replace(iolist_to_binary(Detail), <<"[^ -~]">>, <<" ">>, [global, {return,binary}]),
    logger:warning("damage_pkg action=~p package=~s error=~p ~s",
        [Action, Name, Reason, binary:part(Line, 0, min(800, byte_size(Line)))], Meta),
    {error, Reason}.

allowed(upgrade, <<>>) -> true;
allowed(Op, N) ->
    lists:member(Op, [install, remove, reinstall, hold, unhold])
        andalso damage_pkg_arch:valid_name(N).

%% Plain LC_ALL=C inventory lines give the independent reviewer the same
%% fingerprint without a dependency on the Erlang external term format.
fingerprint(P, U, H) ->
    Installed = [[N, " ", maps:get(version, Row), "\n"] || {N,Row} <- lists:sort(maps:to_list(P))],
    Updates = [["+ ", lists:join(" ", [N, V, "->", Next | Flags]), "\n"]
        || {N,#{from := V,to := Next,flags := Flags}} <- lists:sort(maps:to_list(U))],
    binary:encode_hex(crypto:hash(sha256, [Installed, Updates, [["= ", N, "\n"] || N <- H]]), lowercase).

decode(Data) ->
    case code:ensure_loaded(json) of
        {module, json} -> json:decode(Data);
        _ -> jsx:decode(Data, [return_maps])
    end.

parse(0, #{<<"action">> := Op, <<"name">> := Name, <<"version">> := Version,
           <<"candidate">> := Candidate, <<"held">> := Held, <<"warnings">> := Warnings,
           <<"expires_at">> := Exp, <<"targets">> := Targets, <<"ticket">> := Ticket},
      Id, Action, Name) ->
    Op = atom_to_binary(Action),
    match = re:run(Ticket, <<"^[a-zA-Z0-9_-]{32,2048}$">>, [{capture, none}, dollar_endonly]),
    Rows = lists:map(fun(#{<<"name">> := N, <<"version">> := V}) ->
        #{name => N, version => V} end, Targets),
    {ok, #{action => Action, name => Name, version => Version, candidate => Candidate,
           snapshot => Id, held => Held, warnings => Warnings, targets => Rows,
           ticket => Ticket, expires_at => Exp}};
parse(1, #{<<"error">> := Code}, _, _, _) ->
    Known = [invalid_request, not_installed, held_package, not_available, already_installed,
             version_changed, inventory_changed, database_locked, no_changes, plan_failed,
             database_mismatch, invalid_holds, holds_not_enabled, not_held, invalid_pacman_data],
    case [E || E <- Known, atom_to_binary(E) =:= Code] of
        [Error] -> {error, Error};
        [] -> {error, plan_failed}
    end;
parse(_, _, _, _, _) -> {error, plan_failed}.
