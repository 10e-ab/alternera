#!/usr/bin/env escript
%% -*- erlang -*-
%%! -noshell
-module(fake_agent_replay).
-export([main/1, replay/2]).
%% Interpreted: compiling this file on every run (the default) costs about
%% 60 ms of each turn's start, and a turn replays a few dozen lines.
-mode(interpret).
%%
%% The fake coding agent's replay (spec 057), run by fake_agent.sh, which
%% keeps what needs a shell: --version, the SIGINT answer and the argv log.
%% Written in Erlang so the suite needs nothing the BEAM does not bring:
%% OTP's json module and httpc, no jq or curl on the CI image.
%%
%% Replays test/support/fake_agent/fixtures/<FAKE_AGENT_FIXTURE>.ndjson:
%%   * SESSION_ID becomes the --session-id / --resume value, ${DOCUMENT_ID}
%%     the env FAKE_AGENT_DOCUMENT_ID and ${TOKEN} the "token" of the last
%%     proxy tool answer that had one (join_editing_session's), so a
%%     fixture can join a draft and work in it;
%%   * a tool_use of an mcp__alternera__* tool is called for real
%%     against the server in --mcp-config (a file or the JSON itself), and
%%     the following tool_result carries the real answer;
%%   * a tool_use of a built-in tool, with --permission-prompt-tool, first
%%     calls that tool for real; a deny turns the recorded tool_result into
%%     the denial the CLI would report;
%%   * <name>.stderr goes to stderr, <name>.exit is the exit status.
%%   * a {"type":"fake_sleep","ms":N} line is not written: the replay
%%     pauses N ms there;
%% Env: FAKE_AGENT_DELAY_MS (between stream events, default 5),
%% FAKE_AGENT_SLEEP_BEFORE_RESULT, FAKE_AGENT_SLEEP_AT_END (seconds),
%% FAKE_AGENT_HOLD_FILE (a path: each result line waits until that file
%% exists, so a test holds a turn open for exactly as long as it needs and
%% releases it by writing the file; a later turn of the same server finds
%% it there and runs straight through. Given up after 60 s).

main(Args) ->
    ok = io:setopts(standard_io, [binary, {encoding, latin1}]),
    Dir = filename:join(filename:dirname(escript:script_name()), "fixtures"),
    Ctx = #{
        dir => Dir,
        env => fun os:getenv/1,
        out => fun(IoData) -> io:put_chars(standard_io, IoData) end,
        sleep => fun timer:sleep/1,
        warn => fun(Format, FArgs) -> io:format(standard_error, Format, FArgs) end
    },
    ok = replay(Args, Ctx),
    Fixture = os:getenv("FAKE_AGENT_FIXTURE"),
    case file:read_file(filename:join(Dir, Fixture ++ ".stderr")) of
        {ok, Err} -> io:put_chars(standard_error, Err);
        _ -> ok
    end,
    Exit =
        case file:read_file(filename:join(Dir, Fixture ++ ".exit")) of
            {ok, X} -> binary_to_integer(string:trim(X));
            _ -> 0
        end,
    halt(Exit).

%% The replay itself, up to the stderr and the exit status: the fixture's
%% lines to `out`, then FAKE_AGENT_SLEEP_AT_END. `Ctx` brings the fixtures
%% folder and how to read the env, write a line, pause and warn, so the
%% test VM's replay server (`Alternera.FakeAgent.Server`) runs this same
%% code for a connected fake_agent.sh.
replay(Args, Ctx) ->
    Opts = parse_args(Args, #{}),
    Env = maps:get(env, Ctx),
    Fixture = Env("FAKE_AGENT_FIXTURE"),
    {ok, Bin} = file:read_file(filename:join(maps:get(dir, Ctx), Fixture ++ ".ndjson")),
    Session = maps:get(session, Opts, <<>>),
    State = #{
        ctx => Ctx,
        mcp => mcp_config(maps:get(mcp_config, Opts, undefined)),
        prompt_tool => maps:get(prompt_tool, Opts, undefined),
        allowed => maps:get(allowed, Opts, all),
        mcp_session => undefined,
        answers => #{},
        token => <<>>,
        delay => env_int(Ctx, "FAKE_AGENT_DELAY_MS", 5)
    },
    Lines = [L || L <- binary:split(Bin, <<"\n">>, [global]), L =/= <<>>],
    DocumentId = list_to_binary(env(Ctx, "FAKE_AGENT_DOCUMENT_ID", "")),
    lists:foldl(
        fun(Line, St) ->
            Subst = lists:foldl(
                fun({From, To}, Acc) -> binary:replace(Acc, From, To, [global]) end,
                Line,
                [
                    {<<"SESSION_ID">>, Session},
                    {<<"${DOCUMENT_ID}">>, DocumentId},
                    {<<"${TOKEN}">>, maps:get(token, St)}
                ]
            ),
            line(Subst, St)
        end,
        State,
        Lines
    ),
    sleep_env(Ctx, "FAKE_AGENT_SLEEP_AT_END"),
    ok.

parse_args([Flag, Value | Rest], Acc) when Flag =:= "--session-id"; Flag =:= "--resume" ->
    parse_args(Rest, Acc#{session => list_to_binary(Value)});
parse_args(["--mcp-config", Value | Rest], Acc) ->
    parse_args(Rest, Acc#{mcp_config => Value});
parse_args(["--allowedTools", Value | Rest], Acc) ->
    parse_args(Rest, Acc#{allowed => [list_to_binary(T) || T <- string:split(Value, ",", all)]});
parse_args(["--permission-prompt-tool", Value | Rest], Acc) ->
    parse_args(Rest, Acc#{prompt_tool => list_to_binary(Value)});
parse_args([_ | Rest], Acc) ->
    parse_args(Rest, Acc);
parse_args([], Acc) ->
    Acc.

mcp_config(undefined) ->
    undefined;
mcp_config(Arg) ->
    Json =
        case filelib:is_regular(Arg) of
            true -> element(2, file:read_file(Arg));
            false -> list_to_binary(Arg)
        end,
    case json:decode(Json) of
        #{<<"mcpServers">> := #{<<"alternera">> := Server}} ->
            Auth = maps:get(<<"Authorization">>, maps:get(<<"headers">>, Server, #{}), <<>>),
            {binary_to_list(maps:get(<<"url">>, Server)), binary_to_list(Auth)};
        _ ->
            undefined
    end.

line(Line, St) ->
    Decoded = json:decode(Line),
    case maps:get(<<"type">>, Decoded, undefined) of
        <<"stream_event">> ->
            out(St, Line),
            sleep(St, maps:get(delay, St)),
            St;
        <<"assistant">> ->
            out(St, Line),
            tool_uses(Decoded, St);
        <<"user">> ->
            out(St, splice(Decoded, St)),
            St;
        <<"result">> ->
            Ctx = maps:get(ctx, St),
            hold_env(Ctx, "FAKE_AGENT_HOLD_FILE"),
            sleep_env(Ctx, "FAKE_AGENT_SLEEP_BEFORE_RESULT"),
            out(St, Line),
            St;
        %% Not a CLI line: a pause in the replay (a model call that writes
        %% nothing for a while, a background task at work).
        <<"fake_sleep">> ->
            sleep(St, maps:get(<<"ms">>, Decoded, 0)),
            St;
        _ ->
            out(St, Line),
            St
    end.

out(#{ctx := #{out := Out}}, IoData) -> Out([IoData, $\n]).

sleep(#{ctx := Ctx}, Ms) -> ctx_sleep(Ctx, Ms).

ctx_sleep(#{sleep := Sleep}, Ms) -> Sleep(Ms).

tool_uses(Decoded, St) ->
    Content = maps:get(<<"content">>, maps:get(<<"message">>, Decoded, #{}), []),
    lists:foldl(fun tool_use/2, St, [U || #{<<"type">> := <<"tool_use">>} = U <- Content]).

tool_use(_Use, #{mcp := undefined} = St) ->
    St;
tool_use(#{<<"id">> := Id, <<"name">> := Name} = Use, St) ->
    Input = maps:get(<<"input">>, Use, #{}),
    case {Name, maps:get(prompt_tool, St)} of
        {<<"mcp__alternera__", Tool/binary>>, Prompt} when Prompt =/= undefined ->
            %% A proxy tool missing from --allowedTools asks first, as the CLI
            %% does; a deny is reported instead of the call.
            case ask_first(Name, Input, Id, Prompt, St) of
                {allowed, St1} ->
                    {Text, IsError, St2} = call(Tool, Input, St1),
                    answer(Id, Text, IsError, St2);
                {denied, Message, St1} ->
                    answer(Id, Message, true, St1)
            end;
        {<<"mcp__alternera__", Tool/binary>>, _} ->
            {Text, IsError, St1} = call(Tool, Input, St),
            answer(Id, Text, IsError, St1);
        {<<"mcp__", _/binary>>, _} ->
            St;
        {_, undefined} ->
            St;
        {_, <<"mcp__alternera__", PromptTool/binary>>} ->
            Args = #{<<"tool_name">> => Name, <<"input">> => Input, <<"tool_use_id">> => Id},
            {Text, _IsError, St1} = call(PromptTool, Args, St),
            case decode_or_text(Text) of
                #{<<"behavior">> := <<"allow">>} -> St1;
                #{<<"message">> := Message} -> answer(Id, Message, true, St1);
                _ -> answer(Id, Text, true, St1)
            end;
        _ ->
            St
    end.

ask_first(Name, Input, Id, Prompt, St) ->
    case maps:get(allowed, St) of
        Allowed when Allowed =:= all ->
            {allowed, St};
        Allowed ->
            case lists:member(Name, Allowed) of
                true ->
                    {allowed, St};
                false ->
                    <<"mcp__alternera__", PromptTool/binary>> = Prompt,
                    Args = #{<<"tool_name">> => Name, <<"input">> => Input, <<"tool_use_id">> => Id},
                    {Text, _IsError, St1} = call(PromptTool, Args, St),
                    case decode_or_text(Text) of
                        #{<<"behavior">> := <<"allow">>} -> {allowed, St1};
                        #{<<"message">> := Message} -> {denied, Message, St1};
                        _ -> {denied, Text, St1}
                    end
            end
    end.

decode_or_text(Text) ->
    try json:decode(Text) catch _:_ -> Text end.

answer(Id, Text, IsError, St) ->
    St1 = St#{answers := maps:put(Id, {Text, IsError}, maps:get(answers, St))},
    case decode_or_text(Text) of
        #{<<"token">> := Token} when is_binary(Token) -> St1#{token := Token};
        _ -> St1
    end.

splice(#{<<"message">> := #{<<"content">> := Content} = Message} = Decoded, St) ->
    Answers = maps:get(answers, St),
    Spliced =
        [
            case Block of
                #{<<"type">> := <<"tool_result">>, <<"tool_use_id">> := Id} when
                    is_map_key(Id, Answers)
                ->
                    {Text, IsError} = maps:get(Id, Answers),
                    Block#{<<"content">> => Text, <<"is_error">> => IsError};
                _ ->
                    Block
            end
         || Block <- Content
        ],
    json:encode(Decoded#{<<"message">> := Message#{<<"content">> := Spliced}});
splice(Decoded, _St) ->
    json:encode(Decoded).

%% One MCP call over HTTP, opening the MCP session first when needed.
%% Returns the first text content item and whether it is an error.
call(Tool, Args, St0) ->
    St = connect(St0),
    Request = #{
        <<"jsonrpc">> => <<"2.0">>,
        <<"id">> => 1,
        <<"method">> => <<"tools/call">>,
        <<"params">> => #{<<"name">> => Tool, <<"arguments">> => Args}
    },
    {Response, _Headers} = post(Request, St),
    case Response of
        #{<<"error">> := #{<<"message">> := Message}} ->
            {Message, true, St};
        #{<<"result">> := Result} ->
            Text =
                case maps:get(<<"content">>, Result, []) of
                    [#{<<"text">> := T} | _] -> T;
                    _ -> <<>>
                end,
            {Text, maps:get(<<"isError">>, Result, false), St};
        _ ->
            {<<"no answer">>, true, St}
    end.

connect(#{mcp_session := undefined} = St) ->
    {ok, _} = application:ensure_all_started(inets),
    Init = #{
        <<"jsonrpc">> => <<"2.0">>,
        <<"id">> => 0,
        <<"method">> => <<"initialize">>,
        <<"params">> => #{
            <<"protocolVersion">> => <<"2025-06-18">>,
            <<"capabilities">> => #{},
            <<"clientInfo">> => #{<<"name">> => <<"fake-agent">>, <<"version">> => <<"0.0.1">>}
        }
    },
    {_Response, Headers} = post(Init, St),
    St1 = St#{mcp_session := proplists:get_value("mcp-session-id", Headers, none)},
    _ = post(#{<<"jsonrpc">> => <<"2.0">>, <<"method">> => <<"notifications/initialized">>}, St1),
    St1;
connect(St) ->
    St.

post(Body, #{mcp := {Url, Auth}, mcp_session := Session, ctx := #{warn := Warn}}) ->
    Headers =
        [{"authorization", Auth}, {"accept", "application/json, text/event-stream"}] ++
            case Session of
                S when is_list(S) -> [{"mcp-session-id", S}];
                _ -> []
            end,
    Request = {Url, Headers, "application/json", iolist_to_binary(json:encode(Body))},
    case httpc:request(post, Request, [{timeout, 900000}], [{body_format, binary}]) of
        {ok, {{_, _Status, _}, RespHeaders, RespBody}} ->
            {decode_body(RespBody), RespHeaders};
        {error, Reason} ->
            Warn("fake agent: MCP request failed: ~p~n", [Reason]),
            {undefined, []}
    end.

%% The server answers JSON, or SSE with the JSON in a data: line.
decode_body(<<"{", _/binary>> = Body) ->
    json:decode(Body);
decode_body(Body) ->
    Data = [D || <<"data: ", D/binary>> <- binary:split(Body, <<"\n">>, [global])],
    case Data of
        [First | _] -> json:decode(First);
        [] -> undefined
    end.

env(#{env := Env}, Name, Default) ->
    case Env(Name) of
        false -> Default;
        Value -> Value
    end.

env_int(Ctx, Name, Default) ->
    case env(Ctx, Name, false) of
        false -> Default;
        "" -> Default;
        Value -> list_to_integer(Value)
    end.

sleep_env(Ctx, Name) ->
    case env(Ctx, Name, false) of
        false -> ok;
        "" -> ok;
        Value -> ctx_sleep(Ctx, round(list_to_float_or_int(Value) * 1000))
    end.

hold_env(Ctx, Name) ->
    case env(Ctx, Name, false) of
        false -> ok;
        "" -> ok;
        Path -> hold(Ctx, Path, 6000)
    end.

%% Polled every 10 ms, up to Tries times.
hold(_Ctx, _Path, 0) ->
    ok;
hold(Ctx, Path, Tries) ->
    case filelib:is_file(Path) of
        true ->
            ok;
        false ->
            ctx_sleep(Ctx, 10),
            hold(Ctx, Path, Tries - 1)
    end.

list_to_float_or_int(Value) ->
    try list_to_integer(Value) catch error:badarg -> list_to_float(Value) end.
