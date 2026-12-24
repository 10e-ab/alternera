defmodule AlterneraWeb.SpecsLive.Choices do
  @moduledoc """
  What a spec's link dialogs offer: the tenant's systems, pipelines and API
  definitions, and the tests of the pipelines a spec links to. Read as the
  acting user under each resource's own policy, id and name only, by name.
  A failed read is logged and gives `{:error, sentence}` for the dialog.
  """

  require Ash.Query
  require Logger

  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Testing.PipelineTest

  @sources %{system: ExternalSystem, pipeline: Pipeline, api_definition: ApiDefinition}

  @type choice :: {String.t(), String.t()}

  @doc "The tenant's objects of `kind` as `{name, id}`, by name."
  @spec targets(String.t(), term(), :system | :pipeline | :api_definition) ::
          {:ok, [choice()]} | {:error, String.t()}
  def targets(tenant_id, actor, kind) do
    @sources
    |> Map.fetch!(kind)
    |> Ash.Query.select([:id, :name])
    |> read(tenant_id, actor, "the #{kind} choices")
    |> named(& &1.name)
  end

  @doc """
  The tests of the pipelines `pipelines` (`%{id => name}`) as
  `{"pipeline: test", id}`, by that label.
  """
  @spec tests(String.t(), term(), %{String.t() => String.t()}) ::
          {:ok, [choice()]} | {:error, String.t()}
  def tests(_tenant_id, _actor, pipelines) when map_size(pipelines) == 0, do: {:ok, []}

  def tests(tenant_id, actor, pipelines) do
    ids = Map.keys(pipelines)

    PipelineTest
    |> Ash.Query.filter(pipeline_id in ^ids)
    |> Ash.Query.select([:id, :name, :pipeline_id])
    |> read(tenant_id, actor, "the tests of the linked pipelines")
    |> named(&"#{pipelines[&1.pipeline_id]}: #{&1.name}")
  end

  defp read(query, tenant_id, actor, what) do
    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error("Specs: failed to read #{what} in #{tenant_id}: #{inspect(error)}")
        {:error, "The choices could not be read."}
    end
  end

  defp named({:ok, rows}, label) do
    {:ok,
     rows
     |> Enum.map(&{to_string(label.(&1)), &1.id})
     |> Enum.sort_by(fn {name, _id} -> String.downcase(name) end)}
  end

  defp named({:error, message}, _label), do: {:error, message}
end
