defmodule AlterneraWeb.ObservatoryLive.Show do
  @moduledoc """
  LiveView for viewing individual test run details.
  Shows system test results or load test performance metrics.
  """

  use AlterneraWeb, :live_view

  alias AlterneraWeb.ObservatoryLive.StatusColours
  require Ash.Query
  require Logger

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Observatory.{PerformanceMetric, RunAbort, TestResult, TestRun}
  alias AlterneraWeb.Components.OutsideMark
  alias AlterneraWeb.ObservatoryLive.ConformanceComponents
  alias AlterneraWeb.ObservatoryLive.DownloadComponents
  alias AlterneraWeb.ObservatoryLive.MetricLabels
  alias AlterneraWeb.ObservatoryLive.PipelineAxes
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers

  import AlterneraWeb.ObservatoryLive.ConformanceComponents,
    only: [conformance_diff_block: 1, conformance_case_table: 1]

  import AlterneraWeb.ObservatoryLive.DownloadComponents,
    only: [download_summary_block: 1, download_failure_table: 1]

  import AlterneraWeb.ObservatoryLive.MetricLabels, only: [format_metric_label: 1]

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    # As the dashboard: with the Observatory off, its runs (raw runner
    # output included) are not shown either.
    if Alternera.Features.observatory_enabled?(),
      do: mount_run(id, socket),
      else: {:ok, push_navigate(socket, to: "/")}
  end

  defp mount_run(id, socket) do
    current_user = socket.assigns[:current_user]
    actor = Alternera.SystemActor.new()

    case Ash.get(TestRun, id, actor: actor, load: [:schedule]) do
      {:ok, run} ->
        {test_results, metrics} = load_run_details(run, actor)

        {:ok,
         assign(socket,
           page_title: "Run #{String.slice(run.id, 0, 8)}",
           current_scope: current_user,
           admin?: match?(%{is_super_admin: true}, current_user),
           run: run,
           test_results: test_results,
           metrics: metrics,
           conformance_diff: ConformanceComponents.diff(run),
           download_figures: DownloadComponents.figures(run),
           target_snapshot: target_snapshot(run),
           schedule_name: schedule_name(run),
           show_raw_output: false,
           back_path: "/observatory",
           current_uri: "/observatory/runs/#{id}"
         )}

      {:error, error} ->
        Logger.error("Observatory: failed to load run #{id}: #{inspect(error)}")
        {:ok, push_navigate(socket, to: "/observatory")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    id = socket.assigns.run.id

    tenant_query =
      case params["tenant_id"] do
        nil -> ""
        "" -> ""
        tid -> "?" <> URI.encode_query(%{"tenant_id" => tid})
      end

    {:noreply,
     assign(socket,
       back_path: "/observatory" <> tenant_query,
       current_uri: "/observatory/runs/#{id}" <> tenant_query
     )}
  end

  @impl true
  def handle_event("toggle_raw_output", _, socket) do
    {:noreply, assign(socket, show_raw_output: !socket.assigns.show_raw_output)}
  end

  # The same rule as the Observatory page's own Abort buttons
  # (`ObservatoryLive`, `with_run_control/3`): a super admin, or a tenant
  # admin or test admin of the tab's tenant, read again at the event so a
  # role removed while the page is open is refused. The abort itself runs as
  # the system actor, so this check is the only one.
  def handle_event("abort_run", _params, socket) do
    if run_control?(socket) do
      abort_run(socket)
    else
      user = socket.assigns[:current_user]

      Logger.warning(
        "Observatory: user #{inspect(user && user.id)} " <>
          "(#{inspect(user && to_string(user.email))}) without a test admin role in tenant " <>
          "#{inspect(socket.assigns[:current_tenant_id])} attempted to abort run " <>
          "#{socket.assigns.run.id}"
      )

      {:noreply, put_flash(socket, :error, "Test admin access required")}
    end
  end

  defp run_control?(socket) do
    user = socket.assigns[:current_user]

    match?(%{is_super_admin: true}, user) or
      EffectiveRole.one_of?(
        user,
        socket.assigns[:current_tenant_id],
        [:tenant_admin, :test_admin]
      )
  end

  defp abort_run(socket) do
    run = socket.assigns.run
    actor = Alternera.SystemActor.new()

    case RunAbort.abort(run.id, actor, reason: abort_reason(socket)) do
      {:ok, cancelled} ->
        {:noreply, socket |> assign(run: cancelled) |> put_flash(:info, "Run aborted")}

      {:error, :not_abortable} ->
        {:noreply, put_flash(socket, :error, "That run had already finished")}

      {:error, reason} ->
        Logger.error("Observatory: abort failed for run #{run.id}: #{inspect(reason)}")
        {:noreply, put_flash(socket, :error, "Could not abort the run")}
    end
  end

  # Names the operator in the run's history. `to_string/1` because the email
  # is an `Ash.CiString`, not a binary.
  defp abort_reason(socket) do
    case socket.assigns[:current_user] do
      %{email: email} when not is_nil(email) -> "Aborted by #{to_string(email)}"
      _ -> "Aborted by operator"
    end
  end

  defp load_run_details(run, actor) do
    case run.type do
      :system ->
        results =
          TestResult
          |> Ash.Query.filter(test_run_id == ^run.id)
          |> Ash.Query.sort([:status, :test_file])
          |> Ash.read!(actor: actor)

        {results, []}

      :conformance ->
        results =
          TestResult
          |> Ash.Query.filter(test_run_id == ^run.id)
          |> Ash.read!(actor: actor)
          |> ConformanceComponents.sort_results()

        {results, []}

      :download ->
        # Only failing artifacts have rows; sorted so the same artifact reads
        # in the same place run to run.
        results =
          TestResult
          |> Ash.Query.filter(test_run_id == ^run.id)
          |> Ash.Query.sort([:test_name, :test_file])
          |> Ash.read!(actor: actor)

        {results, []}

      :load ->
        metrics =
          PerformanceMetric
          |> Ash.Query.filter(test_run_id == ^run.id)
          |> Ash.Query.sort([:scenario_number, :metric_name])
          |> Ash.read!(actor: actor)

        {[], metrics}
    end
  end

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

        <%!-- Header --%>
        <div class="alternera-card p-6 mb-6">
          <div class="flex items-center justify-between mb-4">
            <h1 class="text-xl font-bold">
              {String.capitalize(to_string(@run.type))} Test Run
              <%= if @run.protocol do %>
                <span class="text-gray-500 dark:text-gray-400 font-normal">({@run.protocol})</span>
              <% end %>
              <span
                :if={PipelineAxes.label(@run)}
                id="run-pipeline-axes"
                class="alternera-pill alternera-pill-indigo ml-2 align-middle font-normal"
                title="Pipeline profile · door · mode"
              >
                {PipelineAxes.label(@run)}
              </span>
            </h1>
            <div class="flex items-center gap-3">
              <button
                :if={@run.status in [:pending, :running]}
                type="button"
                phx-click="abort_run"
                data-confirm="Abort this run? The runner process is killed and the run is recorded as cancelled."
                class="alternera-btn alternera-btn-danger-outline gap-1 px-3 py-1"
              >
                <.icon name="hero-stop-circle" class="w-4 h-4" /> Abort run
              </button>
              <.run_status_badge status={@run.status} />
            </div>
          </div>
          <div class="grid grid-cols-2 md:grid-cols-4 gap-4 text-sm">
            <div>
              <div class="text-gray-500 dark:text-gray-300">Git SHA</div>
              <div class="font-mono">{String.slice(@run.git_sha || "—", 0, 7)}</div>
            </div>
            <div>
              <div class="text-gray-500 dark:text-gray-300">Branch</div>
              <div>{@run.git_branch || "—"}</div>
            </div>
            <div>
              <div class="text-gray-500 dark:text-gray-300">Trigger</div>
              <div>{@run.trigger}</div>
            </div>
            <div>
              <div class="text-gray-500 dark:text-gray-300">Duration</div>
              <div>{FormatHelpers.format_duration(@run.started_at, @run.finished_at)}</div>
            </div>
            <div>
              <div class="text-gray-500 dark:text-gray-300">Target</div>
              <div>{(@target_snapshot && @target_snapshot["name"]) || "—"}</div>
            </div>
            <div>
              <div class="text-gray-500 dark:text-gray-300">Self-update</div>
              <div>{self_update_label(@run.self_update_ran)}</div>
            </div>
            <%= if @schedule_name do %>
              <div>
                <div class="text-gray-500 dark:text-gray-300">Schedule</div>
                <div>{@schedule_name}</div>
              </div>
            <% end %>
          </div>
          <%= if @target_snapshot do %>
            <div id="run-target-snapshot" class="mt-3 text-sm text-gray-500 dark:text-gray-300">
              Ran against
              <span class="font-medium text-gray-700 dark:text-gray-300">
                {@target_snapshot["name"]}
              </span>
              <%!-- Host topology is operator-level info: super-admins only,
                    same policy as the MCP run payloads and the config tab --%>
              <%= if @admin? do %>
                — proxy <span class="font-mono">
                  {@target_snapshot["proxy_host"]}:{@target_snapshot["proxy_port"]}
                </span>, phoenix
                <span class="font-mono">
                  {@target_snapshot["phoenix_scheme"]}://{@target_snapshot["phoenix_host"]}:{@target_snapshot[
                    "phoenix_port"
                  ]}
                </span>
              <% end %>
            </div>
          <% end %>
          <%= if @run.git_commit_message do %>
            <div class="mt-3 text-sm text-gray-500 dark:text-gray-300">
              {@run.git_commit_message}
            </div>
          <% end %>
        </div>

        <%!-- System Test Results --%>
        <%= if @run.type == :system and @test_results != [] do %>
          <div class="alternera-card mb-6 overflow-hidden">
            <div class="px-4 py-3 border-b border-gray-200 dark:border-gray-700">
              <h2 class="font-medium">
                Test Results
                <span class="text-gray-500 dark:text-gray-300 font-normal">({length(@test_results)} files)</span>
              </h2>
            </div>
            <table class="alternera-table">
              <thead>
                <tr>
                  <th>
                    File
                  </th>
                  <th>
                    Status
                  </th>
                  <th>
                    Duration
                  </th>
                </tr>
              </thead>
              <tbody>
                <%= for result <- @test_results do %>
                  <tr>
                    <td class="font-mono">{result.test_file}</td>
                    <td><.run_status_badge status={result.status} /></td>
                    <td class="text-gray-500 dark:text-gray-300">
                      <%= if result.duration_us do %>
                        {format_us(result.duration_us)}
                      <% end %>
                    </td>
                  </tr>
                  <%= if result.error_message do %>
                    <tr>
                      <td colspan="3" class="bg-white dark:bg-gray-900/60 border-l-4 border-l-red-500">
                        <details>
                          <summary class="text-sm text-red-600 cursor-pointer">Error details</summary>
                          <pre
                            tabindex="0"
                            role="region"
                            aria-label="Error details"
                            class="mt-2 text-xs overflow-auto max-h-60 whitespace-pre-wrap"
                          >{result.error_message}</pre>
                          <%= if result.stacktrace do %>
                            <pre
                              tabindex="0"
                              role="region"
                              aria-label="Stacktrace"
                              class="mt-1 text-xs overflow-auto max-h-40 text-gray-500 dark:text-gray-300 whitespace-pre-wrap"
                            >{result.stacktrace}</pre>
                          <% end %>
                        </details>
                      </td>
                    </tr>
                  <% end %>
                <% end %>
              </tbody>
            </table>
          </div>
        <% end %>

        <%!-- Conformance Results --%>
        <%= if @run.type == :conformance do %>
          <div class="alternera-card grid grid-cols-2 md:grid-cols-4 gap-4 text-sm p-6 mb-6">
            <div>
              <div class="text-gray-500 dark:text-gray-300">Total</div>
              <div>{@run.total_tests || 0}</div>
            </div>
            <div>
              <div class="text-gray-500 dark:text-gray-300">Passed</div>
              <div>{@run.passed_count || 0}</div>
            </div>
            <div>
              <div class="text-gray-500 dark:text-gray-300">Failed</div>
              <div>{@run.failed_count || 0}</div>
            </div>
            <div>
              <div class="text-gray-500 dark:text-gray-300">Unscored</div>
              <div>{@run.skipped_count || 0}</div>
            </div>
          </div>
          <p
            :if={(@run.skipped_count || 0) > 0}
            class="-mt-4 mb-6 text-xs text-gray-500 dark:text-gray-300"
          >
            Unscored cases <span class="font-medium">run and report a verdict</span>
            — they are not switched off. A suite leaves a case unscored when it is
            MAY-level or informational, or when the observation cannot be graded
            from the response alone (Http11Probe marks 54 of its 213 this way, the
            same 54 for every server it publishes). Waived cases are counted here
            too, with the reason on the case row.
          </p>
          <div :if={@conformance_diff} class="mb-6">
            <.conformance_diff_block id="conformance-diff" diff={@conformance_diff} />
          </div>
          <%= if @test_results != [] do %>
            <div class="alternera-card mb-6 overflow-hidden">
              <div class="px-4 py-3 border-b border-gray-200 dark:border-gray-700">
                <h2 class="font-medium">
                  Cases
                  <span class="text-gray-500 dark:text-gray-300 font-normal">({length(@test_results)})</span>
                </h2>
              </div>
              <.conformance_case_table id="conformance-cases" results={@test_results} />
            </div>
          <% end %>
        <% end %>

        <%!-- Download Verification (037) --%>
        <%= if @run.type == :download do %>
          <%= if @download_figures do %>
            <.download_summary_block id="download-summary" figures={@download_figures} />
          <% end %>
          <%= if @test_results != [] do %>
            <div class="alternera-card mb-6 overflow-hidden">
              <div class="px-4 py-3 border-b border-gray-200 dark:border-gray-700">
                <h2 class="font-medium">
                  Differing artifacts
                  <span class="text-gray-500 dark:text-gray-300 font-normal">({length(@test_results)})</span>
                </h2>
              </div>
              <.download_failure_table id="download-failures" results={@test_results} />
            </div>
          <% end %>
        <% end %>

        <%!-- Load Test Metrics --%>
        <%= if @run.type == :load and @metrics != [] do %>
          <div class="space-y-4 mb-6">
            <%= for {scenario_number, scenario_metrics} <- group_metrics(@metrics) do %>
              <% {proxy_metrics, direct_metrics, context_metrics, node_metrics} =
                split_metrics(scenario_metrics) %>
              <div class="alternera-card overflow-hidden">
                <div class="px-4 py-3 border-b border-gray-200 dark:border-gray-700">
                  <h2 class="font-medium">{scenario_name(scenario_number)}</h2>
                  <%= if context_metrics != [] do %>
                    <div class="text-xs text-gray-500 dark:text-gray-300 mt-1">
                      <%= for m <- context_metrics do %>
                        <span class="mr-4">
                          {format_metric_label(m.metric_name)}: {format_metric_value(m.value, m.unit)} {m.unit}
                        </span>
                      <% end %>
                    </div>
                  <% end %>
                </div>
                <%= if direct_metrics != [] do %>
                  <%!-- Side-by-side Proxy vs Direct layout --%>
                  <table class="alternera-table">
                    <thead>
                      <tr>
                        <th>
                          Metric
                        </th>
                        <th class="text-right">
                          Proxy
                        </th>
                        <th class="text-right">
                          Direct
                        </th>
                        <th>
                          Unit
                        </th>
                      </tr>
                    </thead>
                    <tbody>
                      <%= for {label, proxy_m, direct_m, unit} <- pair_metrics(proxy_metrics, direct_metrics) do %>
                        <tr>
                          <td>{label}</td>
                          <td class="text-right font-mono">
                            {if proxy_m, do: format_metric_value(proxy_m.value, unit), else: "—"}
                          </td>
                          <td class="text-right font-mono">
                            {if direct_m, do: format_metric_value(direct_m.value, unit), else: "—"}
                          </td>
                          <td class="text-gray-500 dark:text-gray-300">{unit}</td>
                        </tr>
                      <% end %>
                    </tbody>
                  </table>
                <% else %>
                  <%!-- Proxy-only layout --%>
                  <table class="alternera-table">
                    <thead>
                      <tr>
                        <th>
                          Metric
                        </th>
                        <th class="text-right">
                          Value
                        </th>
                        <th>
                          Unit
                        </th>
                      </tr>
                    </thead>
                    <tbody>
                      <%= for metric <- proxy_metrics do %>
                        <tr>
                          <td>
                            {format_metric_label(metric.metric_name)}
                          </td>
                          <td class="text-right font-mono">
                            {format_metric_value(metric.value, metric.unit)}
                          </td>
                          <td class="text-gray-500 dark:text-gray-300">
                            {metric.unit}
                          </td>
                        </tr>
                      <% end %>
                    </tbody>
                  </table>
                <% end %>
                <%!-- Proxy node: measured on the proxy itself, so one value column, no Direct --%>
                <%= if node_metrics != [] do %>
                  <div
                    id={"proxy-node-metrics-#{scenario_number}"}
                    class="border-t border-gray-200 dark:border-gray-700"
                  >
                    <h3 class="px-4 py-2 text-sm font-medium bg-gray-50 dark:bg-gray-900">
                      Proxy node
                    </h3>
                    <table class="alternera-table">
                      <tbody>
                        <%= for {heading, grouped} <- MetricLabels.group_node_metrics(node_metrics) do %>
                          <tr>
                            <th
                              colspan="3"
                              scope="colgroup"
                              class="px-4 py-1.5 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase"
                            >
                              {heading}
                            </th>
                          </tr>
                          <%= for metric <- grouped do %>
                            <tr>
                              <td>
                                {format_metric_label(metric.metric_name)}
                              </td>
                              <td class="text-right font-mono">
                                {node_metric_value(metric.value, metric.unit)}<OutsideMark.outside_mark
                                  :if={reductions_outside_title(node_metrics, metric.metric_name)}
                                  id={"proxy-node-outside-#{scenario_number}-#{metric.metric_name}"}
                                  title={reductions_outside_title(node_metrics, metric.metric_name)}
                                />
                              </td>
                              <td class="text-gray-500 dark:text-gray-300">
                                {node_metric_unit(metric.unit)}
                              </td>
                            </tr>
                          <% end %>
                        <% end %>
                      </tbody>
                    </table>
                  </div>
                <% end %>
              </div>
            <% end %>
          </div>
        <% end %>

        <%!-- Raw Output --%>
        <%= if @run.raw_output do %>
          <div class="alternera-card overflow-hidden">
            <button
              phx-click="toggle_raw_output"
              class="w-full px-4 py-3 text-left text-sm font-medium hover:bg-gray-50 dark:hover:bg-gray-700/50 flex items-center justify-between"
            >
              <span>Raw Output</span>
              <span class="text-gray-500 dark:text-gray-300">{if @show_raw_output, do: "▲", else: "▼"}</span>
            </button>
            <%= if @show_raw_output do %>
              <div class="border-t border-gray-200 dark:border-gray-700">
                <pre
                  tabindex="0"
                  role="region"
                  aria-label="Raw output"
                  class="p-4 text-xs overflow-auto max-h-96 whitespace-pre-wrap"
                >{@run.raw_output}</pre>
              </div>
            <% end %>
          </div>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  defp run_status_badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
      run_status_class(@status)
    ]}>
      {@status}
    </span>
    """
  end

  defp run_status_class(status), do: StatusColours.status_pill(status)

  defp target_snapshot(%{config: %{"target_snapshot" => %{} = snapshot}}), do: snapshot
  defp target_snapshot(_run), do: nil

  defp schedule_name(%{schedule: %Alternera.Observatory.Schedule{name: name}}), do: name
  defp schedule_name(_run), do: nil

  defp self_update_label(true), do: "ran"
  defp self_update_label(false), do: "skipped (compiled deployment)"
  defp self_update_label(nil), do: "—"

  defp group_metrics(metrics) do
    metrics
    |> Enum.group_by(& &1.scenario_number)
    |> Enum.sort_by(fn {num, _} -> num end)
  end

  defp scenario_name(1), do: "Scenario 1: Light load"
  defp scenario_name(2), do: "Scenario 2: Medium load"
  defp scenario_name(3), do: "Scenario 3: Heavy load"
  defp scenario_name(4), do: "Scenario 4: Peak load"
  defp scenario_name(5), do: "Scenario 5: Overload"
  defp scenario_name(n), do: "Scenario #{n}"

  # Split metrics into proxy, direct, context and proxy-node categories. The
  # node group is taken out before the proxy/direct split: those metrics have
  # no direct twin, so in the paired table they would be rows with an empty
  # Direct column in among the latency figures.
  defp split_metrics(metrics) do
    context_names = ~w(concurrency total_requests file_size)

    {context, rest} =
      Enum.split_with(metrics, fn m -> m.metric_name in context_names end)

    {node, rest} = Enum.split_with(rest, fn m -> MetricLabels.node_metric?(m.metric_name) end)

    {direct, proxy} =
      Enum.split_with(rest, fn m -> String.starts_with?(m.metric_name, "direct_") end)

    {proxy, direct, context, node}
  end

  # Pair proxy and direct metrics by their base name for side-by-side display
  defp pair_metrics(proxy_metrics, direct_metrics) do
    # Build a map of direct metrics by their base name (strip "direct_" prefix)
    direct_map =
      Map.new(direct_metrics, fn m ->
        base = String.replace_prefix(m.metric_name, "direct_", "")
        {base, m}
      end)

    # Build ordered list of paired rows from proxy metrics
    proxy_pairs =
      Enum.map(proxy_metrics, fn m ->
        direct_m = Map.get(direct_map, m.metric_name)
        {format_metric_label(m.metric_name), m, direct_m, m.unit}
      end)

    # Find any direct-only metrics (no matching proxy metric)
    proxy_names = MapSet.new(proxy_metrics, & &1.metric_name)

    direct_only =
      direct_metrics
      |> Enum.reject(fn m ->
        base = String.replace_prefix(m.metric_name, "direct_", "")
        MapSet.member?(proxy_names, base)
      end)
      |> Enum.map(fn m ->
        base = String.replace_prefix(m.metric_name, "direct_", "")
        {format_metric_label(base), nil, m, m.unit}
      end)

    proxy_pairs ++ direct_only
  end

  defp format_metric_value(value, "us") when value >= 1000 do
    "#{Float.round(value / 1000, 2)} ms"
  end

  defp format_metric_value(value, _unit) do
    if value == Float.round(value) do
      "#{round(value)}"
    else
      "#{Float.round(value, 2)}"
    end
  end

  # CPU per request stays in whole microseconds. `format_metric_value/2` would
  # print 1285.6 and 1290.3 both as "1.29 ms", and these two figures are read
  # for differences of a percent or less (their run-to-run spread is 0.1-2%).
  defp node_metric_value(value, "us"), do: "#{round(value)}"
  defp node_metric_value(value, unit), do: format_metric_value(value, unit)

  # The `!` on a scenario's reductions per request when its pipeline steps
  # ran work outside the BEAM (`node_outside_us_per_request`), which the
  # count leaves out; nil on any other row, and when none ran.
  defp reductions_outside_title(node_metrics, name)
       when name in ["node_reductions_per_request", "node_reductions_per_request_settled"] do
    suffix = if String.ends_with?(name, "_settled"), do: "_settled", else: ""
    value = &node_value(node_metrics, &1)

    case value.("node_outside_us_per_request" <> suffix) || value.("node_outside_us_per_request") do
      us when is_number(us) and us > 0 ->
        cpu =
          value.("node_outside_cpu_us_per_request" <> suffix) ||
            value.("node_outside_cpu_us_per_request")

        OutsideMark.load_title(us, cpu)

      _none ->
        nil
    end
  end

  defp reductions_outside_title(_node_metrics, _name), do: nil

  defp node_value(metrics, name) do
    case Enum.find(metrics, &(&1.metric_name == name)) do
      %{value: value} -> value
      nil -> nil
    end
  end

  defp node_metric_unit("us"), do: "µs"
  defp node_metric_unit(unit), do: unit
end
