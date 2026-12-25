defmodule Alternera.Mcp.SpecRefs do
  @moduledoc """
  What the spec tools' arguments name (`Mcp.SpecTools`): a spec, a
  system, a pipeline, an API definition or a pipeline test, by id or by
  name, found within the tenant as the acting user.

  `RecordRef` says how a name is matched; a system is also found by its
  key.
  """

  require Ash.Query

  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.RecordRef
  alias Alternera.Specs.Spec
  alias Alternera.Testing.PipelineTest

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

  @doc "`RecordRef.pick/3`, its refusal as the sentence a tool answers."
  @spec pick([RecordRef.row()], String.t(), String.t()) ::
          {:ok, RecordRef.row()} | {:error, String.t()}
  def pick(rows, value, what) do
    with {:error, {_reason, message}} <- RecordRef.pick(rows, value, what), do: {:error, message}
  end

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
