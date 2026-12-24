defmodule Alternera.Mcp.SpecRefs do
  @moduledoc """
  What the spec tools' arguments name (`Mcp.SpecTools`): a spec, a
  system, a pipeline, an API definition or a pipeline test, by id or by
  name, found within the tenant as the acting user.

  An id wins. A name is matched exactly, then ignoring case; a system
  also by its key. A name that fits several is refused with their ids,
  never guessed at.
  """

  require Ash.Query

  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Specs.Spec
  alias Alternera.Testing.PipelineTest

  @typedoc "A row to choose among: an id, a name and for a system its key."
  @type row :: %{required(:id) => String.t(), required(:name) => term(), optional(:key) => term()}

  @doc "The id of the tenant's spec `value` names."
  @spec spec(String.t(), term(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def spec(tenant_id, actor, value) do
    with {:ok, rows} <- read(Ash.Query.select(Spec, [:id, :name]), tenant_id, actor, "specs"),
         {:ok, row} <- pick(rows, value, "spec"),
         do: {:ok, row.id}
  end

  @doc "The id of the tenant's system, pipeline or API definition (`kind`) `value` names."
  @spec target(String.t(), term(), atom(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def target(tenant_id, actor, kind, value) do
    with {:ok, rows} <- targets(tenant_id, actor, kind),
         {:ok, row} <- pick(rows, value, word(kind)),
         do: {:ok, to_string(row.id)}
  end

  @doc "The id of the test `value` names among the tests of the pipelines `pipeline_ids`."
  @spec test(String.t(), term(), [String.t()], String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def test(tenant_id, actor, pipeline_ids, value) do
    query =
      PipelineTest
      |> Ash.Query.filter(pipeline_id in ^pipeline_ids)
      |> Ash.Query.select([:id, :name])

    with {:ok, rows} <- read(query, tenant_id, actor, "pipeline tests"),
         {:ok, row} <- pick(rows, value, "pipeline test of the spec's pipelines"),
         do: {:ok, row.id}
  end

  @doc """
  The one of `rows` that `value` names: by id, else by exact name or key,
  else by name or key ignoring case. An error in words when none or
  several fit.
  """
  @spec pick([row()], String.t(), String.t()) :: {:ok, row()} | {:error, String.t()}
  def pick(rows, value, what) do
    value = String.trim(value)
    folded = String.downcase(value)

    [
      &(to_string(&1.id) == folded),
      &(value in names(&1)),
      &(folded in Enum.map(names(&1), fn name -> String.downcase(name) end))
    ]
    |> Enum.find_value([], fn match ->
      case Enum.filter(rows, match) do
        [] -> nil
        found -> found
      end
    end)
    |> one(value, what)
  end

  defp one([row], _value, _what), do: {:ok, row}
  defp one([], value, what), do: {:error, "No #{what} has the id or name #{inspect(value)}"}

  defp one(rows, value, what) do
    {:error,
     "#{length(rows)} #{what}s are named #{inspect(value)}: name one by its id (" <>
       Enum.map_join(rows, ", ", &to_string(&1.id)) <> ")"}
  end

  defp names(row),
    do: for(key <- [:name, :key], value = Map.get(row, key), do: to_string(value))

  defp word(:system), do: "system"
  defp word(:pipeline), do: "pipeline"
  defp word(:api_definition), do: "API definition"

  defp targets(tenant_id, actor, :system) do
    case Systems.list(tenant_id, actor) do
      {:ok, systems} -> {:ok, systems}
      {:error, error} -> unread("systems", error)
    end
  end

  defp targets(tenant_id, actor, :pipeline),
    do: read(Ash.Query.select(Pipeline, [:id, :name]), tenant_id, actor, "pipelines")

  defp targets(tenant_id, actor, :api_definition),
    do: read(Ash.Query.select(ApiDefinition, [:id, :name]), tenant_id, actor, "API definitions")

  defp read(query, tenant_id, actor, what) do
    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, rows} -> {:ok, rows}
      {:error, error} -> unread(what, error)
    end
  end

  defp unread(what, error) do
    ErrorLog.log("read the #{what} a spec tool names", error)
    {:error, "The #{what} could not be read"}
  end
end
