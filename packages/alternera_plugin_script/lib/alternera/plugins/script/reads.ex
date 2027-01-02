defmodule Alternera.Plugins.Script.Reads do
  @moduledoc """
  What a Script reads of the exchange, found in its text before it runs,
  so a codec holds a body only for a script that reads it: a request
  script that never names `req.body` and writes a header holds no request
  body and does not delay the request head, and a response script that
  never names `req.body` does not keep the request body until the
  response.

  `analyse/1` scans and parses the script (`luerl_scan`, `luerl_parse`)
  once, when the step is prepared, and walks the tree. Luerl parses
  `req.body` and `req["body"]` as a `.` node whose prefix is the name
  `req` and whose first field is `body`; each such use records the field.
  Any other use of `req` or `res` (`local r = req`, `req[k]`, `req` passed
  to a function or returned, `req = …` assigned) and any
  use of a name that reaches globals indirectly (`_G`, `_ENV`, `rawget`,
  `load`, …) makes the result `unknown`: the step then holds every body
  its direction allows, the cost without the analysis, never a body it
  needed and did not get. A script that does not parse is `unknown` too
  (`init/1` refuses it anyway).

  The walk follows Lua's scopes: a `local`, a function parameter or a
  loop variable named `req`, `res`, `steps`, `vars`, `input`, `context` or
  one of the indirect names is the script's own variable from its
  declaration to the end of its block, and its uses are not the global's.
  `local call, res = err.request, err.response` and then `res.body` reads
  the failed call's response, not the exchange's, and holds no body.

  `steps.<id>.<output>` and `steps["<id>"].<output>` (`Plugins.Script`'s
  read-only `steps` table, `Plugin.StepOutputs`) are recorded as
  `"steps.<id>.<output>"`, and `steps.<id>` used whole as `"steps.<id>"`
  (any output of it), so the runner keeps only the outputs later steps
  read. `steps` reached in a way the walk cannot follow (`steps[k]`,
  `local s = steps`, `steps` passed to a function) and the indirect names
  set `steps_unknown`: the script may read any step's output. It does not
  make the result `unknown`: reading a step output reads no body.
  `input.<name>` and `input["<name>"]`, an input of a called pipeline
  (`Pipelines.CallInputs`) or a wrapper's inner parameter, are
  recorded as `"input.<name>"`. `context.<name>` and `context["<name>"]`
  are recorded as `"context.<name>"`, and `context` reached any other way
  (`context[k]`, `pairs(context)`, `local c = context`) as `"context"`
  (`reads_whole_context?/1`).

  The result is plain data, part of the step's prepared settings: the
  compiler embeds it, and no request parses anything.
  """

  @typedoc """
  The fields of `req` and `res` the script names (`"req.body"`,
  `"res.headers"`), `"vars"` when it uses the variables and the step
  outputs it reads (`"steps.<id>.<output>"`), sorted; whether it reaches
  `req` or `res` in a way the walk cannot follow (`unknown`), and
  `steps_unknown: true`, present only then, when it so reaches `steps`.
  """
  @type t :: %{
          required(:fields) => [String.t()],
          required(:unknown) => boolean(),
          optional(:steps_unknown) => true
        }

  @bases ["req", "res"]
  @indirect ~w(_G _ENV rawget rawset rawequal load loadstring dofile require getfenv setfenv debug)
  # The globals whose chains the walk reads: `steps.id.output`,
  # `input.name`, `context.name`.
  @tables ~w(steps input context)
  # The names the walk treats apart when they are not the script's own.
  @special @bases ++ @indirect ++ ~w(steps vars context)

  @typedoc """
  A script as the readers here take it: its text, or `parsed/1` of it, so
  a caller that asks several questions parses it once.
  """
  alias Alternera.Plugins.Script.Memo

  @type source :: String.t() | {:parsed, {:ok, term()} | :error}

  @tenant_call ~r/tenant\s*\.\s*(var|secret)\s*\(?\s*(?:"([A-Z0-9_]+)"|'([A-Z0-9_]+)')?/

  @tenant_word ~r/(?<![A-Za-z0-9_])tenant(?![A-Za-z0-9_])/
  # `@tenant_call` where `tenant` is the whole name, so a call on
  # `mytenant` counts as neither.
  @tenant_word_call ~r/(?<![A-Za-z0-9_])tenant\s*\.\s*(?:var|secret)\b/

  @doc """
  Whether `source` may read the tenant's variables: it names the global
  `tenant` anywhere (`tenant.var(name)`, `tenant["secret"]`, `local t =
  tenant`), comments and strings included. The runner loads the tenant's
  variable scope only for such a script; one that reaches the table without
  naming it (`_G["ten" .. "ant"]`) finds no variables, and its call fails
  `unresolved_variable`.
  """
  @spec tenant_vars?(String.t()) :: boolean()
  def tenant_vars?(source) when is_binary(source), do: Regex.match?(@tenant_word, source)

  @doc """
  Whether `source` names `tenant` other than in the `tenant.var(...)` and
  `tenant.secret(...)` calls `literal_names/1` reads (an alias, an index,
  a comment): what such a use reads, a secret among them, cannot be seen.
  """
  @spec tenant_unseen?(String.t()) :: boolean()
  def tenant_unseen?(source) when is_binary(source),
    do: length(Regex.scan(@tenant_word, source)) > length(Regex.scan(@tenant_word_call, source))

  @doc """
  The tenant variables `source` reads, by kind: the names its
  `tenant.var(...)` and `tenant.secret(...)` calls pass as a string
  literal, and `dynamic: true` when a call passes anything else (a name
  built while the script runs).
  """
  @spec literal_names(String.t()) :: %{
          plain: [String.t()],
          secret: [String.t()],
          dynamic: boolean()
        }
  def literal_names(source) when is_binary(source) do
    Regex.scan(@tenant_call, source)
    |> Enum.reduce(%{plain: [], secret: [], dynamic: false}, fn match, acc ->
      kind = if Enum.at(match, 1) == "secret", do: :secret, else: :plain

      case Enum.find(Enum.drop(match, 2), &(&1 not in [nil, ""])) do
        nil -> %{acc | dynamic: true}
        name -> Map.update!(acc, kind, &Enum.uniq(&1 ++ [name]))
      end
    end)
  end

  # `pipeline.call("x")`, or the function passed on with its name as the
  # next argument: `pcall(pipeline.call, "x", inputs)`. In either quote.
  @pipeline_call ~r/pipeline\.call\s*[(,]\s*(?:"([^"\\\n]*)"|'([^'\\\n]*)')/
  @store_read ~r/store\.(?:get|list)\(\s*(?:"([A-Za-z0-9_.-]{1,64})"|'([A-Za-z0-9_.-]{1,64})')/
  @store_write ~r/store\.(?:put|update)\(\s*(?:"([A-Za-z0-9_.-]{1,64})"|'([A-Za-z0-9_.-]{1,64})')/

  @doc """
  The literal names a script passes to `pipeline.call`, called directly or
  through `pcall`, each once in the order of the source. A name the script
  builds at run time cannot be seen.
  """
  @spec call_targets(String.t()) :: [String.t()]
  def call_targets(source), do: source |> literals(@pipeline_call) |> Enum.uniq()

  @doc "The store names a script reads and writes literally: `{reads, writes}`."
  @spec store_names(String.t()) :: {[String.t()], [String.t()]}
  def store_names(source), do: {literals(source, @store_read), literals(source, @store_write)}

  defp literals(source, regex) do
    regex
    |> Regex.scan(source, capture: :all_but_first)
    |> Enum.map(fn match -> Enum.find(match, &(&1 != "")) end)
    |> Enum.reject(&is_nil/1)
  end

  @doc "The script parsed once, for the other functions here."
  @spec parsed(String.t()) :: {:parsed, {:ok, term()} | :error}
  def parsed(source) when is_binary(source), do: {:parsed, parse(source)}

  @doc "Analyses a script's text; see the module doc."
  @spec analyse(source()) :: t()
  def analyse({:parsed, _parsed} = parsed), do: analysed(parsed)

  def analyse(source) when is_binary(source),
    do: Memo.fetch(:analyse, source, fn -> analysed(source) end)

  defp analysed(source) do
    case parse(source) do
      {:ok, chunk} ->
        {fields, unknown, steps_unknown} =
          walk(chunk, MapSet.new(), {MapSet.new(), false, false})

        result = %{fields: fields |> MapSet.to_list() |> Enum.sort(), unknown: unknown}
        if steps_unknown, do: Map.put(result, :steps_unknown, true), else: result

      :error ->
        %{fields: [], unknown: true}
    end
  end

  @doc """
  Whether the script reads `base`'s body (`"req"` or `"res"`), as a
  string or through its JSON document, as far as the analysis can tell:
  an `unknown` result reads every body.
  """
  @spec reads_body?(t(), String.t()) :: boolean()
  def reads_body?(analysis, base),
    do: reads_body_text?(analysis, base) or reads_json?(analysis, base)

  @doc """
  Whether the script reads `base`'s body as a string (`req.body`): an
  `unknown` result may.
  """
  @spec reads_body_text?(t(), String.t()) :: boolean()
  def reads_body_text?(%{unknown: true}, _base), do: true
  def reads_body_text?(%{fields: fields}, base), do: "#{base}.body" in fields

  @doc """
  Whether the script reads `base`'s body through its JSON document
  (`req.json`): an `unknown` result may.
  """
  @spec reads_json?(t(), String.t()) :: boolean()
  def reads_json?(%{unknown: true}, _base), do: true
  def reads_json?(%{fields: fields}, base), do: "#{base}.json" in fields

  @doc """
  Whether the script uses the `context` table itself rather than a named
  value of it, so that what it reads cannot be listed by name. The walk
  does not follow `_G` or `rawget` here: a script reaching `context`
  through them is not one.
  """
  @spec reads_whole_context?(t()) :: boolean()
  def reads_whole_context?(%{fields: fields}), do: "context" in fields

  @doc """
  Whether the script defines a top-level global `each`, a record script
  (`Plugins.Script`): `function each(r) … end` or `each = function(r) … end`
  in the chunk itself. A `local` one, one inside a function, `M.each` and
  a script that does not parse are not.
  """
  @spec each?(source()) :: boolean()
  def each?(source), do: defines?(source, "each")

  @doc """
  The script's `stream { from = "$.rows", as = "lines" }` line: a
  top-level call of `stream` with a table of literal strings, read before
  the body arrives; `omit_nulls` and `omit_empty` (`Alternera.Plugin.JsonOmit`) may be
  given too. `{:ok, %{from: from, as: as, omit_nulls: …, omit_empty: …}}`
  (each nil when not given), `:none` without such a line, `{:error, message}` for one the
  proxy cannot read before running the script (a value that is not a
  literal string, an unknown key, the line twice).
  """
  @spec stream(source()) ::
          {:ok,
           %{
             from: String.t() | nil,
             as: String.t() | nil,
             omit_nulls: String.t() | nil,
             omit_empty: boolean() | nil
           }}
          | :none
          | {:error, String.t()}
  def stream(source) do
    case parse(source) do
      {:ok, {:functiondef, _line, _params, body}} ->
        case Enum.filter(body, &stream_call?/1) do
          [] -> :none
          [{:., _line, _name, {:functioncall, _l, args}}] -> stream_args(args)
          _several -> {:error, "stream is declared more than once"}
        end

      :error ->
        :none
    end
  end

  defp stream_call?({:., _line, {:NAME, _l, "stream"}, {:functioncall, _fl, _args}}), do: true
  defp stream_call?(_statement), do: false

  @stream_strings ~w(from as omit_nulls)

  defp stream_args([{:table, _line, fields}]) do
    initial = %{from: nil, as: nil, omit_nulls: nil, omit_empty: nil}

    Enum.reduce_while(fields, {:ok, initial}, fn
      {:name_field, _l, {:NAME, _nl, key}, {:LITERALSTRING, _sl, value}}, {:ok, acc}
      when key in @stream_strings ->
        {:cont, {:ok, Map.put(acc, String.to_existing_atom(key), value)}}

      {:name_field, _l, {:NAME, _nl, "omit_empty"}, {boolean, _bl}}, {:ok, acc}
      when is_boolean(boolean) ->
        {:cont, {:ok, Map.put(acc, :omit_empty, boolean)}}

      {:name_field, _l, {:NAME, _nl, key}, _value}, _acc when key in @stream_strings ->
        {:halt,
         {:error, "stream's #{key} must be a literal string, read before the body arrives"}}

      {:name_field, _l, {:NAME, _nl, "omit_empty"}, _value}, _acc ->
        {:halt,
         {:error, "stream's omit_empty must be true or false, read before the body arrives"}}

      {:name_field, _l, {:NAME, _nl, key}, _value}, _acc ->
        {:halt, {:error, "stream takes from, as, omit_nulls and omit_empty, not #{key}"}}

      _other, _acc ->
        {:halt,
         {:error, "stream takes named fields: stream { from = \"$.rows\", as = \"lines\" }"}}
    end)
  end

  defp stream_args(_args),
    do: {:error, "stream takes one table: stream { from = \"$.rows\", as = \"lines\" }"}

  @doc """
  The top-level global functions among `names` the script defines, as
  `each?/1` finds `each`: `defines(source, ["head", "tail"])` for a
  record script's hooks on the keys around its array.
  """
  @spec defines(source(), [String.t()]) :: [String.t()]
  def defines(source, names) do
    case parse(source) do
      {:ok, {:functiondef, _line, _params, body}} ->
        Enum.filter(names, fn name -> Enum.any?(body, &defines_name?(&1, name)) end)

      :error ->
        []
    end
  end

  defp defines?(source, name), do: defines(source, [name]) == [name]

  @doc """
  How many parameters the script's top-level global function `name`
  declares (a `...` counts as one), or nil when it defines none:
  `tail(t, stats, h)` is 3.
  """
  @spec arity(source(), String.t()) :: non_neg_integer() | nil
  def arity(source, name) do
    case parse(source) do
      {:ok, {:functiondef, _line, _params, body}} ->
        Enum.find_value(body, fn
          {:functiondef, _l, {:NAME, _nl, ^name}, params, _body} -> length(params)
          {:assign, _l, [{:NAME, _nl, ^name}], [{:functiondef, _, params, _}]} -> length(params)
          _other -> nil
        end)

      :error ->
        nil
    end
  end

  # `outputs.name =`, not `==`: a name the script sets in its outputs table.
  @output_assignment ~r/\boutputs\.([A-Za-z_][A-Za-z0-9_]*)\s*=(?!=)/

  @doc """
  The names the script sets in its `outputs` table with `outputs.<name> =`,
  first seen first: suggestions for the editor's To list keys, read from
  the text. A name set another way (`outputs["x-y"]`, a loop) is not
  found, and the script may still set it.
  """
  @spec output_names(String.t() | nil) :: [String.t()]
  def output_names(source) when is_binary(source) do
    Regex.scan(@output_assignment, source, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  def output_names(_source), do: []

  @doc "Whether the script names `pipeline.call`."
  @spec calls_pipeline?(source()) :: boolean()
  def calls_pipeline?(source) do
    case parse(source) do
      {:ok, chunk} -> names_pipeline_call?(chunk)
      :error -> false
    end
  end

  defp parse({:parsed, parsed}), do: parsed

  # Kept by the source (`Script.Memo`): every hook that reads the source
  # parses it.
  defp parse(source) when is_binary(source),
    do: Memo.fetch(:parse, source, fn -> scan_and_parse(source) end)

  defp scan_and_parse(source) do
    with {:ok, tokens, _end} <- :luerl_scan.string(String.to_charlist(source)),
         {:ok, chunk} <- :luerl_parse.chunk(tokens) do
      {:ok, chunk}
    else
      _error -> :error
    end
  rescue
    _error -> :error
  end

  defp defines_name?({:functiondef, _line, {:NAME, _name_line, name}, _params, _body}, name),
    do: true

  defp defines_name?(
         {:assign, _line, [{:NAME, _name_line, name}], [{:functiondef, _, _, _}]},
         name
       ),
       do: true

  defp defines_name?(_statement, _name), do: false

  defp names_pipeline_call?({:., _line, {:NAME, _l, "pipeline"}, suffix}),
    do: first_field(suffix) == {:ok, "call"} or names_pipeline_call?(suffix)

  defp names_pipeline_call?(node) when is_tuple(node),
    do: node |> Tuple.to_list() |> names_pipeline_call?()

  defp names_pipeline_call?(nodes) when is_list(nodes),
    do: Enum.any?(nodes, &names_pipeline_call?/1)

  defp names_pipeline_call?(_leaf), do: false

  @doc "The analysis in words, for the editor: `\"req.headers, res.body\"`."
  @spec describe(t()) :: String.t()
  def describe(%{unknown: true}), do: "anything (every body its direction allows is held)"
  def describe(%{fields: []}), do: "nothing of the exchange"
  def describe(%{fields: fields}), do: Enum.join(fields, ", ")

  # The walk is lexical: `shadow` holds the names a `local`, a function
  # parameter or a loop variable declares in scope, and such a name is
  # the script's own variable, not the global it hides. `local res =
  # err.response` then `res.body` reads no response body. A block's
  # statements add their locals for the statements after them, and a
  # block's locals end with it.

  # A function: its parameters are in scope in its body.
  defp walk({:functiondef, _line, params, body}, shadow, acc),
    do: walk_block(body, declare(shadow, params), acc) |> elem(0)

  # `function name(…)` / `function a.b:c(…)`: the name is assigned to, as
  # `name = function(…)` would be.
  defp walk({:functiondef, line, name, params, body}, shadow, acc),
    do: walk({:functiondef, line, params, body}, shadow, walk(name, shadow, acc))

  # `req.field…` / `req["field"]…`: the first field is what is read.
  defp walk({:., _line, {:NAME, _name_line, base}, suffix}, shadow, acc)
       when base in @bases do
    if MapSet.member?(shadow, base) do
      walk_suffix(suffix, shadow, acc)
    else
      acc =
        case first_field(suffix) do
          {:ok, field} -> record(acc, "#{base}.#{field}")
          :error -> unknown(acc)
        end

      walk_suffix(suffix, shadow, acc)
    end
  end

  # A chain on a name the script declared itself: only its keys and
  # arguments are walked.
  defp walk({:., _line, {:NAME, _name_line, name}, suffix}, shadow, acc)
       when name in @tables do
    if MapSet.member?(shadow, name),
      do: walk_suffix(suffix, shadow, acc),
      else: walk_table(name, suffix, shadow, acc)
  end

  defp walk({:., _line, prefix, suffix}, shadow, acc),
    do: walk_suffix(suffix, shadow, walk(prefix, shadow, acc))

  defp walk({:NAME, _line, name}, shadow, acc) when name in @special do
    cond do
      MapSet.member?(shadow, name) -> acc
      name in @bases -> unknown(acc)
      name in @indirect -> acc |> unknown() |> steps_unknown()
      name == "steps" -> steps_unknown(acc)
      name in ["vars", "context"] -> record(acc, name)
    end
  end

  defp walk(node, shadow, acc) when is_tuple(node),
    do: node |> Tuple.to_list() |> walk(shadow, acc)

  defp walk(nodes, shadow, acc) when is_list(nodes),
    do: Enum.reduce(nodes, acc, &walk(&1, shadow, &2))

  defp walk(_leaf, _shadow, acc), do: acc

  # `steps.id.output…` / `steps["id"].output…`: the step and the output.
  defp walk_table("steps", suffix, shadow, acc) do
    acc =
      case {first_field(suffix), second_field(suffix)} do
        {{:ok, id}, {:ok, output}} -> record(acc, "steps.#{id}.#{output}")
        {{:ok, id}, _whole_or_computed} -> record(acc, "steps.#{id}")
        {:error, _second} -> steps_unknown(acc)
      end

    walk_suffix(suffix, shadow, acc)
  end

  # `input.name…` / `input["name"]…`: the input a called pipeline reads
  # (`Pipelines.CallInputs`), for the Call editor's fields.
  defp walk_table("input", suffix, shadow, acc) do
    acc =
      case first_field(suffix) do
        {:ok, name} -> record(acc, "input.#{name}")
        :error -> acc
      end

    walk_suffix(suffix, shadow, acc)
  end

  # `context.name…` / `context["name"]…`: a context value the script reads
  # (spec 063), for the save's check that a pipeline around declares it.
  defp walk_table("context", suffix, shadow, acc) do
    acc =
      case first_field(suffix) do
        {:ok, name} -> record(acc, "context.#{name}")
        :error -> record(acc, "context")
      end

    walk_suffix(suffix, shadow, acc)
  end

  # A block's statements in order, each `local` in scope for the ones
  # after it. Returns the walk and the names in scope at its end (a
  # `repeat`'s condition sees its body's locals).
  defp walk_block(statements, shadow, acc) do
    Enum.reduce(statements, {acc, shadow}, fn statement, {acc, shadow} ->
      walk_statement(statement, shadow, acc)
    end)
  end

  # `local function name(…)`: the name is in scope in its own body.
  defp walk_statement({:local, _line, {:functiondef, line, name, params, body}}, shadow, acc) do
    shadow = declare(shadow, [name])
    {walk({:functiondef, line, params, body}, shadow, acc), shadow}
  end

  # `local a, b = …`: the values are read before the names exist.
  defp walk_statement({:local, _line, {:assign, _l, names, values}}, shadow, acc),
    do: {walk(values, shadow, acc), declare(shadow, names)}

  defp walk_statement({:block, _line, body}, shadow, acc),
    do: {body |> walk_block(shadow, acc) |> elem(0), shadow}

  defp walk_statement({:while, _line, condition, body}, shadow, acc) do
    acc = walk(condition, shadow, acc)
    {body |> walk_block(shadow, acc) |> elem(0), shadow}
  end

  defp walk_statement({:repeat, _line, body, condition}, shadow, acc) do
    {acc, inner} = walk_block(body, shadow, acc)
    {walk(condition, inner, acc), shadow}
  end

  defp walk_statement({:if, _line, branches, otherwise}, shadow, acc) do
    acc =
      Enum.reduce(branches, acc, fn {condition, body}, acc ->
        acc = walk(condition, shadow, acc)
        body |> walk_block(shadow, acc) |> elem(0)
      end)

    {otherwise |> walk_block(shadow, acc) |> elem(0), shadow}
  end

  # `for i = a, b[, c] do … end`
  defp walk_statement({:for, _line, {:NAME, _l, _name} = var, from, to, body}, shadow, acc),
    do: {walk_for([var], [from, to], body, shadow, acc), shadow}

  defp walk_statement({:for, _line, {:NAME, _l, _name} = var, from, to, step, body}, shadow, acc),
    do: {walk_for([var], [from, to, step], body, shadow, acc), shadow}

  # `for k, v in … do … end`
  defp walk_statement({:for, _line, names, values, body}, shadow, acc) when is_list(names),
    do: {walk_for(names, values, body, shadow, acc), shadow}

  defp walk_statement(statement, shadow, acc), do: {walk(statement, shadow, acc), shadow}

  defp walk_for(names, values, body, shadow, acc) do
    acc = walk(values, shadow, acc)
    body |> walk_block(declare(shadow, names), acc) |> elem(0)
  end

  # The names a declaration brings into scope: `{:NAME, …}`, a name with
  # an attribute (`local x <const>`) and `...` (which declares none).
  defp declare(shadow, names) do
    Enum.reduce(names, shadow, fn
      {:NAME, _line, name}, shadow -> MapSet.put(shadow, name)
      {{:NAME, _line, name}, _attribute}, shadow -> MapSet.put(shadow, name)
      _vararg, shadow -> shadow
    end)
  end

  # The field names of a chain are not variables; what is inside a key, a
  # call's arguments, is walked.
  defp walk_suffix({:., _line, first, rest}, shadow, acc),
    do: walk_suffix(rest, shadow, walk_item(first, shadow, acc))

  defp walk_suffix(item, shadow, acc), do: walk_item(item, shadow, acc)

  defp walk_item({:NAME, _line, _field}, _shadow, acc), do: acc
  defp walk_item({:key_field, _line, key}, shadow, acc), do: walk(key, shadow, acc)
  defp walk_item({:functioncall, _line, args}, shadow, acc), do: walk(args, shadow, acc)

  defp walk_item({:methodcall, _line, _name, args}, shadow, acc),
    do: walk(args, shadow, acc)

  defp walk_item(other, shadow, acc), do: walk(other, shadow, acc)

  defp first_field({:., _line, first, _rest}), do: first_field(first)
  defp first_field({:NAME, _line, field}), do: {:ok, field}
  defp first_field({:key_field, _line, {:LITERALSTRING, _l, field}}), do: {:ok, field}
  defp first_field(_other), do: :error

  # The field after the first of a chain: `:none` when there is none.
  defp second_field({:., _line, _first, rest}), do: first_field(rest)
  defp second_field(_single), do: :none

  defp record({fields, unknown, steps}, field), do: {MapSet.put(fields, field), unknown, steps}
  defp unknown({fields, _unknown, steps}), do: {fields, true, steps}
  defp steps_unknown({fields, unknown, _steps}), do: {fields, unknown, true}
end
