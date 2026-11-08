defmodule AlterneraProxyWeb.PipelinesLive.PipelineHealth do
  @moduledoc """
  How a pipeline is doing, in its expanded row on /pipelines (the table's
  and the tree's): what the editor does not show next to the list.

    * **Last 24 hours** — from the pipeline's metric snapshots
      (`PerformanceMetrics.get_pipeline_activity/3`): the exchanges it
      applied to and how many of them failed, per hour as bars (failures in
      orange on top, sky for the rest, the counts in words beside them), its
      steps' p95 time per side (the worst minute's) and its steps that ran
      past their timeouts. Every exchange counts, recorded or not. With
      metrics off (licensing, or the server's setting) it says so instead.
    * **Recent executions** — the newest five recorded executions in the
      last day (`LastMatch.recent/4`): when, the request, OK or Failed in
      words (with the error), how long, and a link to the pipeline's flow on
      its Executions tab previewing that exchange.
    * **Slowest steps** — each step's median and slowest own time across
      the newest fifty recorded executions in the day, from their
      `summary.steps` (the request phase's time plus a later phase's), the
      five slowest by median, named as the parent's `step_labels` map
      names them.

  Read once when the component mounts on a connected socket, as
  `ActivityLinks` is: the panel renders only for an expanded row. Every
  read of executions runs as the viewer in the tenant.
  """

  use AlterneraProxyWeb, :live_component

  alias AlterneraProxy.Telemetry.PerformanceMetrics
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.PipelinesLive.FlowTimings
  alias AlterneraProxyWeb.PipelinesLive.LastMatch

  @recent 5
  @step_sample 50
  @slowest 5
  @hours 24
  # Where a step's time in a later phase is kept, as `StepOutcomes`
  # walks them.
  @later_phases ~w(request request_body response response_body)
  # What a recent row shows; the summary is read for the step times only.
  @row_fields [
    :id,
    :exchange_id,
    :inserted_at,
    :method,
    :original_url,
    :success,
    :error_message,
    :execution_time_us
  ]

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:loaded_key, nil)
     |> assign(:activity, nil)
     |> assign(:executions, nil)
     |> assign(:recent, [])
     |> assign(:sampled, 0)
     |> assign(:slowest, [])
     |> assign(:step_labels, %{})}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      assign(
        socket,
        Map.take(assigns, [:id, :pipeline_id, :tenant_id, :current_user, :step_labels])
      )

    %{pipeline_id: pipeline_id, tenant_id: tenant_id} = socket.assigns
    key = {pipeline_id, tenant_id}

    # A stream row is re-inserted on every toggle; keep what was read.
    if connected?(socket) and socket.assigns.loaded_key != key do
      {:ok,
       socket
       |> assign(:loaded_key, key)
       |> assign(:activity, load_activity(tenant_id, pipeline_id))
       |> assign_executions(load_executions(socket.assigns))}
    else
      {:ok, socket}
    end
  end

  defp load_activity(nil, _pipeline_id), do: :disabled

  defp load_activity(tenant_id, pipeline_id) do
    hour = DateTime.utc_now() |> DateTime.to_unix() |> div(3600) |> Kernel.*(3600)
    from = DateTime.from_unix!(hour - (@hours - 1) * 3600)
    PerformanceMetrics.get_pipeline_activity(tenant_id, pipeline_id, from: from)
  end

  # What the panel shows of the executions, worked out once: the newest
  # rows without their summaries, and the step table. The executions
  # themselves are not kept: each holds its whole summary.
  defp assign_executions(socket, :error), do: assign(socket, :executions, :error)

  defp assign_executions(socket, executions) do
    socket
    |> assign(:executions, :loaded)
    |> assign(
      :recent,
      executions |> Enum.take(@recent) |> Enum.map(&Map.take(&1, @row_fields))
    )
    |> assign(:sampled, length(executions))
    |> assign(:slowest, slowest_steps(executions, socket.assigns.step_labels))
  end

  defp load_executions(%{pipeline_id: pipeline_id, current_user: user, tenant_id: tenant_id}) do
    case LastMatch.recent(pipeline_id, user, tenant_id, @step_sample) do
      {:ok, executions} -> executions
      :error -> :error
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="space-y-4">
      <section id={"#{@id}-day"} aria-labelledby={"#{@id}-day-title"}>
        <h4 id={"#{@id}-day-title"} class="text-sm font-medium text-gray-700 dark:text-gray-300">
          Last 24 hours
        </h4>
        <%= cond do %>
          <% is_nil(@activity) -> %>
            <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">Loading…</p>
          <% @activity == :disabled -> %>
            <p id={"#{@id}-metrics-off"} class="mt-1 text-sm text-gray-600 dark:text-gray-300">
              Metrics are off, so match counts and step times are not collected.
            </p>
          <% true -> %>
            <.day_figures id={@id} activity={@activity} />
            <.day_bars id={@id} buckets={@activity.buckets} current_user={@current_user} />
        <% end %>
      </section>

      <section id={"#{@id}-recent"} aria-labelledby={"#{@id}-recent-title"}>
        <div class="flex items-baseline justify-between gap-4">
          <h4
            id={"#{@id}-recent-title"}
            class="text-sm font-medium text-gray-700 dark:text-gray-300"
          >
            Recent executions
          </h4>
          <.link
            id={"#{@id}-all-executions"}
            navigate={FlowComponents.flow_path(@pipeline_id, nil, tab: :executions)}
            data-workbench-open={FlowComponents.workbench_key(@pipeline_id, nil, tab: :executions)}
            data-no-expand
            class="text-xs text-indigo-600 hover:text-indigo-800 dark:text-indigo-400 dark:hover:text-indigo-300"
          >
            All executions
          </.link>
        </div>
        <%= cond do %>
          <% is_nil(@executions) -> %>
            <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">Loading…</p>
          <% @executions == :error -> %>
            <p id={"#{@id}-recent-error"} class="mt-1 text-sm text-gray-600 dark:text-gray-300">
              The executions could not be read.
            </p>
          <% @recent == [] -> %>
            <p id={"#{@id}-recent-none"} class="mt-1 text-sm text-gray-600 dark:text-gray-300">
              No recorded execution in the last day.
            </p>
          <% true -> %>
            <table class="alternera-table alternera-table-compact text-xs mt-1">
              <thead>
                <tr>
                  <th>When</th>
                  <th>Request</th>
                  <th>Outcome</th>
                  <th class="text-right">Time</th>
                  <th><span class="sr-only">Open</span></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={execution <- @recent} id={"#{@id}-execution-#{execution.id}"}>
                  <td
                    class="whitespace-nowrap"
                    title={LastMatch.absolute_time(execution.inserted_at, @current_user)}
                  >
                    {LastMatch.relative_time(execution.inserted_at)}
                  </td>
                  <td class="font-mono max-w-md truncate" title={execution.original_url}>
                    {execution.method} {request_path(execution.original_url)}
                  </td>
                  <td>
                    <.alternera_badge :if={execution.success != false} color="sky">
                      OK
                    </.alternera_badge>
                    <span :if={execution.success == false} class="inline-flex items-center gap-2">
                      <.alternera_badge color="orange">Failed</.alternera_badge>
                      <span
                        :if={execution.error_message}
                        class="truncate max-w-xs text-gray-600 dark:text-gray-300"
                        title={execution.error_message}
                      >
                        {execution.error_message}
                      </span>
                    </span>
                  </td>
                  <td class="text-right font-mono whitespace-nowrap">
                    {duration(execution.execution_time_us)}
                  </td>
                  <td class="text-right">
                    <.link
                      :if={execution.exchange_id}
                      id={"#{@id}-execution-open-#{execution.id}"}
                      navigate={
                        FlowComponents.flow_path(@pipeline_id, execution.exchange_id,
                          tab: :executions
                        )
                      }
                      data-workbench-open={
                        FlowComponents.workbench_key(@pipeline_id, execution.exchange_id,
                          tab: :executions
                        )
                      }
                      data-no-expand
                      class="text-indigo-600 hover:text-indigo-800 dark:text-indigo-400 dark:hover:text-indigo-300"
                    >
                      Open
                    </.link>
                  </td>
                </tr>
              </tbody>
            </table>
        <% end %>
      </section>

      <section
        :if={@slowest != []}
        id={"#{@id}-slowest"}
        aria-labelledby={"#{@id}-slowest-title"}
      >
        <h4 id={"#{@id}-slowest-title"} class="text-sm font-medium text-gray-700 dark:text-gray-300">
          Slowest steps
          <span class="font-normal text-xs text-gray-500 dark:text-gray-400">
            · their own time in the last {@sampled} recorded {if @sampled == 1,
              do: "execution",
              else: "executions"}
          </span>
        </h4>
        <table class="alternera-table alternera-table-compact text-xs mt-1">
          <thead>
            <tr>
              <th>Step</th>
              <th class="text-right">Median</th>
              <th class="text-right">Slowest</th>
              <th class="text-right" title="Recorded executions the step ran in">Runs</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={step <- @slowest} id={"#{@id}-step-#{step.id}"}>
              <td class="font-mono">{step.label}</td>
              <td class="text-right font-mono">{duration(step.median)}</td>
              <td class="text-right font-mono">{duration(step.max)}</td>
              <td class="text-right">{step.runs}</td>
            </tr>
          </tbody>
        </table>
      </section>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :activity, :map, required: true

  defp day_figures(assigns) do
    ~H"""
    <div id={"#{@id}-figures"} class="mt-1 flex flex-wrap gap-x-6 gap-y-1 text-sm">
      <span id={"#{@id}-matched"}>
        <span class="font-semibold text-gray-900 dark:text-gray-100">{count(@activity.matched)}</span>
        <span class="text-gray-600 dark:text-gray-300">matched</span>
      </span>
      <span id={"#{@id}-failed"}>
        <span class={[
          "font-semibold",
          if(@activity.failed > 0,
            do: "text-orange-700 dark:text-orange-400",
            else: "text-gray-900 dark:text-gray-100"
          )
        ]}>
          {count(@activity.failed)}
        </span>
        <span class="text-gray-600 dark:text-gray-300">
          failed{failure_rate(@activity)}
        </span>
      </span>
      <span :if={@activity.request_p95 > 0} id={"#{@id}-request-p95"}>
        <span class="font-semibold font-mono text-gray-900 dark:text-gray-100">
          {duration(@activity.request_p95)}
        </span>
        <span class="text-gray-600 dark:text-gray-300">request steps p95</span>
      </span>
      <span :if={@activity.response_p95 > 0} id={"#{@id}-response-p95"}>
        <span class="font-semibold font-mono text-gray-900 dark:text-gray-100">
          {duration(@activity.response_p95)}
        </span>
        <span class="text-gray-600 dark:text-gray-300">response steps p95</span>
      </span>
      <span :if={@activity.timeouts > 0} id={"#{@id}-timeouts"}>
        <span class="font-semibold text-orange-700 dark:text-orange-400">
          {count(@activity.timeouts)}
        </span>
        <span class="text-gray-600 dark:text-gray-300">
          step {if @activity.timeouts == 1, do: "timeout", else: "timeouts"}
        </span>
      </span>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :buckets, :list, required: true
  attr :current_user, :any, required: true

  # One bar per hour, its height the hour's matches against the busiest
  # hour's; the failed part on top in orange. The words are in each bar's
  # title and the chart's label, as the figures above give the totals. No
  # chart for a day without a match: the figures say 0.
  defp day_bars(assigns) do
    assigns =
      assign(assigns, :peak, assigns.buckets |> Enum.map(& &1.matched) |> Enum.max(fn -> 0 end))

    ~H"""
    <div :if={@peak > 0} class="mt-2 max-w-xl">
      <div
        id={"#{@id}-bars"}
        role="img"
        aria-label={"Matches per hour over the last 24 hours, the busiest hour #{@peak}"}
        class="flex items-end gap-px h-12 border-b border-gray-200 dark:border-gray-700"
      >
        <div
          :for={bucket <- @buckets}
          class="flex-1 h-full flex flex-col justify-end"
          title={bar_title(bucket, @current_user)}
        >
          <%!-- The bar's height is the hour's matches; inside it the
               failed share on top, so the parts never pass the bar. --%>
          <div
            :if={bucket.matched > 0}
            class="flex flex-col"
            style={"height: #{bar_height(bucket.matched, @peak)}%"}
          >
            <div
              :if={bucket.failed > 0}
              class="bg-orange-500 dark:bg-orange-400"
              style={"height: #{share(bucket.failed, bucket.matched)}%"}
            />
            <div class="flex-1 bg-sky-500/70 dark:bg-sky-400/70" />
          </div>
        </div>
      </div>
      <div class="flex justify-between text-[11px] text-gray-500 dark:text-gray-400 mt-0.5">
        <span>24 h ago</span>
        <span class="inline-flex items-center gap-3">
          <span class="inline-flex items-center gap-1">
            <span class="inline-block w-2 h-2 bg-sky-500/70 dark:bg-sky-400/70" /> matched
          </span>
          <span class="inline-flex items-center gap-1">
            <span class="inline-block w-2 h-2 bg-orange-500 dark:bg-orange-400" /> failed
          </span>
        </span>
        <span>now</span>
      </div>
    </div>
    """
  end

  defp bar_height(_value, 0), do: 0
  # A non-empty hour stays visible however small it is next to the peak.
  defp bar_height(value, peak), do: max(Float.round(value * 100 / peak, 1), 4)

  # The failed part of a bar, at most all of it.
  defp share(part, whole), do: min(Float.round(part * 100 / whole, 1), 100)

  defp bar_title(bucket, current_user) do
    "#{LastMatch.absolute_time(bucket.at, current_user)}: #{bucket.matched} matched, #{bucket.failed} failed"
  end

  defp failure_rate(%{matched: matched, failed: failed}) when matched > 0 and failed > 0,
    do: " (#{Float.round(failed * 100 / matched, 1)}%)"

  defp failure_rate(_activity), do: ""

  defp count(n) when is_integer(n) and n >= 10_000, do: "#{Float.round(n / 1000, 1)}k"
  defp count(n), do: to_string(n)

  # µs as the flow writes them; a p95 arrives as a float.
  defp duration(nil), do: "–"
  defp duration(us), do: FlowTimings.format(round(us))

  defp request_path(nil), do: ""

  defp request_path(url) do
    case URI.parse(url) do
      %URI{path: path, query: nil} when is_binary(path) -> path
      %URI{path: path, query: query} when is_binary(path) -> path <> "?" <> query
      _other -> url
    end
  end

  @doc false
  # Each step's own time per execution across `executions`, the slowest by
  # median first: `%{id, label, median, max, runs}`, `runs` the executions
  # it ran in. A step's time in one execution is the sum of its entries
  # there (a For each's step has one per pass), each its `time_us` plus
  # each later phase's.
  def slowest_steps(executions, step_labels) do
    executions
    |> Enum.flat_map(fn execution ->
      execution
      |> step_times()
      |> Enum.group_by(fn {id, _us} -> id end, fn {_id, us} -> us end)
      |> Enum.map(fn {id, times} -> {id, Enum.sum(times)} end)
    end)
    |> Enum.group_by(fn {id, _us} -> id end, fn {_id, us} -> us end)
    |> Enum.map(fn {id, times} ->
      sorted = Enum.sort(times)

      %{
        id: id,
        label: Map.get(step_labels, id, id),
        median: Enum.at(sorted, div(length(sorted), 2)),
        max: List.last(sorted),
        runs: length(sorted)
      }
    end)
    |> Enum.filter(&(&1.max > 0))
    |> Enum.sort_by(&{-&1.median, -&1.max, &1.id})
    |> Enum.take(@slowest)
  end

  defp step_times(%{summary: summary}) when is_map(summary) do
    for %{} = entry <- List.wrap(get(summary, "steps")),
        id = get(entry, "id"),
        is_binary(id) do
      later = for phase <- @later_phases, %{} = sub <- [get(entry, phase)], do: time(sub)
      {id, time(entry) + Enum.sum(later)}
    end
  end

  defp step_times(_execution), do: []

  defp time(map) do
    case get(map, "time_us") do
      us when is_integer(us) -> us
      _other -> 0
    end
  end

  # A summary read back from the database has string keys; one built in
  # memory has atoms.
  defp get(map, key), do: Map.get(map, key, Map.get(map, String.to_existing_atom(key)))
end
