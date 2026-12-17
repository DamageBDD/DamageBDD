%%% Controlled transport seam: each call is answered by the current test.
-module(erm_chat_test_api).
-export([list/1, create/2, get/2, send/3, update/3, delete/2,
         search/2, personalities/1, projects/1, login/3]).
list(_) -> request(list, []).
create(_, Attributes) -> request(create, [Attributes]).
get(_, Id) -> request(get, [Id]).
send(#{indexes := none}, Id, Text) -> request(send_direct, [Id, Text]);
send(#{indexes := Indexes}, Id, Text) when is_list(Indexes) -> request(send_selected, [Indexes, Id, Text]);
send(_, Id, Text) -> request(send, [Id, Text]).
update(_, Id, Attributes) -> request(update, [Id, Attributes]).
delete(_, Id) -> request(delete, [Id]).
search(_, Query) -> request(search, [Query]).
personalities(_) -> request(personalities, []).
projects(_) -> request(projects, []).
login(_, Email, Password) -> request(login, [Email, Password]).
request(Function, Arguments) ->
    Owner = persistent_term:get({?MODULE, owner}),
    Monitor = erlang:monitor(process, Owner), Ref = make_ref(),
    Owner ! {chat_api_call, Function, self(), Ref, Arguments},
    receive
        {chat_api_reply, Ref, Reply} -> erlang:demonitor(Monitor, [flush]), Reply;
        {'DOWN', Monitor, process, Owner, _} -> exit(test_owner_gone)
    after 5000 -> exit({unanswered_test_api_call, Function})
    end.
