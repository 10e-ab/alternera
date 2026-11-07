defmodule AlterneraProxy.Testing.Assertions.StepRuns do
  @moduledoc """
  What a pipeline test's run recorded of one step, for the step assertions
  (`StepCalledAssertion`, `StepOutcomeAssertion`, `StepSummaryAssertion`,
  `StepSpyAssertion`).

  The run puts `:pipeline_steps` on the response (`TestRun.Compare`): each
  applied pipeline's step outcomes, by pipeline id. A Call step's outcome
  holds the called pipeline's under `calls`, so a step of a called pipeline
  is found under that pipeline's id.

  ## Counting

  A step is called once for each outcome it recorded in one phase, leaving
  out the outcomes of a step that did not run (`skipped`, `disabled`,
  `unavailable`, `unlicensed`). A step records an outcome per phase it runs
  in, so the count is the largest count of any phase: a step that runs on
  the response head and body was called once, and a pipeline called three
  times from one phase has its steps called three times. A retry inside a
  step is that step's one call. A step that never ran, a disabled one, and
  one of a pipeline the run never reached count 0.

  The Upstream is no step a run reports: an assertion made on it has
  `"upstream" => true`, and it was called when the run forwarded through
  that pipeline (`answered_by`), never more than once.
  """

  @not_run ~w(skipped disabled unavailable unlicensed)
  # Bookkeeping, and what changes by itself: an `equals` on a timing or a
  # revision would not pass a later run.
  @bookkeeping ~w(calls exchange_id pipeline_id pipeline_revision attempt needs_body
                  secret_outputs time_us outbound_us duration_ms elapsed_ms)
  @most_fields 40

  @doc "Every outcome `config` names's step recorded, in run order."
  @spec entries(map(), map() | nil) :: [map()]
  def entries(config, response) do
    pipeline_id = to_string(config["pipeline_id"])
    step_id = config["step_id"]

    response
    |> steps()
    |> Enum.flat_map(fn {id, outcomes} -> walk(to_string(id), outcomes) end)
    |> Enum.filter(fn {id, outcome} ->
      id == pipeline_id and field(outcome, :id) == step_id
    end)
    |> Enum.map(&elem(&1, 1))
  end

  @doc "The outcomes among `entries` of the step actually running."
  @spec ran([map()]) :: [map()]
  def ran(entries), do: Enum.reject(entries, &(outcome(&1) in @not_run))

  @doc "How many times the step `config` names was called (see the module's rule)."
  @spec calls(map(), map() | nil) :: non_neg_integer()
  def calls(%{"upstream" => true} = config, response) do
    case response && Map.get(response, :answered_by) do
      %{kind: :forward, pipeline_id: id} ->
        if to_string(id) == to_string(config["pipeline_id"]), do: 1, else: 0

      _none ->
        0
    end
  end

  def calls(config, response) do
    config
    |> entries(response)
    |> ran()
    |> Enum.frequencies_by(&field(&1, :phase))
    |> Map.values()
    |> Enum.max(fn -> 0 end)
  end

  @doc """
  What the step `config` names recorded in `response`, for a Step result
  assertion to pick from: `%{field, label, value}`, one for each plain value
  in its summary, the first phase's where phases differ, and its error.
  Bookkeeping (ids, attempts) and lists are left out, so a step that
  recorded nothing else offers nothing.
  """
  @spec fields(map(), map() | nil) :: [%{field: String.t(), label: String.t(), value: String.t()}]
  def fields(config, response) do
    config
    |> entries(response)
    |> ran()
    |> Enum.flat_map(&entry_fields/1)
    |> Enum.uniq_by(& &1.field)
    |> Enum.take(@most_fields)
  end

  defp entry_fields(entry) do
    leaves = entry |> field(:summary) |> leaves("")

    case field(entry, :error) do
      nil -> leaves
      error -> leaves ++ [leaf("error", error)]
    end
  end

  defp leaves(%{} = map, prefix) do
    map
    |> Enum.reject(fn {key, _value} -> to_string(key) in @bookkeeping end)
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.flat_map(fn {key, value} -> leaves(value, prefix <> to_string(key) <> ".") end)
  end

  defp leaves(value, prefix) when is_binary(value) or is_number(value) or is_boolean(value),
    do: [leaf(String.trim_trailing(prefix, "."), value)]

  defp leaves(_other, _prefix), do: []

  defp leaf(path, value), do: %{field: path, label: label(path), value: to_string(value)}

  @doc ~S|A recorded field in words: `"output.status"` is `"Output status"`.|
  @spec label(String.t()) :: String.t()
  def label(""), do: "Everything recorded"

  def label(path) do
    path
    |> String.replace(~r/[._]/, " ")
    |> String.replace(~r/\b(url|id|http)\b/i, &String.upcase/1)
    |> capitalize_first()
  end

  defp capitalize_first(<<first::utf8, rest::binary>>),
    do: String.upcase(<<first::utf8>>) <> rest

  @doc "An outcome's `outcome`, as text."
  @spec outcome(map()) :: String.t()
  def outcome(entry), do: to_string(field(entry, :outcome))

  @doc """
  The one outcome `entries` add up to, as the flow's diagram shows it: the
  first that was not `skipped` (a step that only runs on the response records
  a `skipped` request phase first), `"not run"` with no entries.
  """
  @spec overall([map()]) :: String.t()
  def overall([]), do: "not run"

  def overall(entries) do
    outcomes = Enum.map(entries, &outcome/1)
    Enum.find(outcomes, hd(outcomes), &(&1 != "skipped"))
  end

  @doc "The spies (`TestRun.Spy`) the step `config` names left, in run order."
  @spec spies(map(), map()) :: [map()]
  def spies(config, response) do
    for entry <- config |> entries(response) |> ran(),
        %{} = spy <- [field(entry, :spy)],
        do: spy
  end

  @doc """
  Why the step `config` names did not run in `response`, in words, for an
  assertion that fails on it; nil when it ran. Its outcomes say it when
  they are there: disabled, unavailable (with the step's error),
  unlicensed, or skipped with the reason the runner or the plugin gave
  (`not_in_phase`: On error ran in a phase the step cannot run in). A
  step skipped on the head alone runs in a later phase the run did not
  reach (no body to run on, or an answer before it). With no outcome at
  all, its pipeline did not run on this request, or the run never reached
  the step: a step of the same pipeline answered first, the step is not
  in the pipeline, or it is on a path the run did not take.
  """
  @spec why_not_run(map(), map() | nil) :: String.t() | nil
  def why_not_run(config, response) do
    case entries(config, response) do
      [] -> never_reached(config, response)
      entries -> if ran(entries) == [], do: not_run(entries), else: nil
    end
  end

  defp not_run(entries) do
    outcomes = Enum.map(entries, &outcome/1)

    cond do
      "disabled" in outcomes -> "it is disabled"
      "unlicensed" in outcomes -> "its plugin is not licensed"
      "unavailable" in outcomes -> unavailable(entries)
      true -> skipped(entries)
    end
  end

  defp unavailable(entries) do
    case Enum.find_value(entries, &present(field(&1, :error))) do
      nil -> "it is unavailable"
      error -> "it is unavailable: #{error}"
    end
  end

  defp skipped(entries) do
    reason =
      Enum.find_value(entries, fn entry ->
        entry |> field(:summary) |> Kernel.||(%{}) |> field(:reason) |> present()
      end)

    case reason do
      nil -> "it runs in a later phase the run did not reach"
      "not_in_phase" -> "On error ran in a phase it cannot run in"
      reason -> "it was skipped: #{reason}"
    end
  end

  defp never_reached(config, response) do
    pipeline_id = to_string(config["pipeline_id"])

    cond do
      pipeline_id not in ran_pipelines(response) ->
        "its pipeline did not run on this request"

      step = answering_step(pipeline_id, response) ->
        "the run never reached it: step #{step} answered first"

      true ->
        "the run never reached it: it is not in the pipeline, " <>
          "or it is on a path the run did not take"
    end
  end

  # Every pipeline the run went through, the called ones included.
  defp ran_pipelines(response) do
    response
    |> steps()
    |> Enum.flat_map(fn {id, outcomes} -> walk(to_string(id), outcomes) end)
    |> MapSet.new(fn {id, _outcome} -> id end)
    |> MapSet.union(MapSet.new(steps(response), fn {id, _outcomes} -> to_string(id) end))
  end

  defp answering_step(pipeline_id, response) do
    case response && Map.get(response, :answered_by) do
      %{kind: :answer, pipeline_id: id, step_id: step} when step not in [nil, ""] ->
        if to_string(id) == pipeline_id, do: to_string(step)

      _none ->
        nil
    end
  end

  defp present(value) when value in [nil, ""], do: nil
  defp present(value), do: to_string(value)

  @doc "A field of an outcome, whichever way its keys are written."
  @spec field(map(), atom()) :: term()
  def field(entry, key), do: Map.get(entry, key, Map.get(entry, Atom.to_string(key)))

  defp steps(%{pipeline_steps: %{} = steps}), do: steps
  defp steps(_response), do: %{}

  defp walk(id, outcomes) do
    Enum.flat_map(List.wrap(outcomes), fn outcome ->
      [{id, outcome} | called(outcome)]
    end)
  end

  defp called(outcome) do
    case field(outcome, :calls) do
      [_ | _] = calls -> walk(callee(outcome), calls)
      _none -> []
    end
  end

  defp callee(outcome) do
    outcome |> field(:summary) |> Kernel.||(%{}) |> field(:pipeline_id) |> to_string()
  end
end
