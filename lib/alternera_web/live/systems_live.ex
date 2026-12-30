defmodule AlterneraWeb.SystemsLive do
  @moduledoc """
  The Systems page, `/systems` (the context module, `system-page.html`):
  the systems the tenant's integrations connect, as a table, as cards or
  as a map, and the hosts traffic reached that no system claims yet. A tab
  strip (`AlterneraWeb.Components.ListTabs`) switches to People and
  Quantum readiness.

    * **Table** (the default): one row per system with its kind, owner,
      state, calls per day over the last seven days, calls and hosts.
    * **Cards** (`?as=cards`): each system's kind, one sentence, its calls per day over
      the last seven days, how it is doing and its calls. Each open alert
      about it is a thing to look at, and so is a failure rate of at least
      5% of at least 20 calls.
    * **Map** (`?as=map`): the generated picture of the landscape
      (`AlterneraWeb.Components.Picture.landscape/1`): who calls through
      Alternera on the left, the flows (pipelines) in the middle, the systems
      they call on the right, all from the recorded calls. Its filters
      (find, kind, owner, pipeline) keep only the calls that match.
    * **Seen in traffic, not named yet**, a card that folds away: the hosts no system claims and
      nobody ignored, with a guess (`Landscape.Guess`) and the action that
      goes with it: add it to the system it probably belongs to, name it as
      a new system, or ignore it.

  The figures are read once connected, off the process
  (`Landscape.Overview`); a failed read says so and shows no figures. A
  tenant admin or a developer writes (`can_build?/3`); everyone else reads.
  """

  use AlterneraWeb, :live_view

  require Logger

  @alerts_refresh_ms 250

  import AlterneraWeb.Components.RecordPage
  import AlterneraWeb.SystemsLive.Components

  alias Alternera.Alerts.Book
  alias Alternera.ErrorMessage
  alias Alternera.Landscape.Calls
  alias Alternera.Landscape.Guess
  alias Alternera.Landscape.Overview
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Landscape.Traffic
  alias AlterneraWeb.CollapsedParams
  alias AlterneraWeb.Components.Picture
  alias AlterneraWeb.SystemsLive.Filter

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}
  on_mount AlterneraWeb.Components.ListTabs

  import AlterneraWeb.Components.ListTabs, only: [list_tabs: 1]
  import AlterneraWeb.Components.QuickFilters, only: [in_use: 3, quick_filters: 1]

  @days 7
  # The unnamed hosts, collapsed, are in the address.
  @collapsed [unnamed_collapsed: "systems_unnamed_collapsed"]
  @write_events ~w(new_system save_system add_to_existing add_host ignore_host restore_host)

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Systems")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:can_build, can_build?(user, tenant_id, socket.assigns[:mount_memberships]))
     |> assign(:systems, [])
     |> assign(:dismissed_hosts, [])
     |> assign(:people_count, 0)
     |> assign(:open_alerts, %{})
     |> assign(:alerts_refresh_pending, false)
     # An alert raised, taken or closed changes the cards' counts: the
     # `{:alert, id}` the header's count is told of reaches this page too
     # (`AlterneraWeb.AlertsCount`).
     |> assign(:handles_alert_messages, true)
     |> assign(:list_error, nil)
     |> assign(:overview, :loading)
     |> assign(:show_as, "table")
     |> assign(:detailed, true)
     |> assign(:filters, Filter.empty())
     |> assign(:open_groups, MapSet.new())
     |> assign(:map_selected, nil)
     |> assign(:ignored_open, false)
     |> assign(:all_unnamed, false)
     |> assign(:unnamed_collapsed, false)
     |> assign(:modal, nil)
     |> assign(:system_form, new_system_form())
     |> assign(:key_edited, false)
     |> assign(:existing_system, nil)
     |> assign(:form_error, nil)
     |> load_registry()
     |> read_overview()}
  end

  @impl true
  def handle_params(params, uri, socket) do
    show_as = if params["as"] in ["cards", "map"], do: params["as"], else: "table"
    filters = Filter.from_params(params)

    # Another filter regroups the map, so the groups opened in it close.
    socket =
      if filters == socket.assigns.filters,
        do: socket,
        else: assign(socket, filters: filters, open_groups: MapSet.new(), map_selected: nil)

    {:noreply,
     socket
     |> assign(:show_as, show_as)
     |> CollapsedParams.assign_from(params, uri, @collapsed)}
  end

  defp read_overview(%{assigns: %{tenant_id: nil}} = socket), do: socket

  defp read_overview(socket) do
    if connected?(socket) do
      tenant_id = socket.assigns.tenant_id
      matcher = Systems.matcher_of(socket.assigns.systems)
      {from, to} = Overview.window(@days)

      socket
      |> assign(:overview, :loading)
      |> start_async(:overview, fn -> Overview.read(tenant_id, matcher, from, to) end)
    else
      socket
    end
  end

  @impl true
  def handle_async(:overview, {:ok, {:ok, overview}}, socket),
    do: {:noreply, assign(socket, :overview, {:ok, overview})}

  def handle_async(:overview, {:ok, {:error, error}}, socket) do
    Logger.error(
      "Systems: failed to read the traffic of #{socket.assigns.tenant_id}: #{inspect(error)}"
    )

    {:noreply, assign(socket, :overview, :failed)}
  end

  def handle_async(:overview, {:exit, reason}, socket) do
    Logger.error(
      "Systems: the traffic read of #{socket.assigns.tenant_id} exited: #{inspect(reason)}"
    )

    {:noreply, assign(socket, :overview, :failed)}
  end

  @impl true
  # A burst of alerts (a rule raising on many systems at once) reads the
  # open alerts once: the first message schedules one refresh
  # `@alerts_refresh_ms` later, and the rest find it pending.
  def handle_info({:alert, _id}, %{assigns: %{tenant_id: tenant_id}} = socket)
      when is_binary(tenant_id) do
    if socket.assigns.alerts_refresh_pending do
      {:noreply, socket}
    else
      Process.send_after(self(), :refresh_open_alerts, @alerts_refresh_ms)
      {:noreply, assign(socket, :alerts_refresh_pending, true)}
    end
  end

  def handle_info(:refresh_open_alerts, %{assigns: %{tenant_id: tenant_id}} = socket) do
    {:noreply,
     socket
     |> assign(:alerts_refresh_pending, false)
     |> assign(:open_alerts, open_alerts(tenant_id, socket.assigns.current_user))}
  end

  # An `{:alert, id}` before the tenant is known: nothing to refresh yet.
  def handle_info({:alert, _id}, socket), do: {:noreply, socket}

  # Nothing else is subscribed to; anything else is noted, not dropped
  # silently. Keep this clause last: a clause below it would never run.
  def handle_info(message, socket) do
    Logger.debug("SystemsLive: ignored an unexpected message #{inspect(message, limit: 5)}")
    {:noreply, socket}
  end

  # ── events ──────────────────────────────────────────────────────────

  @impl true

  def handle_event("show_as", %{"as" => as}, socket),
    do: {:noreply, patch(socket, as, socket.assigns.filters)}

  def handle_event("filters", %{"filters" => filters}, socket),
    do: {:noreply, patch(socket, socket.assigns.show_as, Filter.from_params(filters))}

  # The sidebar's quick filters set the panel's State and Owner.
  def handle_event("show_only", %{"kind" => kind}, socket) do
    %{show_as: as, filters: filters} = socket.assigns
    {:noreply, patch(socket, as, Filter.quick(filters, kind))}
  end

  def handle_event("clear_filters", _params, socket),
    do: {:noreply, patch(socket, socket.assigns.show_as, Filter.empty())}

  def handle_event("refresh", _params, socket), do: {:noreply, read_overview(socket)}

  def handle_event("open_group", %{"group" => key}, socket),
    do: {:noreply, update(socket, :open_groups, &MapSet.put(&1, key))}

  def handle_event("group_again", _params, socket),
    do: {:noreply, assign(socket, :open_groups, MapSet.new())}

  # A click on the map selects a box (a second click on it lets go); Escape
  # and the panel's close button let go too. Opening the box's own page is
  # the panel's link.
  def handle_event("select_on_map", %{"id" => id} = params, socket) do
    case Picture.select_intent(params) do
      :toggle ->
        {:noreply,
         update(socket, :map_selected, fn selected -> if selected == id, do: nil, else: id end)}

      :clear ->
        {:noreply, assign(socket, :map_selected, nil)}

      :ignore ->
        {:noreply, socket}
    end
  end

  def handle_event("clear_map_selection", _params, socket),
    do: {:noreply, assign(socket, :map_selected, nil)}

  def handle_event("detail", %{"detail" => detail}, socket),
    do: {:noreply, assign(socket, :detailed, detail == "detailed")}

  def handle_event("toggle_all_unnamed", _params, socket),
    do: {:noreply, update(socket, :all_unnamed, &(!&1))}

  def handle_event("toggle_unnamed", _params, socket),
    do:
      {:noreply, CollapsedParams.toggle(socket, :unnamed_collapsed, "systems_unnamed_collapsed")}

  def handle_event("toggle_ignored", _params, socket),
    do: {:noreply, update(socket, :ignored_open, &(!&1))}

  def handle_event("close_modal", _params, socket),
    do: {:noreply, assign(socket, modal: nil, form_error: nil)}

  def handle_event("change_system", %{"system" => params} = all, socket) do
    key_edited = socket.assigns.key_edited or all["_target"] == ["system", "key"]

    params =
      if key_edited,
        do: params,
        else: Map.put(params, "key", suggested_key(params["name"]))

    {:noreply,
     assign(socket,
       system_form: to_form(params, as: :system),
       key_edited: key_edited,
       existing_system: existing_system(socket.assigns.systems, params)
     )}
  end

  def handle_event(event, params, socket) when event in @write_events do
    if socket.assigns.can_build do
      write_event(event, params, socket)
    else
      Logger.error(
        "Systems: #{event} refused for user #{socket.assigns.current_user.id}: neither a tenant admin nor a developer"
      )

      {:noreply,
       put_flash(socket, :error, "Only a tenant admin or a developer can change systems.")}
    end
  end

  defp write_event("new_system", params, socket) do
    hosts = if params["host"], do: [params["host"]], else: []

    {:noreply,
     assign(socket,
       modal: :new_system,
       system_form: new_system_form(hosts),
       key_edited: false,
       existing_system: nil,
       form_error: nil
     )}
  end

  defp write_event("save_system", %{"system" => params}, socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    case Systems.create(
           tenant_id,
           actor,
           system_attrs(params),
           endpoint_lines(params["endpoints"])
         ) do
      {:ok, system} ->
        {:noreply,
         socket
         |> assign(modal: nil, form_error: nil)
         |> push_navigate(to: href(socket.assigns.tenant_query, "/systems/#{system.key}"))}

      {:error, error} ->
        Logger.error("Systems: failed to create a system in #{tenant_id}: #{inspect(error)}")

        {:noreply,
         assign(socket,
           form_error: ErrorMessage.human(error),
           system_form: to_form(params, as: :system),
           existing_system: existing_system(socket.assigns.systems, params)
         )}
    end
  end

  # The dialog found a system with the name or key typed: the endpoints go to
  # it instead of a second system, leaving out the ones it already has.
  defp write_event("add_to_existing", _params, socket) do
    %{existing_system: system, system_form: form, current_user: actor} = socket.assigns
    path = href(socket.assigns.tenant_query, "/systems/#{system && system.key}")

    case system && new_hosts(system, form.params["endpoints"]) do
      nil ->
        Logger.error("Systems: add_to_existing with no existing system in the dialog")
        {:noreply, assign(socket, form_error: "That system is not there any more.")}

      [] ->
        {:noreply, socket |> assign(modal: nil, form_error: nil) |> push_navigate(to: path)}

      hosts ->
        case Systems.add_hosts(system, actor, hosts) do
          {:ok, _endpoints} ->
            {:noreply,
             socket
             |> assign(modal: nil, form_error: nil)
             |> put_flash(:info, "#{added_text(hosts)} added to #{system.name}.")
             |> push_navigate(to: path)}

          {:error, error} ->
            Logger.error(
              "Systems: failed to add #{inspect(hosts)} to #{system.id}: #{inspect(error)}"
            )

            {:noreply, assign(socket, form_error: ErrorMessage.human(error))}
        end
    end
  end

  defp write_event("add_host", %{"host" => host, "system" => id}, socket) do
    case Enum.find(socket.assigns.systems, &(&1.id == id)) do
      nil ->
        Logger.error("Systems: add_host named no system of the list: #{inspect(id)}")
        {:noreply, put_flash(socket, :error, "That system is not there any more.")}

      system ->
        case Systems.add_hosts(system, socket.assigns.current_user, [host]) do
          {:ok, _system} ->
            {:noreply,
             socket
             |> put_flash(:info, "#{host} is now part of #{system.name}.")
             |> load_registry()
             |> read_overview()}

          {:error, error} ->
            Logger.error("Systems: failed to add #{host} to #{system.id}: #{inspect(error)}")

            {:noreply,
             put_flash(socket, :error, "Could not add #{host}: " <> ErrorMessage.human(error))}
        end
    end
  end

  defp write_event("ignore_host", %{"host" => host}, socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    case Systems.dismiss(tenant_id, actor, [host]) do
      {:ok, _} ->
        {:noreply, load_registry(socket)}

      {:error, error} ->
        Logger.error("Systems: failed to ignore #{host} in #{tenant_id}: #{inspect(error)}")

        {:noreply,
         put_flash(socket, :error, "Could not ignore #{host}: " <> ErrorMessage.human(error))}
    end
  end

  defp write_event("restore_host", %{"host" => host}, socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    case Systems.restore(tenant_id, actor, [host]) do
      {:ok, _} ->
        {:noreply, load_registry(socket)}

      {:error, error} ->
        Logger.error("Systems: failed to restore #{host} in #{tenant_id}: #{inspect(error)}")

        {:noreply,
         put_flash(socket, :error, "Could not restore #{host}: " <> ErrorMessage.human(error))}
    end
  end

  # ── data ────────────────────────────────────────────────────────────

  defp load_registry(%{assigns: %{tenant_id: nil}} = socket),
    do: assign(socket, list_error: "Pick a tenant to see its systems.")

  defp load_registry(socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    with {:ok, systems} <- Systems.list(tenant_id, actor),
         {:ok, dismissed} <- Systems.dismissed_hosts(tenant_id, actor),
         {:ok, people} <- People.list(tenant_id, actor) do
      assign(socket,
        systems: systems,
        dismissed_hosts: dismissed,
        people_count: length(people),
        open_alerts: open_alerts(tenant_id, actor),
        list_error: nil
      )
    else
      {:error, error} ->
        Logger.error("Systems: failed to read the systems of #{tenant_id}: #{inspect(error)}")

        assign(socket,
          systems: [],
          dismissed_hosts: [],
          list_error: "The systems could not be read."
        )
    end
  end

  # How many open alerts are about each system, by system id. A failed
  # read is logged and counts none: the cards still show the traffic.
  defp open_alerts(tenant_id, actor) do
    case Book.open_by_system(tenant_id, actor) do
      {:ok, counts} ->
        counts

      {:error, error} ->
        Logger.error("Systems: failed to read the open alerts of #{tenant_id}: #{inspect(error)}")
        %{}
    end
  end

  # The system whose key is the key typed, or whose name is the name typed
  # (case aside): adding it again would only fail on the key or make a twin.
  defp existing_system(systems, params) do
    key = String.trim(params["key"] || "")
    name = params["name"] |> Kernel.||("") |> String.trim() |> String.downcase()

    Enum.find(systems, &(key != "" and &1.key == key)) ||
      Enum.find(systems, &(name != "" and String.downcase(&1.name) == name))
  end

  # The form's endpoints the system does not have yet.
  defp new_hosts(system, text) do
    have = MapSet.new(system.endpoints, & &1.host_pattern)

    text
    |> endpoint_lines()
    |> Enum.map(& &1.host_pattern)
    |> Enum.reject(&MapSet.member?(have, &1))
  end

  defp added_text([host]), do: host
  defp added_text(hosts), do: "#{length(hosts)} endpoints"

  @doc "What the dialog offers for a system that already exists."
  def existing_action(system, form) do
    case new_hosts(system, form.params["endpoints"]) do
      [] -> "Open #{system.name}"
      [_] -> "Add the endpoint to #{system.name}"
      hosts -> "Add the #{length(hosts)} endpoints to #{system.name}"
    end
  end

  defp suggested_key(name) do
    if String.trim(name || "") == "", do: "", else: Systems.suggest_key(name)
  end

  # The view and the filters are in the address.
  defp patch(socket, as, filters) do
    query = Filter.to_query(filters)
    query = if as in ["cards", "map"], do: Map.put(query, "as", as), else: query
    query = Map.merge(query, CollapsedParams.query(socket.assigns, @collapsed))
    push_patch(socket, to: href(socket.assigns.tenant_query, "/systems", query))
  end

  # ── what the template shows ─────────────────────────────────────────

  @doc false
  def cards(entries, overview, open_alerts \\ %{}) do
    Enum.map(entries, fn entry ->
      summary = summary(overview, entry.system.id)
      alerts = Map.get(open_alerts, entry.system.id, 0)
      %{system: entry.system, summary: summary, health: health(summary, alerts)}
    end)
  end

  @doc """
  The table's rows: each entry (`Filter.entries/3`) with its calls per day
  over the window, for the sparkline (none without figures).
  """
  def table_rows(entries, overview) do
    Enum.map(entries, fn entry ->
      series =
        case summary(overview, entry.system.id) do
          nil -> []
          summary -> Enum.map(summary.series, &elem(&1, 1))
        end

      Map.put(entry, :series, series)
    end)
  end

  defp summary({:ok, %{calls: calls}}, id), do: Calls.for_system(calls, id)
  defp summary(_overview, _id), do: nil

  @doc """
  How a system is doing, from its calls and its open alerts: each open
  alert is a thing to look at, and so is a failure rate of at least 5% of
  at least 20 calls. A system with an open alert is never "quiet".
  """
  def health(summary, open_alerts \\ 0) do
    things = open_alerts + if failing?(summary), do: 1, else: 0

    cond do
      things == 1 -> {"warn", "1 thing to look at"}
      things > 1 -> {"warn", "#{things} things to look at"}
      summary == nil -> {"none", "No figures"}
      summary.calls == 0 -> {"none", "No calls in #{@days} days"}
      true -> {"ok", "Working normally"}
    end
  end

  defp failing?(%{calls: calls, failed: failed}) when calls >= 20, do: failed / calls >= 0.05
  defp failing?(_summary), do: false

  @doc false
  def owner_name(system) do
    case Enum.find(system.roles || [], &(&1.part == :decides)) do
      nil -> "No owner yet"
      role -> role.person.name
    end
  end

  @doc false
  def sub_line(system) do
    kind = kind_label(system.kind)
    if system.criticality == :critical, do: kind <> " · critical", else: kind
  end

  @doc false
  def unnamed(systems, dismissed, {:ok, overview}) do
    matcher = Systems.matcher_of(systems)
    ignored = MapSet.new(dismissed, & &1.host)

    overview.rows
    |> Traffic.unassigned(matcher, ignored)
    |> Enum.map(fn row ->
      {calls, _failed} = Calls.host_calls(overview.calls, row.host)
      flows = Map.get(overview.calls.host_flows, row.host, [])

      %{
        host: row.host,
        calls: calls,
        connections: row.connections,
        guess: Guess.for_host(row.host, systems, flows),
        pipeline_names: Enum.map(flows, &Map.get(overview.pipeline_names, &1, "a pipeline"))
      }
    end)
    |> Enum.sort_by(&{-&1.calls, -&1.connections, &1.host})
  end

  def unnamed(_systems, _dismissed, _overview), do: []

  @doc false
  def host_count({:ok, overview}),
    do: overview.rows |> Enum.map(& &1.host) |> Enum.uniq() |> length()

  def host_count(_overview), do: nil

  @doc """
  The box selected on the map, found among the picture's nodes and chips
  (`nil` when nothing is selected or the selection is no longer drawn), with
  `:side` saying where it stands.
  """
  def map_selection(_picture, nil), do: nil

  def map_selection(%{left: left, right: right, flows: flows}, id) do
    Enum.find_value([{:left, left}, {:right, right}, {:flow, flows}], fn {side, items} ->
      case Enum.find(items, &(&1.id == id)) do
        nil -> nil
        item -> Map.put(item, :side, side)
      end
    end)
  end

  @doc """
  The lines of a box's hover after its name, for the selection panel: its
  hosts, a pipeline's signers. The call counts are left out, since the panel
  shows them as figures.
  """
  def selection_lines(%{title: title}) when is_binary(title) do
    title
    |> String.split("\n")
    |> tl()
    |> Enum.reject(&Regex.match?(~r/calls? \/ \d+ d$/, &1))
  end

  def selection_lines(_item), do: []

  @doc false
  def landscape_mermaid(%{left: left, right: right, flows: flows}),
    do: Picture.mermaid(Enum.map(left ++ right, &{&1.id, &1.name}), flows)
end
