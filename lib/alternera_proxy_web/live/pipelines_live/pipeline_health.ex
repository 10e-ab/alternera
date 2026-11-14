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
      last day (`LastMatch.recent/4`), its Async scopes' runs left out, as
      the tiles count them apart: when, the request, OK or Failed in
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

  import AlterneraProxyWeb.Components.DetailPanel, only: [hourly_bars: 1, stat_tile: 1]

  alias AlterneraProxy.Telemetry.PerformanceMetrics
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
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
    # For masking the URL by its tenant's lists.
    :tenant_id,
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
          <% @activity.matched == 0 -> %>
            <p id={"#{@id}-none"} class="mt-1 text-sm text-gray-600 dark:text-gray-300">
              No matches in the last 24 hours.
            </p>
          <% true -> %>
            <%!-- Tiles beside the chart where the panel has room, above it
                 where it has not (the panel root is the container). --%>
            <div class="mt-2 flex flex-col @3xl:flex-row @3xl:items-end gap-3">
              <.day_figures id={@id} activity={@activity} />
              <.hourly_bars
                id={"#{@id}-bars"}
                buckets={bar_buckets(@activity.buckets, @current_user)}
                label="Matches per hour over the last 24 hours"
                class="flex-1 min-w-0 max-w-xl"
              />
            </div>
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
                  <td
                    class="font-mono max-w-md truncate"
                    title={PipelineExecutionComponents.shown_url(execution, :original_url)}
                  >
                    {execution.method} {request_path(
                      PipelineExecutionComponents.shown_url(execution, :original_url)
                    )}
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
                    {format_us(execution.execution_time_us, "–")}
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
              <td class="text-right font-mono">{format_us(step.median, "–")}</td>
              <td class="text-right font-mono">{format_us(step.max, "–")}</td>
              <td class="text-right">{step.runs}</td>
            </tr>
          </tbody>
        </table>
      </section>
    </div>
    """
  end

  # The day's tiles, `activity` as `PerformanceMetrics.get_pipeline_activity/3`
  # gives it. Public for its test, which renders it without metrics on.
  @doc false
  attr :id, :string, required: true
  attr :activity, :map, required: true

  def day_figures(assigns) do
    ~H"""
    <div id={"#{@id}-figures"} class="flex flex-wrap gap-2">
      <.stat_tile id={"#{@id}-matched"} value={count(@activity.matched)} label="matched" />
      <.stat_tile
        id={"#{@id}-failed"}
        value={count(@activity.failed)}
        label="failed"
        note={failure_rate(@activity)}
        tone={if @activity.failed > 0, do: :fail, else: :neutral}
      />
      <.stat_tile
        :if={@activity.request_p95 > 0}
        id={"#{@id}-request-p95"}
        value={format_us(@activity.request_p95, "–")}
        label="request steps p95"
        mono
      />
      <.stat_tile
        :if={@activity.response_p95 > 0}
        id={"#{@id}-response-p95"}
        value={format_us(@activity.response_p95, "–")}
        label="response steps p95"
        mono
      />
      <%!-- Failed runs of its inline Async scopes, counted apart from the
           requests it matched (`PerformanceMetrics`' `async_failed`). --%>
      <.stat_tile
        :if={Map.get(@activity, :async_failed, 0) > 0}
        id={"#{@id}-async-failed"}
        value={count(@activity.async_failed)}
        label={if @activity.async_failed == 1, do: "async run failed", else: "async runs failed"}
        tone={:fail}
      />
      <.stat_tile
        :if={@activity.timeouts > 0}
        id={"#{@id}-timeouts"}
        value={count(@activity.timeouts)}
        label={if @activity.timeouts == 1, do: "step timeout", else: "step timeouts"}
        tone={:fail}
      />
    </div>
    """
  end

  # The hours as `DetailPanel.hourly_bars/1` draws them, each with its
  # counts in words.
  defp bar_buckets(buckets, current_user) do
    for bucket <- buckets do
      %{
        total: bucket.matched,
        failed: bucket.failed,
        title:
          "#{LastMatch.absolute_time(bucket.at, current_user)}: " <>
            "#{bucket.matched} matched, #{bucket.failed} failed"
      }
    end
  end

  defp failure_rate(%{matched: matched, failed: failed}) when matched > 0 and failed > 0,
    do: "#{Float.round(failed * 100 / matched, 1)}%"

  defp failure_rate(_activity), do: nil

  defp count(n) when is_integer(n) and n >= 10_000, do: "#{Float.round(n / 1000, 1)}k"
  defp count(n), do: to_string(n)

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
