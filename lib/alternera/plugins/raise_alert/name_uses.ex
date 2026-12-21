defmodule Alternera.Plugins.RaiseAlert.NameUses do
  @moduledoc """
  The pipelines that name a system as text, which renaming the system does
  not change: a "Raise an alert" step (`Plugins.RaiseAlert`) adds systems by
  key in `also_about` and leaves them out by key or name in `leave_out`.
  After a rename such a step names a system that is no longer there:
  `also_about` drops it (and logs that it was not found), `leave_out` stops
  leaving it out. The system page lists them before a rename so the admin
  can change those steps too.

  A pipeline is read as saved and, under release control, also as its
  released revision (`released_revision`) when that is another one: that is
  what runs, and a step the draft dropped can still name the system there.

  Everything else refers to a system by its id and follows a rename.
  """

  require Logger

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Revisions
  alias Alternera.Plugins.RaiseAlert

  @doc """
  The names of the pipelines that name `key` (in `also_about` or
  `leave_out`) and `name` (in `leave_out`), each sorted:
  `{:ok, %{key: [pipeline name], name: [pipeline name]}}`.
  """
  @spec pipelines(String.t(), term(), String.t(), String.t()) ::
          {:ok, %{key: [String.t()], name: [String.t()]}} | {:error, term()}
  def pipelines(tenant_id, actor, key, name) do
    case Ash.read(Pipeline, actor: actor, tenant: tenant_id) do
      {:ok, pipelines} ->
        named =
          for pipeline <- pipelines,
              state <- [pipeline | released(tenant_id, pipeline)],
              %{also_about: also_about, leave_out: leave_out} <-
                RaiseAlert.named_systems(steps_of(state)),
              reduce: %{key: MapSet.new(), name: MapSet.new()} do
            acc ->
              acc
              |> add_if(:key, key in also_about or key in leave_out, pipeline.name)
              |> add_if(:name, name in leave_out, pipeline.name)
          end

        {:ok, Map.new(named, fn {by, names} -> {by, Enum.sort(names)} end)}

      {:error, error} ->
        Logger.error("NameUses: failed to read the pipelines of #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  # The released revision, when the release runs another revision than the
  # saved one. One that cannot be read is logged and adds nothing (a failed
  # read is logged by `Revisions.fetch/3` as well).
  defp released(tenant_id, %{released_revision: released, revision: current} = pipeline)
       when is_integer(released) and released != current do
    case Revisions.fetch(tenant_id, pipeline.id, released) do
      {:ok, revision, _saved_at} ->
        [revision]

      {:error, reason} ->
        Logger.warning(
          "NameUses: released revision #{released} of pipeline #{pipeline.id} not read: " <>
            inspect(reason)
        )

        []
    end
  end

  defp released(_tenant_id, _pipeline), do: []

  defp add_if(acc, by, true, pipeline_name),
    do: Map.update!(acc, by, &MapSet.put(&1, pipeline_name))

  defp add_if(acc, _by, false, _pipeline_name), do: acc

  # Every step of a pipeline, at any depth.
  defp steps_of(pipeline) do
    [:before, :implementation, :after, :on_error]
    |> Enum.flat_map(&(Map.get(pipeline, &1) || []))
    |> Enum.flat_map(&flatten/1)
  end

  defp flatten(%{} = step) do
    nested =
      step
      |> Map.values()
      |> Enum.flat_map(fn
        list when is_list(list) -> Enum.flat_map(list, &flatten/1)
        %{} = map -> flatten(map)
        _ -> []
      end)

    if Map.has_key?(step, "plugin"), do: [step | nested], else: nested
  end

  defp flatten(_other), do: []
end
