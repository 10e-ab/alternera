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

  alias ReactiveProxyWeb.ObservatoryLive.StatusColours

  alias ReactiveProxy.Conformance

  @doc """
  Sorts conformance `TestResult` rows into spec order.

  Ordering is `ReactiveProxy.Conformance.case_sort_key/1`, which compares
  numeric id segments as numbers — so h2spec's `http2/6.10` follows
  `http2/6.2` and Autobahn's `10.1.1` follows `9.9.6` rather than sorting
  as text. Because a case id starts with its section's segments, this also
  leaves sections contiguous for `group_by_section/1`.
  """
  @spec sort_results([map()]) :: [map()]
  def sort_results(results) do
    Enum.sort_by(results, &Conformance.case_sort_key(&1.test_file))
  end

  @doc """
  Groups sorted results by section, preserving order. Each entry is
  `{section, %{passed: n, failed: n, unscored: n, cases: [...]}}`.

  `unscored` is reported separately from `passed`/`failed` and is deliberately
  NOT called "skipped": those cases ran and returned a verdict, the suite just
  does not grade them.
  """
  @spec group_by_section([map()]) :: [{String.t(), map()}]
  def group_by_section(results) do
    results
    |> Enum.chunk_by(&Conformance.case_section(&1.test_file))
    |> Enum.map(fn [first | _] = cases ->
      {Conformance.case_section(first.test_file),
       cases |> status_counts() |> Map.put(:cases, cases)}
    end)
  end

  @doc """
  Counts results as `%{passed: n, failed: n, unscored: n}`; an `:error`
  case counts as failed.
  """
  @spec status_counts([map()]) :: %{
          passed: non_neg_integer(),
          failed: non_neg_integer(),
          unscored: non_neg_integer()
        }
  def status_counts(results) do
    %{
      passed: Enum.count(results, &(&1.status == :pass)),
      failed: Enum.count(results, &(&1.status in [:fail, :error])),
      unscored: Enum.count(results, &(&1.status == :skip))
    }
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
        <span class="text-xs text-gray-500 dark:text-gray-300">
          previously {@diff["previous_failed_count"] || 0} failing
        </span>
      </div>
      <%= if @new_failures == [] and @fixed == [] do %>
        <p class="text-xs text-gray-500 dark:text-gray-300">No change in the failing set</p>
      <% else %>
        <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
          <div :if={@new_failures != []}>
            <div class={["text-xs font-medium mb-1", elem(StatusColours.list_text(:failing), 0)]}>
              New failures ({length(@new_failures)})
            </div>
            <ul class="space-y-0.5">
              <li
                :for={case_id <- @new_failures}
                class={["font-mono text-xs", elem(StatusColours.list_text(:failing), 1)]}
              >
                {case_id}
              </li>
            </ul>
          </div>
          <div :if={@fixed != []}>
            <div class={["text-xs font-medium mb-1", elem(StatusColours.list_text(:fixed), 0)]}>
              Fixed ({length(@fixed)})
            </div>
            <ul class="space-y-0.5">
              <li
                :for={case_id <- @fixed}
                class={["font-mono text-xs", elem(StatusColours.list_text(:fixed), 1)]}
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
      tabindex="0"
      role="region"
      aria-label="Conformance cases"
      class="border border-gray-200 dark:border-gray-700 rounded-lg overflow-x-auto"
    >
      <table class="min-w-full divide-y divide-gray-200 dark:divide-gray-700 text-sm">
        <thead class="bg-gray-50 dark:bg-gray-900">
          <tr>
            <th class="px-3 py-1.5 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
              Case
            </th>
            <th class="px-3 py-1.5 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
              Title
            </th>
            <th class="px-3 py-1.5 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
              Status
            </th>
            <th class="px-3 py-1.5 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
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
                <span class="ml-2 text-gray-500 dark:text-gray-300">
                  {summary_line(summary)}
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
              <td class="px-3 py-1.5 text-xs font-mono text-gray-600 dark:text-gray-300 whitespace-pre-wrap">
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
      {case_status_label(@status)}
    </span>
    """
  end

  @doc """
  "N passed, N failed[, N unscored]" for a `status_counts/1` map.

  Built here rather than inline in a template: an inline `<%= if %>` puts
  newlines and indentation into the middle of the sentence, which renders
  fine but makes the text untestable and awkward to read in the DOM.
  """
  @spec summary_line(map()) :: String.t()
  def summary_line(%{passed: p, failed: f, unscored: 0}),
    do: "#{p} passed, #{f} failed"

  def summary_line(%{passed: p, failed: f, unscored: u}),
    do: "#{p} passed, #{f} failed, #{u} unscored"

  @doc """
  The label of a case status. `:skip` is shown as "unscored", never
  "skipped": the case ran and returned a verdict — the suite declined to
  GRADE it (MAY-level, informational, not decidable from the response
  alone), or it is waived with a reason in the Detail column. "Skipped"
  reads as "switched off", which is the one thing it does not mean.
  """
  @spec case_status_label(atom()) :: String.t() | atom()
  def case_status_label(:skip), do: "unscored"
  def case_status_label(status), do: status

  defp status_class(status), do: StatusColours.status_pill(status)
end
