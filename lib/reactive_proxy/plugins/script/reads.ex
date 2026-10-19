defmodule ReactiveProxy.Plugins.Script.Reads do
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
  to a function or returned, a `req` the script declares itself) and any
  use of a name that reaches globals indirectly (`_G`, `_ENV`, `rawget`,
  `load`, …) makes the result `unknown`: the step then holds every body
  its direction allows, the cost without the analysis, never a body it
  needed and did not get. A script that does not parse is `unknown` too
  (`init/1` refuses it anyway).

  `steps.<id>.<output>` and `steps["<id>"].<output>` (`Plugins.Script`'s
  read-only `steps` table, `Pipelines.StepOutputs`) are recorded as
  `"steps.<id>.<output>"`, and `steps.<id>` used whole as `"steps.<id>"`
  (any output of it), so the runner keeps only the outputs later steps
  read. `steps` reached in a way the walk cannot follow (`steps[k]`,
  `local s = steps`, `steps` passed to a function) and the indirect names
  set `steps_unknown`: the script may read any step's output. It does not
  make the result `unknown`: reading a step output reads no body.
  `input.<name>` and `input["<name>"]`, an input of a called pipeline
  (`Pipelines.CallInputs`), are recorded as `"input.<name>"`, and
  `provided.<name>`, a value the pipelines inside a wrapper provided, as
  `"provided.<name>"`.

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

  @typedoc """
  A script as the readers here take it: its text, or `parsed/1` of it, so
  a caller that asks several questions parses it once.
  """
  @type source :: String.t() | {:parsed, {:ok, term()} | :error}

  @doc "The script parsed once, for the other functions here."
  @spec parsed(String.t()) :: {:parsed, {:ok, term()} | :error}
  def parsed(source) when is_binary(source), do: {:parsed, parse(source)}

  @doc "Analyses a script's text; see the module doc."
  @spec analyse(source()) :: t()
  def analyse(source) do
    case parse(source) do
      {:ok, chunk} ->
        {fields, unknown, steps_unknown} = walk(chunk, {MapSet.new(), false, false})

        result = %{fields: fields |> MapSet.to_list() |> Enum.sort(), unknown: unknown}
        if steps_unknown, do: Map.put(result, :steps_unknown, true), else: result

      :error ->
        %{fields: [], unknown: true}
    end
  end

  @doc """
  Whether the script reads `base`'s body (`"req"` or `"res"`), as far as
  the analysis can tell: an `unknown` result reads every body.
  """
  @spec reads_body?(t(), String.t()) :: boolean()
  def reads_body?(%{unknown: true}, _base), do: true
  def reads_body?(%{fields: fields}, base), do: "#{base}.body" in fields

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
  the body arrives; `omit_nulls` and `omit_empty` (`Script.Omit`) may be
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

  defp parse(source) when is_binary(source) do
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

  # `req.field…` / `req["field"]…`: the first field is what is read.
  defp walk({:., _line, {:NAME, _name_line, base}, suffix}, acc) when base in @bases do
    acc =
      case first_field(suffix) do
        {:ok, field} -> record(acc, "#{base}.#{field}")
        :error -> unknown(acc)
      end

    walk_suffix(suffix, acc)
  end

  # `steps.id.output…` / `steps["id"].output…`: the step and the output.
  defp walk({:., _line, {:NAME, _name_line, "steps"}, suffix}, acc) do
    acc =
      case {first_field(suffix), second_field(suffix)} do
        {{:ok, id}, {:ok, output}} -> record(acc, "steps.#{id}.#{output}")
        {{:ok, id}, _whole_or_computed} -> record(acc, "steps.#{id}")
        {:error, _second} -> steps_unknown(acc)
      end

    walk_suffix(suffix, acc)
  end

  # `input.name…` / `input["name"]…`: the input a called pipeline reads
  # (`Pipelines.CallInputs`), for the Call editor's fields.
  defp walk({:., _line, {:NAME, _name_line, "input"}, suffix}, acc) do
    acc =
      case first_field(suffix) do
        {:ok, name} -> record(acc, "input.#{name}")
        :error -> acc
      end

    walk_suffix(suffix, acc)
  end

  # `provided.name…` / `provided["name"]…`: a value the pipelines inside
  # a wrapper provided (`Plugins.Location`'s `:provided`), for the save's
  # check of what the wrapper reads.
  defp walk({:., _line, {:NAME, _name_line, "provided"}, suffix}, acc) do
    acc =
      case first_field(suffix) do
        {:ok, name} -> record(acc, "provided.#{name}")
        :error -> acc
      end

    walk_suffix(suffix, acc)
  end

  defp walk({:., _line, prefix, suffix}, acc), do: walk_suffix(suffix, walk(prefix, acc))

  defp walk({:NAME, _line, name}, acc) when name in @bases, do: unknown(acc)

  defp walk({:NAME, _line, name}, acc) when name in @indirect,
    do: acc |> unknown() |> steps_unknown()

  defp walk({:NAME, _line, "steps"}, acc), do: steps_unknown(acc)

  defp walk({:NAME, _line, "vars"}, acc), do: record(acc, "vars")

  defp walk(node, acc) when is_tuple(node), do: node |> Tuple.to_list() |> walk(acc)
  defp walk(nodes, acc) when is_list(nodes), do: Enum.reduce(nodes, acc, &walk/2)
  defp walk(_leaf, acc), do: acc

  # The field names of a chain are not variables; what is inside a key, a
  # call's arguments, is walked.
  defp walk_suffix({:., _line, first, rest}, acc), do: walk_suffix(rest, walk_item(first, acc))
  defp walk_suffix(item, acc), do: walk_item(item, acc)

  defp walk_item({:NAME, _line, _field}, acc), do: acc
  defp walk_item({:key_field, _line, key}, acc), do: walk(key, acc)
  defp walk_item({:functioncall, _line, args}, acc), do: walk(args, acc)
  defp walk_item({:methodcall, _line, _name, args}, acc), do: walk(args, acc)
  defp walk_item(other, acc), do: walk(other, acc)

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
