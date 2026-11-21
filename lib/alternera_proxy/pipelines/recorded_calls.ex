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
  entry, one call a step made itself (outcome `called`, with the called
  pipeline in its summary), or an Async step's entry where a pipeline test
  or the preview ran its pipeline at the step (`summary.dry_run`). A live
  Async step's entry is none: its pipeline ran in an exchange of its own.
  """
  @spec call?(term()) :: boolean()
  def call?(%{} = entry) do
    plugin = field(entry, :plugin)

    plugin in ["call", "for_each", :call, :for_each] or
      (plugin in ["async", :async] and dry_run?(entry) and is_binary(callee_id(entry))) or
      (field(entry, :outcome) in ["called", :called] and is_binary(callee_id(entry)))
  end

  def call?(_other), do: false

  defp dry_run?(entry), do: entry |> field(:summary) |> field(:dry_run) == true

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

  @later_phases [:response, :request_body, :response_body]

  @doc """
  `entry` and the records of its later phases (`StepOutcomes`' phase keys
  `response`, `request_body`, `response_body`), each with its outcome and
  error in that phase.
  """
  @spec phases(map()) :: [map()]
  def phases(%{} = entry),
    do: [
      entry | for(phase <- @later_phases, %{} = recorded <- [field(entry, phase)], do: recorded)
    ]

  @doc """
  `entry` with the `calls` of its later phases (`entry.request_body.calls`
  and the like) moved into its own `calls`, at every depth, as
  `StepOutcomes` folds a phase into a pipeline's steps: by path, a step
  already there gaining the phase's key, a new one appended. A path that
  is there more than once (a step that ran more than once) is matched in
  order: a phase's first entry for it goes to the first, its second to the
  second. The phase keys keep the rest of what they record (the call's
  outcome and error in that phase) and lose their `calls`, so folding a
  folded entry again changes nothing. A call whose callee ran a step in a
  body phase records that step's outcome there, so a walk that reads only
  `calls` would see it skipped.
  """
  @spec fold_phases(term()) :: term()
  def fold_phases(%{} = entry) do
    calls = entry |> nested() |> Enum.map(&fold_phases/1)

    {entry, folded} =
      Enum.reduce(@later_phases, {entry, calls}, fn phase, {entry, acc} ->
        {acc, _matched} =
          entry
          |> field(phase)
          |> nested()
          |> Enum.reduce({acc, %{}}, &put_phase(&2, phase, fold_phases(&1)))

        {without_phase_calls(entry, phase), acc}
      end)

    cond do
      folded == [] -> entry
      Map.has_key?(entry, "calls") -> Map.put(entry, "calls", folded)
      true -> Map.put(entry, :calls, folded)
    end
  end

  def fold_phases(other), do: other

  # `matched` counts, per path, the phase's entries placed so far, so the
  # n-th of a path goes to the n-th call with that path.
  defp put_phase({calls, matched}, phase, step) do
    path = field(step, :path)
    seen = Map.get(matched, path, 0)

    case path && nth_index(calls, path, seen) do
      nil ->
        {calls ++ [step], matched}

      index ->
        call = Enum.at(calls, index)
        key = if Map.has_key?(call, "path"), do: Atom.to_string(phase), else: phase

        {List.replace_at(calls, index, Map.put(call, key, phase_entry(step))),
         Map.put(matched, path, seen + 1)}
    end
  end

  # The phase's record without the calls it held, now in `calls`.
  defp without_phase_calls(entry, phase) do
    Enum.reduce([phase, Atom.to_string(phase)], entry, fn key, entry ->
      case Map.get(entry, key) do
        %{} = recorded -> Map.put(entry, key, Map.drop(recorded, [:calls, "calls"]))
        _other -> entry
      end
    end)
  end

  defp nth_index(calls, path, n) do
    calls
    |> Enum.with_index()
    |> Enum.filter(fn {call, _index} -> field(call, :path) == path end)
    |> Enum.at(n)
    |> case do
      {_call, index} -> index
      nil -> nil
    end
  end

  # A step's outcome in a later phase, as `StepOutcomes` keeps it: without
  # what names the step, which its entry says already.
  defp phase_entry(step),
    do:
      Map.drop(
        step,
        [:id, :path, :section, :side, :plugin, :type] ++ ~w(id path section side plugin type)
      )

  defp field(%{} = map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp field(_other, _key), do: nil
end
