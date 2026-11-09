defmodule AlterneraProxy.Pipelines.RecordedCalls do
  @moduledoc """
  The pipeline calls an execution's recorded steps hold (`summary.steps`).

  A call nests the called pipeline's step entries under its own entry's
  `calls`, and three kinds of entry record one:

    * a Call step's entry;
    * a For each step's entry, and each iteration's entry under it;
    * each call a step made itself while it ran (a Script's
      `pipeline.call`, `Plugin.Provisional.Calls`): the step's entry is
      not a call, its `calls` hold one entry per call it made, each with
      the outcome `called`, the called pipeline in its summary
      (`pipeline_id`) and that pipeline's step entries under its own
      `calls`.

  The walks that look for a pipeline's recorded steps (the recorded calls a
  preview replays, `ApiActions.recorded_outputs/4`; the flow's recorded run
  of a called pipeline; a private pipeline's last call) tell a call from a
  step that made calls with `call?/1`: they go one call deeper into a
  call's `calls`, and into the `calls` of a step that made calls without
  going deeper. Entries are read with atom or string keys.
  """

  @doc """
  Whether `entry` records a pipeline call: a Call or For each step's
  entry, or one call a step made itself (outcome `called`, with the called
  pipeline in its summary).
  """
  @spec call?(term()) :: boolean()
  def call?(%{} = entry) do
    field(entry, :plugin) in ["call", "for_each", :call, :for_each] or
      (field(entry, :outcome) in ["called", :called] and is_binary(callee_id(entry)))
  end

  def call?(_other), do: false

  @doc """
  The id of the pipeline `entry` called as it recorded it
  (`summary.pipeline_id`), or nil.
  """
  @spec callee_id(term()) :: String.t() | nil
  def callee_id(%{} = entry) do
    case entry |> field(:summary) |> field(:pipeline_id) do
      id when is_binary(id) -> id
      _none -> nil
    end
  end

  def callee_id(_other), do: nil

  @doc """
  The entries nested under `entry` (`calls`): the called pipeline's step
  entries for a call, the calls a step made for a step that made them;
  `[]` without.
  """
  @spec nested(term()) :: [map()]
  def nested(%{} = entry), do: entry |> field(:calls) |> List.wrap() |> Enum.filter(&is_map/1)
  def nested(_other), do: []

  defp field(%{} = map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp field(_other, _key), do: nil
end
