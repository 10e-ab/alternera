defmodule Alternera.Testing.Simulator.OutsideSteps do
  @moduledoc """
  The pipeline steps of a tenant that reach outside in a way no answer rule
  sees (a queue, a command, a Camel route), for a simulation to let through
  one by one (`Simulation.allowed_steps`).

  They are the steps the runner leaves out of a run
  (`Pipelines.Runner`'s `left_out_of_simulation?/2`): their plugin says
  `side_effect?/0`, and not `calls_through_proxy?/0`, whose calls meet the
  rules at the proxy's door. A pipeline or step that is switched off runs
  nothing and is left out.

  A run's environment decides which version of a pipeline serves it
  (`Pipelines.EnvironmentReleases`), so the steps are those of the versions
  served there. A private pipeline that prepares a request or a call runs as
  it is saved (`Pipelines.PreparedRequest`), so its saved steps are listed
  too.
  """

  alias Alternera.Pipelines.Catalogue
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.StepKinds

  @type step :: %{
          key: String.t(),
          name: String.t(),
          kind: String.t(),
          pipeline_id: String.t(),
          pipeline: String.t()
        }

  @doc """
  The steps a run in `environment_id` can meet, by pipeline and in order.
  `key` is what `allowed_steps` holds. `:error` (logged) when the pipelines
  could not be read.
  """
  @spec list(String.t(), String.t() | nil) :: {:ok, [step()]} | :error
  def list(tenant_id, environment_id) do
    with {:ok, served} <- served(tenant_id, environment_id),
         {:ok, saved} <- Releases.candidate_pipelines(tenant_id) do
      {:ok,
       (served ++ Enum.filter(saved, &Private.private?/1))
       |> Enum.flat_map(&steps/1)
       |> Enum.uniq_by(& &1.key)
       |> Enum.sort_by(&{&1.pipeline, &1.pipeline_id})}
    end
  end

  # As the engine picks them for a request in the environment.
  defp served(tenant_id, environment_id) do
    case EnvironmentReleases.served(%{auth_info: %{environment_id: environment_id}}) do
      :default ->
        Releases.live_pipelines(tenant_id)

      {:saves, id} ->
        with {:ok, saved} <- Releases.candidate_pipelines(tenant_id),
             do: MigrationUnit.without_held(saved, tenant_id, id, false)

      {:releases, id} ->
        case EnvironmentReleases.active(tenant_id, id) do
          {:ok, nil} -> Releases.live_pipelines(tenant_id, id)
          {:ok, active} -> EnvironmentReleases.pipelines(tenant_id, active)
          :error -> :error
        end
    end
  end

  defp steps(pipeline) do
    for section <- [:before, :implementation, :after, :on_error],
        node <- Node.steps_in(Flow.get(pipeline, section), skip_disabled: true),
        node["enabled"] != false,
        is_binary(node["id"]),
        {:ok, plugin} <- [fetch(node["plugin"])],
        outside?(plugin) do
      %{
        key: "#{pipeline.id}/#{node["id"]}",
        name: node["id"],
        kind: StepKinds.meta(plugin).name,
        pipeline_id: to_string(pipeline.id),
        pipeline: pipeline.name
      }
    end
  end

  defp fetch(plugin) when is_binary(plugin), do: StepKinds.fetch(plugin)
  defp fetch(_none), do: :none

  defp outside?(plugin) do
    Catalogue.side_effect?(plugin) and
      not (function_exported?(plugin, :calls_through_proxy?, 0) and plugin.calls_through_proxy?())
  end
end
