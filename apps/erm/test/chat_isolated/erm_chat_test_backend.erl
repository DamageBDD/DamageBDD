%%% Real GTKGS/controller with deterministic native protocol implementation.
%%% Enforces the single-child window rule; makes no visual fidelity claim.
-module(erm_chat_test_backend).
-behaviour(gtknode4_backend).
-export([init/1, handle_command/2, handle_cast/2, terminate/2]).
init(Options) ->
    {ok, Fake, Caps0} = gtknode4_fake:init(Options),
    Caps = case maps:get(chat_ui, Options, 2) of
        absent -> Caps0; Version -> Caps0#{chat_ui => Version}
    end,
    {ok, #{fake => Fake, ids => [], stylesheets => #{}}, Caps}.
handle_command({set_stylesheet, Name, Css}, S) ->
    {reply, ok, S#{stylesheets := (maps:get(stylesheets, S))#{Name => Css}}};
handle_command({remove_stylesheet, Name}, S) ->
    {reply, ok, S#{stylesheets := maps:remove(Name, maps:get(stylesheets, S))}};
handle_command(test_objects, S) -> {reply, {ok, objects(S)}, S};
handle_command(test_stylesheets, S) -> {reply, {ok, maps:get(stylesheets, S)}, S};
handle_command({inject, Id, destroy, _} = Command, S) ->
    %% A real native destroy event is emitted after that native subtree has
    %% ceased to exist. Keep the fixture faithful to that ordering.
    {reply, Reply, S1, Events} = delegate(Command, S),
    {reply, _, S2} = delegate({destroy, Id}, S1),
    {reply, Reply, S2, Events};
handle_command({create, Id, _, Parent, _} = Command, S) ->
    Objects = objects(S),
    IsWindow = case maps:find(Parent, Objects) of
        {ok, #{type := window}} -> true; _ -> false
    end,
    HasChild = lists:any(fun(#{parent := P}) -> P =:= Parent end, maps:values(Objects)),
    case IsWindow andalso HasChild of
        true -> {reply, {error, native_window_has_child}, S};
        false -> case delegate(Command, S) of
            {reply, {ok, _} = Reply, Next} ->
                {reply, Reply, Next#{ids := [Id | maps:get(ids, Next)]}};
            Other -> Other
        end
    end;
handle_command(Command, S) -> delegate(Command, S).
delegate(Command, #{fake := Fake} = S) ->
    case gtknode4_fake:handle_command(Command, Fake) of
        {reply, Reply, Next} -> {reply, Reply, S#{fake := Next}};
        {reply, Reply, Next, Events} -> {reply, Reply, S#{fake := Next}, Events}
    end.
objects(#{fake := Fake, ids := Ids}) ->
    maps:from_list(lists:filtermap(fun(Id) ->
        case gtknode4_fake:handle_command({inspect, Id}, Fake) of
            {reply, {ok, Object}, _} -> {true, {Id, Object}}; _ -> false
        end
    end, Ids)).
handle_cast(_, S) -> {noreply, S}.
terminate(_, _) -> ok.
