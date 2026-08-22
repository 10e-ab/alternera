defmodule ReactiveProxyWeb.ObservatoryLive.ConformanceComponents do
  @moduledoc """
  Function components and pure helpers shared by the Observatory dashboard
  (expanded run row) and the run detail page for `:conformance` runs.

  A conformance run's interesting output is the per-case matrix grouped by
  suite section and how the failing set moved since the previous run (the
  worker stores that diff in `TestRun.config["diff"]`). Both LiveViews
  render exactly the same blocks, so they live here once.
  """

  use Phoenix.Component

  @doc """
  Sorts conformance `TestResult` rows by `{section, ordinal}` where the
  section is the case id minus its last `/segment` and the ordinal is that
  last segment as an integer (0 when it is not one).
  """
  @spec sort_results([map()]) :: [map()]
  def sort_results(results) do
    Enum.sort_by(results, fn result -> {section(result.test_file), ordinal(result.test_file)} end)
  end

  @doc """
  Groups sorted results by section, preserving order. Each entry is
  `{section, %{passed: n, failed: n, cases: [...]}}`.
  """
  @spec group_by_section([map()]) :: [{String.t(), map()}]
  def group_by_section(results) do
    results
    |> Enum.chunk_by(&section(&1.test_file))
    |> Enum.map(fn [first | _] = cases ->
      {section(first.test_file),
       %{
         passed: Enum.count(cases, &(&1.status == :pass)),
         failed: Enum.count(cases, &(&1.status in [:fail, :error])),
         cases: cases
       }}
    end)
  end

  @doc """
  Extracts the run-to-run diff stored by the worker, or nil when the run has
  none (first run of a suite, or a run that errored before comparison).
  """
  @spec diff(map()) :: map() | nil
  def diff(%{config: %{"diff" => %{} = diff}}), do: diff
  def diff(_run), do: nil

  @doc """
  Counts of new/fixed failures from a run's diff, for the list badge.
  """
  @spec diff_counts(map()) :: %{new: non_neg_integer(), fixed: non_neg_integer()} | nil
  def diff_counts(run) do
    case diff(run) do
      nil ->
        nil

      diff ->
        %{
          new: diff |> Map.get("new_failures") |> List.wrap() |> length(),
          fixed: diff |> Map.get("fixed") |> List.wrap() |> length()
        }
    end
  end

  defp section(nil), do: ""

  defp section(case_id) do
    case String.split(case_id, "/") do
      [_single] -> ""
      parts -> parts |> Enum.drop(-1) |> Enum.join("/")
    end
  end

  defp ordinal(nil), do: 0

  defp ordinal(case_id) do
    case case_id |> String.split("/") |> List.last() |> Integer.parse() do
      {n, ""} -> n
      _ -> 0
    end
  end

  @doc """
  "Since previous run" block: link to the previous run, its failed count,
  and the lists of newly failing / fixed case ids.
  """
  attr :diff, :map, required: true
  attr :id, :string, required: true

  def conformance_diff_block(assigns) do
    assigns =
      assign(assigns,
        new_failures: List.wrap(assigns.diff["new_failures"]),
        fixed: List.wrap(assigns.diff["fixed"])
      )

    ~H"""
    <div
      id={@id}
      class="rounded-lg border border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-900/40 p-3 text-sm"
    >
      <div class="flex flex-wrap items-center gap-x-3 gap-y-1 mb-2">
        <span class="font-medium text-gray-700 dark:text-gray-300">Since previous run</span>
        <.link
          :if={@diff["previous_run_id"]}
          navigate={"/observatory/runs/#{@diff["previous_run_id"]}"}
          class="font-mono text-xs text-blue-600 dark:text-blue-400 hover:underline"
        >
          {String.slice(to_string(@diff["previous_run_id"]), 0, 8)}
        </.link>
        <span class="text-xs text-gray-500 dark:text-gray-400">
          previously {@diff["previous_failed_count"] || 0} failing
        </span>
      </div>
      <%= if @new_failures == [] and @fixed == [] do %>
        <p class="text-xs text-gray-500 dark:text-gray-400">No change in the failing set</p>
      <% else %>
        <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
          <div :if={@new_failures != []}>
            <div class="text-xs font-medium text-red-600 dark:text-red-400 mb-1">
              New failures ({length(@new_failures)})
            </div>
            <ul class="space-y-0.5">
              <li
                :for={case_id <- @new_failures}
                class="font-mono text-xs text-red-700 dark:text-red-300"
              >
                {case_id}
              </li>
            </ul>
          </div>
          <div :if={@fixed != []}>
            <div class="text-xs font-medium text-green-600 dark:text-green-400 mb-1">
              Fixed ({length(@fixed)})
            </div>
            <ul class="space-y-0.5">
              <li
                :for={case_id <- @fixed}
                class="font-mono text-xs text-green-700 dark:text-green-300"
              >
                {case_id}
              </li>
            </ul>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  @doc """
  Per-case table grouped by suite section: a subheader row per section with
  its pass/fail counts, then one row per case.
  """
  attr :results, :list, required: true, doc: "sorted conformance TestResult rows"
  attr :id, :string, required: true

  def conformance_case_table(assigns) do
    assigns = assign(assigns, :sections, group_by_section(assigns.results))

    ~H"""
    <div
      id={@id}
      class="border border-gray-200 dark:border-gray-700 rounded-lg overflow-x-auto"
    >
      <table class="min-w-full divide-y divide-gray-200 dark:divide-gray-700 text-sm">
        <thead class="bg-gray-50 dark:bg-gray-900">
          <tr>
            <th class="px-3 py-1.5 text-left text-xs font-medium text-gray-500 uppercase">
              Case
            </th>
            <th class="px-3 py-1.5 text-left text-xs font-medium text-gray-500 uppercase">
              Title
            </th>
            <th class="px-3 py-1.5 text-left text-xs font-medium text-gray-500 uppercase">
              Status
            </th>
            <th class="px-3 py-1.5 text-left text-xs font-medium text-gray-500 uppercase">
              Detail
            </th>
          </tr>
        </thead>
        <tbody class="divide-y divide-gray-200 dark:divide-gray-700">
          <%= for {section, summary} <- @sections do %>
            <tr class="bg-gray-100 dark:bg-gray-800/60" data-conformance-section={section}>
              <td colspan="4" class="px-3 py-1 text-xs">
                <span class="font-mono font-medium text-gray-700 dark:text-gray-200">
                  {section}
                </span>
                <span class="ml-2 text-gray-500 dark:text-gray-400">
                  {summary.passed} passed, {summary.failed} failed
                </span>
              </td>
            </tr>
            <tr :for={result <- summary.cases}>
              <td class="px-3 py-1.5 font-mono text-xs whitespace-nowrap text-gray-900 dark:text-gray-100">
                {result.test_file}
              </td>
              <td class="px-3 py-1.5 text-xs text-gray-700 dark:text-gray-300">
                {result.test_name}
              </td>
              <td class="px-3 py-1.5">
                <.case_status_badge status={result.status} />
              </td>
              <td class="px-3 py-1.5 text-xs font-mono text-gray-600 dark:text-gray-400 whitespace-pre-wrap">
                {result.error_message}
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    """
  end

  attr :status, :atom, required: true

  defp case_status_badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
      status_class(@status)
    ]}>
      {@status}
    </span>
    """
  end

  defp status_class(:pass),
    do: "bg-sky-100 text-sky-800 dark:bg-sky-900/30 dark:text-sky-300"

  defp status_class(:fail),
    do: "bg-amber-100 text-amber-800 dark:bg-amber-900/30 dark:text-amber-400"

  defp status_class(:error),
    do: "bg-orange-100 text-orange-800 dark:bg-orange-900/30 dark:text-orange-400"

  defp status_class(_), do: "bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-400"
end
