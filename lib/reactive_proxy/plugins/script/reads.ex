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

  @doc "Analyses a script's text; see the module doc."
  @spec analyse(String.t()) :: t()
  def analyse(source) when is_binary(source) do
    with {:ok, tokens, _end} <- :luerl_scan.string(String.to_charlist(source)),
         {:ok, chunk} <- :luerl_parse.chunk(tokens) do
      {fields, unknown} = walk(chunk, {MapSet.new(), false})
      %{fields: fields |> MapSet.to_list() |> Enum.sort(), unknown: unknown}
    else
      _error -> %{fields: [], unknown: true}
    end
  rescue
    _error -> %{fields: [], unknown: true}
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
  @spec each?(String.t()) :: boolean()
  def each?(source) when is_binary(source) do
    case parse(source) do
      {:ok, {:functiondef, _line, _params, body}} -> Enum.any?(body, &defines_each?/1)
      :error -> false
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
    @output_assignment
    |> Regex.scan(source, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  def output_names(_source), do: []

  @doc "Whether the script names `pipeline.call`."
  @spec calls_pipeline?(String.t()) :: boolean()
  def calls_pipeline?(source) when is_binary(source) do
    case parse(source) do
      {:ok, chunk} -> names_pipeline_call?(chunk)
      :error -> false
    end
  end

  defp parse(source) do
    with {:ok, tokens, _end} <- :luerl_scan.string(String.to_charlist(source)),
         {:ok, chunk} <- :luerl_parse.chunk(tokens) do
      {:ok, chunk}
    else
      _error -> :error
    end
  rescue
    _error -> :error
  end

  defp defines_each?({:functiondef, _line, {:NAME, _name_line, "each"}, _params, _body}),
    do: true

  defp defines_each?({:assign, _line, [{:NAME, _name_line, "each"}], [{:functiondef, _, _, _}]}),
    do: true

  defp defines_each?(_statement), do: false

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
