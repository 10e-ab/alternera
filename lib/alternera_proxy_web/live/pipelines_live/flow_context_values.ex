defmodule AlterneraProxyWeb.PipelinesLive.FlowContextValues do
  @moduledoc """
  The context values of a dry run, for the flow's chips: what each step
  that ran wrote, and what it could read when it began.

  A step's record holds what it wrote (`context`). What it read is not
  recorded, so it is worked out by replaying the run in order
  (`PreviewSetup.outcomes/1`) from the context the preview was given, as
  `Runner`'s `visible_context/1` scopes it: a called pipeline sees what its
  callers saw, and its own writes stay its own. A step left out of the
  record, or recorded only as skipped, did not run and has no entry.

  Only a masked result goes in (`Preview.mask/3`): the values are text as
  the viewer may see them. Recorded executions (the wrappers' runs) are not
  masked for the viewer, so they never come here.
  """

  alias AlterneraProxyWeb.PipelinesLive.FlowGraph
  alias AlterneraProxyWeb.PipelinesLive.PreviewSetup

  @typedoc "Flow path (scoped) => the names the step wrote and those it could read."
  @type t :: %{String.t() => %{wrote: map(), saw: map()}}

  @doc """
  The values of the masked dry-run `result`; `calls` are the flow's call
  frames (`FlowState`'s `calls`, the Call step's flow path => `scope`), so
  a callee's steps come under the paths the canvas draws them at. A callee
  no frame draws is left out.
  """
  @spec build(map(), map()) :: t()
  def build(result, calls) do
    given = Map.get(result, :given_context) || %{}
    {_visible, values} = replay(PreviewSetup.outcomes(result), "", given, {calls, %{}})
    values
  end

  defp replay(steps, prefix, visible, {calls, values}) do
    Enum.reduce(steps, {visible, values}, fn step, {visible, values} ->
      if ran?(step) do
        path = prefix <> to_string(Map.get(step, :path))
        wrote = Map.get(step, :context) || %{}

        values =
          values
          |> Map.update(path, %{wrote: wrote, saw: visible}, fn entry ->
            %{entry | wrote: Map.merge(entry.wrote, wrote)}
          end)
          |> called(step, path, visible, calls)

        {Map.merge(visible, wrote), values}
      else
        {visible, values}
      end
    end)
  end

  # The callee sees what its caller sees; what it writes goes no further.
  defp called(values, %{calls: [_ | _] = steps}, path, visible, calls) do
    case Map.get(calls, path) do
      %{scope: scope} ->
        {_visible, values} = replay(steps, scope <> ":", visible, {calls, values})
        values

      # A Script's: the callees drawn in it, each from its last call.
      nil ->
        calls
        |> FlowGraph.script_callee_runs(path, steps)
        |> Enum.reduce(values, fn {scope, run}, values ->
          {_visible, values} = replay(run, scope <> ":", visible, {calls, values})
          values
        end)
    end
  end

  defp called(values, _step, _path, _visible, _calls), do: values

  defp ran?(step), do: to_string(Map.get(step, :outcome)) not in ["skipped", ""]
end
