defmodule Alternera.Pipelines.CallTargets do
  @moduledoc """
  Finds the pipeline a call runs (a `call` step, or Lua's
  `pipeline.call`): an enabled pipeline of the tenant, by id or by name
  (names are unique per tenant), with its sections prepared.

  Callees are read from the engine's prepared cache (`{tenant_id,
  :pipelines}` in `:pipelines_cache`), the list the interpreted cascade
  uses. In compiled mode the engine never fills that cache (a compiled
  request does not need the list), so a miss fills it here
  (`Pipelines.Engine.tenant_pipelines/1`): a compiled caller runs an
  interpreted callee. The cache only holds enabled pipelines, so a
  disabled or deleted callee is not found.

  A preview may run a called pipeline as an editor holds it, saved or not
  (`Pipelines.Preview`'s `:called_drafts`): `draft/2` finds it among
  those, by id or by name as `fetch/2` does, and the runner asks it before
  `fetch/2`. Live traffic has none.
  """

  require Logger

  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Runner

  @doc """
  `pipeline` (a record or its map) with `tenant_id` as its tenant unless it
  already names one. A record read with some of its fields (`Ash.Query.select`)
  holds `%Ash.NotLoaded{}` there, which `Map.put_new/3` keeps, and a step
  that reads the tenant's API definitions or schemas as it is prepared
  then fails to prepare and never runs.
  """
  @spec with_tenant_id(map(), String.t() | nil) :: map()
  def with_tenant_id(pipeline, tenant_id) when is_map(pipeline) do
    case Map.get(pipeline, :tenant_id) do
      own when is_binary(own) -> pipeline
      _missing -> Map.put(pipeline, :tenant_id, tenant_id)
    end
  end

  @doc "The ids of the pipelines `pipeline`'s Call, For each and Async steps run, at any depth."
  @spec called_ids(map()) :: [String.t()]
  def called_ids(pipeline) do
    Flow.keys()
    |> Enum.flat_map(&Flow.get(pipeline, &1))
    |> Node.steps_in()
    |> Enum.flat_map(fn node ->
      case Node.settings(node) do
        %{"pipeline_id" => id} when is_binary(id) ->
          if Node.pipeline_step?(node), do: [id], else: []

        _other ->
          []
      end
    end)
    |> Enum.uniq()
  end

  @doc "`{:ok, prepared_pipeline}` or `:error` when no enabled pipeline of the tenant is `target`."
  @spec fetch(String.t() | nil, String.t() | nil) :: {:ok, map()} | :error
  def fetch(nil, _target), do: :error
  def fetch(_tenant_id, nil), do: :error

  def fetch(tenant_id, target) when is_binary(target) do
    pipelines = cached(tenant_id)

    case Enum.find(pipelines, &(to_string(Map.get(&1, :id)) == target)) ||
           Enum.find(pipelines, &(Map.get(&1, :name) == target)) do
      nil ->
        :error

      pipeline ->
        {:ok,
         Runner.prepare_pipeline(pipeline, %{
           tenant_id: tenant_id,
           pipeline_id: Map.get(pipeline, :id),
           pipeline_name: Map.get(pipeline, :name)
         })}
    end
  end

  def fetch(_tenant_id, _target), do: :error

  @doc """
  Whether `fetch/2` finds the pipeline `id`: one of the tenant's enabled
  pipelines the proxy serves (under releases, at its released revision).
  """
  @spec served?(String.t() | nil, String.t() | nil) :: boolean()
  def served?(tenant_id, id) when is_binary(tenant_id) and is_binary(id),
    do: Enum.any?(cached(tenant_id), &(to_string(Map.get(&1, :id)) == id))

  def served?(_tenant_id, _id), do: false

  @doc """
  The prepared draft among `drafts` (pipeline id => prepared pipeline, the
  preview's `:called_drafts`) that `target` names: by id, else by its
  name. `:error` when none does, and the saved pipeline runs.
  """
  @spec draft(%{optional(String.t()) => map()} | nil, String.t() | nil) :: {:ok, map()} | :error
  def draft(drafts, target) when is_map(drafts) and map_size(drafts) > 0 and is_binary(target) do
    case Map.fetch(drafts, target) do
      {:ok, draft} ->
        {:ok, draft}

      :error ->
        case Enum.find(Map.values(drafts), &(Map.get(&1, :name) == target)) do
          nil -> :error
          draft -> {:ok, draft}
        end
    end
  end

  def draft(_drafts, _target), do: :error

  @typedoc """
  The callees a run brings: `:targets` (a run's `:pipeline_call_targets`)
  and `:drafts` (a preview's `:called_drafts`).
  """
  @type callees :: %{optional(:targets) => map() | nil, optional(:drafts) => map() | nil}

  @doc """
  The pipeline `target` names for a run that brings its own callees
  (`callees`: `:targets`, a run's `:pipeline_call_targets`, and `:drafts`,
  a preview's `:called_drafts`): among the targets, else the drafts, else
  the tenant's enabled pipelines (`fetch/2`). A target held as `:off` is not
  found: a pipeline whose draft is turned off (`Engine`). The run looks its
  callees up this way (`Runner`'s `callee/3`), and so do the phase checks, from the
  callees a pipeline carries (`with_callees/2`).
  """
  @spec find(callees() | nil, String.t() | nil, String.t() | nil) :: {:ok, map()} | :error
  def find(callees, tenant_id, target) do
    callees = callees || %{}

    with nil <- target && Map.get(Map.get(callees, :targets) || %{}, target),
         :error <- draft(Map.get(callees, :drafts), target) do
      fetch(tenant_id, target)
    else
      :off -> :error
      %{} = callee -> {:ok, callee}
      {:unprepared, _memo, _pipeline} = lazy -> {:ok, prepared(lazy)}
      {:ok, draft} -> {:ok, draft}
    end
  end

  @doc """
  `pipeline` (or each of `pipelines`) carrying the callees its run finds
  (`find/3`) under `:callees`, so that the phase checks, which get no
  request, find the same ones (`Runner.needs_phase?/2` and its siblings): a
  pipeline test run's pipelines, a preview's drafts. Nothing to carry leaves it as it is.
  """
  @spec with_callees(map() | [map()], map()) :: map() | [map()]
  def with_callees(pipelines, callees) when is_list(pipelines),
    do: Enum.map(pipelines, &with_callees(&1, callees))

  def with_callees(pipeline, callees) when is_map(pipeline) do
    callees = Map.reject(callees, fn {_kind, found} -> found in [nil, %{}] end)

    if callees == %{}, do: pipeline, else: Map.put(pipeline, :callees, callees)
  end

  @doc """
  `pipelines` prepared as a run's own callees (`:pipeline_call_targets`),
  each under its id and its name: the set an environment serves
  (`Engine`), which arrives prepared.
  """
  @spec by_id_and_name([map()], String.t()) :: %{String.t() => map()}
  def by_id_and_name(pipelines, tenant_id) do
    Enum.reduce(pipelines, %{}, fn pipeline, acc ->
      prepared = prepare(with_tenant_id(pipeline, tenant_id))
      name = Map.get(pipeline, :name)

      acc
      |> Map.put(to_string(pipeline_id(pipeline)), prepared)
      |> then(&if(name, do: Map.put(&1, name, prepared), else: &1))
    end)
  end

  @doc """
  The pipeline of id `pipeline_id` among `pipelines`, as
  `by_id_and_name/2` holds it, or nil: one lookup that prepares that
  pipeline alone, for a caller that wants a single one each time (a
  trigger's run in an environment, `Triggers.Run`).
  """
  @spec by_id([map()], String.t(), String.t()) :: map() | nil
  def by_id(pipelines, tenant_id, pipeline_id) do
    wanted = to_string(pipeline_id)

    case Enum.find(pipelines, &(to_string(pipeline_id(&1)) == wanted)) do
      nil -> nil
      pipeline -> prepare(Map.put_new(pipeline, :tenant_id, tenant_id))
    end
  end

  @doc """
  `by_id_and_name/2` for a pipeline test run, which hands every enabled
  pipeline of the tenant in stored form and whose request calls two or
  three: each is prepared when a call first finds it (`find/3`), once for
  the run. The first `find/3` keeps it in an ETS table (public, for the
  run's step tasks) that the calling process owns, so the table goes when
  that process does: call it from a process that lives as long as the run
  and no longer (`Pipelines.TestRun`'s guarded task), never from one that
  serves many requests.
  """
  @spec lazy_by_id_and_name([map()], String.t()) :: %{String.t() => tuple()}
  def lazy_by_id_and_name(pipelines, tenant_id) do
    memo = :ets.new(__MODULE__, [:set, :public, read_concurrency: true])

    Enum.reduce(pipelines, %{}, fn pipeline, acc ->
      pipeline = with_tenant_id(pipeline, tenant_id)
      lazy = {:unprepared, memo, pipeline}
      name = Map.get(pipeline, :name)

      acc
      |> Map.put(to_string(pipeline_id(pipeline)), lazy)
      |> then(&if(name, do: Map.put(&1, name, lazy), else: &1))
    end)
  end

  defp pipeline_id(pipeline), do: Map.get(pipeline, :id) || Map.get(pipeline, "id")

  # A run's callee, prepared on its first call and kept for the run's
  # others (`lazy_by_id_and_name/2`). Two calls at once may both prepare it,
  # the same pipeline twice. A table gone with its owner (a call that
  # outlived its run) prepares without keeping.
  defp prepared({:unprepared, memo, pipeline}) do
    key = to_string(pipeline_id(pipeline))

    case lookup(memo, key) do
      {:ok, prepared} ->
        prepared

      :none ->
        prepared = prepare(pipeline)
        keep(memo, key, prepared)
        prepared
    end
  end

  defp prepare(pipeline) do
    Runner.prepare_pipeline(pipeline, %{
      tenant_id: pipeline.tenant_id,
      pipeline_id: pipeline_id(pipeline),
      pipeline_name: Map.get(pipeline, :name)
    })
  end

  defp lookup(memo, key) do
    case :ets.lookup(memo, key) do
      [{^key, prepared}] -> {:ok, prepared}
      [] -> :none
    end
  rescue
    ArgumentError ->
      Logger.warning("CallTargets: the run's callee table is gone; preparing #{key} again")
      :none
  end

  defp keep(memo, key, prepared) do
    :ets.insert(memo, {key, prepared})
  rescue
    ArgumentError ->
      Logger.warning("CallTargets: the run's callee table is gone; #{key} is not kept")
      false
  end

  @doc """
  The tenant's enabled pipelines as a call finds them (the engine's cache,
  filled on a miss), unprepared or prepared: their stored sections are
  there either way.
  """
  @spec pipelines(String.t()) :: [map()]
  def pipelines(tenant_id) when is_binary(tenant_id), do: cached(tenant_id)

  defp cached(tenant_id) do
    case Engine.cached_pipelines(tenant_id) do
      :miss -> Engine.tenant_pipelines(tenant_id)
      pipelines -> pipelines
    end
  end
end
