-module(my_script_core).
-compile([no_auto_import, nowarn_ignored, nowarn_unused_vars, nowarn_unused_function, nowarn_nomatch, inline]).
-export([parse/1, apply_op/2, stores/1, pipelines/1]).
-export_type([op/0]).
-moduledoc(~" The language of My Script. A script has one instruction per line, and a
 line that starts with `#` is a comment:

     upper
     prefix \"hello \"
     replace \"a\" \"b\"
     count \"visits\" \"total\"
     call \"other pipeline\"

 `call` starts from the body the step got, so it comes first in a script
 that edits the body.").

-type op() :: upper | lower | trim | {prefix, binary()} | {suffix, binary()} | {replace, binary(), binary()} | {count, binary(), binary()} | {call, binary()}.

-spec parse_line(binary()) -> {ok, op()} | {error, binary()}.
parse_line(Line) ->
    case gleam@string:split(Line, ~"\"") of
        [~"upper"] ->
            {ok, upper};

        [~"lower"] ->
            {ok, lower};

        [~"trim"] ->
            {ok, trim};

        [~"prefix ", Text, ~""] ->
            {ok, {prefix, Text}};

        [~"suffix ", Text@1, ~""] ->
            {ok, {suffix, Text@1}};

        [~"replace ", From, ~" ", To, ~""] ->
            {ok, {replace, From, To}};

        [~"count ", Store, ~" ", Key, ~""] ->
            {ok, {count, Store, Key}};

        [~"call ", Pipeline, ~""] ->
            {ok, {call, Pipeline}};

        _ ->
            {error, <<"not an instruction: "/utf8, Line/binary>>}
    end.

-spec parse(binary()) -> {ok, list(op())} | {error, binary()}.
-doc(~" The instructions of a script, or the first line that is not one.").
parse(Source) ->
    _pipe = Source,
    _pipe@1 = gleam@string:split(_pipe, ~"\n"),
    _pipe@2 = gleam@list:index_map(_pipe@1, fun(Line, Index) ->
        {Index + 1, gleam@string:trim(Line)}
    end),
    _pipe@3 = gleam@list:filter(_pipe@2, fun(Line) ->
        (erlang:element(2, Line) /= ~"") andalso not gleam_stdlib:string_starts_with(erlang:element(2, Line), ~"#")
    end),
    gleam@list:try_map(_pipe@3, fun(Line) ->
        _pipe@4 = parse_line(erlang:element(2, Line)),
        gleam@result:map_error(_pipe@4, fun(Why) ->
            <<<<<<"line "/utf8, (erlang:integer_to_binary(erlang:element(1, Line)))/binary>>/binary, ": "/utf8>>/binary, Why/binary>>
        end)
    end).

-spec apply_op(op(), binary()) -> binary().
-doc(~" An instruction that needs only the body, on the body. The others are the
 proxy's to run: they come back as they went in.").
apply_op(Op, Body) ->
    case Op of
        upper ->
            string:uppercase(Body);

        lower ->
            string:lowercase(Body);

        trim ->
            gleam@string:trim(Body);

        {prefix, Text} ->
            <<Text/binary, Body/binary>>;

        {suffix, Text@1} ->
            <<Body/binary, Text@1/binary>>;

        {replace, From, To} ->
            gleam@string:replace(Body, From, To);

        {count, _, _} ->
            Body;

        {call, _} ->
            Body
    end.

-spec stores(list(op())) -> list(binary()).
-doc(~" The stores a script writes.").
stores(Ops) ->
    _pipe = gleam@list:filter_map(Ops, fun(Op) ->
        case Op of
            {count, Store, _} ->
                {ok, Store};

            _ ->
                {error, nil}
        end
    end),
    gleam@list:unique(_pipe).

-spec pipelines(list(op())) -> list(binary()).
-doc(~" The pipelines a script calls.").
pipelines(Ops) ->
    _pipe = gleam@list:filter_map(Ops, fun(Op) ->
        case Op of
            {call, Pipeline} ->
                {ok, Pipeline};

            _ ->
                {error, nil}
        end
    end),
    gleam@list:unique(_pipe).

