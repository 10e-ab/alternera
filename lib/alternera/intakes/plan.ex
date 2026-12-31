defmodule Alternera.Intakes.Plan do
  @moduledoc """
  What comes before a request's drafts: the analysis (`analysis`, what was
  found), the plan (`decisions`, what changes in which pipeline and step,
  what stays, what was agreed, and the test that proves each scenario) and
  its tasks (`Work.Task`), written by a person or by the assistant, then
  reviewed by a person, plan and tasks together.

  A review is kept in the request's `section_checks` under `"plan"`: who,
  when, for which build, and a fingerprint of the plan and of what the tasks
  say, so that a plan has to be read again when it changed afterwards, a task
  was added, removed or reworded, or the next version is built. A scenario
  changed later does not: its test needs a person's word of its own. Ticking a task off, giving it to someone, its dates and its
  time change nothing, nor does the task that `Intakes.Versions` adds by
  itself to bring what was built up to date. Only the request's page marks a review
  (`reviewed_attrs/4`): the tools write the other checks and never this one.
  `"tasks"` there says that no tasks are needed (`no_tasks_attrs/2`), and
  `"skipped"` which steps before the change a person chose to go on without
  (`skip_attrs/3`), for the version being built: the next one asks for them again.

  The tasks are passed in: they are Work's, which is built on this context.
  """

  @key "plan"
  @no_tasks "tasks"
  @skipped "skipped"
  @skippable ~w(analyze plan plan_tasks review start_pipeline)

  @typep request :: map()
  @typep tasks :: [map()]

  @doc "The plan's text, or nil when nothing is written."
  @spec text(request()) :: String.t() | nil
  def text(request), do: written(request.decisions)

  @doc "The analysis's text, or nil when nothing is written."
  @spec analysis(request()) :: String.t() | nil
  def analysis(request), do: written(request.analysis)

  defp written(text) do
    case String.trim(text || "") do
      "" -> nil
      text -> text
    end
  end

  @doc """
  Where the plan stands: `:none` (nothing written), `:written` (not
  reviewed), `{:changed, check}` (it or its tasks changed since the review)
  or `{:reviewed, check}`; `check` has `"by"` and `"at"`.
  """
  @spec state(request(), tasks()) :: :none | :written | {:changed, map()} | {:reviewed, map()}
  def state(request, tasks) do
    check = Map.get(request.section_checks || %{}, @key)

    cond do
      text(request) == nil -> :none
      check == nil -> :written
      check["what"] == seen(request, tasks) -> {:reviewed, check}
      true -> {:changed, check}
    end
  end

  @doc "Whether the plan as it is now, with its tasks, was reviewed."
  @spec reviewed?(request(), tasks()) :: boolean()
  def reviewed?(request, tasks), do: match?({:reviewed, _check}, state(request, tasks))

  @doc "Whether a review (`state/2`'s `check`) was of an earlier build's plan."
  @spec earlier_build?(request(), map()) :: boolean()
  def earlier_build?(request, check), do: (check["build"] || 0) != request.build_number

  @doc "What names the plan and tasks as they are now, for the page to send back with the review."
  @spec seen(request(), tasks()) :: String.t() | nil
  def seen(request, tasks) do
    case text(request) do
      nil ->
        nil

      text ->
        fingerprint([
          "build #{request.build_number}",
          text
          | tasks |> Enum.filter(&planned?/1) |> Enum.map(&words/1) |> Enum.sort()
        ])
    end
  end

  # Not one that a new version of the request made: nobody planned it.
  defp planned?(task), do: task.request_version == nil

  # What a task says, without where it stands.
  defp words(task) do
    steps = for step <- task.steps || [], do: step["text"]
    Jason.encode!([to_string(task.id), task.title, task.notes || "", steps])
  end

  @doc """
  The change that marks the plan as reviewed with `stamp` (`"by"`, `"at"`),
  for `Submissions.plan/3`; `:changed` when it is not the one `seen`.
  """
  @spec reviewed_attrs(request(), tasks(), String.t() | nil, map()) :: {:ok, map()} | :changed
  def reviewed_attrs(request, tasks, seen, stamp) do
    if is_binary(seen) and seen == seen(request, tasks),
      do:
        {:ok,
         put(
           request,
           @key,
           Map.merge(stamp, %{
             "state" => "checked",
             "what" => seen,
             "build" => request.build_number
           })
         )},
      else: :changed
  end

  @doc "Whether somebody said that the request needs no tasks."
  @spec no_tasks?(request()) :: boolean()
  def no_tasks?(request),
    do: match?(%{"state" => "none"}, Map.get(request.section_checks || %{}, @no_tasks))

  @doc "The change that says so, for `Submissions.plan/3`."
  @spec no_tasks_attrs(request(), map()) :: map()
  def no_tasks_attrs(request, stamp),
    do: put(request, @no_tasks, Map.put(stamp, "state", "none"))

  @doc "The steps before the pipeline that are not done: what Skip to this passes over."
  @spec open_steps(request(), tasks()) :: [String.t()]
  def open_steps(request, tasks) do
    [
      {"analyze", analysis(request) != nil},
      {"plan", text(request) != nil},
      {"plan_tasks", tasks != [] or no_tasks?(request)},
      {"review", reviewed?(request, tasks)}
    ]
    |> Enum.reject(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  @doc "The steps a person skipped for the version being built."
  @spec skipped(request()) :: [String.t()]
  def skipped(request) do
    build = request.build_number

    case Map.get(request.section_checks || %{}, @skipped) do
      %{"build" => ^build, "steps" => steps} when is_list(steps) -> steps
      _none_or_earlier -> []
    end
  end

  @doc """
  Whether a person said to go on without a reviewed plan: the review skipped,
  or the plan itself, with none written, so that there is nothing to review.
  """
  @spec review_skipped?(request()) :: boolean()
  def review_skipped?(request) do
    skipped = skipped(request)
    "review" in skipped or ("plan" in skipped and text(request) == nil)
  end

  @doc "The change that skips `steps`, for `Submissions.plan/3`; what cannot be skipped is left out."
  @spec skip_attrs(request(), [String.t()], map()) :: map()
  def skip_attrs(request, steps, stamp) do
    steps = Enum.filter(@skippable, &(&1 in steps or &1 in skipped(request)))
    put_skipped(request, steps, stamp)
  end

  @doc "The change that takes a skipped step back."
  @spec bring_back_attrs(request(), String.t(), map()) :: map()
  def bring_back_attrs(request, step, stamp),
    do: put_skipped(request, List.delete(skipped(request), step), stamp)

  defp put_skipped(request, steps, stamp) do
    check = %{"state" => "skipped", "steps" => steps, "build" => request.build_number}
    put(request, @skipped, Map.merge(stamp, check))
  end

  defp put(request, key, check),
    do: %{section_checks: Map.put(request.section_checks || %{}, key, check)}

  # The text alone when there are no tasks, so that a review stands when the
  # last task goes back to how it was read.
  defp fingerprint(parts) do
    :sha256
    |> :crypto.hash(Enum.join(parts, "\n\0"))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 32)
  end
end
