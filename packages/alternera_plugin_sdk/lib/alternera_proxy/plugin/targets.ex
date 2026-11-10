defmodule AlterneraProxy.Plugin.Targets do
  @moduledoc """
  A step's To list: which of the values its plugin registers
  (`AlterneraProxy.Plugin`'s `outputs/0`) go where.

  Settings carry `"targets"`, a list of rows:

      [%{"output" => "status", "to" => %{"in" => "vars", "name" => "order_status"}},
       %{"output" => "headers", "key" => "etag",
         "to" => %{"in" => "vars", "name" => "order_etag"}}]

  A row names one registered output, a `key` when the output is keyed
  (one named value of a set, a header) and the location it is written
  to (`Plugin.Location`). A step that carries a single `"target"`, the
  shape every step had before, has one row of the plugin's default
  output; a step carries one or the other, never both.

  `parse/3` checks a list against the registration and the step's
  direction:

    * every row names a registered output; a key only on a keyed one;
    * the location fits the output's kind: a status goes to a variable
      or the response status, one header to a variable or one header of
      the step's side, the whole headers to a variable (a head's headers
      are never written at once, `Location.allowed/3`), and a header only
      to a whole variable, never a path inside one (its masking marks the
      variable, `Pipelines.StepVars`); a body or any other value goes
      where the direction allows (`Location.allowed/3`, checked for every
      row);
    * one write per body and per variable: at most one row to the whole
      of it, and rows into the same one name paths neither of which leads
      into the other (`a` and `b`, never `a` and `a.b`), and never the
      whole of it;
    * no two rows to the same header or the response status.

  A refusal names the row: `To row 2 (headers · etag): …`, which a
  plugin returns after its name; `row_error/1` reads that back, for an
  editor that shows it at the row.

  `writes/2` turns the rows and the values one run produced into the
  `[{location, value}]` the runner writes (`Pipelines.Runner`), in row
  order; a keyed row whose key the values lack, or a nil value, writes
  nothing. `selected/2` is what the same rows pick, as a map, for a
  failed step's error (`Runner.Error`'s `outputs`).
  """

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.RowError

  @type row :: %{
          output: String.t(),
          key: String.t() | nil,
          kind: :body | :status | :headers | :value,
          to: Location.t()
        }

  @doc """
  The rows of `settings` for a step whose plugin registers `outputs`,
  running in `direction`. Options: `:default`, the location a step with
  neither `"targets"` nor `"target"` writes its default output to (nil:
  no row). `{:ok, rows}` or `{:error, message}`.
  """
  @spec parse(map(), [AlterneraProxy.Plugin.output()], :request | :response, keyword()) ::
          {:ok, [row()]} | {:error, String.t()}
  def parse(settings, outputs, direction, opts \\ []) when is_map(settings) do
    case {Map.fetch(settings, "targets"), Map.fetch(settings, "target")} do
      {{:ok, _rows}, {:ok, _target}} ->
        {:error, "a step takes \"targets\" or \"target\", not both"}

      {{:ok, rows}, :error} ->
        parse_rows(rows, outputs, direction)

      {:error, {:ok, target}} ->
        case default_output(outputs) do
          nil -> {:error, "this step has no default output for \"target\""}
          output -> parse_rows([%{"output" => output.name, "to" => target}], outputs, direction)
        end

      {:error, :error} ->
        case {Keyword.get(opts, :default), default_output(outputs)} do
          {%{} = location, %{} = output} ->
            {:ok, [%{output: output.name, key: nil, kind: output.kind, to: location}]}

          _none ->
            {:ok, []}
        end
    end
  end

  @doc """
  For a plugin that writes one value to one place (Transform, Script):
  `settings` with a one-row `"targets"` of the default output read back
  as the `"target"` it means, so the plugin's own target checks run on
  it. A list of more than one row, a row of another output or with a
  key, or `"targets"` beside `"target"`, is refused.
  """
  @spec single_target(map(), [AlterneraProxy.Plugin.output()]) ::
          {:ok, map()} | {:error, String.t()}
  def single_target(%{"targets" => _rows, "target" => _target}, _outputs),
    do: {:error, "a step takes \"targets\" or \"target\", not both"}

  def single_target(%{"targets" => rows} = settings, outputs) do
    default = default_output(outputs)

    case rows do
      [] ->
        {:ok, Map.delete(settings, "targets")}

      [%{"output" => output, "to" => to} = row]
      when map_size(row) == 2 and is_map(to) and output == default.name ->
        {:ok, settings |> Map.delete("targets") |> Map.put("target", to)}

      [_row] ->
        {:error,
         "To row 1: this step writes its #{default.name} to one place: " <>
           "a row of #{default.name} and a location"}

      rows when is_list(rows) ->
        {:error, "this step takes one To row"}

      _other ->
        {:error, "\"targets\" must be a list"}
    end
  end

  def single_target(settings, _outputs), do: {:ok, settings}

  @doc """
  The settings field a plugin's `settings_schema/0` lists for its To list,
  given what it registers. `extra` is a sentence of the plugin's own
  rules, or nil.
  """
  @spec schema_field([AlterneraProxy.Plugin.output()], String.t() | nil) ::
          AlterneraProxy.Plugin.schema_field()
  def schema_field(outputs, extra \\ nil) do
    keyed = for %{keyed?: true, name: name} <- outputs, do: name

    %{
      key: "targets",
      type: :list,
      # The To list (`Plugin.Signature`): each row's `to` is a place the
      # step writes, and a `call/3` plugin's outputs go through the rows
      # (`Plugin.CallAdapter`).
      role: :targets,
      required: false,
      description:
        "The To list, instead of `target`: which of the step's outputs " <>
          "(#{Enum.map_join(outputs, ", ", &"`#{&1.name}`")}) go where, one row each. " <>
          "At most one row writes a whole body, and no two rows write the same variable, " <>
          "header or JSON path." <> if(extra, do: " " <> extra, else: ""),
      item: %{
        fields: [
          %{
            key: "output",
            type: :enum,
            required: true,
            values: Enum.map(outputs, & &1.name),
            description: "The output the row writes."
          },
          %{
            key: "key",
            type: :string,
            required: false,
            description:
              if(keyed == [],
                do: "Not used: no output of this step takes a key.",
                else:
                  "For #{Enum.map_join(keyed, ", ", &"`#{&1}`")}: the one named value " <>
                    "to write (a header name, any case); without it the whole set, to a variable."
              )
          },
          Map.put(Location.schema_field("to", "Where the row writes."), :role, :target)
        ]
      }
    }
  end

  @doc "The output a single `\"target\"` writes, or nil."
  @spec default_output([AlterneraProxy.Plugin.output()]) :: AlterneraProxy.Plugin.output() | nil
  def default_output(outputs), do: Enum.find(outputs, & &1.default?)

  defp parse_rows(rows, outputs, direction) when is_list(rows) do
    rows
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {row, index}, {:ok, acc} ->
      case parse_row(row, outputs, direction) do
        {:ok, parsed} -> {:cont, {:ok, [{parsed, index} | acc]}}
        {:error, message} -> {:halt, {:error, "#{row_label(row, index)}: #{message}"}}
      end
    end)
    |> case do
      {:ok, indexed} ->
        indexed = Enum.reverse(indexed)

        with :ok <- distinct(indexed), do: {:ok, Enum.map(indexed, &elem(&1, 0))}

      error ->
        error
    end
  end

  defp parse_rows(_rows, _outputs, _direction), do: {:error, "\"targets\" must be a list"}

  defp parse_row(%{} = row, outputs, direction) do
    with :ok <- known_keys(row),
         {:ok, output} <- output(row["output"], outputs),
         {:ok, key} <- key(row["key"], output),
         {:ok, to} <- location(row["to"]),
         :ok <- fits(output.kind, key, to),
         :ok <- Location.allowed(to, direction, :write) do
      {:ok, %{output: output.name, key: key, kind: output.kind, to: to}}
    end
  end

  defp parse_row(_row, _outputs, _direction), do: {:error, "a row must be an object"}

  defp known_keys(row) do
    case Map.keys(row) -- ["output", "key", "to"] do
      [] -> :ok
      extra -> {:error, "unknown key(s) #{Enum.join(Enum.sort(extra), ", ")}"}
    end
  end

  defp output(name, outputs) when is_binary(name) do
    case Enum.find(outputs, &(&1.name == name)) do
      nil -> {:error, "no output #{inspect(name)} (one of #{names(outputs)})"}
      output -> {:ok, output}
    end
  end

  defp output(nil, _outputs), do: {:error, "a row needs an output"}
  defp output(_other, _outputs), do: {:error, "the output must be text"}

  defp names([]), do: "none"
  defp names(outputs), do: Enum.map_join(outputs, ", ", & &1.name)

  defp key(nil, _output), do: {:ok, nil}
  defp key("", _output), do: {:ok, nil}

  defp key(key, %{keyed?: true}) when is_binary(key) do
    case String.trim(key) do
      "" -> {:ok, nil}
      key -> {:ok, String.downcase(key)}
    end
  end

  defp key(key, %{keyed?: true}) when not is_binary(key), do: {:error, "the key must be text"}
  defp key(_key, output), do: {:error, "#{output.name} takes no key"}

  defp location(%{} = settings), do: Location.parse(settings)
  defp location(nil), do: {:error, "a row needs a location (to)"}
  defp location(_other), do: {:error, "the location (to) must be an object"}

  @headers [:request_headers, :response_headers]

  defp fits(:status, _key, %{in: kind}) when kind in [:vars, :response_status], do: :ok

  defp fits(:status, _key, _to),
    do: {:error, "a status goes to a variable or the response status"}

  # Header masking marks a whole variable (`header_vars`), not a path
  # inside one: a header written into a path would escape its rule.
  defp fits(:headers, _key, %{in: :vars, path: [_ | _]}),
    do: {:error, "a header goes to a whole variable, not to a path inside one"}

  defp fits(:headers, _key, %{in: :vars}), do: :ok

  defp fits(:headers, key, %{in: kind, name: name})
       when kind in @headers and key != nil and name != nil, do: :ok

  defp fits(:headers, nil, _to), do: {:error, "the headers as a whole go to a variable"}

  defp fits(:headers, _key, _to), do: {:error, "one header goes to a variable or to one header"}
  defp fits(_kind, _key, _to), do: :ok

  # What a row writes, for telling two rows to one place apart.
  defp place(%{in: :vars, name: name, path: path}), do: {{:vars, name}, {:path, path}}
  defp place(%{in: :vars, name: name}), do: {{:vars, name}, :whole}
  defp place(%{in: kind, path: nil}), do: {kind, :whole}
  defp place(%{in: kind, path: path}), do: {kind, {:path, path}}
  defp place(%{in: kind, name: nil}) when kind in @headers, do: {kind, :whole}
  defp place(%{in: kind, name: name}) when kind in @headers, do: {kind, String.downcase(name)}
  defp place(%{in: kind, name: name}), do: {kind, name}
  defp place(%{in: kind}), do: {kind, :whole}

  defp distinct(indexed) do
    indexed
    |> Enum.reduce_while(%{}, fn {row, index}, seen ->
      {kind, address} = place(row.to)

      clash =
        Enum.find(seen, fn {{seen_kind, seen_address}, _index} ->
          seen_kind == kind and clashes?(address, seen_address)
        end)

      case clash do
        nil -> {:cont, Map.put(seen, {kind, address}, index)}
        {_place, first} -> {:halt, {:error, index, first, row}}
      end
    end)
    |> case do
      {:error, index, first, row} ->
        {:error,
         "#{row_label(row, index)}: writes where row #{first} writes (#{Location.describe(row.to)})"}

      _seen ->
        :ok
    end
  end

  # One write per body, per head and per variable: the whole and any part
  # of it clash, two paths clash when one leads into the other.
  defp clashes?(:whole, _other), do: true
  defp clashes?(_other, :whole), do: true
  defp clashes?(address, address), do: true

  defp clashes?({:path, a}, {:path, b}),
    do: List.starts_with?(a, b) or List.starts_with?(b, a)

  defp clashes?(_address, _other), do: false

  defp row_label(%{output: output, key: key}, index), do: label(output, key, index)

  defp row_label(%{} = row, index) do
    output = if is_binary(row["output"]), do: row["output"]
    key = if is_binary(row["key"]) and row["key"] != "", do: row["key"]
    label(output, key, index)
  end

  defp row_label(_row, index), do: "To row #{index}"

  defp label(nil, _key, index), do: "To row #{index}"
  defp label(output, nil, index), do: "To row #{index} (#{output})"
  defp label(output, key, index), do: "To row #{index} (#{output} · #{key})"

  @doc """
  The row a save error is about and the reason, or nil when it names no
  row (`Plugin.RowError.parse/2` with the label `To row`). A refusal of
  one row reads `To row N: reason`, or `To row N (output): reason` /
  `To row N (output · key): reason` once the row names its output, rows
  counted from 1, after at most one `<Plugin name>: ` (`Store: To row 2
  (body): …`). The row comes back counted from 0, the reason as written.

      iex> AlterneraProxy.Plugin.Targets.row_error("Store: To row 2 (headers · etag): writes where row 1 writes")
      {1, "writes where row 1 writes"}

      iex> AlterneraProxy.Plugin.Targets.row_error("Store: this step takes one To row")
      nil
  """
  @spec row_error(term()) :: {non_neg_integer(), String.t()} | nil
  def row_error(message), do: RowError.parse(message, "To row")

  @doc """
  The writes the rows make from `values`, a map of output name to the
  value one run produced (a keyed output's value is a map of key to
  value), in row order.
  """
  @spec writes([row()], map()) :: [{Location.t(), term()}]
  def writes(rows, values) do
    Enum.flat_map(rows, fn row ->
      case pick(row, values) do
        nil -> []
        value -> [{row.to, value}]
      end
    end)
  end

  @doc """
  What the rows pick from `values`, keyed by the variable a row writes,
  else by its output (`output.key` for a keyed row).
  """
  @spec selected([row()], map()) :: %{String.t() => term()}
  def selected(rows, values) do
    rows
    |> Enum.flat_map(fn row ->
      case pick(row, values) do
        nil -> []
        value -> [{selected_name(row), value}]
      end
    end)
    |> Map.new()
  end

  defp selected_name(%{to: %{in: :vars, name: name}}), do: name
  defp selected_name(%{output: output, key: nil}), do: output
  defp selected_name(%{output: output, key: key}), do: "#{output}.#{key}"

  @doc "What one row picks from `values` (`writes/2`), or nil."
  @spec pick(row(), map()) :: term()
  def pick(%{output: output, key: nil}, values), do: Map.get(values, output)

  def pick(%{output: output, key: key}, values) do
    case Map.get(values, output) do
      %{} = set -> Map.get(set, key)
      _none -> nil
    end
  end
end
