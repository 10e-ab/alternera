defmodule AlterneraProxyWeb.PipelinesLive.SchedulesTab do
  @moduledoc """
  The Schedules tab of the Pipelines page (`/pipelines?pipelines_tab=schedules`):
  the tenant's pipeline schedules (`Pipelines.Schedule`), each with its
  pipeline (a link to its flow, when the user can read it), its mode and
  timing, an on/off switch, its last run, its counters and the node
  holding its lease (`Pipelines.ScheduleState`), and
  an actions menu (Edit, Run now, Delete). A row folds open to the
  schedule's last runs, each failed one with its error and each recorded
  one linked to its exchange (a Workbench tab).

  New and Edit open the schedule's editor in the Workbench
  (`Workbench.ScheduleItem`), whose key names the tenant
  (`tenant: :key`). The switch writes `enabled` at once; a refusal (the
  tenant's `max_scheduled_runs`, a proxy user that lost its grant) shows
  its message in the tab's error callout.

  The times are in the user's zone, which the Last run and When headings
  name as the other tables' time columns do (`Components.ZoneSuffix`),
  and the next run beside its time.

  The parent passes `tenant_id`, `current_user`, `timezone` and
  `write_access` (`PipelineWriteAccess.check/2`). The schedules and their
  states load when the tenant changes, and again when the page hears that
  a schedule or its state was written (`PipelinesLive.ScheduleUpdates`
  sends `refresh: true`, at most once a second): a save in the Workbench,
  a runner's counters, last runs and failures. A slow tick every
  30 seconds while the tab is mounted (`send_update_after/3` to the
  component's own cid, so a removed tab stops it) catches what no write
  announces: a lease that lapsed, the next cron run.
  Every write is checked with `PipelineWriteAccess` and carries the user
  as the actor for the resource's policies.

  Without the `pipeline_schedules` licence schedules are saved and edited
  but never run; an info callout says so and Run now refuses.
  """
  use AlterneraProxyWeb, :live_component

  require Logger
  require Ash.Query

  import AlterneraProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.Schedules
  alias AlterneraProxy.Pipelines.Schedules.Lease
  alias AlterneraProxy.Pipelines.Schedules.Source
  alias AlterneraProxy.Pipelines.Schedules.State
  alias AlterneraProxy.Pipelines.Schedules.Timing
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.PipelineWriteAccess
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers

  import AlterneraProxyWeb.Components.ZoneSuffix, only: [zone_suffix: 1]
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ScheduleItem

  @log "[PipelinesLive.SchedulesTab]"
  @tick_ms 30_000

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, :unset)
     |> assign(:schedules, [])
     |> assign(:states, %{})
     |> assign(:pipeline_names, %{})
     |> assign(:upcoming, %{})
     |> assign(:upcoming_warned, MapSet.new())
     |> assign(:expanded, MapSet.new())
     |> assign(:error, nil)
     |> assign(:ticking, false)}
  end

  @impl true
  # The tick: read the schedules and their states again, and set the next.
  def update(%{tick: true}, socket) do
    {:ok, socket |> load() |> schedule_tick()}
  end

  # Writes the page heard of (`PipelinesLive.ScheduleUpdates`): a schedule
  # saved, switched or deleted reads everything again; state writes alone
  # read just those schedules' states.
  def update(%{refresh: :all}, socket), do: {:ok, load(socket)}

  def update(%{refresh: {:states, ids}}, socket), do: {:ok, load_states_of(socket, ids)}

  def update(assigns, socket) do
    tenant_changed? = assigns.tenant_id != socket.assigns.tenant_id
    timezone = Map.get(assigns, :timezone) || "Etc/UTC"
    timezone_changed? = timezone != socket.assigns[:timezone]
    access = assigns.write_access

    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, timezone)
      |> assign(:write_access, access)
      |> assign(:can_write, PipelineWriteAccess.granted?(access))
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:licensed, Licensing.feature_enabled?(:pipeline_schedules))

    socket =
      cond do
        tenant_changed? ->
          socket |> assign(:expanded, MapSet.new()) |> assign(:error, nil) |> load()

        timezone_changed? ->
          put_upcoming(socket)

        true ->
          socket
      end

    socket =
      if connected?(socket) and not socket.assigns.ticking,
        do: socket |> assign(:ticking, true) |> schedule_tick(),
        else: socket

    {:ok, socket}
  end

  defp schedule_tick(socket) do
    send_update_after(socket.assigns.myself, %{tick: true}, @tick_ms)
    socket
  end

  # -- events ---------------------------------------------------------------

  @impl true
  def handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  def handle_event("toggle_row", %{"id" => id}, socket) do
    expanded = socket.assigns.expanded

    expanded =
      if MapSet.member?(expanded, id),
        do: MapSet.delete(expanded, id),
        else: MapSet.put(expanded, id)

    {:noreply, assign(socket, :expanded, expanded)}
  end

  def handle_event("dismiss_error", _params, socket), do: {:noreply, assign(socket, :error, nil)}

  def handle_event("new_schedule", _params, socket) do
    with_write(socket, "create a schedule", fn socket ->
      open_editor(socket, :new)
    end)
  end

  def handle_event("edit_schedule", %{"id" => id}, socket) do
    with_write(socket, "edit a schedule", fn socket ->
      with_schedule(socket, id, fn schedule -> open_editor(socket, schedule.id) end)
    end)
  end

  def handle_event("toggle_enabled", %{"id" => id}, socket) do
    with_write(socket, "switch a schedule on or off", fn socket ->
      with_schedule(socket, id, &set_enabled(socket, &1, not &1.enabled))
    end)
  end

  def handle_event("run_now", %{"id" => id}, socket) do
    with_write(socket, "run a schedule", fn socket ->
      with_schedule(socket, id, &run_now(socket, &1))
    end)
  end

  def handle_event("delete_schedule", %{"id" => id}, socket) do
    with_write(socket, "delete a schedule", fn socket ->
      with_schedule(socket, id, &delete(socket, &1))
    end)
  end

  def handle_event(event, params, socket) do
    Logger.warning("#{@log} Ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # Every write runs only for a tenant admin, whatever the tab showed.
  defp with_write(socket, action, fun) do
    %{write_access: access, current_user: user, tenant_id: tenant_id} = socket.assigns

    if PipelineWriteAccess.granted?(access) do
      {:noreply, fun.(socket)}
    else
      PipelineWriteAccess.log_refusal("SchedulesTab #{action}", user, tenant_id, access)
      {:noreply, assign(socket, :error, PipelineWriteAccess.refusal_message(access, action))}
    end
  end

  defp with_schedule(socket, id, fun) do
    case Enum.find(socket.assigns.schedules, &(&1.id == id)) do
      nil ->
        Logger.warning("#{@log} No schedule #{inspect(id)} in tenant #{socket.assigns.tenant_id}")
        socket |> assign(:error, "That schedule is gone; the list is read again.") |> load()

      schedule ->
        fun.(schedule)
    end
  end

  defp open_editor(socket, schedule_id) do
    if Workbench.enabled?() do
      key = ScheduleItem.key(socket.assigns.tenant_id, schedule_id)
      Workbench.open_or_queue(socket, key, tenant: :key)
    else
      Logger.warning("#{@log} Schedule editor not opened: the Workbench is switched off")
      assign(socket, :error, "The schedule editor opens in the Workbench, which is switched off.")
    end
  end

  defp set_enabled(socket, schedule, enable?) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case Schedule.update(schedule, %{enabled: enable?}, actor: user, tenant: tenant_id) do
      {:ok, updated} ->
        word = if updated.enabled, do: "is on", else: "is off"

        socket
        |> assign(:error, nil)
        |> put_flash(:info, "Schedule #{updated.name} #{word}")
        |> load()

      {:error, error} ->
        Logger.error(
          "#{@log} Could not switch schedule #{schedule.id} (#{schedule.name}) " <>
            "#{if enable?, do: "on", else: "off"} in tenant #{tenant_id}: #{inspect(error)}"
        )

        assign(
          socket,
          :error,
          "Could not switch #{schedule.name} #{if enable?, do: "on", else: "off"}: " <>
            ErrorMessage.human(error)
        )
    end
  end

  defp run_now(socket, schedule) do
    cond do
      not socket.assigns.licensed ->
        Logger.warning(
          "#{@log} Run now of #{schedule.id} refused: :pipeline_schedules unlicensed"
        )

        assign(
          socket,
          :error,
          "#{schedule.name} cannot run: schedules run only where the pipeline schedules feature is licensed."
        )

      not schedule.enabled ->
        Logger.warning("#{@log} Run now of #{schedule.id} refused: the schedule is off")
        assign(socket, :error, "#{schedule.name} is off: switch it on to run it.")

      true ->
        case Schedules.run_now(schedule) do
          :ok ->
            socket |> assign(:error, nil) |> put_flash(:info, "#{schedule.name} starts a run")

          {:error, message} ->
            Logger.warning("#{@log} Run now of #{schedule.id} refused: #{message}")
            assign(socket, :error, "#{schedule.name} cannot run now: #{message}")
        end
    end
  end

  defp delete(socket, schedule) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case Schedule.destroy(schedule, actor: user, tenant: tenant_id) do
      :ok ->
        socket
        |> assign(:error, nil)
        |> assign(:expanded, MapSet.delete(socket.assigns.expanded, schedule.id))
        |> put_flash(:info, "Schedule #{schedule.name} deleted")
        |> load()

      {:error, error} ->
        Logger.error(
          "#{@log} Could not delete schedule #{schedule.id} in tenant #{tenant_id}: " <>
            inspect(error)
        )

        assign(socket, :error, "Could not delete #{schedule.name}: " <> ErrorMessage.human(error))
    end
  end

  # -- loading ----------------------------------------------------------------

  defp load(%{assigns: %{tenant_id: tenant_id}} = socket) when not is_binary(tenant_id) do
    socket |> assign(:schedules, []) |> assign(:states, %{}) |> assign(:pipeline_names, %{})
  end

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    schedules =
      case Schedule.list_for_tenant(tenant_id, actor: user, tenant: tenant_id) do
        {:ok, schedules} ->
          schedules

        {:error, error} ->
          Logger.error(
            "#{@log} Could not read the schedules of tenant #{tenant_id}: #{inspect(error)}"
          )

          socket.assigns.schedules
      end

    socket
    |> assign(:schedules, schedules)
    |> assign(:states, load_states(tenant_id, user, socket.assigns.states))
    |> assign(:pipeline_names, pipeline_names(tenant_id, user, schedules))
    |> put_upcoming()
  end

  # Each enabled cron schedule's next run as the viewer reads times, worked
  # out here at load rather than in the template, so a render (a row
  # folding open) walks no cron. A schedule whose cron or zone is refused
  # is logged once, not on every tick.
  defp put_upcoming(socket) do
    %{schedules: schedules, licensed: licensed, timezone: timezone} = socket.assigns
    now = DateTime.utc_now()

    {upcoming, warned} =
      Enum.reduce(schedules, {%{}, socket.assigns.upcoming_warned}, fn schedule, {acc, warned} ->
        case next_runs(schedule, licensed, 1, now) do
          {:ok, [at | _]} ->
            {Map.put(acc, schedule.id, FormatHelpers.format_timestamp(at, timezone)), warned}

          {:ok, []} ->
            {acc, warned}

          {:error, reason} ->
            {acc, warn_once(warned, schedule, reason)}
        end
      end)

    socket |> assign(:upcoming, upcoming) |> assign(:upcoming_warned, warned)
  end

  defp warn_once(warned, schedule, reason) do
    if MapSet.member?(warned, {schedule.id, reason}) do
      warned
    else
      Logger.warning("#{@log} No next run for schedule #{schedule.id}: #{reason}")
      MapSet.put(warned, {schedule.id, reason})
    end
  end

  defp load_states_of(%{assigns: %{tenant_id: tenant_id}} = socket, _ids)
       when not is_binary(tenant_id),
       do: socket

  defp load_states_of(socket, ids) do
    %{tenant_id: tenant_id, current_user: user, states: states} = socket.assigns

    case Schedules.states(tenant_id, actor: user, schedule_ids: ids) do
      {:ok, changed} ->
        assign(socket, :states, Map.merge(states, changed))

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read the states of schedules #{inspect(ids)} of tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        socket
    end
  end

  defp load_states(tenant_id, user, previous) do
    case Schedules.states(tenant_id, actor: user) do
      {:ok, states} ->
        states

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read the schedule states of tenant #{tenant_id}: #{inspect(error)}"
        )

        previous
    end
  end

  defp pipeline_names(_tenant_id, _user, []), do: %{}

  defp pipeline_names(tenant_id, user, schedules) do
    ids = schedules |> Enum.map(& &1.pipeline_id) |> Enum.uniq()

    Pipeline
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        Map.new(pipelines, &{&1.id, &1.name})

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read the scheduled pipelines of tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end

  # -- render ---------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="pipelines-schedules-tab" class="w-full space-y-6">
      <div class="flex justify-between items-start gap-4">
        <p class="text-sm text-gray-600 dark:text-gray-300">
          Pipelines that run on their own: on a cron expression, at an interval, or continuously as a queue consumer.
        </p>
        <div class="flex items-center gap-2 shrink-0">
          <button
            type="button"
            id="pipelines-schedules-refresh"
            phx-click="refresh"
            phx-target={@myself}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          >
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1" /> Refresh
          </button>
          <.alternera_button
            :if={@can_write}
            id="pipelines-schedules-new"
            variant="primary"
            size="sm"
            phx-click="new_schedule"
            phx-target={@myself}
          >
            <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> New schedule
          </.alternera_button>
          <.help_link topic={:pipeline_schedules} />
        </div>
      </div>

      <.callout :if={not @licensed} id="pipelines-schedules-unlicensed" kind={:info} size={:sm}>
        <:title>Pipeline schedules need the licence</:title>
        Schedules are saved and can be edited here, but they run only where the pipeline schedules feature is licensed.
      </.callout>

      <.callout :if={@error} id="pipelines-schedules-error" kind={:error} size={:sm}>
        <div class="flex items-start justify-between gap-2">
          <span id="pipelines-schedules-error-text">{@error}</span>
          <button
            type="button"
            phx-click="dismiss_error"
            phx-target={@myself}
            class="alternera-icon-btn"
            aria-label="Dismiss"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </.callout>

      <div
        :if={@schedules == []}
        id="pipelines-schedules-empty"
        class="alternera-card p-8 text-center"
      >
        <.icon name="hero-clock" class="w-8 h-8 mx-auto text-gray-400" />
        <p class="mt-2 text-sm text-gray-600 dark:text-gray-300">
          No schedules yet. A schedule runs a pipeline on its own, without a request.
        </p>
        <.alternera_button
          :if={@can_write}
          id="pipelines-schedules-empty-new"
          variant="primary"
          size="sm"
          class="mt-4"
          phx-click="new_schedule"
          phx-target={@myself}
        >
          <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> New schedule
        </.alternera_button>
      </div>

      <.alternera_expandable_table
        :if={@schedules != []}
        id="pipelines-schedules-table"
        rows={schedule_rows(@schedules, @states, @pipeline_names, @upcoming)}
        row_id={& &1.id}
        row_label={& &1.schedule.name}
        expanded_ids={@expanded}
        expand_event="toggle_row"
        expand_target={@myself}
        timezone={@timezone}
      >
        <:col :let={row} label="Name">
          <div class="font-medium text-gray-900 dark:text-white truncate">{row.schedule.name}</div>
          <div
            :if={row.schedule.description}
            class="text-xs text-gray-500 dark:text-gray-300 truncate"
            title={row.schedule.description}
          >
            {row.schedule.description}
          </div>
        </:col>
        <:col :let={row} label="Pipeline">
          <%!-- A pipeline the user cannot read, or one that is gone, has no
               name and no flow to open: its id, unlinked. data-no-expand
               and an empty phx-click: following the link does not toggle
               the row. --%>
          <span
            :if={row.pipeline_name}
            data-no-expand
            phx-click={%JS{}}
            class="block min-w-0 truncate"
          >
            <%!-- `data-workbench-open`: with the Workbench on, the
                 pipeline's flow opens there as a tab instead of leaving the page. --%>
            <.link
              id={"pipelines-schedule-pipeline-#{row.id}"}
              data-workbench-open={FlowComponents.workbench_key(to_string(row.schedule.pipeline_id))}
              navigate={~p"/pipelines/#{row.schedule.pipeline_id}/flow"}
              class="text-blue-700 dark:text-blue-300 hover:underline"
              title={row.pipeline_name}
            >
              {row.pipeline_name}
            </.link>
          </span>
          <span
            :if={!row.pipeline_name}
            id={"pipelines-schedule-pipeline-#{row.id}"}
            class="block truncate font-mono text-xs text-gray-500 dark:text-gray-300"
          >
            {row.schedule.pipeline_id}
          </span>
        </:col>
        <:col :let={row} label="Timing">
          <div class="flex items-center gap-1 min-w-0 whitespace-nowrap">
            <.alternera_badge color="gray">{mode_label(row.schedule.mode)}</.alternera_badge>
            <span class="truncate text-gray-700 dark:text-gray-300" title={timing(row.schedule)}>
              {timing(row.schedule)}
            </span>
          </div>
          <div
            :if={row.next_run}
            id={"pipelines-schedule-next-#{row.id}"}
            class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap"
          >
            next {row.next_run} <.zone_suffix timezone={@timezone} />
          </div>
          <%!-- A consumer has no next run; its message counters instead. --%>
          <div
            :if={row.messages}
            id={"pipelines-schedule-messages-#{row.id}"}
            class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap truncate"
            title={row.messages}
          >
            {row.messages}
          </div>
        </:col>
        <:col :let={row} label="On" class="w-16">
          <span data-no-expand phx-click={%JS{}} class="inline-flex">
            <.switch_button
              id={"pipelines-schedule-enabled-#{row.id}"}
              checked={row.schedule.enabled}
              aria-label={"#{row.schedule.name} on"}
              disabled={!@can_write}
              phx-click="toggle_enabled"
              phx-value-id={row.id}
              phx-target={@myself}
            />
          </span>
        </:col>
        <:col :let={row} label="Last run" type="datetime" class="w-52">
          <%!-- A consumer's health in place of its last message's outcome:
               one bad message among good ones is not the consumer failing,
               and a source it cannot read leaves no run at all. --%>
          <%= cond do %>
            <% row.health -> %>
              <div
                id={"pipelines-schedule-health-#{row.id}"}
                class="flex items-center gap-1 min-w-0 whitespace-nowrap"
                title={row.health.title}
              >
                <.alternera_badge color={row.health.colour} data-health={row.health.state}>
                  {row.health.word}
                </.alternera_badge>
                <span class="truncate text-xs text-gray-500 dark:text-gray-300">
                  {health_detail(row.health, @timezone)}
                </span>
              </div>
            <% last = last_run(row.state) -> %>
              <div class="flex items-center gap-1 whitespace-nowrap">
                <.outcome_badge outcome={last["outcome"]} />
                <span class="text-xs text-gray-500 dark:text-gray-300">
                  {run_time(last, @timezone)}
                </span>
              </div>
            <% true -> %>
              <span class="text-xs text-gray-500 dark:text-gray-300">Never</span>
          <% end %>
        </:col>
        <:col :let={row} label="Done" class="hidden md:block w-16 text-right font-mono">
          {count(row.state, :done)}
        </:col>
        <:col :let={row} label="Empty" class="hidden md:block w-16 text-right font-mono">
          {count(row.state, :empty)}
        </:col>
        <:col :let={row} label="Failed" class="hidden md:block w-16 text-right font-mono">
          {count(row.state, :failed)}
        </:col>
        <:col :let={row} label="Skipped" class="hidden md:block w-20 text-right font-mono">
          {count(row.state, :skipped)}
        </:col>
        <:col :let={row} label="Node" class="hidden lg:block w-36 font-mono text-xs truncate">
          {lease_node(row.state) || "—"}
        </:col>
        <:row_action :let={row}>
          <%!-- An empty phx-click: the closest binding to a click on the
               menu, so the row's toggle_row never sees it. --%>
          <span :if={@can_write} data-no-expand phx-click={%JS{}}>
            <.schedule_menu schedule={row.schedule} myself={@myself} />
          </span>
        </:row_action>
        <:expanded :let={row}>
          <.schedule_details
            schedule={row.schedule}
            state={row.state}
            timezone={@timezone}
          />
        </:expanded>
      </.alternera_expandable_table>
    </div>
    """
  end

  # One table row per schedule, with its state, its pipeline's name and, for
  # a consumer, its message counters in words and its health.
  defp schedule_rows(schedules, states, pipeline_names, upcoming) do
    Enum.map(schedules, fn schedule ->
      state = Map.get(states, schedule.id)

      %{
        id: schedule.id,
        schedule: schedule,
        state: state,
        pipeline_name: Map.get(pipeline_names, schedule.pipeline_id),
        next_run: Map.get(upcoming, schedule.id),
        messages: if(schedule.mode == :consume, do: message_counts(state)),
        health: if(schedule.mode == :consume, do: consumer_health(schedule, state))
      }
    end)
  end

  attr :schedule, :map, required: true
  attr :myself, :any, required: true

  defp schedule_menu(assigns) do
    ~H"""
    <.actions_menu
      id={"pipelines-schedule-menu-#{@schedule.id}"}
      palette_scope={@schedule.name}
      fixed
      trigger_class="alternera-icon-btn p-1"
    >
      <:trigger>
        <.icon name="hero-ellipsis-vertical" class="w-4 h-4" />
        <span class="sr-only">Actions for {@schedule.name}</span>
      </:trigger>
      <:group>
        <button
          type="button"
          id={"pipelines-schedule-edit-#{@schedule.id}"}
          phx-click="edit_schedule"
          phx-value-id={@schedule.id}
          phx-target={@myself}
          class="alternera-menu-item"
        >
          <.icon name="hero-pencil-square" class="w-4 h-4 mr-2" /> <span>Edit</span>
        </button>
        <button
          :if={@schedule.mode != :consume}
          type="button"
          id={"pipelines-schedule-run-#{@schedule.id}"}
          phx-click="run_now"
          phx-value-id={@schedule.id}
          phx-target={@myself}
          class="alternera-menu-item"
        >
          <.icon name="hero-play" class="w-4 h-4 mr-2" /> <span>Run now</span>
        </button>
      </:group>
      <:group>
        <button
          type="button"
          id={"pipelines-schedule-delete-#{@schedule.id}"}
          phx-click="delete_schedule"
          phx-value-id={@schedule.id}
          phx-target={@myself}
          data-confirm={"Delete the schedule #{@schedule.name}? This cannot be undone."}
          class="alternera-menu-item alternera-menu-item-danger"
        >
          <.icon name="hero-trash" class="w-4 h-4 mr-2" /> <span>Delete</span>
        </button>
      </:group>
    </.actions_menu>
    """
  end

  attr :schedule, :map, required: true
  attr :state, :map, default: nil
  attr :timezone, :string, required: true

  # The expanded row: failures in a row and the last runs.
  defp schedule_details(assigns) do
    assigns = assign(assigns, :runs, if(assigns.state, do: assigns.state.last_runs, else: []))

    ~H"""
    <div id={"pipelines-schedule-details-#{@schedule.id}"}>
      <div :if={@schedule.mode == :consume} id={"pipelines-schedule-consumer-#{@schedule.id}"}>
        <.alternera_detail_list layout="grid" cols={4} size="xs" class="mb-3">
          <:item label="Polls">
            <span id={"pipelines-schedule-polls-#{@schedule.id}"}>
              {count(@state, :polls)}
              <span class="text-gray-500 dark:text-gray-300">
                ({count(@state, :empty_polls)} empty)
              </span>
            </span>
          </:item>
          <:item label="Last poll">
            <span id={"pipelines-schedule-last-poll-#{@schedule.id}"}>
              {if @state && @state.last_polled_at,
                do: FormatHelpers.format_timestamp(@state.last_polled_at, @timezone),
                else: "Never"}
            </span>
          </:item>
          <:item :if={@state && @state.last_received_at} label="Last received">
            {FormatHelpers.format_timestamp(@state.last_received_at, @timezone)}
          </:item>
          <:item label="Source calls">
            <.link
              :if={@schedule.record_source_calls != :off}
              id={"pipelines-schedule-source-calls-#{@schedule.id}"}
              navigate={source_calls_path(@schedule)}
              class="text-blue-700 dark:text-blue-300 hover:underline"
            >
              {source_recording_word(@schedule.record_source_calls)}: open in the Monitor
            </.link>
            <span
              :if={@schedule.record_source_calls == :off}
              id={"pipelines-schedule-source-calls-#{@schedule.id}"}
              class="text-gray-500 dark:text-gray-300"
            >
              Not recorded
            </span>
          </:item>
          <:item label="Received">
            <span
              id={"pipelines-schedule-received-#{@schedule.id}"}
              title="Deliveries, not distinct messages: a message delivered again after a retry counts each time."
            >
              {count(@state, :received)}
              <span class="text-gray-500 dark:text-gray-300">{deliveries(count(@state, :received))}</span>
            </span>
          </:item>
          <:item label="Acked">{count(@state, :acked)}</:item>
          <:item label="Retried">{count(@state, :retried)}</:item>
          <:item label="Rejected">{count(@state, :rejected)}</:item>
          <:item :if={count(@state, :settle_failed) > 0} label="Not settled">
            {count(@state, :settle_failed)}
          </:item>
        </.alternera_detail_list>
      </div>
      <p
        :if={@schedule.mode == :consume && @state && @state.last_consumer_error}
        id={"pipelines-schedule-consumer-error-#{@schedule.id}"}
        class="text-xs text-orange-700 dark:text-orange-300 mb-2 break-words"
      >
        Last source error<span :if={@state.last_consumer_error_at}>, {FormatHelpers.format_timestamp(
            @state.last_consumer_error_at,
            @timezone
          )}</span>: {@state.last_consumer_error}
      </p>
      <p
        :if={@state && @state.failures_in_row > 0}
        class="text-xs text-gray-600 dark:text-gray-300 mb-2"
      >
        {@state.failures_in_row} failed in a row.
      </p>
      <p :if={@runs == []} class="text-xs text-gray-500 dark:text-gray-300">
        No runs yet.
      </p>
      <table
        :if={@runs != []}
        class="alternera-table alternera-table-plain alternera-table-compact text-xs"
      >
        <thead>
          <tr>
            <th>When <.zone_suffix timezone={@timezone} /></th>
            <th>Outcome</th>
            <th class="text-right">Duration</th>
            <th>Error</th>
            <th>Exchange</th>
          </tr>
        </thead>
        <tbody>
          <tr
            :for={{run, index} <- Enum.with_index(@runs)}
            id={"pipelines-schedule-run-#{@schedule.id}-#{index}"}
          >
            <td class="whitespace-nowrap">{run_time(run, @timezone)}</td>
            <td><.outcome_badge outcome={run["outcome"]} /></td>
            <td class="text-right font-mono">{format_ms(run["duration_ms"], "—")}</td>
            <td class="text-orange-700 dark:text-orange-300 break-words">{run["error"]}</td>
            <td>
              <a
                :if={run["exchange_id"]}
                href="#"
                data-workbench-open={"exchange:#{run["exchange_id"]}"}
                class="text-blue-700 dark:text-blue-300 hover:underline"
              >
                Open
              </a>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :outcome, :string, default: nil

  # Readable with red-green colour blindness, as the Observatory's outcomes
  # (`ObservatoryLive.StatusColours`): sky for done, orange for failed, gray
  # for empty, and the outcome in words.
  defp outcome_badge(assigns) do
    ~H"""
    <.alternera_badge color={outcome_colour(@outcome)} data-outcome={@outcome}>
      {outcome_word(@outcome)}
    </.alternera_badge>
    """
  end

  @doc "A run outcome's badge colour."
  @spec outcome_colour(String.t() | nil) :: String.t()
  def outcome_colour("done"), do: "sky"
  def outcome_colour("failed"), do: "orange"
  def outcome_colour(_empty), do: "gray"

  defp outcome_word("done"), do: "Done"
  defp outcome_word("failed"), do: "Failed"
  defp outcome_word("empty"), do: "Empty"
  defp outcome_word(other), do: to_string(other || "Unknown")

  @doc "A mode's label."
  @spec mode_label(atom()) :: String.t()
  def mode_label(:cron), do: "Cron"
  def mode_label(:interval), do: "Interval"
  def mode_label(:continuous), do: "Continuous"
  def mode_label(:consume), do: "Consume"

  @doc "A schedule's timing in words: its cron and zone, its interval, its loops and placement, or its source, messages at once and placement."
  @spec timing(Schedule.t()) :: String.t()
  def timing(%{mode: :cron, cron: cron, timezone: zone}), do: "#{cron} (#{zone})"
  def timing(%{mode: :interval, interval_ms: ms}), do: "every #{seconds(ms)}"

  def timing(%{mode: :continuous, max_parallel: loops, placement: placement}) do
    loops_text = if loops == 1, do: "1 loop", else: "#{loops} loops"
    place = if placement == :spread, do: "spread", else: "one instance"
    "#{loops_text}, #{place}"
  end

  def timing(
        %{mode: :consume, source: source, max_parallel: slots, placement: placement} = schedule
      ) do
    slots_text = if slots == 1, do: "1 message at once", else: "#{slots} messages at once"
    place = if placement == :spread, do: "spread", else: "one instance"

    [Source.name(source), batch_text(Map.get(schedule, :batch_size)), slots_text, place]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  defp batch_text(nil), do: nil
  defp batch_text(batch), do: "#{batch} per poll"

  @doc """
  The Monitor's HTTP tab filtered on `schedule`'s recorded source calls:
  the trace they are all in (`Schedules.Source.trace_id/1`).
  """
  @spec source_calls_path(Schedule.t()) :: String.t()
  def source_calls_path(schedule) do
    query = %{
      "monitor_tab" => "http",
      "trace_id" => Source.trace_id(schedule.id),
      "tenant_id" => schedule.tenant_id
    }

    ~p"/monitor?#{query}"
  end

  defp source_recording_word(:messages), do: "Polls with messages"
  defp source_recording_word(:all), do: "Every call"

  @doc """
  The next `count` runs after `now` (UTC) of a schedule that will run them:
  an enabled cron schedule where schedules are `licensed`. None for another
  mode, a schedule that is off, an unlicensed install or a cron that never
  fires; the message when the cron or its zone is refused.
  """
  @spec next_runs(Schedule.t(), boolean(), pos_integer(), DateTime.t()) ::
          {:ok, [DateTime.t()]} | {:error, String.t()}
  def next_runs(
        %{mode: :cron, enabled: true, cron: cron, timezone: zone},
        true = _licensed,
        count,
        now
      ),
      do: Timing.next_crons(cron, zone, count, now)

  def next_runs(_schedule, _licensed, _count, _now), do: {:ok, []}

  defp seconds(ms) when is_integer(ms) and rem(ms, 1000) == 0, do: "#{div(ms, 1000)} s"
  defp seconds(ms) when is_integer(ms), do: "#{ms / 1000} s"
  defp seconds(_none), do: "?"

  defp last_run(%{last_runs: [last | _]}), do: last
  defp last_run(_none), do: nil

  # The node holding the lease, while the lease holds.
  defp lease_node(%{lease_node: node, lease_expires_at: %DateTime{} = until})
       when is_binary(node) do
    if DateTime.compare(until, DateTime.utc_now()) == :gt,
      do: Lease.node_name(node),
      else: nil
  end

  defp lease_node(_none), do: nil

  defp deliveries(1), do: "delivery"
  defp deliveries(_count), do: "deliveries"

  # A consumer's message counters in words, `settle_failed` only when some
  # message could not be settled.
  defp message_counts(state) do
    settle_failed = count(state, :settle_failed)

    [
      "#{count(state, :received)} #{deliveries(count(state, :received))}",
      "#{count(state, :acked)} acked",
      "#{count(state, :retried)} retried",
      "#{count(state, :rejected)} rejected",
      settle_failed > 0 && "#{settle_failed} not settled"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  @typedoc "A consumer's health, as its row shows it."
  @type health :: %{
          state: :off | :source_failing | :paused | :retrying | :waiting | :acking,
          word: String.t(),
          colour: String.t(),
          in_row: non_neg_integer(),
          at: DateTime.t() | nil,
          title: String.t() | nil
        }

  @doc """
  A consume schedule's health from its stored state, worst first: off
  (switched off; what its runners last counted no longer holds), its
  source failing (failed opens or receives in a row, `failures_in_row`),
  paused (`message_failures_in_row` retried messages in a row, at least
  `notify_after_failures`), retrying (fewer), waiting (nothing received
  yet), else acking. The counts are those of the worst of the nodes in
  `nodes` that run it (`Schedules.State.in_row_by_node/2`), so one node
  paused under `spread` is not hidden by another that acks. In words, and
  in the Observatory's colour-blind-safe colours
  (`ObservatoryLive.StatusColours`): orange for trouble, sky for acking,
  gray for waiting and off.
  """
  @spec consumer_health(Schedule.t(), map() | nil, [node()]) :: health()
  def consumer_health(schedule, state, nodes \\ [node() | Node.list()]) do
    in_row = if state, do: State.in_row_by_node(state, nodes), else: [{0, 0}]
    failures = in_row |> Enum.map(&elem(&1, 0)) |> Enum.max()
    retried = in_row |> Enum.map(&elem(&1, 1)) |> Enum.max()
    received_at = state && state.last_received_at

    cond do
      not schedule.enabled ->
        health(:off, "Off", "gray", 0, received_at, nil)

      failures > 0 ->
        health(:source_failing, "Source failing", "orange", failures, nil, source_error(state))

      retried >= schedule.notify_after_failures ->
        health(
          :paused,
          "Paused",
          "orange",
          retried,
          nil,
          "Polls paused after #{retried} retried messages in a row; an ack ends the pause."
        )

      retried > 0 ->
        health(:retrying, "Retrying", "orange", retried, nil, nil)

      is_nil(received_at) ->
        health(:waiting, "Waiting", "gray", 0, nil, nil)

      true ->
        health(:acking, "Acking", "sky", 0, received_at, nil)
    end
  end

  defp health(state, word, colour, in_row, at, title),
    do: %{state: state, word: word, colour: colour, in_row: in_row, at: at, title: title}

  defp source_error(%{last_consumer_error: error}) when is_binary(error),
    do: "Last source error: " <> error

  defp source_error(_state), do: nil

  defp health_detail(%{state: state, at: %DateTime{} = at}, timezone)
       when state in [:acking, :off],
       do: "last received " <> FormatHelpers.format_timestamp(at, timezone)

  defp health_detail(%{state: :off}, _timezone), do: "nothing received"

  defp health_detail(%{state: :waiting}, _timezone), do: "nothing received"
  defp health_detail(%{state: :paused, in_row: n}, _timezone), do: "#{n} retried in a row"
  defp health_detail(%{in_row: n}, _timezone), do: "#{n} in a row"

  defp count(nil, _field), do: 0
  defp count(state, field), do: Map.get(state, field) || 0

  defp run_time(%{"at" => at}, timezone) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> FormatHelpers.format_timestamp(time, timezone)
      {:error, _reason} -> at
    end
  end

  defp run_time(_run, _timezone), do: "—"
end
