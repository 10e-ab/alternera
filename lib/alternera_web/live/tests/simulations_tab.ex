defmodule AlterneraWeb.Tests.SimulationsTab do
  @moduledoc """
  The Tests page's **Simulations** tab: the tenant's simulations
  (`Alternera.Testing.Simulation`), what each sends and how its last run
  went, to open, copy or delete.

  The page offers the tab where the tenant has the Simulator on, to the roles
  that may replay. Both are asked again by every event that opens, copies or
  deletes (`SimulationParts.check/3`). With the switch turned off under an
  open tab, the tab says so in place of its list.

  While a listed run goes, or when the list could not be read, it reads itself
  again every five seconds.
  One timer at most waits, and none once nothing runs.
  """
  use AlterneraWeb, :live_component

  import AlterneraWeb.AlterneraEmptyState, only: [alternera_empty_state: 1]
  import AlterneraWeb.NotificationHelpers
  import Ash.Expr, only: [expr: 1]

  require Logger

  alias Alternera.Intakes.Submissions
  alias Alternera.TenantFeatures
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.Simulation.Rows
  alias Alternera.Testing.SimulationRun
  alias Alternera.Testing.Simulator.Recording
  alias AlterneraWeb.SimulationLive.Window
  alias AlterneraWeb.Tests.SimulationParts
  alias Phoenix.LiveView.JS

  @refresh_ms 5_000
  @gone "That simulation is gone."
  @unreadable "The simulations could not be read."
  # Room for " (copy 99)" within the name's 200 characters.
  @max_copied_name 190

  @copied [
    :environment_id,
    :duration_seconds,
    :send_rows,
    :answer_rules,
    :rest_mock_ids,
    :allowed_steps,
    :stop_at_failed_percent,
    :playback_speed,
    :repeat,
    :rest_volume,
    :rest_pipeline_id,
    :rest_answer,
    :rest_time_factor,
    :sequence_header,
    :correlation_headers
  ]

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(
       find: "",
       filters_collapsed: false,
       load_error: nil,
       total: 0,
       shown: 0,
       refresh_waits?: false,
       # No row expands: a click opens the simulation's page.
       expanded_rows: MapSet.new()
     )
     |> stream(:simulations, [])}
  end

  @impl true
  def update(%{refresh: true}, socket),
    do: {:ok, socket |> assign(:refresh_waits?, false) |> load()}

  def update(assigns, socket) do
    before = {socket.assigns[:tenant_id], socket.assigns[:on?]}
    socket = assign(socket, assigns)
    now = {socket.assigns.tenant_id, on?(socket)}

    # Without the rows of the tenant before, which a failed read would leave.
    {:ok, if(now == before, do: socket, else: socket |> put_rows([], %{}) |> load())}
  end

  @impl true
  def handle_event("toggle_filters", _params, socket),
    do: {:noreply, update(socket, :filters_collapsed, &(!&1))}

  def handle_event("filter_change", params, socket) do
    find = if is_binary(params["find"]), do: params["find"], else: ""
    {:noreply, socket |> assign(:find, find) |> load()}
  end

  def handle_event("clear_filters", _params, socket),
    do: {:noreply, socket |> assign(:find, "") |> load()}

  def handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  def handle_event("new_simulation", _params, socket) do
    case check(socket, "create a simulation") do
      :ok ->
        {:noreply,
         push_navigate(socket,
           to: SimulationParts.simulation_path("new", socket.assigns.tenant_query)
         )}

      {:error, message} ->
        {:noreply, refuse(socket, message)}
    end
  end

  def handle_event("open_simulation", %{"id" => id}, socket) do
    with :ok <- check(socket, "open a simulation"),
         {:ok, simulation} <- fetch(socket, id) do
      {:noreply,
       push_navigate(socket,
         to: SimulationParts.simulation_path(simulation.id, socket.assigns.tenant_query)
       )}
    else
      {:error, message} -> {:noreply, refuse(socket, message)}
    end
  end

  def handle_event("copy_simulation", %{"id" => id}, socket) do
    with :ok <- check(socket, "copy a simulation"),
         {:ok, simulation} <- fetch(socket, id),
         {:ok, copy} <- copy(socket, simulation) do
      {:noreply,
       push_navigate(socket,
         to: SimulationParts.simulation_path(copy.id, socket.assigns.tenant_query)
       )}
    else
      {:error, message} -> {:noreply, refuse(socket, message)}
    end
  end

  def handle_event("delete_simulation", %{"id" => id}, socket) do
    with :ok <- check(socket, "delete a simulation"),
         {:ok, simulation} <- fetch(socket, id),
         :ok <- destroy(socket, simulation) do
      {:noreply, socket |> notify_success("Simulation deleted") |> load()}
    else
      {:error, message} -> {:noreply, refuse(socket, message)}
    end
  end

  defp check(socket, what),
    do: SimulationParts.check(socket.assigns.current_user, socket.assigns.tenant_id, what)

  # The list is read again: what was refused may no longer be what it shows.
  defp refuse(socket, message), do: socket |> notify_error(message) |> load()

  defp on?(socket), do: TenantFeatures.on?(socket.assigns.tenant_id, :simulator)

  defp as_user(socket),
    do: [actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id]

  defp fetch(socket, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %Simulation{} = simulation} <-
           Ash.get(Simulation, id, [error?: false] ++ as_user(socket)) do
      {:ok, simulation}
    else
      {:error, error} ->
        Logger.error("Failed to read a simulation: #{inspect(error)}")
        {:error, "The simulation could not be read."}

      _none ->
        Logger.warning("Simulation #{inspect(id)} is not in tenant #{socket.assigns.tenant_id}")
        {:error, @gone}
    end
  end

  defp copy(socket, simulation) do
    with {:ok, name} <- free_name(socket, simulation.name) do
      attrs =
        simulation
        |> Map.take(@copied)
        |> Map.merge(%{name: name, tenant_id: socket.assigns.tenant_id})

      case Simulation.create(attrs, as_user(socket)) do
        {:ok, copy} ->
          {:ok, copy}

        {:error, error} ->
          Logger.error("Failed to copy simulation #{simulation.id}: #{inspect(error)}")
          {:error, "The simulation could not be copied."}
      end
    end
  end

  # A simulation's name is unique in its tenant.
  defp free_name(socket, name) do
    base = String.slice(name, 0, @max_copied_name)

    case Simulation |> Ash.Query.select([:name]) |> Ash.read(as_user(socket)) do
      {:ok, simulations} ->
        taken = MapSet.new(simulations, & &1.name)

        {:ok,
         2
         |> Stream.iterate(&(&1 + 1))
         |> Stream.map(&"#{base} (copy #{&1})")
         |> then(&Stream.concat(["#{base} (copy)"], &1))
         |> Enum.find(&(not MapSet.member?(taken, &1)))}

      {:error, error} ->
        Logger.error("Failed to read the simulations' names: #{inspect(error)}")
        {:error, @unreadable}
    end
  end

  defp destroy(socket, simulation) do
    case Simulation.destroy(simulation, as_user(socket)) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Failed to delete simulation #{simulation.id}: #{inspect(error)}")
        {:error, "The simulation could not be deleted."}
    end
  end

  # -- the list --------------------------------------------------------------

  defp load(socket) do
    socket = assign(socket, :on?, on?(socket))
    if socket.assigns.on?, do: read(socket), else: put_rows(socket, [], %{})
  end

  defp read(socket) do
    with {:ok, simulations} <-
           Simulation.list([load: [:environment, :created_by]] ++ as_user(socket)),
         {:ok, runs} <- last_runs(socket) do
      socket |> assign(:load_error, nil) |> put_rows(simulations, runs)
    else
      {:error, error} ->
        Logger.error(
          "Failed to list the simulations of tenant #{socket.assigns.tenant_id}: #{inspect(error)}"
        )

        # The rows stay as they were, and are read again as while a run goes.
        socket |> assign(:load_error, @unreadable) |> follow_running(true)
    end
  end

  # The newest run of every simulation in one query. The setup, which is large,
  # is opened for a run that goes only, for the length it was started with: the
  # simulation may have been changed since.
  defp last_runs(socket) do
    SimulationRun
    |> Ash.Query.select([
      :simulation_id,
      :status,
      :stop_reason,
      :started_at,
      :finished_at,
      :totals
    ])
    |> Ash.Query.calculate(
      :planned_s,
      :integer,
      expr(
        fragment(
          "CASE WHEN ? = 'running' THEN (? ->> 'duration_seconds')::integer END",
          status,
          setup
        )
      )
    )
    |> Ash.Query.distinct([:simulation_id])
    |> Ash.Query.distinct_sort(started_at: :desc, id: :desc)
    |> Ash.read(as_user(socket))
    |> case do
      {:ok, runs} -> {:ok, Map.new(runs, &{&1.simulation_id, &1})}
      {:error, error} -> {:error, error}
    end
  end

  defp put_rows(socket, simulations, runs) do
    %{current_user: user, tenant_id: tenant_id, find: find, timezone: timezone} = socket.assigns

    # The policy asks for a role in the tenant, so one row answers for all.
    can_change? =
      simulations != [] and Ash.can?({hd(simulations), :destroy}, user, tenant: tenant_id)

    rows =
      for simulation <- simulations, found?(simulation, find) do
        row(simulation, runs[simulation.id], can_change?, timezone)
      end

    socket
    |> assign(total: length(simulations), shown: length(rows))
    |> stream(:simulations, rows, reset: true)
    |> follow_running(Enum.any?(rows, &(&1.run && &1.run.status == :running)))
  end

  # A list read for another reason leaves the timer that waits as it is.
  defp follow_running(%{assigns: %{refresh_waits?: false}} = socket, true) do
    if connected?(socket) do
      send_update_after(socket.assigns.myself, %{refresh: true}, @refresh_ms)
      assign(socket, :refresh_waits?, true)
    else
      socket
    end
  end

  defp follow_running(socket, _running?), do: socket

  defp row(simulation, run, can_change?, timezone) do
    %{
      id: simulation.id,
      name: simulation.name,
      holds: holds(simulation),
      environment: environment(simulation),
      sends:
        simulation.send_rows
        |> Enum.map(&Rows.per_second/1)
        |> Enum.sum()
        |> sends(Recording.ready?(simulation)),
      window: window(simulation, timezone),
      runs_for: SimulationParts.duration(simulation.duration_seconds),
      run: run && %{id: run.id, status: run.status, stop_reason: run.stop_reason},
      last: last(run, simulation, timezone),
      can_change?: can_change?
    }
  end

  defp holds(%{send_rows: sent} = simulation),
    do: "#{SimulationParts.counted(length(sent), "request")}, #{answers(simulation)}"

  defp answers(%{answer_rules: [], rest_mock_ids: []}), do: "no answer rules"
  defp answers(%{answer_rules: []}), do: "only mocks"
  defp answers(%{answer_rules: rules}), do: SimulationParts.counted(length(rules), "answer rule")

  defp environment(%{environment_id: nil}), do: "Saved"
  defp environment(%{environment: %{name: name}}), do: name
  defp environment(_unreadable), do: "–"

  defp sends(per_second, true) when per_second == 0, do: "Recorded traffic"
  defp sends(per_second, _no_window) when per_second == 0, do: "Nothing"
  defp sends(per_second, _window?), do: SimulationParts.rate(per_second)

  # The recorded window a simulation has, in a few words; nil without one.
  defp window(%{recorded_from: nil}, _timezone), do: nil

  defp window(simulation, timezone) do
    cond do
      Recording.ready?(simulation) -> "Recorded window: #{Window.dates(simulation, timezone)}"
      Recording.copying?(simulation) -> "Recorded window: being copied"
      true -> "Recorded window: not copied"
    end
  end

  defp last(nil, simulation, timezone) do
    created = "Created #{day(simulation.inserted_at, timezone, "today", "yesterday")}"

    case simulation.created_by do
      %{} = user -> "#{created} by #{Submissions.user_name(user)}"
      _none -> created
    end
  end

  defp last(%{status: :running} = run, _simulation, _timezone),
    do: progress(run.totals["elapsed_s"] || 0, run.calculations.planned_s)

  defp last(run, _simulation, timezone) do
    at = run.finished_at || run.started_at
    time = at |> local(timezone) |> Calendar.strftime("%H:%M")
    "#{day(at, timezone, "Today", "Yesterday")} #{time}, #{failed(run.totals)}"
  end

  defp failed(totals) do
    case totals["failed"] || 0 do
      0 -> "0 failed"
      n -> "#{SimulationParts.number(n)} of #{SimulationParts.number(totals["sent"] || n)} failed"
    end
  end

  # `5 of 10 minutes`; a length in other units names both: `18 seconds of 1 hour`.
  defp progress(elapsed_s, planned_s) do
    elapsed_s = min(elapsed_s, planned_s)

    cond do
      planned_s in 120..3599 and rem(planned_s, 60) == 0 ->
        "#{div(elapsed_s, 60)} of #{SimulationParts.duration(planned_s)}"

      planned_s < 60 ->
        "#{elapsed_s} of #{SimulationParts.duration(planned_s)}"

      elapsed_s < 60 ->
        "#{SimulationParts.duration(elapsed_s)} of #{SimulationParts.duration(planned_s)}"

      true ->
        "#{SimulationParts.duration(elapsed_s - rem(elapsed_s, 60))} of " <>
          SimulationParts.duration(planned_s)
    end
  end

  defp day(at, timezone, today, yesterday) do
    date = at |> local(timezone) |> DateTime.to_date()

    case DateTime.utc_now() |> local(timezone) |> DateTime.to_date() |> Date.diff(date) do
      0 -> today
      1 -> yesterday
      _days -> Date.to_iso8601(date)
    end
  end

  defp local(at, timezone) do
    case DateTime.shift_zone(at, timezone) do
      {:ok, local} ->
        local

      {:error, reason} ->
        Logger.warning("Could not show a time in #{inspect(timezone)}: #{inspect(reason)}")
        at
    end
  end

  defp found?(simulation, find),
    do:
      String.contains?(
        String.downcase(simulation.name),
        find |> String.trim() |> String.downcase()
      )

  @impl true
  def render(assigns) do
    ~H"""
    <div id="simulations-tab">
      <.callout :if={!@on?} id="simulations-turned-off" kind={:info}>
        The simulator is turned off for this tenant. Its simulations are kept.
      </.callout>
      <div :if={@on?}>
        <div class="mb-4 flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
          <p class="min-w-0 flex-1 basis-64 text-sm text-gray-500 dark:text-gray-300">
            A simulation sends saved requests at a steady rate, to mocks or to systems a tenant
            admin has allowed.
          </p>
          <div class="flex items-center gap-2">
            <.help_link topic={:tests_simulations} />
            <.alternera_button
              id="new-simulation"
              variant="primary"
              phx-click="new_simulation"
              phx-target={@myself}
              data-palette-section="Actions"
              data-palette-action
            >
              <.icon name="hero-plus" class="w-4 h-4 mr-1" /> New simulation
            </.alternera_button>
          </div>
        </div>

        <.alternera_filter_panel
          id="simulations-filter-form"
          collapsed={@filters_collapsed}
          active_filter_count={if(String.trim(@find) == "", do: 0, else: 1)}
          displayed_count={@shown}
          total_count={@total}
          item_type="simulations"
          filter_description="Filter simulations by name"
          toggle_event="toggle_filters"
          clear_event="clear_filters"
          filter_event="filter_change"
          refresh_event="refresh"
          target={@myself}
        >
          <:action>
            <.refresh_button id="simulations-refresh" phx-click="refresh" phx-target={@myself} />
          </:action>
          <.alternera_filter_text_input
            id="simulations-find"
            label="Search"
            name="find"
            value={@find}
            placeholder="Search by name"
            phx-debounce="150"
          />
        </.alternera_filter_panel>

        <.callout :if={@load_error} id="simulations-error" kind={:error} class="mb-4">
          {@load_error}
        </.callout>

        <div :if={@total == 0 and !@load_error} id="simulations-empty">
          <.alternera_empty_state
            variant="card"
            icon="hero-play-circle"
            message="No simulations"
            description="Choose New simulation to send saved requests at a steady rate."
          />
        </div>

        <div :if={@total > 0} data-palette-section="Simulations">
          <%!-- A row click opens the simulation's page, so no chevron
               promises it expands. --%>
          <.alternera_expandable_table
            id="simulations-table"
            rows={@streams.simulations}
            row_id={& &1.id}
            row_label={& &1.name}
            empty_message="No simulations match the filter"
            timezone={@timezone}
            expanded_ids={@expanded_rows}
            expand_event="open_simulation"
            expand_target={@myself}
            chevron={false}
          >
            <:col :let={row} label="Name">
              <div class="truncate font-medium" title={row.name}>{row.name}</div>
              <div
                id={"simulation-holds-#{row.id}"}
                class="truncate text-xs text-gray-500 dark:text-gray-300"
              >
                {row.holds}
              </div>
            </:col>
            <:col :let={row} label="Environment" class="hidden xl:block w-36">
              <div id={"simulation-environment-#{row.id}"} class="truncate" title={row.environment}>
                {row.environment}
              </div>
            </:col>
            <:col :let={row} label="Sends" class="w-36">
              <span id={"simulation-sends-#{row.id}"}>{row.sends}</span>
              <div
                :if={row.window}
                id={"simulation-window-#{row.id}"}
                class="truncate text-xs text-gray-500 dark:text-gray-300"
                title={row.window}
              >
                {row.window}
              </div>
            </:col>
            <:col :let={row} label="Runs for" class="hidden md:block w-32">
              <span id={"simulation-runs-for-#{row.id}"}>{row.runs_for}</span>
            </:col>
            <:col :let={row} label="Last run" class="w-60">
              <div id={"simulation-last-run-#{row.id}"}>
                <SimulationParts.run_pill
                  :if={row.run}
                  status={row.run.status}
                  stop_reason={row.run.stop_reason}
                />
                <.alternera_badge :if={!row.run} color="gray">Not run yet</.alternera_badge>
                <div class="mt-0.5 truncate text-xs text-gray-500 dark:text-gray-300" title={row.last}>
                  {row.last}
                </div>
              </div>
            </:col>
            <:col :let={row} label="Run" class="w-28">
              <%!-- An empty phx-click: the closest binding to a click here, so
                   the row's own click never sees it. --%>
              <span :if={row.run} data-no-expand phx-click={%JS{}}>
                <.link
                  id={"simulation-run-#{row.id}"}
                  navigate={SimulationParts.run_path(row.id, row.run.id, @tenant_query)}
                  aria-label={"#{run_label(row.run)} of #{row.name}"}
                  class="alternera-btn alternera-btn-secondary alternera-btn-sm"
                >
                  {run_label(row.run)}
                </.link>
              </span>
            </:col>
            <:row_action :let={row}>
              <span data-no-expand phx-click={%JS{}}>
                <.row_menu row={row} myself={@myself} />
              </span>
            </:row_action>
            <:expanded></:expanded>
          </.alternera_expandable_table>
        </div>
      </div>
    </div>
    """
  end

  defp run_label(%{status: :running}), do: "Watch"
  defp run_label(_ended), do: "Last run"

  attr :row, :map, required: true
  attr :myself, :any, required: true

  # The icons are written out rather than <.icon>: a stream row re-sends a
  # dynamic class.
  defp row_menu(assigns) do
    ~H"""
    <.actions_menu
      id={"simulation-menu-#{@row.id}"}
      palette_scope={@row.name}
      fixed
      trigger_class="alternera-icon-btn p-1"
    >
      <:trigger>
        <span class="hero-ellipsis-vertical w-4 h-4" aria-hidden="true" />
        <span class="sr-only">Actions for {@row.name}</span>
      </:trigger>
      <:group>
        <button
          type="button"
          id={"simulation-open-#{@row.id}"}
          phx-click="open_simulation"
          phx-value-id={@row.id}
          phx-target={@myself}
          class="alternera-menu-item"
        >
          <span class="hero-pencil-square w-4 h-4 mr-2" aria-hidden="true" /> <span>Open</span>
        </button>
        <button
          :if={@row.can_change?}
          type="button"
          id={"simulation-copy-#{@row.id}"}
          phx-click="copy_simulation"
          phx-value-id={@row.id}
          phx-target={@myself}
          class="alternera-menu-item"
        >
          <span class="hero-document-duplicate w-4 h-4 mr-2" aria-hidden="true" />
          <span>Copy</span>
        </button>
      </:group>
      <:group :if={@row.can_change?}>
        <button
          type="button"
          id={"simulation-delete-#{@row.id}"}
          phx-click="delete_simulation"
          phx-value-id={@row.id}
          phx-target={@myself}
          data-confirm={"Delete the simulation #{@row.name}? The results of its runs are deleted with it, and a run that is going stops. This cannot be undone."}
          class="alternera-menu-item alternera-menu-item-danger"
        >
          <span class="hero-trash w-4 h-4 mr-2" aria-hidden="true" /> <span>Delete</span>
        </button>
      </:group>
    </.actions_menu>
    """
  end
end
