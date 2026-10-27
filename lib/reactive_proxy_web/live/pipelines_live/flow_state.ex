defmodule ReactiveProxyWeb.PipelinesLive.FlowState do
  @moduledoc """
  What the flow view of a pipeline shows, read once: the pipeline's flow
  (`PipelinesLive.FlowGraph`), the pipelines that may wrap it
  (`Pipelines.Nesting.wrappers/2`, outermost first, each with its own
  flow), the names of the pipelines its Call steps run, and what the
  viewer has picked (the step whose details are open, whether the wrappers
  are drawn). The flow page (`PipelinesLive.Flow`) and the Workbench's flow
  tab (`Workbench.PipelineFlowItem`) both hold one and draw it with
  `PipelinesLive.FlowComponents`.

  The wrappers are the save's static answer: a `:matches` wrapper takes
  every request this pipeline takes, a `:may_match` one some of them (a
  header or query condition, a regex). Which actually run is the request's
  (`Pipelines.Runner`).
  """

  require Ash.Query
  require Logger

  alias ReactiveProxy.Pipelines.Flow
  alias ReactiveProxy.Pipelines.Nesting
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxyWeb.PipelinesLive.FlowGraph
  alias ReactiveProxyWeb.PipelineWriteAccess

  @type wrapper :: %{
          pipeline: map(),
          class: :matches | :may_match,
          scope: String.t(),
          flow: FlowGraph.t()
        }
  @type t :: %{
          pipeline: map(),
          tenant_id: String.t(),
          flow: FlowGraph.t(),
          wrappers: [wrapper()],
          called: %{String.t() => String.t()},
          can_write?: boolean(),
          show_wrappers?: boolean(),
          selected: FlowGraph.view_node() | nil,
          deleted?: boolean()
        }

  @doc """
  Reads pipeline `id` as `user` in `tenant_id` and builds its state.
  `{:error, :not_found}` when there is none the user may read there.
  """
  @spec read(String.t(), term(), String.t() | nil) :: {:ok, t()} | {:error, term()}
  def read(id, user, tenant_id) do
    case Ash.get(Pipeline, id, actor: user, tenant: tenant_id) do
      {:ok, pipeline} ->
        {:ok, build(pipeline, user)}

      {:error, error} ->
        if not_found?(error) do
          {:error, :not_found}
        else
          Logger.error("Pipeline flow: failed to read pipeline #{id}: #{inspect(error)}")
          {:error, error}
        end
    end
  end

  @doc "The state of a pipeline already read, as `user` sees it."
  @spec build(map(), term()) :: t()
  def build(pipeline, user) do
    tenant_id = pipeline.tenant_id
    flow = FlowGraph.build(pipeline)

    wrappers =
      pipeline
      |> Nesting.wrappers(tenant_pipelines(pipeline, user))
      |> Enum.with_index()
      |> Enum.map(fn {%{pipeline: wrapper, class: class}, index} ->
        scope = "w#{index}"

        %{
          pipeline: wrapper,
          class: class,
          scope: scope,
          flow: FlowGraph.build(wrapper, scope: scope)
        }
      end)

    called_ids =
      [flow | Enum.map(wrappers, & &1.flow)]
      |> Enum.flat_map(&FlowGraph.called_ids/1)
      |> Enum.uniq()

    %{
      pipeline: pipeline,
      tenant_id: tenant_id,
      flow: flow,
      wrappers: wrappers,
      called: called_names(called_ids, tenant_id, user),
      can_write?: PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant_id)),
      show_wrappers?: false,
      selected: nil,
      deleted?: false
    }
  end

  @doc """
  The state read again for the same pipeline, keeping what the viewer
  picked: the wrappers drawn or not, and the open step while it is still
  there.
  """
  @spec refresh(t(), term()) :: t()
  def refresh(state, user) do
    case read(state.pipeline.id, user, state.tenant_id) do
      {:ok, fresh} ->
        fresh = %{fresh | show_wrappers?: state.show_wrappers?}
        if state.selected, do: select(fresh, state.selected.path), else: fresh

      {:error, :not_found} ->
        %{state | deleted?: true}

      {:error, _logged} ->
        state
    end
  end

  @doc "The ids of the pipelines drawn: this one and its wrappers."
  @spec pipeline_ids(t()) :: [String.t()]
  def pipeline_ids(state),
    do: Enum.map([state.pipeline | Enum.map(state.wrappers, & &1.pipeline)], &to_string(&1.id))

  @doc "Opens the details of the node at `path` (this pipeline's or a wrapper's)."
  @spec select(t(), String.t()) :: t()
  def select(state, path) do
    node =
      Enum.find_value(
        [state.flow | Enum.map(state.wrappers, & &1.flow)],
        &FlowGraph.find(&1, path)
      )

    %{state | selected: node}
  end

  @doc "Closes the details."
  @spec deselect(t()) :: t()
  def deselect(state), do: %{state | selected: nil}

  @doc """
  Draws the wrappers around the pipeline, or not. Hiding them closes the
  details of a wrapper's step.
  """
  @spec toggle_wrappers(t()) :: t()
  def toggle_wrappers(%{show_wrappers?: true} = state) do
    selected =
      if state.selected && String.contains?(state.selected.path, ":"),
        do: nil,
        else: state.selected

    %{state | show_wrappers?: false, selected: selected}
  end

  def toggle_wrappers(state), do: %{state | show_wrappers?: true}

  # The tenant's other pipelines, with what `Nesting.wrappers/2` reads and
  # the sections a wrapper's flow is drawn from.
  defp tenant_pipelines(pipeline, user) do
    Pipeline
    |> Ash.Query.filter(id != ^pipeline.id)
    |> Ash.Query.select(
      [:id, :name, :tenant_id, :host_pattern, :priority, :enabled, :conditions] ++ Flow.keys()
    )
    |> Ash.read(actor: user, tenant: pipeline.tenant_id)
    |> case do
      {:ok, pipelines} ->
        pipelines

      {:error, error} ->
        Logger.error(
          "Pipeline flow: failed to read the pipelines of tenant #{pipeline.tenant_id} " <>
            "for the wrappers of #{pipeline.id}: #{inspect(error)}"
        )

        []
    end
  end

  # The pipelines the Call steps run that the user can read, id => name: a
  # Call step links to the callee's flow only while it exists.
  defp called_names([], _tenant_id, _user), do: %{}

  defp called_names(ids, tenant_id, user) do
    Pipeline
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        Map.new(pipelines, &{to_string(&1.id), &1.name})

      {:error, error} ->
        Logger.error(
          "Pipeline flow: failed to read the called pipelines #{inspect(ids)}: #{inspect(error)}"
        )

        %{}
    end
  end

  defp not_found?(error) do
    case Ash.Error.to_error_class(error) do
      %{errors: errors} -> Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))
      _other -> false
    end
  end
end
