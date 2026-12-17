-module(html_formatter).

-author("Steven Joseph <steven@stevenjoseph.in>").

-copyright("Steven Joseph <steven@stevenjoseph.in>").

-license("Apache-2.0").

-export([format/3]).

%% Keep the fragment readable by table-based viewers. Version 2 cells contain
%% literal text, so the viewer need not guess whether quotes belong to a step.
format(Config, feature, {Name, Line, Tags, Description}) ->
    write_file(Config, row(["Feature", Name, tags(Tags), Line, description(Description)]));
format(Config, scenario, {Name, Line, Tags}) ->
    write_file(Config, row(["Scenario", Name, tags(Tags), Line, <<>>]));
format(Config, error, {Line, Message}) ->
    write_file(Config, row(["Error", Message, <<>>, Line, fail]));
format(Config, step, {Keyword, Line, Statement, Args, Context, Status}) ->
    {Result, Diagnostic} =
        case Status of
            {fail, Reason} ->
                {fail, [
                    "\n<tr class='failure'><td colspan='5'><strong>Failure:</strong><pre>",
                    escape(redact(Context, Reason)),
                    "</pre></td></tr>"
                ]};
            _ ->
                {Status, []}
        end,
    %% Append the step and its failure together so another write cannot split them.
    Step = row([keyword(Keyword), statement(Statement), arguments(Args, Context), Line, Result]),
    write_file(Config, [Step, Diagnostic]);
format(Config, print, {_Keyword, _Line, _Statement, Args, Context, _Status}) ->
    write_file(Config, row([redact(Context, Args)]));
format(Config, stdout, Output) ->
    write_file(Config, ["<code class='stdout'>", escape(Output), "</code>"]);
format(Config, stderr, Output) ->
    write_file(Config, ["<code class='stderr'>", escape(Output), "</code>"]);
format(Config, summary, #{
    report_dir := ReportDir, run_id := RunId, feature_hash := FeatureHash, public_key := Address
} = Summary) ->
    CostHits = maps:get(cost_hits, Summary, maps:get(cost, Summary, maps:get(spend, Summary, 0))),
    Result = maps:get(result, Summary, maps:get(result_status, Summary, undefined)),
    write_file(Config, [
        "<h2>Summary</h2><br>",
        field("Feature", FeatureHash),
        field("Report", ReportDir),
        field("Context", maps:get(context_ipfs_url, Summary, undefined)),
        field("RunId", RunId),
        "<br>",
        field("Address", Address),
        field("Run status", maps:get(status, Summary, undefined)),
        field("Run result", Result),
        field("Cost DAMAGE", maps:get(cost_damage, Summary, undefined)),
        field("Cost hits", CostHits),
        field("Cost BTC", maps:get(cost_btc, Summary, undefined)),
        field("Cost sats", maps:get(cost_sats, Summary, undefined)),
        field("Cost AE", maps:get(cost_ae, Summary, undefined)),
        field("tx_hash", maps:get(tx_hash, Summary, undefined))
    ]).

write_file(#{output := Output}, Fragment) ->
    [_, PidStr, _] = string:split(pid_to_list(self()), ".", all),
    OutputFile = damage_utils:render(
        Output, [{process_id, list_to_binary(PidStr)}, {node_id, atom_to_binary(node())}]
    ),
    ok = file:write_file(OutputFile, [Fragment, "\n"], [append]).

row(Cells) ->
    ["<tr data-report=\"2\">", [["<td>", escape(Cell), "</td>"] || Cell <- Cells], "</tr>"].

field(Label, undefined) -> field(Label, "unknown");
field(Label, Value) -> [Label, ": ", escape(Value), "<br>"].

keyword(then_keyword) -> "Then";
keyword(when_keyword) -> "When";
keyword(and_keyword) -> "And";
keyword(given_keyword) -> "Given";
keyword(but_keyword) -> "But";
keyword(Keyword) -> Keyword.

tags(Tags) when is_list(Tags) ->
    lists:join(", ", [tag(T) || T <- Tags]);
tags(_) ->
    <<>>.

tag({_Line, Tag}) -> Tag;
tag(Tag) -> Tag.

%% The parser supplies one binary per description line. Keep blank lines
%% and let row/1 escape the complete text once. A charlist is a single string.
description([First | _] = Lines) when is_binary(First); is_list(First) ->
    lists:join(<<"\n">>, Lines);
description(Text) ->
    Text.

statement([First | _] = Tokens) when is_list(First); is_binary(First) ->
    lists:join(" ", Tokens);
statement(Text) ->
    Text.

%% The runner passes normalized Gherkin data tables as lists of binary cells.
%% Flattening those as ordinary chardata would lose row and column boundaries.
arguments([[Cell | _] | _] = Rows, Context) when is_binary(Cell) ->
    Lines = [["| ", lists:join(" | ", Row), " |"] || Row <- Rows],
    redact(Context, lists:join("\n", Lines));
arguments(Args, _Context) ->
    Args.

%% Print and failure events bypass the normal step body/argument redaction.
redact(Context, Value) ->
    try damage_context:redact_text(Context, text(Value))
    catch
        %% A missing context store must never expose the original diagnostic.
        _:_ -> <<"XX-REDACTED-XX">>
    end.

text(undefined) -> <<>>;
text(Value) when is_atom(Value) -> atom_to_binary(Value, utf8);
text(Value) when is_integer(Value) -> integer_to_binary(Value);
text(Value) when is_binary(Value); is_list(Value) ->
    %% A malformed log chunk or a non-text list must not abort a run.
    try unicode:characters_to_binary(Value) of
        Utf8 when is_binary(Utf8) -> Utf8;
        _ -> term_text(Value)
    catch
        error:badarg -> term_text(Value)
    end;
text(Value) -> term_text(Value).

term_text(Value) ->
    unicode:characters_to_binary(io_lib:format("~0tp", [Value])).

escape(Value) ->
    B1 = binary:replace(text(Value), <<"&">>, <<"&amp;">>, [global]),
    B2 = binary:replace(B1, <<"<">>, <<"&lt;">>, [global]),
    B3 = binary:replace(B2, <<">">>, <<"&gt;">>, [global]),
    B4 = binary:replace(B3, <<"\"">>, <<"&quot;">>, [global]),
    binary:replace(B4, <<"'">>, <<"&#39;">>, [global]).
