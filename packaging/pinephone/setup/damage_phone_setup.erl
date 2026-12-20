%% First-owner enrollment for the split PinePhone release only.
%% The privileged VM verifies identities and writes the owner binding.
%% Only a fresh, unprivileged VM loads sys.config and opens the keystore.
-module(damage_phone_setup).
-export([main/0, wallet/0]).
-include_lib("kernel/include/file.hrl").

-define(CONFIG, "/etc/damage-pinephone").
-define(STATE, "/var/lib/damage-pinephone").
-define(OWNER, "owner.config").
-define(PENDING, ".owner.pending").

main() ->
    process_flag(sensitive, true),
    logger:set_primary_config(level, none),
    try
        false = is_alive(),
        dispatch(init:get_plain_arguments()),
        halt(0)
    catch
        throw:{setup, Reason} ->
            io:format(standard_error, "damage-phone-setup: ~ts~n", [Reason]), halt(1);
        _:_ ->
            io:put_chars(standard_error, "damage-phone-setup: Could not verify the phone installation or protected state.\n"),
            halt(1)
    end.

dispatch(["version"]) ->
    {module, damage_phone_dashboard} = code:ensure_loaded(damage_phone_dashboard),
    io:format("damage-phone-setup Erlang v1 / automatic wallet / GTKGS bridge / OTP ~s~n",
              [erlang:system_info(otp_release)]);
dispatch(Args) ->
    Uid = uid(),
    Service = number(command("/usr/bin/id", ["-u", "damage"])),
    Group = number(command("/usr/bin/id", ["-g", "damage"])),
    ensure(Service > 0 andalso Group > 0 andalso
           command("/usr/bin/id", ["-gn", "damage"]) =:= <<"damage">>,
           "A dedicated damage user and group are required."),
    ensure(Uid =:= 0 orelse (Uid =:= Service andalso Args =:= ["check"]),
           "Use sudo from the owner's login. The service can only check the binding."),
    C = #{config => ?CONFIG, state => ?STATE, root => 0, group => Group, service => Service,
          passwd => read("/etc/passwd"), limits => limits("/etc/login.defs")},
    directory(C),
    case Args of
        ["check"] -> check(C), ok;
        ["plan"] ->
            Owner = owner(C, caller()),
            io:format("~s~n", [plan(C, Owner)]);
        [Mode] when Mode =:= "create"; Mode =:= "resume" ->
            Owner = owner(C, caller()),
            Mode = atom_to_list(plan(C, Owner)),
            Pass = password(),
            prepare(C),
            Address = enroll(C, Owner, fun() ->
                launch_wallet(Mode, Pass, C)
            end),
            io:format("Node wallet and administrator address: ~s~n", [Address]),
            io:put_chars("Start damage.service and choose Unlock node in ERM.\n");
        ["bind", Address] -> bind(C, owner(C, caller()), list_to_binary(Address));
        ["bind", Address, Name] -> bind(C, owner(C, list_to_binary(Name)), list_to_binary(Address));
        _ -> fail("Invalid arguments.")
    end.

uid() ->
    {ok, #file_info{uid = Uid}} = file:read_file_info("/proc/self"),
    Uid.

caller() ->
    case os:getenv("SUDO_UID") of
        false -> fail("Run sudo damage-phone-setup from the owning login.");
        Value -> number(list_to_binary(Value))
    end.

limits(Path) ->
    case file:read_file(Path) of
        {error, enoent} -> {1000,60000};
        {ok, Data} ->
            Lines = binary:split(Data, <<"\n">>, [global]),
            {limit(Lines, <<"UID_MIN">>, 1000), limit(Lines, <<"UID_MAX">>, 60000)}
    end.

limit(Lines, Key, Default) ->
    lists:foldl(fun(Line, Acc) ->
        [Body | _] = binary:split(Line, <<"#">>),
        case string:lexemes(Body, " \t\r") of
            [Key, Val] -> number(Val);
            [Key | _] -> fail("Malformed local UID policy.");
            _ -> Acc
        end
    end, Default, Lines).

number(B) ->
    ensure(re:run(B, <<"^[0-9]{1,10}\\z">>, [{capture,none}]) =:= match,
           "No valid local account ID. Run sudo from a regular user login."),
    binary_to_integer(B).

%% Check the local account file and the system's identity resolver in both
%% directions. A deleted account or a reused UID with another name fails.
owner(C, Who) ->
    {Uid, Name} = local_owner(C, Who),
    ensure(command("/usr/bin/id", ["-u", binary_to_list(Name)]) =:= integer_to_binary(Uid)
        andalso command("/usr/bin/id", ["-un", integer_to_list(Uid)]) =:= Name,
        "The local account and system identity lookup disagree."),
    {Uid, Name}.

local_owner(#{passwd := Data, limits := {Min,Max}, service := Service}, Who) ->
    Users = [{Id,N,Shell} || L <- binary:split(Data, <<"\n">>, [global]),
        [N,_,Id,_,_,_,Shell] <- [binary:split(L, <<":">>, [global])]],
    Candidates = [X || {Id,Name,_} = X <- Users, Name =:= Who orelse
                       (is_integer(Who) andalso Id =:= integer_to_binary(Who))],
    case Candidates of
        [{Raw,N,S}] ->
            U = number(Raw),
            ensure(U > 0 andalso U >= Min andalso U =< Max andalso U =/= Service andalso
                integer_to_binary(U) =:= Raw andalso
                not lists:member(N, [<<"root">>,<<"damage">>,<<"nobody">>]) andalso
                not lists:member(filename:basename(S), [<<"false">>,<<"nologin">>]) andalso
                re:run(N, <<"^[a-zA-Z_][a-zA-Z0-9_.-]{0,31}\\z">>, [{capture,none}]) =:= match
                andalso length([ok || {Id,Name,_} <- Users, Id =:= Raw orelse Name =:= N]) =:= 1,
                "A unique, regular local login is required."),
            {U,N};
        _ -> fail("Local phone owner is missing or ambiguous.")
    end.

directory(#{config := Dir, root := Root, group := Group}) ->
    case file:read_link_info(Dir) of
        {ok, #file_info{type = directory, uid = Root, gid = G, mode = Mode}} ->
            Read = case G =:= Group of true -> 8#050; false -> 8#005 end,
            ensure(Mode band 8#022 =:= 0 andalso Mode band Read =:= Read,
                   "Configuration must be protected and readable by damage.");
        _ -> fail("Missing or unsafe phone configuration directory.")
    end.

protected(#{root := Root, group := Group, config := Dir}, Base) ->
    Path = filename:join(Dir, Base),
    case file:read_link_info(Path) of
        {error, enoent} -> missing;
        {ok, #file_info{uid = Root, gid = Group, mode = M, type = regular, size = Size}}
              when M band 8#7777 =:= 8#640, Size > 0, Size =< 512 -> read(Path);
        _ -> fail("Expected a protected root:damage file with mode 0640.")
    end.

%% Keep the existing canonical format. Never evaluate external Erlang terms.
binding({U,Name}, Address) ->
    valid_address(Address),
    iolist_to_binary(io_lib:format(
        "[{damage,[{phone_owner,{~B,\"~s\"}},{node_admins,[<<\"~s\">>]}]}].~n",
        [U,Name,Address])).

valid_address(A) ->
    ensure(is_binary(A) andalso byte_size(A) >= 39 andalso byte_size(A) =< 53
        andalso damage_browser_auth:valid_address(A), "Invalid ak_ account address or checksum.").

check(C) ->
    Owner = check_local(C),
    Owner = owner(C,element(1,Owner)).

check_local(C) ->
    case protected(C, ?OWNER) of
        missing -> fail("Missing owner.config. On a new phone run sudo damage-phone-setup.");
        Bytes ->
            Pattern = <<"phone_owner,\\{([0-9]{1,10}),\"([a-zA-Z0-9_.-]+)\"\\}.*\"(ak_[a-zA-Z0-9]+)\"">>,
            case re:run(Bytes, Pattern, [{capture,all_but_first,binary}]) of
                {match,[Raw,N,A]} ->
                    Owner = local_owner(C, number(Raw)),
                    ensure(element(2, Owner) =:= N andalso binding(Owner,A) =:= Bytes,
                           "Malformed owner binding or changed local login."),
                    Owner;
                _ -> fail("Malformed owner.config.")
            end
    end.

marker({U,N}) -> iolist_to_binary([integer_to_binary(U)," ",N,"\n"]).

plan(C, Owner) ->
    case protected(C, ?OWNER) of
        missing ->
            Pending = protected(C, ?PENDING),
            ensure(Pending =:= missing orelse Pending =:= marker(Owner),
                   "Setup is reserved for the original login."),
            case {wallet_exists(C),Pending} of
                {true,missing} -> fail("A wallet already exists. Restore its original owner.config from backup.");
                {true,_} -> resume;
                _ -> create
            end;
        _ ->
            ensure(check(C) =:= Owner, "Another login already owns this phone."),
            existing
    end.

bind(C, Owner, Address) ->
    ensure(plan(C, Owner) =:= create andalso protected(C, ?PENDING) =:= missing,
           "An owner or incomplete wallet setup already exists."),
    publish(C, ?OWNER, binding(Owner, Address)),
    io:put_chars("Bound the separate administrator. Initialize the wallet once with erm-phone init.\n").

enroll(C, Owner, Wallet) ->
    case protected(C, ?PENDING) of
        missing -> publish(C, ?PENDING, marker(Owner));
        M -> ensure(M =:= marker(Owner), "Owner mismatch.")
    end,
    Address = Wallet(),
    ensure(wallet_exists(C), "Missing encrypted wallet."),
    %% Re-check the saved login after a potentially long key generation.
    Owner = owner(C#{passwd := read("/etc/passwd")}, element(1,Owner)),
    publish(C, ?OWNER, binding(Owner, Address)),
    ok = file:delete(filename:join(maps:get(config,C), ?PENDING)),
    sync_dir(maps:get(config,C)),
    Address.

%% The package owns this directory. Only root may write to it. link(2)
%% publishes a complete file atomically and refuses to replace any target.
publish(#{config := Dir,group := G}, Base, Bytes) ->
    Tmp = filename:join(Dir, ".enroll-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16)))),
    {ok,F} = file:open(Tmp,[raw,binary,write,exclusive]),
    try
        try
            ok = file:write(F,Bytes),
            ok = file:change_group(Tmp,G),
            ok = file:change_mode(Tmp,8#640),
            ok = file:sync(F)
        after file:close(F) end,
        case file:make_link(Tmp, filename:join(Dir,Base)) of
            ok -> ok;
            _ -> fail("Cannot publish a new binding. Existing state was preserved.")
        end
    after file:delete(Tmp) end,
    sync_dir(Dir).

sync_dir(D) ->
    {ok,F} = file:open(D,[raw,read,directory]),
    try ok = file:sync(F) after file:close(F) end.

prepare(#{state := State, service := S, group := G}) ->
    case file:make_dir(State) of
        ok ->
            ok = file:change_mode(State,8#700),
            ok = file:change_owner(State,S,G),
            sync_dir(filename:dirname(State));
        {error,eexist} -> ok
    end,
    true = private_dir(State,S).

private_dir(P,U) ->
    case file:read_link_info(P) of
        {error,enoent} -> false;
        {ok,#file_info{type=directory,uid=U,mode=M}} when M band 8#7777 =:= 8#700 -> true;
        _ -> fail("Expected a private damage-owned state directory (0700).")
    end.

wallet_exists(#{state := State,service := S}) ->
    Keys = filename:join(State,"keys"),
    case private_dir(State,S) andalso private_dir(Keys,S) of
        false -> false;
        true ->
            case file:read_link_info(filename:join(Keys,"damage.key")) of
                {error,enoent} -> false;
                {ok,#file_info{uid=S,type=regular,links=1,size=Size,mode=M}}
                    when Size > 0, M band 8#7777 =:= 8#600 -> true;
                _ -> fail("Unsafe or incomplete keystore. Preserve it and check the backup.")
            end
    end.

password() ->
    ok = io:setopts(standard_io,[binary,{encoding,utf8}]),
    case io:get_line(standard_io,"") of
        B when is_binary(B), byte_size(B) > 1, byte_size(B) =< 4097 ->
            Size = byte_size(B)-1,
            <<P:Size/binary,10>> = B,
            ensure(binary:match(P,[<<0>>,<<13>>]) =:= nomatch, "Invalid password input."),
            P;
        _ -> fail("A non-empty password up to 4096 bytes is required.")
    end.

launch_wallet(Mode, Password, #{service := S,group := G,state := Home,config := Dir}) ->
    Root = code:root_dir(),
    Bin = filename:join([Root,"erts-" ++ erlang:system_info(version),"bin"]),
    [_,Version] = string:lexemes(binary_to_list(read(filename:join(Root,"releases/start_erl.data")))," \n\t\r"),
    Boot = filename:join([Root,"releases",Version,"start_clean"]),
    Lib = filename:join(Root,"lib"),
    Args = ["--reuid=" ++ integer_to_list(S), "--regid=" ++ integer_to_list(G),
            "--clear-groups","--no-new-privs","/usr/bin/env","-i","PATH=/usr/bin:/bin",
            "LANG=C.UTF-8","HOME=" ++ Home,"SHELL=/bin/bash","ERL_CRASH_DUMP=/dev/null",
            "ROOTDIR=" ++ Root,"BINDIR=" ++ Bin,"EMU=beam","PROGNAME=erl",
            "/usr/bin/timeout","-k","5s","150s",filename:join(Bin,"erlexec"),
            "+S","1:1","+A","1","+SDio","1","-noshell","-start_epmd","false",
            "-boot",Boot,"-boot_var","ERTS_LIB_DIR",Lib,"-boot_var","SYSTEM_LIB_DIR",Lib,
            "-pa"] ++ filelib:wildcard(filename:join(Lib,"*/ebin")) ++
            ["-config",filename:join(Dir,"sys.config"),"-s","damage_phone_setup","wallet",
             "-extra",Mode],
    case invoke("/usr/bin/setpriv",Args,<<Password/binary,10>>,160000) of
        {0, Data} ->
            A = string:trim(Data,trailing,"\n"),
            ensure(Data =:= <<A/binary,10>>, "Unexpected wallet response."),
            valid_address(A),
            A;
        {65,_} -> fail("Use at least 8 characters with upper and lower case, a digit and a symbol.");
        {66,_} -> fail("Wallet state changed. Check the existing keystore before retrying.");
        {67,_} -> fail("Incorrect wallet password. Retry as the original owner.");
        _ -> fail("Wallet setup failed. Retry with the same login and password.")
    end.

%% This entry point is never run as root. Only the public address is returned.
wallet() ->
    process_flag(sensitive,true),
    logger:set_primary_config(level,none),
    try
        false = is_alive(),
        S = uid(), true = S > 0,
        [Mode] = init:get_plain_arguments(),
        Home = os:getenv("HOME"),
        C = #{state => Home,service => S},
        true = private_dir(Home,S),
        ok = application:load(damage),
        Expected = filename:join([Home,"keys","damage.key"]),
        Expected = secrets:keystore_path(),
        {ok,_} = application:ensure_all_started(crypto),
        {ok,_} = application:ensure_all_started(gproc),
        {ok,_} = secrets:start_link(),
        Pw = password(),
        case {Mode,wallet_exists(C),secrets:node_unlock_status()} of
            {"create",false,{ok,uninitialized}} ->
                case damage_accounts:validate_password(Pw) of
                    true -> ok = secrets:set_node_password(Pw);
                    false -> halt(65)
                end;
            {"resume",true,{ok,locked}} -> ok;
            _ -> halt(66)
        end,
        case secrets:unlock_existing_node(Pw) of
            ok -> ok;
            {error,invalid_password} -> halt(67)
        end,
        true = wallet_exists(C),
        sync_dir(filename:join(Home,"keys")), sync_dir(Home),
        {ok,Address} = secrets:node_wallet_address(),
        valid_address(Address),
        io:format("~s~n",[Address]), halt(0)
    catch _:_ -> halt(70) end.

command(Program, Args) ->
    {0,Output} = invoke(Program,Args,<<>>,5000),
    string:trim(Output,trailing,"\n").

invoke(Exe,Args,Input,Timeout) ->
    P = open_port({spawn_executable,Exe},[binary,exit_status,use_stdio,{args,Args}]),
    try
        case Input of <<>> -> ok; _ -> true = port_command(P,Input) end,
        collect(P,<<>>,erlang:monotonic_time(millisecond)+Timeout)
    after
        try port_close(P) catch error:badarg -> ok end
    end.

collect(P,Acc,Deadline) ->
    Remaining = max(0,Deadline-erlang:monotonic_time(millisecond)),
    receive
        {P,{data,Bytes}} when byte_size(Acc)+byte_size(Bytes) =< 512 ->
            collect(P,<<Acc/binary,Bytes/binary>>,Deadline);
        {P,{exit_status,Status}} -> {Status,Acc};
        {P,{data,_}} -> fail("Unexpected helper output.")
    after Remaining -> fail("Enrollment helper timed out.")
    end.

read(Path) -> {ok,B} = file:read_file(Path), B.
ensure(true,_) -> ok;
ensure(false,Message) -> fail(Message).
fail(Message) -> throw({setup,Message}).
