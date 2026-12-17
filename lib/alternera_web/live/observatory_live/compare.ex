defmodule AlterneraWeb.ObservatoryLive.Compare do
  @moduledoc """
  LiveView for comparing two test runs side-by-side.
  Shows status changes for system tests, metric deltas for load tests and
  per-case status changes for conformance runs of the same suite.
  """

  use AlterneraWeb, :live_view

  alias AlterneraWeb.ObservatoryLive.StatusColours
  require Ash.Query
  require Logger

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  alias Alternera.Conformance
  alias Alternera.Observatory.{PerformanceMetric, TestResult, TestRun}
  alias AlterneraWeb.Components.OutsideMark
  alias AlterneraWeb.ObservatoryLive.ConformanceComponents
  alias AlterneraWeb.ObservatoryLive.MetricLabels
  alias AlterneraWeb.ObservatoryLive.PipelineAxes

  @impl true
  def mount(_params, _session, socket) do
    # As the dashboard: with the Observatory off, its runs are not shown.
    if Alternera.Features.observatory_enabled?(),
      do: mount_compare(socket),
      else: {:ok, push_navigate(socket, to: "/")}
  end

  defp mount_compare(socket) do
    current_user = socket.assigns[:current_user]

    {:ok,
     assign(socket,
       page_title: "Compare Runs",
       current_scope: current_user,
       run1: nil,
       run2: nil,
       comparison: nil,
       error: nil,
       back_path: "/observatory",
       current_uri: "/observatory/compare"
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    run1_id = params["run1"]
    run2_id = params["run2"]

    tenant_id = params["tenant_id"]

    back_path =
      case tenant_id do
        nil -> "/observatory"
        "" -> "/observatory"
        tid -> "/observatory?" <> URI.encode_query(%{"tenant_id" => tid})
      end

    # Build current_uri preserving run IDs and tenant
    current_uri_params =
      %{}
      |> then(fn q -> if run1_id, do: Map.put(q, "run1", run1_id), else: q end)
      |> then(fn q -> if run2_id, do: Map.put(q, "run2", run2_id), else: q end)
      |> then(fn q ->
        if tenant_id in [nil, ""], do: q, else: Map.put(q, "tenant_id", tenant_id)
      end)

    current_uri =
      if map_size(current_uri_params) == 0,
        do: "/observatory/compare",
        else: "/observatory/compare?" <> URI.encode_query(current_uri_params)

    socket = assign(socket, back_path: back_path, current_uri: current_uri)

    socket =
      if run1_id && run2_id do
        load_comparison(socket, run1_id, run2_id)
      else
        assign(socket, error: "Select two runs from the Observatory dashboard to compare.")
      end

    {:noreply, socket}
  end

  defp load_comparison(socket, run1_id, run2_id) do
    actor = Alternera.SystemActor.new()

    with {:ok, run1} <- Ash.get(TestRun, run1_id, actor: actor),
         {:ok, run2} <- Ash.get(TestRun, run2_id, actor: actor) do
      case build_comparison(run1, run2, actor) do
        {:ok, comparison} ->
          assign(socket,
            run1: run1,
            run2: run2,
            comparison: comparison,
            error: nil
          )

        {:error, message} ->
          Logger.warning(
            "Observatory: refused to compare runs #{run1.id} and #{run2.id}: #{message}"
          )

          assign(socket, error: message)
      end
    else
      {:error, error} ->
        Logger.error("Failed to load runs for comparison: #{inspect(error)}")
        assign(socket, error: "One or both runs could not be found.")
    end
  end

  defp build_comparison(%{type: type1}, %{type: type2}, _actor) when type1 != type2,
    do: {:error, "Cannot compare runs of different types (#{type1} vs #{type2})."}

  defp build_comparison(%{type: :system} = run1, run2, actor),
    do: {:ok, build_system_comparison(run1, run2, actor)}

  defp build_comparison(%{type: :load} = run1, run2, actor),
    do: {:ok, build_load_comparison(run1, run2, actor)}

  # A conformance run's `protocol` is its suite id. Two suites share no case
  # ids, so a comparison across them would list every case as new or removed.
  defp build_comparison(%{type: :conformance, protocol: suite1}, %{protocol: suite2}, _actor)
       when suite1 != suite2,
       do:
         {:error, "Cannot compare runs of different conformance suites (#{suite1} vs #{suite2})."}

  defp build_comparison(%{type: :conformance} = run1, run2, actor),
    do: {:ok, build_conformance_comparison(run1, run2, actor)}

  defp build_comparison(%{type: type}, _run2, _actor),
    do: {:error, "Comparing #{type} runs is not supported."}

  defp load_results(run, actor) do
    case TestResult
         |> Ash.Query.filter(test_run_id == ^run.id)
         |> Ash.read(actor: actor) do
      {:ok, results} ->
        results

      {:error, error} ->
        Logger.error("Observatory: failed to load results for run #{run.id}: #{inspect(error)}")
        []
    end
  end

  defp build_system_comparison(run1, run2, actor) do
    results1 = run1 |> load_results(actor) |> Map.new(fn r -> {r.test_file, r.status} end)
    results2 = run2 |> load_results(actor) |> Map.new(fn r -> {r.test_file, r.status} end)

    all_files = MapSet.union(MapSet.new(Map.keys(results1)), MapSet.new(Map.keys(results2)))

    changes =
      all_files
      |> Enum.map(fn file ->
        old_status = Map.get(results1, file)
        new_status = Map.get(results2, file)
        change_type = classify_change(old_status, new_status)
        %{file: file, old_status: old_status, new_status: new_status, change: change_type}
      end)
      |> Enum.sort_by(fn c -> {change_priority(c.change), c.file} end)

    %{type: :system, changes: changes}
  end

  # Per case rather than per file, and only the cases whose status moved: a
  # suite runs up to a few hundred cases and the unchanged ones are what the
  # run page is for. Within a change class the cases keep spec order.
  defp build_conformance_comparison(run1, run2, actor) do
    results1 = run1 |> load_results(actor) |> Map.new(&{&1.test_file, &1})
    results2 = run2 |> load_results(actor) |> Map.new(&{&1.test_file, &1})
    all_cases = MapSet.union(MapSet.new(Map.keys(results1)), MapSet.new(Map.keys(results2)))

    {unchanged, changes} =
      all_cases
      |> Enum.map(fn case_id ->
        old = Map.get(results1, case_id)
        new = Map.get(results2, case_id)
        old_status = old && old.status
        new_status = new && new.status

        %{
          file: case_id,
          title: (new || old).test_name,
          old_status: old_status,
          new_status: new_status,
          change: classify_change(old_status, new_status)
        }
      end)
      |> Enum.split_with(&(&1.change == :unchanged))

    %{
      type: :conformance,
      changes:
        Enum.sort_by(changes, &{change_priority(&1.change), Conformance.case_sort_key(&1.file)}),
      unchanged_count: length(unchanged),
      summary1: results1 |> Map.values() |> ConformanceComponents.status_counts(),
      summary2: results2 |> Map.values() |> ConformanceComponents.status_counts()
    }
  end

  defp build_load_comparison(run1, run2, actor) do
    metrics1 = load_metrics_map(run1.id, actor)
    metrics2 = load_metrics_map(run2.id, actor)
    all_keys = MapSet.union(MapSet.new(Map.keys(metrics1)), MapSet.new(Map.keys(metrics2)))

    deltas =
      all_keys
      |> Enum.map(fn key ->
        m1 = Map.get(metrics1, key)
        m2 = Map.get(metrics2, key)
        {metric_name, scenario_number} = key

        {old_value, new_value, unit} =
          case {m1, m2} do
            {nil, m} -> {nil, m.value, m.unit}
            {m, nil} -> {m.value, nil, m.unit}
            {a, b} -> {a.value, b.value, b.unit}
          end

        delta = if old_value && new_value, do: new_value - old_value, else: nil

        # Relative to the magnitude of the old value: memory growth after
        # cleanup can be negative, and dividing by a negative would flip the
        # percentage's sign against the delta beside it.
        pct_change =
          if old_value && new_value && old_value != 0.0,
            do: (new_value - old_value) / abs(old_value) * 100.0,
            else: nil

        direction = metric_direction(metric_name, delta)

        %{
          metric_name: metric_name,
          scenario_number: scenario_number,
          old_value: old_value,
          new_value: new_value,
          old_outside: reductions_outside(metrics1, metric_name, scenario_number),
          new_outside: reductions_outside(metrics2, metric_name, scenario_number),
          unit: unit,
          delta: delta,
          pct_change: pct_change,
          direction: direction
        }
      end)
      |> Enum.sort_by(fn d -> {d.scenario_number, d.metric_name} end)

    %{type: :load, deltas: deltas, outside: outside_warning(metrics1, metrics2)}
  end

  # A reduction row's `!` for one run: that run's pipeline steps ran work
  # outside the BEAM in the scenario, which the count leaves out.
  defp reductions_outside(metrics, name, scenario)
       when name in ["node_reductions_per_request", "node_reductions_per_request_settled"] do
    suffix = if String.ends_with?(name, "_settled"), do: "_settled", else: ""
    value = &metric_value(metrics, &1, scenario)

    case value.("node_outside_us_per_request" <> suffix) || value.("node_outside_us_per_request") do
      us when is_number(us) and us > 0 ->
        OutsideMark.load_title(
          us,
          value.("node_outside_cpu_us_per_request" <> suffix) ||
            value.("node_outside_cpu_us_per_request")
        )

      _none ->
        nil
    end
  end

  defp reductions_outside(_metrics, _name, _scenario), do: nil

  defp metric_value(metrics, name, scenario) do
    case Map.get(metrics, {name, scenario}) do
      %{value: value} -> value
      nil -> nil
    end
  end

  @doc false
  # Whether the two runs differ in work outside the BEAM, which their
  # reductions leave out: `{:differ, text}` when one did some and the other
  # none (or was recorded before it was measured), `{:both, text}` when both
  # did, nil when neither did. Public for its test.
  def outside_warning(metrics1, metrics2) do
    a = most_outside(metrics1)
    b = most_outside(metrics2)

    case {did_some?(a), did_some?(b)} do
      {false, false} ->
        nil

      {true, true} ->
        {:both,
         "Both runs did work outside the BEAM (WebAssembly steps, plugin hosts) that their " <>
           "reductions leave out: up to #{format_us(a)} per request in Run A and " <>
           "#{format_us(b)} in Run B. The reductions compare only the rest; compare " <>
           "such runs on time as well."}

      {true, false} ->
        {:differ, differ_text("Run A", a, "Run B", b)}

      {false, true} ->
        {:differ, differ_text("Run B", b, "Run A", a)}
    end
  end

  defp did_some?(us), do: is_number(us) and us > 0

  defp differ_text(did, us, other, other_value) do
    other_text =
      if is_nil(other_value),
        do: "#{other} was recorded before this was measured",
        else: "#{other} did none"

    "These runs cannot be compared on reductions: #{did} did work outside the BEAM " <>
      "(WebAssembly steps, plugin hosts), up to #{format_us(us)} per request, that its " <>
      "count leaves out, and #{other_text}. Compare them on time instead."
  end

  # The most µs per request any scenario of a run spent outside the BEAM;
  # nil for a run recorded before it was measured.
  defp most_outside(metrics) do
    metrics
    |> Enum.filter(fn {{name, _scenario}, _m} ->
      name in ["node_outside_us_per_request", "node_outside_us_per_request_settled"]
    end)
    |> Enum.map(fn {_key, m} -> m.value end)
    |> Enum.max(fn -> nil end)
  end

  defp load_metrics_map(run_id, actor) do
    case PerformanceMetric
         |> Ash.Query.filter(test_run_id == ^run_id)
         |> Ash.read(actor: actor) do
      {:ok, metrics} ->
        Map.new(metrics, fn m -> {{m.metric_name, m.scenario_number}, m} end)

      {:error, error} ->
        Logger.error("Observatory: failed to load metrics for run #{run_id}: #{inspect(error)}")
        %{}
    end
  end

  defp classify_change(nil, _new), do: :added
  defp classify_change(_old, nil), do: :removed
  defp classify_change(old, new) when old == new, do: :unchanged

  defp classify_change(old, new) when old in [:pass, :passed] and new in [:fail, :failed, :error],
    do: :regression

  defp classify_change(old, new) when old in [:fail, :failed, :error] and new in [:pass, :passed],
    do: :fixed

  defp classify_change(_old, _new), do: :changed

  defp change_priority(:regression), do: 0
  defp change_priority(:fixed), do: 1
  defp change_priority(:changed), do: 2
  defp change_priority(:added), do: 3
  defp change_priority(:removed), do: 4
  defp change_priority(:unchanged), do: 5

  # Which way is "better" is a property of the metric, not of its name's
  # spelling: `MetricLabels.direction/2` holds the classification.
  defp metric_direction(name, delta), do: MetricLabels.direction(name, delta)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      environment_picker={assigns[:environment_picker]}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      alerts_count={assigns[:alerts_count]}
      current_uri={@current_uri}
      active_section={:observatory}
    >
      <div class="max-w-7xl mx-auto px-4 py-6">
        <.link
          navigate={@back_path}
          class="text-sm text-blue-600 dark:text-blue-400 hover:underline mb-4 inline-block"
        >
          &larr; Back to Observatory
        </.link>

        <h1 class="text-2xl font-bold mb-6">
          Compare Runs
        </h1>

        <%= if @error do %>
          <.callout kind={:warning}>
            {@error}
          </.callout>
        <% end %>

        <%= if @run1 && @run2 do %>
          <%!-- Run Headers --%>
          <div class="grid grid-cols-2 gap-4 mb-6">
            <.run_header run={@run1} label="Run A" />
            <.run_header run={@run2} label="Run B" />
          </div>

          <%!-- Cross-target warning --%>
          <.callout
            :if={cross_target?(@run1, @run2)}
            id="cross-target-warning"
            kind={:warning}
            class="mb-6"
          >
            These runs executed against different targets ({target_name(@run1)} vs {target_name(@run2)}) — differences include network distance, not just proxy performance.
          </.callout>

          <%!-- System Test Comparison --%>
          <%= if @comparison && @comparison.type == :system do %>
            <.system_comparison changes={@comparison.changes} />
          <% end %>

          <%!-- Load Test Comparison --%>
          <%= if @comparison && @comparison.type == :load do %>
            <.callout
              :if={match?({:differ, _}, @comparison.outside)}
              id="outside-work-warning"
              kind={:warning}
              class="mb-4"
            >
              <:title>Reductions leave work out</:title>
              {elem(@comparison.outside, 1)}
            </.callout>
            <.callout
              :if={match?({:both, _}, @comparison.outside)}
              id="outside-work-note"
              kind={:info}
              class="mb-4"
            >
              <:title>Reductions leave work out</:title>
              {elem(@comparison.outside, 1)}
            </.callout>
            <.load_comparison deltas={@comparison.deltas} />
          <% end %>

          <%!-- Conformance Comparison --%>
          <%= if @comparison && @comparison.type == :conformance do %>
            <.conformance_comparison comparison={@comparison} />
          <% end %>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  defp run_header(assigns) do
    ~H"""
    <div class="alternera-card p-4">
      <div class="text-xs text-gray-400 uppercase mb-1">{@label}</div>
      <div class="flex items-center gap-2 mb-2">
        <span class={[
          "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
          status_class(@run.status)
        ]}>
          {@run.status}
        </span>
        <span class="font-mono text-sm">{String.slice(@run.git_sha || "—", 0, 7)}</span>
      </div>
      <div class="text-sm text-gray-500">
        {if @run.git_branch, do: @run.git_branch, else: "—"} · {if @run.protocol,
          do: @run.protocol,
          else: to_string(@run.type)}
      </div>
      <%!-- Pipeline axes (047): Compare takes the two runs the operator
           picked, whatever their protocol or axes, so show what is compared. --%>
      <div
        :if={PipelineAxes.label(@run)}
        id={"compare-axes-#{@run.id}"}
        class="mt-1"
        title="Pipeline profile · door · mode"
      >
        <span class="alternera-pill alternera-pill-indigo">
          {PipelineAxes.label(@run)}
        </span>
      </div>
      <%= if target_name(@run) do %>
        <div class="text-xs text-gray-500 mt-1">
          Target:
          <span class="font-medium text-gray-700 dark:text-gray-300">
            {target_name(@run)}
          </span>
        </div>
      <% end %>
      <%= if @run.started_at do %>
        <div class="text-xs text-gray-400 mt-1">
          {Calendar.strftime(@run.started_at, "%Y-%m-%d %H:%M")}
        </div>
      <% end %>
    </div>
    """
  end

  defp target_name(%{config: %{"target_snapshot" => %{"name" => name}}}) when is_binary(name),
    do: name

  defp target_name(_run), do: nil

  defp cross_target?(run1, run2) do
    name1 = target_name(run1)
    name2 = target_name(run2)
    is_binary(name1) and is_binary(name2) and name1 != name2
  end

  defp system_comparison(assigns) do
    ~H"""
    <div class="alternera-card overflow-hidden">
      <div class="px-4 py-3 border-b border-gray-200 dark:border-gray-700">
        <h2 class="font-medium">Test File Changes</h2>
      </div>
      <table class="alternera-table">
        <thead>
          <tr>
            <th>
              File
            </th>
            <th class="text-center">
              Run A
            </th>
            <th class="text-center">
              <span class="sr-only">versus</span>
            </th>
            <th class="text-center">
              Run B
            </th>
            <th>
              Change
            </th>
          </tr>
        </thead>
        <tbody>
          <%= for c <- @changes do %>
            <tr class={change_row_class(c.change)}>
              <td class="font-mono">{c.file}</td>
              <td class="text-center">
                <.status_pill status={c.old_status} />
              </td>
              <td class="text-center text-gray-400">&rarr;</td>
              <td class="text-center">
                <.status_pill status={c.new_status} />
              </td>
              <td>
                <.change_badge change={c.change} />
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    """
  end

  defp conformance_comparison(assigns) do
    ~H"""
    <div
      id="conformance-comparison"
      class="alternera-card overflow-hidden"
    >
      <div class="px-4 py-3 border-b border-gray-200 dark:border-gray-700">
        <h2 class="font-medium">Case Changes</h2>
        <div class="mt-1 flex flex-wrap gap-x-4 gap-y-1 text-xs text-gray-500 dark:text-gray-300">
          <span id="conformance-summary-a">
            Run A: {ConformanceComponents.summary_line(@comparison.summary1)}
          </span>
          <span id="conformance-summary-b">
            Run B: {ConformanceComponents.summary_line(@comparison.summary2)}
          </span>
          <span id="conformance-unchanged">
            {@comparison.unchanged_count} {if @comparison.unchanged_count == 1,
              do: "case",
              else: "cases"} unchanged
          </span>
        </div>
      </div>
      <%= if @comparison.changes == [] do %>
        <p class="px-4 py-3 text-sm text-gray-500 dark:text-gray-300">
          No case changed status between the two runs.
        </p>
      <% else %>
        <div
          tabindex="0"
          role="region"
          aria-label="Changed conformance cases"
          class="overflow-x-auto"
        >
          <table class="alternera-table">
            <thead>
              <tr>
                <th>
                  Case
                </th>
                <th>
                  Title
                </th>
                <th class="text-center">
                  Run A
                </th>
                <th class="text-center">
                  <span class="sr-only">versus</span>
                </th>
                <th class="text-center">
                  Run B
                </th>
                <th>
                  Change
                </th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={c <- @comparison.changes}
                data-conformance-case={c.file}
                data-change={c.change}
                class={change_row_class(c.change)}
              >
                <td class="font-mono whitespace-nowrap">{c.file}</td>
                <td class="text-xs text-gray-700 dark:text-gray-300 min-w-64">{c.title}</td>
                <td class="text-center">
                  <.status_pill status={c.old_status} label={case_label(c.old_status)} />
                </td>
                <td class="text-center text-gray-400">&rarr;</td>
                <td class="text-center">
                  <.status_pill status={c.new_status} label={case_label(c.new_status)} />
                </td>
                <td>
                  <.change_badge change={c.change} />
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      <% end %>
    </div>
    """
  end

  defp case_label(nil), do: nil
  defp case_label(status), do: ConformanceComponents.case_status_label(status)

  defp load_comparison(assigns) do
    grouped = Enum.group_by(assigns.deltas, & &1.scenario_number) |> Enum.sort_by(&elem(&1, 0))
    assigns = assign(assigns, grouped: grouped)

    ~H"""
    <div class="space-y-4">
      <%= for {scenario_num, deltas} <- @grouped do %>
        <div class="alternera-card overflow-hidden">
          <div class="px-4 py-3 border-b border-gray-200 dark:border-gray-700">
            <h2 class="font-medium">{scenario_label(scenario_num)}</h2>
          </div>
          <table class="alternera-table">
            <thead>
              <tr>
                <th>
                  Metric
                </th>
                <th class="text-right">
                  Run A
                </th>
                <th class="text-right">
                  Run B
                </th>
                <th class="text-right">
                  Delta
                </th>
                <th class="text-right">
                  Change
                </th>
              </tr>
            </thead>
            <tbody>
              <%= for d <- deltas do %>
                <tr
                  id={"metric-delta-#{d.scenario_number}-#{d.metric_name}"}
                  data-direction={d.direction}
                >
                  <td title={d.metric_name}>
                    {MetricLabels.format_metric_label(d.metric_name)}
                  </td>
                  <td class="text-right font-mono">
                    {format_value(d.old_value, d.unit)}<OutsideMark.outside_mark
                      :if={d.old_outside}
                      title={d.old_outside}
                    />
                  </td>
                  <td class="text-right font-mono">
                    {format_value(d.new_value, d.unit)}<OutsideMark.outside_mark
                      :if={d.new_outside}
                      title={d.new_outside}
                    />
                  </td>
                  <td class={[
                    "px-4 py-2 text-sm text-right font-mono",
                    direction_text_class(d.direction)
                  ]}>
                    {format_delta(d.delta, d.unit)}
                  </td>
                  <td class={[
                    "px-4 py-2 text-sm text-right font-mono",
                    direction_text_class(d.direction)
                  ]}>
                    {format_pct(d.pct_change)}
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      <% end %>
    </div>
    """
  end

  defp status_pill(%{status: nil} = assigns) do
    ~H"""
    <span class="text-xs text-gray-400">—</span>
    """
  end

  defp status_pill(assigns) do
    assigns = assign_new(assigns, :label, fn -> assigns.status end)

    ~H"""
    <span class={[
      "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
      status_class(@status)
    ]}>
      {@label}
    </span>
    """
  end

  defp change_badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
      change_class(@change)
    ]}>
      {change_label(@change)}
    </span>
    """
  end

  defp status_class(status), do: StatusColours.status_pill(status)

  defp change_class(status), do: StatusColours.change_pill(status)

  defp change_label(:regression), do: "Regression"
  defp change_label(:fixed), do: "Fixed"
  defp change_label(:changed), do: "Changed"
  defp change_label(:added), do: "New"
  defp change_label(:removed), do: "Removed"
  defp change_label(:unchanged), do: "Unchanged"

  defp change_row_class(status), do: StatusColours.change_row(status)

  defp direction_text_class(status), do: StatusColours.direction_text(status)

  defp scenario_label(1), do: "Scenario 1: Light load"
  defp scenario_label(2), do: "Scenario 2: Medium load"
  defp scenario_label(3), do: "Scenario 3: Heavy load"
  defp scenario_label(4), do: "Scenario 4: Peak load"
  defp scenario_label(5), do: "Scenario 5: Overload"
  defp scenario_label(n), do: "Scenario #{n}"

  defp format_value(nil, _unit), do: "—"

  # Microseconds stay microseconds. Rounded to "1.29 ms" on both sides, two
  # CPU-per-request figures 0.4% apart read as identical next to a non-zero
  # delta, and a difference of that size is what this page is opened for.
  defp format_value(value, "us"), do: "#{round(value)} µs"

  defp format_value(value, unit) do
    number =
      if value == Float.round(value),
        do: "#{round(value)}",
        else: "#{Float.round(value, 2)}"

    with_unit(number, unit)
  end

  defp format_delta(nil, _unit), do: "—"

  defp format_delta(delta, "us") do
    sign = if delta > 0, do: "+", else: ""
    "#{sign}#{round(delta)} µs"
  end

  defp format_delta(delta, unit) do
    sign = if delta > 0, do: "+", else: ""
    with_unit("#{sign}#{Float.round(delta, 2)}", unit)
  end

  # `load_metrics_map/2` loads every metric a run has, with no `node_metric?`
  # split of its own, so the node metrics read "MB" and "messages" alongside
  # the scenario ones. Without a suffix a delta of 12.5 gave no clue whether
  # it was megabytes of growth or mailbox depth, while `show.ex` labelled the
  # very same metric in its unit column. Every unit the parser emits reads as
  # a suffix; only a percentage closes up against its number.
  defp with_unit(number, unit) when unit in [nil, ""], do: number
  defp with_unit(number, "%"), do: number <> "%"
  defp with_unit(number, unit), do: number <> " " <> unit

  defp format_pct(nil), do: "—"

  defp format_pct(pct) do
    sign = if pct > 0, do: "+", else: ""
    "#{sign}#{Float.round(pct, 1)}%"
  end
end
