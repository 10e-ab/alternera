defmodule Alternera.Plugins.Script.AutoStream do
  @moduledoc """
  A Full body script that only maps the records of its own body, run per
  record as a Stream script is, with the same result: the body is not
  decoded into Lua tables whole, and the Luerl state goes back to the one
  after setup every `Lua.records_per_reset/0` records, so the store of
  tables stays small (`Plugins.Script`'s run).

  `derive/2` recognises the script by its parse tree (`Script.Reads`), in
  one of three forms, `base` being `res` (a response step) or `req`:

      local input = json.decode(res.body[, options])
      local output = map(input, function(r) … end)
      return json.encode(output)

      local input = json.decode(res.body[, options])
      return json.encode(map(input, function(r) … end))

      return json.encode(map(json.decode(res.body[, options]), function(r) … end))

  or a loop that edits the records in place:

      local input = json.decode(res.body[, options])
      for _, r in ipairs(input) do … end
      return json.encode(input)

  and nothing else at the top level. The encode may name the options that
  leave out nothing, `{ omit_nulls = "none", omit_empty = false }`, as the
  starter does. The loop's body is taken as the
  function of its record; it must leave the loop only at its end (no
  `break`, no `return` outside a function of its own) and never assign
  the record's name, and the index is not given to it. The function takes one parameter
  (`map` also passes the index, which `each` does not get) and must not
  carry anything from one record to the next or read the body: it may name
  only its own locals and the helpers and libraries in `@free_names`, and
  it assigns only to its own locals or to fields of them. Of `store`
  and `resources` it may call only what reads (`@read_calls`). A name it does
  not declare and that is not one of those (`input`, `res`, `vars`,
  `steps`, `outputs`, `pipeline`, a global of its own) leaves the script
  as it is.

  The result is a source that defines the function as `each`: the
  original, run once at setup with `map` and `json` standing in for
  capture (the decode returns an empty table, `map` keeps its function,
  the encode returns an empty string), then the real ones put back. The
  loop form's `each` runs the whole original for each record instead,
  with a `json` whose first decode gives a one-record array and whose
  encode of that array hands back its record; every other `json` call is
  the real one's. The original's lines keep their numbers, so an error in
  a record names the line the user wrote.
  """

  alias Alternera.Plugins.Script.Reads

  # What the record function may name without declaring it: the Script
  # helpers and the standard libraries, none of which keeps state between
  # records unless assigned to, which is refused.
  # `store` and `resources` are not among them: see `@read_calls`.
  @free_names ~w(obj arr map merge blank omit_blank fail json xml tenant
                 string table math utf8 os tostring tonumber type pairs ipairs next select
                 error assert pcall xpcall unpack rawlen setmetatable getmetatable)

  # What the record function may call of the tables that can write. A run
  # per record can stop half way and run the script again as written
  # (`Script.Lua`'s skips), so a write would be made twice; the table named
  # any other way could hold one.
  @read_calls %{"store" => ~w(get list), "resources" => ~w(get)}

  # A body in memory smaller than this runs the script as written: on
  # lists of small records, a run per record was the slower one up to
  # about 300 KB and two to three times the faster at 800 KB.
  @min_body_bytes 384 * 1024

  # One line, so the original's lines keep their numbers.
  @prelude "local __alternera_map, __alternera_json, __alternera_each = map, json; " <>
             "map = function(_, f) __alternera_each = f; return {} end; " <>
             "json = {decode = function() return {} end, encode = function() return \"\" end}; " <>
             "local function __alternera_script() "

  @postlude "\nend; __alternera_script(); " <>
              "map, json, each = __alternera_map, __alternera_json, __alternera_each\n"

  # The loop form runs the whole original once per record, with a `json`
  # whose first decode gives a one-record array and whose encode of that
  # array keeps the record; any other call of `json` is the real one's.
  # What a record's run keeps is local to its `each` call: an upvalue of
  # the setup assigned per record would read as state carried between
  # records (`Script.Lua`'s check after each reset).
  @loop_prelude "local __alternera_json = json; local function __alternera_script() "

  @loop_postlude "\nend; function each(__alternera_r) " <>
                   "local rows, out, first = nil, nil, true; " <>
                   "json = setmetatable({decode = function(...) " <>
                   "if first then first = false; rows = {__alternera_r}; return rows end " <>
                   "return __alternera_json.decode(...) end, encode = function(t, ...) " <>
                   "if t == rows then out = t[1]; return \"\" end " <>
                   "return __alternera_json.encode(t, ...) end}, {__index = __alternera_json}); " <>
                   "__alternera_script(); json = __alternera_json; return out end\n"

  @doc "The size from which a body held in memory is run per record."
  @spec min_body_bytes() :: pos_integer()
  def min_body_bytes, do: @min_body_bytes

  @doc """
  The per-record source of a mapping script on its own body, `base` being
  `"res"` or `"req"`; `:none` for any other script.
  """
  @spec derive(Reads.source(), String.t()) :: {:ok, String.t()} | :none
  def derive(source, base) when is_binary(source),
    do: derive({source, Reads.parsed(source)}, base)

  def derive({source, {:parsed, {:ok, {:functiondef, _line, _params, statements}}}}, base) do
    statements = Enum.reject(statements, &match?({:";", _line}, &1))

    with :none <- shape(statements, base),
         :none <- loop_shape(statements, base) do
      :none
    else
      {:ok, fun} ->
        if record_function?(fun), do: {:ok, @prelude <> source <> @postlude}, else: :none

      {:loop, fun} ->
        if record_function?(fun),
          do: {:ok, @loop_prelude <> source <> @loop_postlude},
          else: :none
    end
  end

  def derive({_source, _unparsed}, _base), do: :none

  # The three forms; the function of the `map` call.
  defp shape(
         [
           {:local, _l1, {:assign, _a1, [{:NAME, _n1, input}], [decode]}},
           {:local, _l2, {:assign, _a2, [{:NAME, _n2, output}], [map_call]}},
           {:return, _l3, [encode]}
         ],
         base
       ) do
    with true <- decoded?(decode, base),
         {:ok, {:NAME, _l, ^output}} <- encoded(encode),
         {:ok, {:NAME, _li, ^input}, fun} <- map_call(map_call),
         do: {:ok, fun},
         else: (_mismatch -> :none)
  end

  defp shape(
         [
           {:local, _l1, {:assign, _a1, [{:NAME, _n1, input}], [decode]}},
           {:return, _l2, [encode]}
         ],
         base
       ) do
    with true <- decoded?(decode, base),
         {:ok, map} <- encoded(encode),
         {:ok, {:NAME, _li, ^input}, fun} <- map_call(map),
         do: {:ok, fun},
         else: (_mismatch -> :none)
  end

  defp shape([{:return, _line, [encode]}], base) do
    with {:ok, map} <- encoded(encode),
         {:ok, decode, fun} <- map_call(map),
         true <- decoded?(decode, base),
         do: {:ok, fun},
         else: (_mismatch -> :none)
  end

  defp shape(_statements, _base), do: :none

  # The loop form: the records decoded, each edited in place by a
  # `for _, r in ipairs(…)` loop, the same array encoded. Its body, as a
  # function of the record, is the record function; it must leave the
  # loop only at its end (no `break`, no `return` outside a function of
  # its own) and never assign the record's name, which `each` hands back.
  defp loop_shape(
         [
           {:local, _l1, {:assign, _a1, [{:NAME, _n1, input}], [decode]}},
           {:for, line, [{:NAME, _il, _index}, {:NAME, _rl, record} = var], [ipairs], body},
           {:return, _l3, [encode]}
         ],
         base
       ) do
    with true <- decoded?(decode, base),
         true <-
           match?({:., _, {:NAME, _, "ipairs"}, {:functioncall, _, [{:NAME, _, ^input}]}}, ipairs),
         {:ok, {:NAME, _l, ^input}} <- encoded(encode),
         true <- loop_body?(body, record, false) do
      {:loop, {:functiondef, line, [var], body}}
    else
      _mismatch -> :none
    end
  end

  defp loop_shape(_statements, _base), do: :none

  # Whether a loop body leaves the loop only at its end and keeps the
  # record's name: walked through every node, a function of its own free
  # to return and break.
  defp loop_body?({:functiondef, _line, _params, body}, record, _in_function),
    do: loop_body?(body, record, true)

  defp loop_body?({:functiondef, _line, _name, _params, body}, record, _in_function),
    do: loop_body?(body, record, true)

  defp loop_body?({:return, _line, _values}, _record, false), do: false
  defp loop_body?({:break, _line}, _record, false), do: false

  defp loop_body?({:assign, _line, targets, values}, record, in_function) do
    not Enum.any?(targets, &match?({:NAME, _l, ^record}, &1)) and
      loop_body?(values, record, in_function) and loop_body?(targets, record, in_function)
  end

  defp loop_body?(node, record, in_function) when is_tuple(node),
    do: node |> Tuple.to_list() |> loop_body?(record, in_function)

  defp loop_body?(nodes, record, in_function) when is_list(nodes),
    do: Enum.all?(nodes, &loop_body?(&1, record, in_function))

  defp loop_body?(_leaf, _record, _in_function), do: true

  # `json.encode(<value>)`: the value.
  defp encoded(
         {:., _l, {:NAME, _jl, "json"},
          {:., _el, {:NAME, _nl, "encode"}, {:functioncall, _fl, [value | options]}}}
       ) do
    if options == [] or default_options?(options), do: {:ok, value}, else: :none
  end

  defp encoded(_value), do: :none

  # The options the starter spells out (`Script.Starter`), which leave out
  # nothing, as no options do. Any other table may, and a record's `each`
  # would encode without it.
  defp default_options?([{:table, _line, fields}]) do
    Enum.all?(fields, fn
      {:name_field, _fl, {:NAME, _nl, "omit_nulls"}, {:LITERALSTRING, _vl, "none"}} -> true
      {:name_field, _fl, {:NAME, _nl, "omit_empty"}, {false, _vl}} -> true
      _other -> false
    end)
  end

  defp default_options?(_options), do: false

  # `json.decode(<base>.body)` or `json.decode(<base>.body, {…})`.
  defp decoded?(
         {:., _l, {:NAME, _jl, "json"},
          {:., _dl, {:NAME, _nl, "decode"}, {:functioncall, _fl, [body | options]}}},
         base
       ) do
    match?({:., _bl, {:NAME, _rl, ^base}, {:NAME, _kl, "body"}}, body) and
      (options == [] or match?([{:table, _tl, _fields}], options))
  end

  defp decoded?(_value, _base), do: false

  # `map(<list>, function(r) … end)`: the list and the function, which
  # takes one parameter.
  defp map_call(
         {:., _l, {:NAME, _ml, "map"},
          {:functioncall, _fl, [list, {:functiondef, _dl, [_param], _body} = fun]}}
       ),
       do: {:ok, list, fun}

  defp map_call(_value), do: :none

  # ── the record function ─────────────────────────────────────────────

  defp record_function?({:functiondef, _line, params, body}) do
    case block(body, declare(MapSet.new(), params)) do
      {:ok, _scope} -> true
      :refused -> false
    end
  end

  # A block's statements in order, each `local` in scope for those after
  # it.
  defp block(statements, scope) do
    Enum.reduce_while(statements, {:ok, scope}, fn statement, {:ok, scope} ->
      case statement(statement, scope) do
        {:ok, scope} -> {:cont, {:ok, scope}}
        :refused -> {:halt, :refused}
      end
    end)
  end

  defp statement({:local, _line, {:functiondef, line, name, params, body}}, scope) do
    scope = declare(scope, [name])
    with :ok <- expr({:functiondef, line, params, body}, scope), do: {:ok, scope}
  end

  defp statement({:local, _line, {:assign, _l, names, values}}, scope) do
    with :ok <- exprs(values, scope), do: {:ok, declare(scope, names)}
  end

  defp statement({:assign, _line, targets, values}, scope) do
    with :ok <- exprs(values, scope),
         :ok <- all(targets, &target(&1, scope)),
         do: {:ok, scope}
  end

  # `function name() … end` assigns a global (or a field of one).
  defp statement({:functiondef, _line, name, params, body}, scope) do
    with :ok <- target(name, scope),
         :ok <- expr({:functiondef, 0, params, body}, scope),
         do: {:ok, scope}
  end

  defp statement({:block, _line, body}, scope), do: inner(body, scope)

  defp statement({:while, _line, condition, body}, scope) do
    with :ok <- expr(condition, scope), do: inner(body, scope)
  end

  defp statement({:repeat, _line, body, condition}, scope) do
    with {:ok, inside} <- block(body, scope),
         :ok <- expr(condition, inside),
         do: {:ok, scope}
  end

  defp statement({:if, _line, branches, otherwise}, scope) do
    with :ok <-
           all(branches, fn {condition, body} ->
             with :ok <- expr(condition, scope), {:ok, _scope} <- block(body, scope), do: :ok
           end),
         do: inner(otherwise, scope)
  end

  defp statement({:for, _line, {:NAME, _l, _name} = var, from, to, body}, scope),
    do: for_loop([var], [from, to], body, scope)

  defp statement({:for, _line, {:NAME, _l, _name} = var, from, to, step, body}, scope),
    do: for_loop([var], [from, to, step], body, scope)

  defp statement({:for, _line, names, values, body}, scope) when is_list(names),
    do: for_loop(names, values, body, scope)

  defp statement({:return, _line, values}, scope) do
    with :ok <- exprs(values, scope), do: {:ok, scope}
  end

  defp statement({:break, _line} = _statement, scope), do: {:ok, scope}
  defp statement({:";", _line}, scope), do: {:ok, scope}

  # A call or a chain used as a statement.
  defp statement({:., _line, _prefix, _suffix} = call, scope) do
    with :ok <- expr(call, scope), do: {:ok, scope}
  end

  # `goto`, labels and anything else the walk does not know.
  defp statement(_other, _scope), do: :refused

  defp inner(body, scope) do
    case block(body, scope) do
      {:ok, _inside} -> {:ok, scope}
      :refused -> :refused
    end
  end

  defp for_loop(names, values, body, scope) do
    with :ok <- exprs(values, scope), do: inner(body, declare(scope, names))
  end

  # An assignment target: a local, or a field of a chain that starts at
  # one.
  defp target({:NAME, _line, name}, scope), do: if(local?(scope, name), do: :ok, else: :refused)

  defp target({:., _line, {:NAME, _l, name}, suffix}, scope) do
    if local?(scope, name), do: suffix(suffix, scope), else: :refused
  end

  defp target(_other, _scope), do: :refused

  defp exprs(values, scope), do: all(values, &expr(&1, scope))

  defp expr({:NAME, _line, name}, scope),
    do: if(local?(scope, name) or name in @free_names, do: :ok, else: :refused)

  defp expr({:functiondef, _line, params, body}, scope) do
    case block(body, declare(scope, params)) do
      {:ok, _inside} -> :ok
      :refused -> :refused
    end
  end

  defp expr({:., _line, {:NAME, _l, table}, suffix}, scope)
       when is_map_key(@read_calls, table) do
    if local?(scope, table) or called(suffix) in @read_calls[table],
      do: suffix(suffix, scope),
      else: :refused
  end

  defp expr({:., _line, prefix, suffix}, scope) do
    with :ok <- expr(prefix, scope), do: suffix(suffix, scope)
  end

  defp expr({:table, _line, fields}, scope), do: all(fields, &field(&1, scope))

  defp expr(node, scope) when is_tuple(node), do: node |> Tuple.to_list() |> exprs(scope)
  defp expr(nodes, scope) when is_list(nodes), do: exprs(nodes, scope)
  defp expr(_leaf, _scope), do: :ok

  # The function a chain calls first (`get` of `store.get(…).name`), or nil.
  defp called({:., _line, {:NAME, _l, name}, {:functioncall, _c, _args}}), do: name

  defp called({:., _line, {:NAME, _l, name}, {:., _r, {:functioncall, _c, _args}, _rest}}),
    do: name

  defp called(_suffix), do: nil

  # A table constructor's field: `name = v` names no variable.
  defp field({:name_field, _line, {:NAME, _l, _key}, value}, scope), do: expr(value, scope)
  defp field({:exp_field, _line, key, value}, scope), do: exprs([key, value], scope)
  defp field({:exp_field, _line, value}, scope), do: expr(value, scope)
  defp field(other, scope), do: expr(other, scope)

  # The fields of a chain are not variables; a key and a call's
  # arguments are walked.
  defp suffix({:., _line, first, rest}, scope) do
    with :ok <- item(first, scope), do: suffix(rest, scope)
  end

  defp suffix(item, scope), do: item(item, scope)

  defp item({:NAME, _line, _field}, _scope), do: :ok
  defp item({:key_field, _line, key}, scope), do: expr(key, scope)
  defp item({:functioncall, _line, args}, scope), do: exprs(args, scope)
  defp item({:methodcall, _line, _name, args}, scope), do: exprs(args, scope)
  defp item(other, scope), do: expr(other, scope)

  defp declare(scope, names) do
    Enum.reduce(names, scope, fn
      {:NAME, _line, name}, scope -> MapSet.put(scope, name)
      {{:NAME, _line, name}, _attribute}, scope -> MapSet.put(scope, name)
      _vararg, scope -> scope
    end)
  end

  defp local?(scope, name), do: MapSet.member?(scope, name)

  defp all(items, check),
    do: Enum.reduce_while(items, :ok, fn item, :ok -> step(check.(item)) end)

  defp step(:ok), do: {:cont, :ok}
  defp step({:ok, _scope}), do: {:cont, :ok}
  defp step(:refused), do: {:halt, :refused}
end
