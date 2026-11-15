defmodule AlterneraProxyWeb.PipelinesLive.DeclarationRows do
  @moduledoc """
  The rows of a pipeline's declared parameters and context as their
  panels edit them (`Editor.Panels`' `parameters_panel/1` and
  `context_panel/1`; the stored form, `Editor.Draft.parameter_rows/1`):
  a new row, the fields a change posts put on the rows, and the rows
  "Declare from the steps" adds. The pipeline editor (`Editor.Events`) and
  the flow view (`FlowEvents`) both edit them through here, and send the
  rows whole (`set_parameters`, `set_context`).
  """

  require Logger

  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.ContextDeclarations
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Flow

  @doc "A new parameter row: an optional text input."
  @spec new_parameter(String.t()) :: map()
  def new_parameter(name),
    do: %{
      "name" => name,
      "required" => false,
      "type" => "text",
      "kind" => "input",
      "description" => ""
    }

  @doc "A new context row, of type text."
  @spec new_context(String.t()) :: map()
  def new_context(name), do: %{"name" => name, "type" => "text", "description" => ""}

  @doc "The most rows of each a pipeline declares."
  @spec max(:parameters | :context) :: pos_integer()
  def max(:parameters), do: Declarations.max()
  def max(:context), do: ContextDeclarations.max()

  @doc "A posted row index, when it names one of `rows`."
  @spec index(term(), list()) :: {:ok, non_neg_integer()} | :error
  def index(index, rows) do
    case Integer.parse(to_string(index)) do
      {at, ""} when at >= 0 and at < length(rows) -> {:ok, at}
      _other -> :error
    end
  end

  @doc """
  The rows with the fields a panel posts (`parameters[<index>][<field>]`)
  put on them: a change event carries one field, a submitted form all.
  """
  @spec put_submitted_parameters(list(), term()) :: list()
  def put_submitted_parameters(rows, submitted) when is_map(submitted),
    do: put_submitted(rows, submitted, "parameter", &put_parameter_fields/2)

  def put_submitted_parameters(rows, _submitted), do: rows

  @doc "As `put_submitted_parameters/2`, for the context rows (`context[<index>][<field>]`)."
  @spec put_submitted_context(list(), term()) :: list()
  def put_submitted_context(rows, submitted) when is_map(submitted),
    do: put_submitted(rows, submitted, "context", &put_context_fields/2)

  def put_submitted_context(rows, _submitted), do: rows

  @doc """
  "Declare from the steps": every input the steps of `lists` (a pipeline's
  stored lists) read that `rows` lack, as an optional text parameter to
  be completed; on a wrapper, a name read only once the pipelines inside
  have answered is an inner parameter. At most `max(:parameters)` rows.
  """
  @spec declare_from_steps(map(), list()) :: list()
  def declare_from_steps(lists, rows) do
    declared = rows |> Declarations.names() |> Enum.reject(&(&1 in [nil, ""]))

    wrapper =
      if Flow.pivot_kind(lists) == :continue,
        do: CallInputs.read_after_continue_only(lists),
        else: []

    added =
      for name <- CallInputs.refs(lists), name not in declared do
        if name in wrapper,
          do: Map.put(new_parameter(name), "kind", "inner"),
          else: new_parameter(name)
      end

    Enum.take(rows ++ added, Declarations.max())
  end

  defp put_submitted(rows, submitted, what, put_fields) do
    Enum.reduce(submitted, rows, fn {index, fields}, rows ->
      case {index(index, rows), fields} do
        {{:ok, at}, %{} = fields} ->
          List.update_at(rows, at, &put_fields.(&1, fields))

        _other ->
          Logger.warning(
            "PipelinesLive ignored #{what} fields #{inspect(index)}: #{length(rows)} row(s) declared"
          )

          rows
      end
    end)
  end

  defp put_context_fields(row, fields) do
    ~w(name type description)
    |> Enum.filter(&Map.has_key?(fields, &1))
    |> Enum.reduce(row, fn field, row -> put_context_field(row, field, fields[field]) end)
  end

  defp put_context_field(row, "type", value) when is_binary(value) do
    if value in Declarations.types() do
      Map.put(row, "type", value)
    else
      Logger.warning("PipelinesLive ignored context type #{inspect(value)}")
      row
    end
  end

  defp put_context_field(row, field, value)
       when field in ["name", "description"] and is_binary(value),
       do: Map.put(row, field, value)

  defp put_context_field(row, field, value) do
    Logger.warning("PipelinesLive ignored context field #{field} = #{inspect(value, limit: 5)}")
    row
  end

  # `required` before `default`: a required row takes no new default.
  defp put_parameter_fields(row, fields) do
    ~w(name kind type required default description schema)
    |> Enum.filter(&Map.has_key?(fields, &1))
    |> Enum.reduce(row, fn field, row -> put_parameter_field(row, field, fields[field]) end)
  end

  defp put_parameter_field(row, "name", value) when is_binary(value),
    do: Map.put(row, "name", value)

  defp put_parameter_field(row, "type", value) when is_binary(value) do
    if value in Declarations.types() do
      Map.put(row, "type", value)
    else
      Logger.warning("PipelinesLive ignored parameter type #{inspect(value)}")
      row
    end
  end

  defp put_parameter_field(row, "kind", value) when is_binary(value) do
    if value in Declarations.kinds() do
      Map.put(row, "kind", value)
    else
      Logger.warning("PipelinesLive ignored parameter kind #{inspect(value)}")
      row
    end
  end

  # A required row keeps the default it had, hidden, so unticking
  # Required gives it back; it is left out when saved
  # (`Draft.stored_parameters/1`).
  defp put_parameter_field(row, "required", value),
    do: Map.put(row, "required", value in ["on", "true", true])

  defp put_parameter_field(%{"required" => true} = row, "default", _value), do: row

  defp put_parameter_field(row, "default", value) when is_binary(value) do
    if String.trim(value) == "",
      do: Map.delete(row, "default"),
      else: Map.put(row, "default", value)
  end

  # A schema written in (a map) is kept: the field shows it read-only and
  # sends nothing; a name is the registry's.
  defp put_parameter_field(%{"schema" => schema} = row, "schema", _value) when is_map(schema),
    do: row

  defp put_parameter_field(row, "schema", value) when is_binary(value) do
    if String.trim(value) == "",
      do: Map.delete(row, "schema"),
      else: Map.put(row, "schema", String.trim(value))
  end

  defp put_parameter_field(row, "description", value) when is_binary(value),
    do: Map.put(row, "description", value)

  defp put_parameter_field(row, field, value) do
    Logger.warning("PipelinesLive ignored parameter field #{field} = #{inspect(value, limit: 5)}")
    row
  end
end
