-module(erm_askpass_tests).
-include_lib("eunit/include/eunit.hrl").

askpass_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun masked_return/0,
        fun text_submit/0,
        fun mask_lost/0,
        fun cancellation/0,
        fun escape/0,
        fun concurrent_prompts/0
    ]}.

setup() ->
    application:set_env(erm, log_to_file, false),
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake}),
    unlink(Sup),
    ok = gtknode4:await_ready(1000),
    Sup.

cleanup(Sup) -> gen_server:stop(Sup).

prompt(Ask) ->
    Parent = self(),
    Owner = spawn(fun() ->
        %% A stale click must not terminate the current dialog.
        self() ! {gtkgs, askpass_cancel, click, make_ref(), []},
        Reply = try Ask("Prompt") catch error:Reason -> {error, Reason} end,
        Parent ! {self(), Reply}
    end),
    {Owner, await_enabled(Owner, 100)}.

object(Owner, Name) ->
    gen_server:call(gtkgs:server(), {read, Owner, Name, id}).

await_enabled(_, 0) -> error(prompt_not_ready);
await_enabled(Owner, N) ->
    Entry = object(Owner, askpass_entry),
    case element(1, Entry) =:= gtkgs_ref andalso gtkgs:read(Entry, enabled) =:= true of
        true -> Entry;
        false -> timer:sleep(10), await_enabled(Owner, N - 1)
    end.

reply(Owner) ->
    receive
        {Owner, Value} ->
            ?assertMatch({error, _}, object(Owner, askpass_window)),
            Value
    after 1000 -> error(prompt_did_not_finish)
    end.

masked_return() ->
    {Owner, Entry} = prompt(fun erm_askpass:ask_password/1),
    ?assertEqual(true, gtkgs:read(Entry, secret)),
    Sample = <<"  café #42!  "/utf8>>,
    ok = gtkgs:config(Entry, {text, Sample}),
    ok = gtkgs:inject(Entry, activate, #{key => return}),
    ?assertEqual(Sample, reply(Owner)),
    ?assertEqual(nomatch, binary:match(term_to_binary(gtkgs:events_since(0)), Sample)).

text_submit() ->
    {Owner, Entry} = prompt(fun erm_askpass:ask_text/1),
    ?assertEqual(false, gtkgs:read(Entry, secret)),
    Sample = "café",
    ok = gtkgs:config(Entry, {text, unicode:characters_to_binary(Sample)}),
    ok = gtkgs:inject(object(Owner, askpass_submit), clicked, #{}),
    ?assertEqual(Sample, reply(Owner)).

cancellation() ->
    {Owner, Entry} = prompt(fun erm_askpass:ask_password/1),
    ok = gtkgs:config(Entry, {text, <<"unsubmitted">>}),
    ok = gtkgs:inject(object(Owner, askpass_cancel), clicked, #{}),
    ?assertEqual({error, {user_cancelled, password}}, reply(Owner)).

escape() ->
    {Owner, _} = prompt(fun erm_askpass:ask_text/1),
    ok = gtkgs:inject(object(Owner, askpass_window), keypress, #{key => escape}),
    ?assertEqual({error, {user_cancelled, text}}, reply(Owner)).

mask_lost() ->
    {Owner, Entry} = prompt(fun erm_askpass:ask_password/1),
    ok = gtkgs:config(Entry, [{secret, false}, {text, <<"unmasked">>}]),
    ok = gtkgs:inject(object(Owner, askpass_submit), clicked, #{}),
    ?assertEqual({error, {no_user_input_available, password}}, reply(Owner)).

concurrent_prompts() ->
    {First, Secret} = prompt(fun erm_askpass:ask_password/1),
    {Second, Text} = prompt(fun erm_askpass:ask_text/1),
    ok = gtkgs:config(Secret, {text, <<"secret">>}),
    ok = gtkgs:config(Text, {text, <<"ordinary">>}),
    ok = gtkgs:inject(object(First, askpass_window), hidden, #{}),
    ?assertEqual({error, {user_cancelled, password}}, reply(First)),
    ok = gtkgs:inject(Text, activate, #{key => return}),
    ?assertEqual("ordinary", reply(Second)).
