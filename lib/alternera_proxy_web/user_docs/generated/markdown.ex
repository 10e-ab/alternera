defmodule AlterneraProxyWeb.UserDocs.Generated.Markdown do
  @moduledoc """
  Helpers the reference-page generators share: a front matter block with
  `generated: true`, GFM tables with escaped cells, and code spans. Output
  is deterministic — the generators sort what they emit.
  """

  @doc "Front matter for a generated page (`verified` is forbidden there)."
  @spec front_matter(keyword()) :: String.t()
  def front_matter(keys) do
    lines =
      keys
      |> Keyword.put(:generated, true)
      |> Enum.map_join("\n", fn {key, value} -> "#{key}: #{yaml_value(value)}" end)

    "---\n" <> lines <> "\n---\n\n"
  end

  defp yaml_value(value) when is_binary(value), do: inspect(value)
  defp yaml_value(value), do: to_string(value)

  @doc "A GFM table; cells are escaped so a `|` or a newline cannot break a row."
  @spec table([String.t()], [[String.t()]]) :: String.t()
  def table(headers, rows) do
    head = "| " <> Enum.join(headers, " | ") <> " |\n"
    rule = "|" <> Enum.map_join(headers, "|", fn _ -> "---" end) <> "|\n"

    body =
      Enum.map_join(rows, "\n", fn row -> "| " <> Enum.map_join(row, " | ", &cell/1) <> " |" end)

    head <> rule <> body <> "\n\n"
  end

  @doc "Escapes one table cell."
  @spec cell(term()) :: String.t()
  def cell(value) do
    value
    |> to_string()
    |> String.replace("|", "\\|")
    |> String.replace(~r/\s*\n\s*/, " ")
    |> String.trim()
    |> case do
      "" -> "—"
      text -> text
    end
  end

  @doc "An inline code span."
  @spec code(term()) :: String.t()
  def code(value), do: "`" <> to_string(value) <> "`"

  @doc """
  A readable name for an Ash type with its constraints, e.g. `integer (0–100)`,
  `one of a, b`, `list of string`.
  """
  @spec type_name(term(), keyword()) :: String.t()
  def type_name({:array, inner}, constraints),
    do: "list of " <> type_name(inner, Keyword.get(constraints, :items, []))

  def type_name(type, constraints) do
    base = base_type_name(type)
    constraints = if Keyword.keyword?(constraints), do: constraints, else: []
    one_of = Keyword.get(constraints, :one_of)
    min = Keyword.get(constraints, :min)
    max = Keyword.get(constraints, :max)

    cond do
      base == "atom" and is_list(one_of) ->
        "one of " <> Enum.map_join(one_of, ", ", &code/1)

      base in ~w(integer float) and (min != nil or max != nil) ->
        "#{base} (#{min || "…"}–#{max || "…"})"

      true ->
        base
    end
  end

  @base_type_names %{
    Ash.Type.String => "string",
    Ash.Type.CiString => "string",
    Ash.Type.Integer => "integer",
    Ash.Type.Float => "float",
    Ash.Type.Decimal => "decimal",
    Ash.Type.Boolean => "boolean",
    Ash.Type.Atom => "atom",
    Ash.Type.Map => "map",
    Ash.Type.UUID => "uuid",
    Ash.Type.UtcDatetimeUsec => "timestamp",
    Ash.Type.UtcDatetime => "timestamp",
    Ash.Type.Date => "date",
    Ash.Type.Duration => "duration",
    Ash.Type.Binary => "binary",
    Ash.Type.Term => "term",
    Ash.Type.Struct => "struct"
  }

  defp base_type_name(type) do
    Map.get_lazy(@base_type_names, type, fn ->
      type |> Module.split() |> List.last() |> Macro.underscore()
    end)
  end

  @doc "A default value as it should read in a table."
  @spec default_value(term()) :: String.t()
  def default_value(nil), do: "—"
  def default_value(fun) when is_function(fun, 0), do: "from configuration"
  def default_value(fun) when is_function(fun), do: "computed"
  def default_value([]), do: code("[]")
  def default_value(%{} = map) when map_size(map) == 0, do: code("%{}")
  # Atoms read as the values the API and the YAML take, without Elixir's colon.
  def default_value(value) when is_atom(value) and not is_boolean(value),
    do: code(Atom.to_string(value))

  def default_value(list) when is_list(list) do
    if Enum.all?(list, &(is_atom(&1) and not is_boolean(&1) and not is_nil(&1))),
      do: code("[" <> Enum.map_join(list, ", ", &Atom.to_string/1) <> "]"),
      else: code(inspect(list))
  end

  def default_value(value), do: code(inspect(value))
end
