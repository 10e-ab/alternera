defmodule AlterneraProxyWeb.PipelinesLive.FlowTestFacts do
  @moduledoc """
  What the test picked says about each node of the flow, drawn at the node's
  bottom (`FlowComponents`): the mock it answers with, its Spy (`Spy: 3
  passed`) and the other assertions naming it. The Request and Response ends keep
  the pipeline view's look: `method/1` and the run's outcome in the pill.
  Each fact is `%{text, tone}`, the tone `:pass`, `:fail`
  or `:info`, and its text says the outcome in words.

  The test is the one being edited, as drafted, or the one picked, masked; the run
  is `FlowTests.shown_run/1`. Nodes are found by the step ids the stubs and
  the assertions name, among this pipeline's and the frames drawn
  (`FlowState.frames/1`), so a node's key is its path, scope included.
  """

  alias AlterneraProxy.Pipelines.TestRun.Compare
  alias AlterneraProxyWeb.PipelinesLive.FlowGraph
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelinesLive.FlowTestEditing
  alias AlterneraProxyWeb.PipelinesLive.FlowTests

  # A step's Spy (Called, Input, Output) reads as one fact.
  @spy_types ~w(step_called step_input step_output)

  @type fact :: %{text: String.t(), tone: :pass | :fail | :info}

  @doc "The facts by node path."
  @spec build(FlowState.t()) :: %{String.t() => [fact()]}
  def build(%{details_tab: :tests} = state) do
    case draft(state) do
      nil ->
        %{}

      draft ->
        run = FlowTests.shown_run(state)
        results = Compare.results(run && run[:assertion_results])
        frames = FlowState.frames(state)

        %{}
        |> add(stubs(draft, frames))
        |> add(spies(draft, frames, results))
        |> add(values(draft, frames, results))
    end
  end

  def build(_state), do: %{}

  defp draft(state) do
    case {FlowTestEditing.editing(state), FlowTests.picked(state)} do
      {%{draft: draft}, _picked} -> draft
      {nil, _picked} -> viewing_draft(state)
    end
  end

  defp viewing_draft(%{tests: %{viewing: %{draft: draft}}}), do: draft
  defp viewing_draft(_state), do: nil

  @doc "The method of the test's request, for the Request end."
  @spec method(FlowState.t()) :: String.t() | nil
  def method(state) do
    case state |> draft() |> then(&(&1 && &1["input"])) do
      %{"method" => method} when is_binary(method) and method != "" -> method
      _none -> nil
    end
  end

  @doc "How many of the run's assertions held, for the Response end's title."
  @spec held(map() | nil) :: String.t() | nil
  def held(run) do
    case Compare.results(run && run[:assertion_results]) do
      results when results == %{} ->
        nil

      results ->
        passed = Enum.count(results, fn {_id, result} -> result.passed end)
        "#{passed} of #{map_size(results)} assertions passed"
    end
  end

  defp add(facts, pairs) do
    Enum.reduce(pairs, facts, fn {path, fact}, facts ->
      Map.update(facts, path, [fact], &(&1 ++ [fact]))
    end)
  end

  # The mocks: on the Upstream, and on each Request step its calls'.
  defp stubs(draft, frames) do
    {upstream, calls} = Enum.split_with(draft["stubs"] || [], &(&1["kind"] == "upstream"))

    upstream_facts =
      for stub <- upstream, path = upstream_path(frames), path != nil do
        {path, %{text: "Mocked #{stub["status_code"]}", tone: :info}}
      end

    call_facts =
      for {{pipeline_id, step_id}, stubs} <-
            Enum.group_by(calls, &{&1["pipeline_id"], &1["step_id"]}),
          path = step_path(frames, pipeline_id, step_id),
          path != nil do
        statuses =
          stubs |> Enum.sort_by(& &1["ordinal"]) |> Enum.map_join(", ", & &1["status_code"])

        {path, %{text: "Mocked #{statuses}", tone: :info}}
      end

    upstream_facts ++ call_facts
  end

  defp upstream_path(frames) do
    Enum.find_value(frames, fn frame ->
      case FlowGraph.find_upstream(frame.flow) do
        nil -> nil
        node -> node.path
      end
    end)
  end

  defp spies(draft, frames, results) do
    draft["expectations"]
    |> Compare.step_assertions()
    |> Enum.filter(&(&1["type"] in @spy_types))
    |> by_step(frames)
    |> Enum.flat_map(fn {path, assertions} ->
      assertions |> tally(results, "Spy: ") |> Enum.map(&{path, &1})
    end)
  end

  # The step's other assertions, counted.
  defp values(draft, frames, results) do
    draft["expectations"]
    |> Compare.step_assertions()
    |> Enum.reject(&(&1["type"] in @spy_types))
    |> by_step(frames)
    |> Enum.flat_map(fn {path, assertions} ->
      assertions |> tally(results, "") |> Enum.map(&{path, &1})
    end)
  end

  defp by_step(assertions, frames) do
    assertions
    |> Enum.group_by(&step_path(frames, &1["pipeline_id"], &1["step_id"]))
    |> Enum.reject(fn {path, _assertions} -> is_nil(path) end)
  end

  defp tally(assertions, results, lead) do
    shown = Enum.map(assertions, &results[&1["id"]])
    passed = Enum.count(shown, &match?(%{passed: true}, &1))
    failed = Enum.count(shown, &match?(%{passed: false}, &1))
    waiting = length(shown) - passed - failed

    [
      passed > 0 && %{text: "#{lead}#{counted(passed, lead)} passed", tone: :pass},
      failed > 0 && %{text: "#{lead}#{counted(failed, lead)} failed", tone: :fail},
      waiting > 0 && %{text: "#{lead}#{count(waiting)}", tone: :info}
    ]
    |> Enum.filter(& &1)
  end

  defp counted(number, ""), do: count(number)
  defp counted(number, _lead), do: number

  defp count(1), do: "1 assertion"
  defp count(number), do: "#{number} assertions"

  defp step_path(frames, pipeline_id, step_id) do
    Enum.find_value(frames, fn frame ->
      if to_string(frame.pipeline.id) == pipeline_id do
        case FlowGraph.find_by_id(frame.flow, step_id) do
          nil -> nil
          node -> node.path
        end
      end
    end)
  end
end
