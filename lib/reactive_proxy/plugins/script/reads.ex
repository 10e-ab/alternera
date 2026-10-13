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

  The result is plain data, part of the step's prepared settings: the
  compiler embeds it, and no request parses anything.
  """

  @typedoc """
  The fields of `req` and `res` the script names (`"req.body"`,
  `"res.headers"`), and `"vars"` when it uses the variables, sorted, and
  whether it reaches them in a way the walk cannot follow.
  """
  @type t :: %{fields: [String.t()], unknown: boolean()}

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
        {fields, unknown} = walk(chunk, {MapSet.new(), false})
        %{fields: fields |> MapSet.to_list() |> Enum.sort(), unknown: unknown}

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

  defp walk({:., _line, prefix, suffix}, acc), do: walk_suffix(suffix, walk(prefix, acc))

  defp walk({:NAME, _line, name}, acc) when name in @bases or name in @indirect,
    do: unknown(acc)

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

  defp record({fields, unknown}, field), do: {MapSet.put(fields, field), unknown}
  defp unknown({fields, _unknown}), do: {fields, true}
end
