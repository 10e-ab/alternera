defmodule AlterneraWeb.PipelinesLive.TriggersTab do
  @moduledoc """
  The Triggers tab of the Pipelines page (`/pipelines?pipelines_tab=triggers`):
  the tenant's pipeline triggers (`Pipelines.Trigger`), each with its
  pipeline (a link to its flow, when the user can read it), its mode and
  timing, an on/off switch, its last run, its counters and the node
  holding its lease (`Pipelines.TriggerState`), and
  an actions menu (Edit, Run now, Delete). A row folds open to the
  trigger's last runs, each failed one with its error and each recorded
  one linked to its exchange (a Workbench tab).

  New and Edit open the trigger's editor in the Workbench
  (`Workbench.TriggerItem`), whose key names the tenant
  (`tenant: :key`). The switch writes `enabled` at once; a refusal (the
  tenant's `max_trigger_runs`, a client that lost its grant) shows
  its message in the tab's error callout.

  The times are in the user's zone, which the Last run and When headings
  name as the other tables' time columns do (`Components.ZoneSuffix`),
  and the next run beside its time.

  The parent passes `tenant_id`, `current_user`, `timezone` and
  `write_access` (`PipelineWriteAccess.check/2`). The triggers and their
  states load when the tenant changes, and again when the page hears that
  a trigger or its state was written (`PipelinesLive.TriggerUpdates`
  sends `refresh: true`, at most once a second): a save in the Workbench,
  a runner's counters, last runs and failures. A slow tick every
  30 seconds while the tab is mounted (`send_update_after/3` to the
  component's own cid, so a removed tab stops it) catches what no write
  announces: a lease that lapsed, the next cron run.
  The page's quick filters (`show_only`: `:failing`, `:off` or nil) narrow
  the table; how many triggers each leaves is told to the page as
  `{:tab_views, "triggers", counts}` when it changes (`publish_views/1`).
  Every write is checked with `PipelineWriteAccess` and carries the user
  as the actor for the resource's policies.

  A trigger runs in each place it lists (`Triggers.Unit`): Live, and the
  environments in `environment_ids`, each with a state of its own. The
  parent also passes the header picker's `environment_picker` and
  `current_environment_id`; the counters, last runs and lease shown are
  that environment's (Live's for none or no picker), Run now runs there,
  and a trigger that runs in more than one place says where under its
  name, as does one that does not run in the picked place.
  """
  use AlterneraWeb, :live_component

  # A component's own flash reaches the page only with a redirect, so its
  # outcomes are toasts (which also set the flash).
  import AlterneraWeb.NotificationHelpers, only: [notify_success: 2]

  require Logger
  require Ash.Query

  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]
  import AlterneraWeb.Components.QuickFilters, only: [quick_filter_empty: 1]

  alias Alternera.ErrorMessage
  alias Alternera.Pipelines.BodySteps
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers
  alias Alternera.Pipelines.Triggers.Lease
  alias Alternera.Pipelines.Triggers.Source
  alias Alternera.Pipelines.Triggers.State
  alias Alternera.Pipelines.Triggers.Timing
  alias Alternera.Settings
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers

  import AlterneraWeb.Components.ZoneSuffix, only: [zone_suffix: 1]
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.TriggerItem

  @log "[PipelinesLive.TriggersTab]"
  @tick_ms 30_000

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, :unset)
     |> assign(:triggers, [])
     |> assign(:states, %{})
     |> assign(:environment_id, nil)
     |> assign(:environment_names, %{})
     |> assign(:pipeline_names, %{})
     |> assign(:pipeline_bodies, %{})
     |> assign(:upcoming, %{})
     |> assign(:upcoming_warned, MapSet.new())
     |> assign(:expanded, MapSet.new())
     |> assign(:error, nil)
     |> assign(:show_only, nil)
     |> assign(:published_views, nil)
     |> assign(:ticking, false)}
  end

  @impl true
  # The tick: read the triggers and their states again, and set the next.
  def update(%{tick: true}, socket) do
    {:ok, socket |> load() |> trigger_tick()}
  end

  # Writes the page heard of (`PipelinesLive.TriggerUpdates`): a trigger
  # saved, switched or deleted reads everything again; state writes alone
  # read just those triggers' states.
  def update(%{refresh: :all}, socket), do: {:ok, load(socket)}

  def update(%{refresh: {:states, ids}}, socket), do: {:ok, load_states_of(socket, ids)}

  def update(assigns, socket) do
    environment_id = picked_environment_id(assigns)

    tenant_changed? =
      assigns.tenant_id != socket.assigns.tenant_id or
        environment_id != socket.assigns.environment_id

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
      |> assign(:environment_id, environment_id)
      |> assign(:environment_names, environment_names(assigns))
      |> assign(:show_only, Map.get(assigns, :show_only))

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
        do: socket |> assign(:ticking, true) |> trigger_tick(),
        else: socket

    {:ok, socket}
  end

  # The environment the header picker names; nil for Live, no choice or
  # no picker.
  defp picked_environment_id(assigns) do
    case {Map.get(assigns, :environment_picker), Map.get(assigns, :current_environment_id)} do
      {%{environments: environments}, id} when is_binary(id) ->
        Enum.find_value(environments, &(&1.id == id && id))

      _none ->
        nil
    end
  end

  defp environment_names(assigns) do
    case Map.get(assigns, :environment_picker) do
      %{environments: environments} -> Map.new(environments, &{&1.id, &1.name})
      _none -> %{}
    end
  end

  defp trigger_tick(socket) do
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

  def handle_event("new_trigger", %{"kind" => kind}, socket)
      when kind in ["schedule", "source"] do
    with_write(socket, "create a trigger", fn socket ->
      open_editor(socket, {:new, String.to_existing_atom(kind)})
    end)
  end

  def handle_event("edit_trigger", %{"id" => id}, socket) do
    with_write(socket, "edit a trigger", fn socket ->
      with_trigger(socket, id, fn trigger -> open_editor(socket, trigger.id) end)
    end)
  end

  def handle_event("toggle_enabled", %{"id" => id}, socket) do
    with_write(socket, "switch a trigger on or off", fn socket ->
      with_trigger(socket, id, &set_enabled(socket, &1, not &1.enabled))
    end)
  end

  def handle_event("run_now", %{"id" => id}, socket) do
    with_write(socket, "run a trigger", fn socket ->
      with_trigger(socket, id, &run_now(socket, &1))
    end)
  end

  def handle_event("delete_trigger", %{"id" => id}, socket) do
    with_write(socket, "delete a trigger", fn socket ->
      with_trigger(socket, id, &delete(socket, &1))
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
      PipelineWriteAccess.log_refusal("TriggersTab #{action}", user, tenant_id, access)
      {:noreply, assign(socket, :error, PipelineWriteAccess.refusal_message(access, action))}
    end
  end

  defp with_trigger(socket, id, fun) do
    case Enum.find(socket.assigns.triggers, &(&1.id == id)) do
      nil ->
        Logger.warning("#{@log} No trigger #{inspect(id)} in tenant #{socket.assigns.tenant_id}")
        socket |> assign(:error, "That trigger is gone; the list is read again.") |> load()

      trigger ->
        fun.(trigger)
    end
  end

  defp open_editor(socket, trigger_id) do
    key = TriggerItem.key(socket.assigns.tenant_id, trigger_id)
    Workbench.open_or_queue(socket, key, tenant: :key)
  end

  defp set_enabled(socket, trigger, enable?) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case Trigger.update(trigger, %{enabled: enable?}, actor: user, tenant: tenant_id) do
      {:ok, updated} ->
        word = if updated.enabled, do: "is on", else: "is off"

        socket
        |> assign(:error, nil)
        |> notify_success("Trigger #{updated.name} #{word}")
        |> load()

      {:error, error} ->
        Logger.error(
          "#{@log} Could not switch trigger #{trigger.id} (#{trigger.name}) " <>
            "#{if enable?, do: "on", else: "off"} in tenant #{tenant_id}: #{inspect(error)}"
        )

        assign(
          socket,
          :error,
          "Could not switch #{trigger.name} #{if enable?, do: "on", else: "off"}: " <>
            ErrorMessage.human(error)
        )
    end
  end

  defp run_now(socket, trigger) do
    environment_id = socket.assigns.environment_id

    case Triggers.run_now(trigger, environment_id) do
      :ok ->
        where = place_name(socket.assigns.environment_names, environment_id)

        socket
        |> assign(:error, nil)
        |> notify_success("#{trigger.name} starts a run in #{where}")

      {:error, message} ->
        Logger.warning("#{@log} Run now of #{trigger.id} refused: #{message}")
        assign(socket, :error, "#{trigger.name} cannot run now: #{message}")
    end
  end

  defp delete(socket, trigger) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case Trigger.destroy(trigger, actor: user, tenant: tenant_id) do
      :ok ->
        socket
        |> assign(:error, nil)
        |> assign(:expanded, MapSet.delete(socket.assigns.expanded, trigger.id))
        |> notify_success("Trigger #{trigger.name} deleted")
        |> load()

      {:error, error} ->
        Logger.error(
          "#{@log} Could not delete trigger #{trigger.id} in tenant #{tenant_id}: " <>
            inspect(error)
        )

        assign(socket, :error, "Could not delete #{trigger.name}: " <> ErrorMessage.human(error))
    end
  end

  # -- loading ----------------------------------------------------------------

  defp load(%{assigns: %{tenant_id: tenant_id}} = socket) when not is_binary(tenant_id) do
    socket
    |> assign(:triggers, [])
    |> assign(:states, %{})
    |> assign(:pipeline_names, %{})
    |> assign(:pipeline_bodies, %{})
    |> publish_views()
  end

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    triggers =
      case Trigger.list_for_tenant(tenant_id, actor: user, tenant: tenant_id) do
        {:ok, triggers} ->
          triggers

        {:error, error} ->
          Logger.error(
            "#{@log} Could not read the triggers of tenant #{tenant_id}: #{inspect(error)}"
          )

          socket.assigns.triggers
      end

    socket
    |> assign(:triggers, triggers)
    |> assign(:states, load_states(socket))
    |> assign(:pipeline_names, pipeline_names(tenant_id, user, triggers))
    |> assign(:pipeline_bodies, pipeline_bodies(tenant_id, user, triggers))
    |> put_upcoming()
    |> publish_views()
  end

  # How many triggers each quick filter leaves, for the page's sidebar.
  defp publish_views(socket) do
    %{triggers: triggers, states: states} = socket.assigns
    count = fn view -> Enum.count(triggers, &in_view?(&1, states[&1.id], view)) end
    views = %{all: length(triggers), failing: count.(:failing), off: count.(:off)}

    if views != socket.assigns.published_views, do: send(self(), {:tab_views, "triggers", views})

    assign(socket, :published_views, views)
  end

  @doc """
  Whether a quick filter keeps the trigger. Failing: it is on, and its
  source fails or gives messages it retries, or the last run of its
  schedule failed. Off: it is switched off.
  """
  @spec in_view?(Trigger.t(), map() | nil, :failing | :off | nil) :: boolean()
  def in_view?(_trigger, _state, nil), do: true
  def in_view?(trigger, _state, :off), do: not trigger.enabled
  def in_view?(%{enabled: false}, _state, :failing), do: false

  def in_view?(%{mode: :source} = trigger, state, :failing),
    do: consumer_health(trigger, state).state in [:source_failing, :paused, :retrying]

  def in_view?(_schedule, state, :failing), do: last_run(state)["outcome"] == "failed"

  # Each enabled cron trigger's next run as the viewer reads times, worked
  # out here at load rather than in the template, so a render (a row
  # folding open) walks no cron. A trigger whose cron or zone is refused
  # is logged once, not on every tick.
  defp put_upcoming(socket) do
    %{triggers: triggers, timezone: timezone} = socket.assigns
    now = DateTime.utc_now()

    {upcoming, warned} =
      Enum.reduce(triggers, {%{}, socket.assigns.upcoming_warned}, fn trigger, {acc, warned} ->
        case next_runs(trigger, 1, now) do
          {:ok, [at | _]} ->
            {Map.put(acc, trigger.id, FormatHelpers.format_timestamp(at, timezone)), warned}

          {:ok, []} ->
            {acc, warned}

          {:error, reason} ->
            {acc, warn_once(warned, trigger, reason)}
        end
      end)

    socket |> assign(:upcoming, upcoming) |> assign(:upcoming_warned, warned)
  end

  defp warn_once(warned, trigger, reason) do
    if MapSet.member?(warned, {trigger.id, reason}) do
      warned
    else
      Logger.warning("#{@log} No next run for trigger #{trigger.id}: #{reason}")
      MapSet.put(warned, {trigger.id, reason})
    end
  end

  defp load_states_of(%{assigns: %{tenant_id: tenant_id}} = socket, _ids)
       when not is_binary(tenant_id),
       do: socket

  defp load_states_of(socket, ids) do
    %{tenant_id: tenant_id, current_user: user, states: states, environment_id: environment} =
      socket.assigns

    case Triggers.states(tenant_id,
           actor: user,
           trigger_ids: ids,
           environment_id: environment
         ) do
      {:ok, changed} ->
        socket |> assign(:states, Map.merge(states, changed)) |> publish_views()

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read the states of triggers #{inspect(ids)} of tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        socket
    end
  end

  defp load_states(socket) do
    %{tenant_id: tenant_id, current_user: user, environment_id: environment} = socket.assigns
    previous = socket.assigns.states

    case Triggers.states(tenant_id, actor: user, environment_id: environment) do
      {:ok, states} ->
        states

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read the trigger states of tenant #{tenant_id}: #{inspect(error)}"
        )

        previous
    end
  end

  defp pipeline_names(_tenant_id, _user, []), do: %{}

  defp pipeline_names(tenant_id, user, triggers) do
    ids = triggers |> Enum.map(& &1.pipeline_id) |> Enum.uniq()

    Pipeline
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        Map.new(pipelines, &{&1.id, &1.name})

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read the triggered pipelines of tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end

  # What the tenant's body transformations being off makes of each source
  # trigger's pipeline (`BodySteps.affected/2`): `:refuse`, every message
  # fails `body_unavailable` and is retried; `:bypass`, the body steps are
  # skipped. Read only while the setting is off; a schedule's run has no
  # body, so its pipeline is left out.
  defp pipeline_bodies(tenant_id, user, triggers) do
    ids = for %{mode: :source, pipeline_id: id} <- triggers, uniq: true, do: id

    if ids == [] or Settings.body_transformations_enabled?(tenant_id) do
      %{}
    else
      Pipeline
      |> Ash.Query.filter(id in ^ids)
      |> Ash.read(actor: user, tenant: tenant_id)
      |> case do
        {:ok, pipelines} ->
          BodySteps.affected(tenant_id, pipelines)

        {:error, error} ->
          Logger.error(
            "#{@log} Could not read the consumed pipelines of tenant #{tenant_id} for " <>
              "their body steps: #{inspect(error)}"
          )

          %{}
      end
    end
  end

  # -- places -----------------------------------------------------------------

  defp place_name(_names, nil), do: "Live"
  defp place_name(names, id), do: Map.get(names, id, "(deleted environment)")

  # Under a trigger's name, while environments are licensed (a picker): where
  # it runs when that is more than one place, or that it does not run in
  # the picked one; nil otherwise.
  defp places_note(_trigger, _picked, names) when names == %{}, do: nil

  defp places_note(trigger, picked, names) do
    places =
      if(trigger.runs_in_live, do: [nil], else: []) ++
        Enum.map(trigger.environment_ids || [], &to_string/1)

    listed = Enum.map_join(places, ", ", &place_name(names, &1))

    cond do
      picked not in places and places == [] -> "Runs nowhere"
      picked not in places -> "Not run in #{place_name(names, picked)}: runs in #{listed}"
      length(places) > 1 -> "Runs in #{listed}; shown: #{place_name(names, picked)}"
      true -> nil
    end
  end

  # -- render ---------------------------------------------------------------

  @impl true
  def render(assigns) do
    %{triggers: triggers, states: states, show_only: only} = assigns
    assigns = assign(assigns, :shown, Enum.filter(triggers, &in_view?(&1, states[&1.id], only)))

    ~H"""
    <div id="pipelines-triggers-tab" class="w-full space-y-6" data-palette-section="Triggers">
      <div class="flex justify-between items-start gap-4">
        <p class="text-sm text-gray-600 dark:text-gray-300">
          Pipelines that run on their own: on a schedule (cron, interval or continuous), or once for each message a source delivers.
        </p>
        <div class="flex items-center gap-2 shrink-0">
          <button
            type="button"
            id="pipelines-triggers-refresh"
            phx-click="refresh"
            phx-target={@myself}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          >
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1" /> Refresh
          </button>
          <.new_menu :if={@can_write} myself={@myself} />
          <.help_link topic={:pipeline_triggers} />
        </div>
      </div>

      <.callout :if={@error} id="pipelines-triggers-error" kind={:error} size={:sm}>
        <div class="flex items-start justify-between gap-2">
          <span id="pipelines-triggers-error-text">{@error}</span>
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
        :if={@triggers == []}
        id="pipelines-triggers-empty"
        class="alternera-card p-8 text-center"
      >
        <.icon name="hero-clock" class="w-8 h-8 mx-auto text-gray-400" />
        <p class="mt-2 text-sm text-gray-600 dark:text-gray-300">
          No triggers yet. A trigger runs a pipeline on its own, without a request.
        </p>
        <div :if={@can_write} class="mt-4 flex flex-wrap justify-center gap-2">
          <.alternera_button
            id="pipelines-triggers-empty-new-schedule"
            variant="primary"
            size="sm"
            phx-click="new_trigger"
            phx-value-kind="schedule"
            phx-target={@myself}
          >
            <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> New schedule
          </.alternera_button>
          <.alternera_button
            id="pipelines-triggers-empty-new-source"
            variant="secondary"
            size="sm"
            phx-click="new_trigger"
            phx-value-kind="source"
            phx-target={@myself}
          >
            <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> New source trigger
          </.alternera_button>
        </div>
      </div>

      <.quick_filter_empty
        :if={@triggers != [] and @shown == []}
        id="pipelines-triggers-none-left"
      >
        {if @show_only == :off, do: "No trigger is off.", else: "No trigger is failing."}
      </.quick_filter_empty>

      <.alternera_expandable_table
        :if={@shown != []}
        id="pipelines-triggers-table"
        rows={trigger_rows(@shown, @states, @pipeline_names, @pipeline_bodies, @upcoming)}
        row_id={& &1.id}
        row_label={& &1.trigger.name}
        expanded_ids={@expanded}
        expand_event="toggle_row"
        expand_target={@myself}
        timezone={@timezone}
      >
        <:col :let={row} label="Name">
          <div class="font-medium text-gray-900 dark:text-white truncate">{row.trigger.name}</div>
          <div
            :if={row.trigger.description}
            class="text-xs text-gray-500 dark:text-gray-300 truncate"
            title={row.trigger.description}
          >
            {row.trigger.description}
          </div>
          <div
            :if={places_note(row.trigger, @environment_id, @environment_names)}
            id={"pipelines-trigger-places-" <> row.trigger.id}
            class="text-xs text-gray-500 dark:text-gray-300 truncate"
          >
            {places_note(row.trigger, @environment_id, @environment_names)}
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
            <%!-- The pipeline's flow opens as a Workbench tab
                 (`data-workbench-open`), and this page stays. --%>
            <.link
              id={"pipelines-trigger-pipeline-#{row.id}"}
              data-workbench-open={FlowComponents.workbench_key(to_string(row.trigger.pipeline_id))}
              navigate={~p"/pipelines/#{row.trigger.pipeline_id}/flow"}
              class="text-blue-700 dark:text-blue-300 hover:underline"
              title={row.pipeline_name}
            >
              {row.pipeline_name}
            </.link>
          </span>
          <span
            :if={!row.pipeline_name}
            id={"pipelines-trigger-pipeline-#{row.id}"}
            class="block truncate font-mono text-xs text-gray-500 dark:text-gray-300"
          >
            {row.trigger.pipeline_id}
          </span>
          <.alternera_badge
            :if={row.body}
            id={"pipelines-trigger-body-#{row.id}"}
            color={if(row.body == :refuse, do: "amber", else: "gray")}
            title={body_title(row.body)}
          >
            {if(row.body == :refuse, do: "Body steps fail", else: "Body steps skipped")}
          </.alternera_badge>
        </:col>
        <:col :let={row} label="Timing">
          <div class="flex items-center gap-1 min-w-0 whitespace-nowrap">
            <.alternera_badge color={kind_colour(row.trigger.mode)}>
              {mode_label(row.trigger.mode)}
            </.alternera_badge>
            <span class="truncate text-gray-700 dark:text-gray-300" title={timing(row.trigger)}>
              {timing_head(row.trigger)}
            </span>
          </div>
          <%!-- A cron's zone on a line of its own: beside the badge and the
               expression it was cut off. --%>
          <div
            :if={row.trigger.mode == :cron}
            id={"pipelines-trigger-zone-#{row.id}"}
            class="text-xs text-gray-500 dark:text-gray-300 truncate"
            title={row.trigger.timezone}
          >
            in {row.trigger.timezone}
          </div>
          <div
            :if={row.next_run}
            id={"pipelines-trigger-next-#{row.id}"}
            class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap"
          >
            next {row.next_run} <.zone_suffix timezone={@timezone} />
          </div>
          <%!-- A consumer has no next run; its message counters instead. --%>
          <div
            :if={row.messages}
            id={"pipelines-trigger-messages-#{row.id}"}
            class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap truncate"
            title={row.messages}
          >
            {row.messages}
          </div>
        </:col>
        <:col :let={row} label="On" class="w-16">
          <span data-no-expand phx-click={%JS{}} class="inline-flex">
            <.switch_button
              id={"pipelines-trigger-enabled-#{row.id}"}
              checked={row.trigger.enabled}
              aria-label={"#{row.trigger.name} on"}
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
                id={"pipelines-trigger-health-#{row.id}"}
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
            <.trigger_menu trigger={row.trigger} myself={@myself} />
          </span>
        </:row_action>
        <:expanded :let={row}>
          <.trigger_details
            trigger={row.trigger}
            state={row.state}
            timezone={@timezone}
            can_write={@can_write}
            myself={@myself}
          />
        </:expanded>
      </.alternera_expandable_table>
    </div>
    """
  end

  # One table row per trigger, with its state, its pipeline's name and, for
  # a consumer, its message counters in words and its health.
  defp trigger_rows(triggers, states, pipeline_names, pipeline_bodies, upcoming) do
    Enum.map(triggers, fn trigger ->
      state = Map.get(states, trigger.id)

      %{
        id: trigger.id,
        trigger: trigger,
        state: state,
        pipeline_name: Map.get(pipeline_names, trigger.pipeline_id),
        body: if(trigger.mode == :source, do: pipeline_bodies[to_string(trigger.pipeline_id)]),
        next_run: Map.get(upcoming, trigger.id),
        messages: if(trigger.mode == :source, do: message_counts(state)),
        health: if(trigger.mode == :source, do: consumer_health(trigger, state))
      }
    end)
  end

  attr :myself, :any, required: true

  # New, a menu of the two kinds, as the Tests page offers a mock or a spy.
  defp new_menu(assigns) do
    ~H"""
    <.actions_menu
      id="pipelines-triggers-new-menu"
      palette_scope="New trigger"
      trigger_id="pipelines-triggers-new"
      trigger_class="alternera-btn alternera-btn-primary alternera-btn-sm whitespace-nowrap"
      menu_id="pipelines-triggers-new-items"
      width="min-w-[16rem]"
    >
      <:trigger>
        <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> New
        <.icon name="hero-chevron-down" class="w-3.5 h-3.5 ml-1" />
      </:trigger>
      <:group>
        <button
          type="button"
          id="pipelines-triggers-new-schedule"
          data-palette-label="New schedule"
          phx-click="new_trigger"
          phx-value-kind="schedule"
          phx-target={@myself}
          class="alternera-menu-item gap-2"
        >
          <.alternera_badge color={kind_colour(:cron)} class="w-16 justify-center shrink-0">
            Schedule
          </.alternera_badge>
          <span>
            New schedule
            <span class="block text-xs text-gray-500 dark:text-gray-300">
              By the clock: cron, interval or continuous
            </span>
          </span>
        </button>
        <button
          type="button"
          id="pipelines-triggers-new-source"
          data-palette-label="New source trigger"
          phx-click="new_trigger"
          phx-value-kind="source"
          phx-target={@myself}
          class="alternera-menu-item gap-2"
        >
          <.alternera_badge color={kind_colour(:source)} class="w-16 justify-center shrink-0">
            Source
          </.alternera_badge>
          <span>
            New source trigger
            <span class="block text-xs text-gray-500 dark:text-gray-300">
              Once for each message a queue delivers
            </span>
          </span>
        </button>
      </:group>
    </.actions_menu>
    """
  end

  attr :trigger, :map, required: true
  attr :myself, :any, required: true

  defp trigger_menu(assigns) do
    ~H"""
    <.actions_menu
      id={"pipelines-trigger-menu-#{@trigger.id}"}
      palette_scope={@trigger.name}
      fixed
      trigger_class="alternera-icon-btn p-1"
    >
      <:trigger>
        <.icon name="hero-ellipsis-vertical" class="w-4 h-4" />
        <span class="sr-only">Actions for {@trigger.name}</span>
      </:trigger>
      <:group>
        <button
          type="button"
          id={"pipelines-trigger-edit-#{@trigger.id}"}
          phx-click="edit_trigger"
          phx-value-id={@trigger.id}
          phx-target={@myself}
          class="alternera-menu-item"
        >
          <.icon name="hero-pencil-square" class="w-4 h-4 mr-2" /> <span>Edit</span>
        </button>
        <button
          :if={@trigger.mode != :source}
          type="button"
          id={"pipelines-trigger-run-#{@trigger.id}"}
          phx-click="run_now"
          phx-value-id={@trigger.id}
          phx-target={@myself}
          class="alternera-menu-item"
        >
          <.icon name="hero-play" class="w-4 h-4 mr-2" /> <span>Run now</span>
        </button>
      </:group>
      <:group>
        <button
          type="button"
          id={"pipelines-trigger-delete-#{@trigger.id}"}
          phx-click="delete_trigger"
          phx-value-id={@trigger.id}
          phx-target={@myself}
          data-confirm={"Delete the trigger #{@trigger.name}? This cannot be undone."}
          class="alternera-menu-item alternera-menu-item-danger"
        >
          <.icon name="hero-trash" class="w-4 h-4 mr-2" /> <span>Delete</span>
        </button>
      </:group>
    </.actions_menu>
    """
  end

  attr :trigger, :map, required: true
  attr :state, :map, default: nil
  attr :timezone, :string, required: true
  attr :can_write, :boolean, default: false
  attr :myself, :any, required: true

  # The expanded row: the row menu's Run now and Edit as buttons, failures
  # in a row and the last runs.
  defp trigger_details(assigns) do
    assigns = assign(assigns, :runs, if(assigns.state, do: assigns.state.last_runs, else: []))

    ~H"""
    <div id={"pipelines-trigger-details-#{@trigger.id}"}>
      <div :if={@can_write} class="flex items-center gap-2 mb-3">
        <.alternera_button
          :if={@trigger.mode != :source}
          id={"pipelines-trigger-details-run-#{@trigger.id}"}
          size="sm"
          phx-click="run_now"
          phx-value-id={@trigger.id}
          phx-target={@myself}
        >
          <.icon name="hero-play" class="w-4 h-4 mr-1" /> Run now
        </.alternera_button>
        <.alternera_button
          id={"pipelines-trigger-details-edit-#{@trigger.id}"}
          variant="secondary"
          size="sm"
          phx-click="edit_trigger"
          phx-value-id={@trigger.id}
          phx-target={@myself}
        >
          <.icon name="hero-pencil-square" class="w-4 h-4 mr-1" /> Edit
        </.alternera_button>
      </div>
      <div :if={@trigger.mode == :source} id={"pipelines-trigger-consumer-#{@trigger.id}"}>
        <.alternera_detail_list layout="grid" cols={4} size="xs" class="mb-3">
          <:item label="Polls">
            <span id={"pipelines-trigger-polls-#{@trigger.id}"}>
              {count(@state, :polls)}
              <span class="text-gray-500 dark:text-gray-300">
                ({count(@state, :empty_polls)} empty)
              </span>
            </span>
          </:item>
          <:item label="Last poll">
            <span id={"pipelines-trigger-last-poll-#{@trigger.id}"}>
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
              :if={@trigger.record_source_calls != :off}
              id={"pipelines-trigger-source-calls-#{@trigger.id}"}
              navigate={source_calls_path(@trigger)}
              class="text-blue-700 dark:text-blue-300 hover:underline"
            >
              {source_recording_word(@trigger.record_source_calls)}: open in the Monitor
            </.link>
            <span
              :if={@trigger.record_source_calls == :off}
              id={"pipelines-trigger-source-calls-#{@trigger.id}"}
              class="text-gray-500 dark:text-gray-300"
            >
              Not recorded
            </span>
          </:item>
          <:item label="Received">
            <span
              id={"pipelines-trigger-received-#{@trigger.id}"}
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
        :if={@trigger.mode == :source && @state && @state.last_consumer_error}
        id={"pipelines-trigger-consumer-error-#{@trigger.id}"}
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
            id={"pipelines-trigger-run-#{@trigger.id}-#{index}"}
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

  @doc "The badge colour of a mode's kind: one for the schedules, one for source triggers."
  @spec kind_colour(atom()) :: String.t()
  def kind_colour(mode) do
    case Trigger.kind(mode) do
      :schedule -> "indigo"
      :source -> "purple"
    end
  end

  @doc "A mode's label."
  @spec mode_label(atom()) :: String.t()
  def mode_label(:cron), do: "Cron"
  def mode_label(:interval), do: "Interval"
  def mode_label(:continuous), do: "Continuous"
  def mode_label(:source), do: "Source"

  @doc "A trigger's timing in words: its cron and zone, its interval, its loops and placement, or its source, messages at once and placement."
  @spec timing(Trigger.t()) :: String.t()
  def timing(%{mode: :cron, cron: cron, timezone: zone}), do: "#{cron} (#{zone})"
  def timing(%{mode: :interval, interval_ms: ms}), do: "every #{seconds(ms)}"

  def timing(%{mode: :continuous, max_parallel: loops, placement: placement}) do
    loops_text = if loops == 1, do: "1 loop", else: "#{loops} loops"
    place = if placement == :spread, do: "spread", else: "one instance"
    "#{loops_text}, #{place}"
  end

  def timing(
        %{mode: :source, source: source, max_parallel: slots, placement: placement} = trigger
      ) do
    slots_text = if slots == 1, do: "1 message at once", else: "#{slots} messages at once"
    place = if placement == :spread, do: "spread", else: "one instance"

    [Source.name(source), batch_text(Map.get(trigger, :batch_size)), slots_text, place]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  defp body_title(:refuse),
    do:
      "Body transformations are off for this tenant: the pipeline's body steps fail with body_unavailable, so every message's run fails and the message is retried until the setting is on"

  defp body_title(:bypass),
    do:
      "Body transformations are off for this tenant: the pipeline's body steps are skipped, so its runs never see a message's body"

  # What the row shows beside the badge: a cron's expression alone, its
  # zone going on the line under it.
  defp timing_head(%{mode: :cron, cron: cron}), do: cron
  defp timing_head(trigger), do: timing(trigger)

  defp batch_text(nil), do: nil
  defp batch_text(batch), do: "#{batch} per poll"

  @doc """
  The Monitor's HTTP tab filtered on `trigger`'s recorded source calls:
  the trace they are all in (`Triggers.Source.trace_id/1`).
  """
  @spec source_calls_path(Trigger.t()) :: String.t()
  def source_calls_path(trigger) do
    query = %{
      "monitor_tab" => "http",
      "trace_id" => Source.trace_id(trigger.id),
      "tenant_id" => trigger.tenant_id
    }

    ~p"/monitor?#{query}"
  end

  defp source_recording_word(:messages), do: "Polls with messages"
  defp source_recording_word(:all), do: "Every call"

  @doc """
  The next `count` runs after `now` (UTC) of a trigger that will run them:
  an enabled cron trigger. None for another mode, a trigger that is off or
  a cron that never fires; the message when the cron or its zone is
  refused.
  """
  @spec next_runs(Trigger.t(), pos_integer(), DateTime.t()) ::
          {:ok, [DateTime.t()]} | {:error, String.t()}
  def next_runs(%{mode: :cron, enabled: true, cron: cron, timezone: zone}, count, now),
    do: Timing.next_crons(cron, zone, count, now)

  def next_runs(_trigger, _count, _now), do: {:ok, []}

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
  A source trigger's health from its stored state, worst first: off
  (switched off; what its runners last counted no longer holds), its
  source failing (failed opens or receives in a row, `failures_in_row`),
  paused (`message_failures_in_row` retried messages in a row, at least
  `notify_after_failures`), retrying (fewer), waiting (nothing received
  yet), else acking. The counts are those of the worst of the nodes in
  `nodes` that run it (`Triggers.State.in_row_by_node/2`), so one node
  paused under `spread` is not hidden by another that acks. In words, and
  in the Observatory's colour-blind-safe colours
  (`ObservatoryLive.StatusColours`): orange for trouble, sky for acking,
  gray for waiting and off.
  """
  @spec consumer_health(Trigger.t(), map() | nil, [node()]) :: health()
  def consumer_health(trigger, state, nodes \\ [node() | Node.list()]) do
    in_row = if state, do: State.in_row_by_node(state, nodes), else: [{0, 0}]
    failures = in_row |> Enum.map(&elem(&1, 0)) |> Enum.max()
    retried = in_row |> Enum.map(&elem(&1, 1)) |> Enum.max()
    received_at = state && state.last_received_at

    cond do
      not trigger.enabled ->
        health(:off, "Off", "gray", 0, received_at, nil)

      failures > 0 ->
        health(:source_failing, "Source failing", "orange", failures, nil, source_error(state))

      retried >= trigger.notify_after_failures ->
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
