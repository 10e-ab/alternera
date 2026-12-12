defmodule AlterneraWeb.SystemsLive do
  @moduledoc """
  The Systems page (spec 070), `/systems`: the external systems the
  tenant's integrations connect (`Landscape.ExternalSystem`), each with its
  endpoints and its traffic over a window, and the hosts traffic reached
  that no system claims.

    * **Systems**: name, key, kind, lifecycle, criticality, endpoints, and
      the hosts, connections and bytes of the window per system
      (`Landscape.Traffic.by_system/2`).
    * **Unassigned hosts**: `Traffic.unassigned/3`, the hosts no endpoint
      claims and nobody dismissed. A tenant admin ticks hosts and creates a
      system from them, adds them to a system (`Systems.add_hosts/3`, all
      or none) or dismisses them (`Systems.dismiss/3`).
    * **Dismissed hosts**: every dismissed host, with its traffic of the
      window when it had any, and Restore (`Systems.restore/3`).

  The window (24 hours, 7 days, 30 days) is `?days=` in the URL. The
  traffic is read with `start_async/3`, so the page renders at once; a
  failed read is logged and shown as such, with no figures (see
  `SystemsLive.Components`). A write rereads the systems and the dismissed
  hosts and re-derives the views from the traffic already read: what a
  host's traffic was does not change, only whose it is.

  Every read and write runs through `Landscape.Systems` as the signed-in
  user, so the resources' policies decide (tenant admins write, every
  member reads). The page shows the write controls only to a tenant admin
  or super admin (`Components.can_admin?/3`), and each write event checks
  that again.

  A system's own page is `SystemsLive.Show`.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.AlterneraEmptyState, only: [alternera_empty_state: 1]
  import AlterneraWeb.SystemsLive.Components

  alias Alternera.ErrorMessage
  alias Alternera.Landscape.Systems
  alias Alternera.Landscape.Traffic

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @write_events ~w(new_system save_system open_add_to_system add_to_system dismiss restore)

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
     |> assign(:can_admin, can_admin?(user, tenant_id, socket.assigns[:mount_memberships]))
     |> assign(:days, nil)
     |> assign(:traffic, :loading)
     |> assign(:systems, [])
     |> assign(:dismissed_hosts, [])
     |> assign(:list_error, nil)
     |> assign(:system_stats, %{})
     |> assign(:unassigned, [])
     |> assign(:dismissed_traffic, %{})
     |> assign(:selected, MapSet.new())
     |> assign(:dismissed_open, false)
     |> assign(:modal, nil)
     |> assign(:system_form, new_system_form())
     |> assign(:key_edited, false)
     |> assign(:form_error, nil)
     |> assign(:add_form, to_form(%{"system_id" => ""}, as: :add))
     |> load_registry()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    days = parse_days(params)

    if days == socket.assigns.days do
      {:noreply, socket}
    else
      {:noreply, socket |> assign(:days, days) |> read_traffic()}
    end
  end

  # The traffic of the window, off the LiveView process (only once
  # connected: `start_async/3` runs nothing on the static render).
  defp read_traffic(socket) do
    tenant_id = socket.assigns.tenant_id
    {from, to} = window(socket.assigns.days)

    socket = assign(socket, :traffic, :loading) |> derive()

    if tenant_id,
      do: start_async(socket, :traffic, fn -> Traffic.read(tenant_id, from, to) end),
      else: socket
  end

  @impl true
  def handle_async(:traffic, {:ok, {:ok, rows}}, socket),
    do: {:noreply, socket |> assign(:traffic, {:ok, rows}) |> derive()}

  def handle_async(:traffic, {:ok, {:error, error}}, socket) do
    Logger.error(
      "Systems: failed to read the traffic of tenant #{socket.assigns.tenant_id}: " <>
        inspect(error)
    )

    {:noreply, socket |> assign(:traffic, :failed) |> derive()}
  end

  def handle_async(:traffic, {:exit, reason}, socket) do
    Logger.error(
      "Systems: the traffic read of tenant #{socket.assigns.tenant_id} exited: " <>
        inspect(reason)
    )

    {:noreply, socket |> assign(:traffic, :failed) |> derive()}
  end

  # ── events ──────────────────────────────────────────────────────────

  @impl true
  def handle_event("window", %{"days" => days}, socket) do
    query = Map.put(socket.assigns.tenant_query, "days", days)
    {:noreply, push_patch(socket, to: href(query, "/systems"))}
  end

  def handle_event("toggle_dismissed", _params, socket),
    do: {:noreply, update(socket, :dismissed_open, &(!&1))}

  def handle_event("toggle_host", %{"host" => host}, socket) do
    selected = socket.assigns.selected

    selected =
      if MapSet.member?(selected, host),
        do: MapSet.delete(selected, host),
        else: MapSet.put(selected, host)

    {:noreply, assign(socket, :selected, selected)}
  end

  def handle_event("toggle_all_hosts", _params, socket) do
    hosts = MapSet.new(socket.assigns.unassigned, & &1.host)

    selected =
      if hosts != MapSet.new() and MapSet.subset?(hosts, socket.assigns.selected),
        do: MapSet.new(),
        else: hosts

    {:noreply, assign(socket, :selected, selected)}
  end

  def handle_event("close_modal", _params, socket),
    do: {:noreply, assign(socket, modal: nil, form_error: nil)}

  def handle_event(event, params, socket) when event in @write_events do
    if socket.assigns.can_admin do
      write_event(event, params, socket)
    else
      Logger.error(
        "Systems: #{event} refused for user #{socket.assigns.current_user.id}: not a tenant admin"
      )

      {:noreply, put_flash(socket, :error, "Only a tenant admin can change systems.")}
    end
  end

  def handle_event("change_system", %{"system" => params} = all, socket) do
    key_edited = socket.assigns.key_edited or all["_target"] == ["system", "key"]

    params =
      if key_edited,
        do: params,
        else: Map.put(params, "key", suggested_key(params["name"]))

    {:noreply, assign(socket, system_form: to_form(params, as: :system), key_edited: key_edited)}
  end

  defp write_event("new_system", params, socket) do
    hosts =
      if params["from"] == "selection",
        do: selected_hosts(socket),
        else: []

    {:noreply,
     assign(socket,
       modal: :new_system,
       system_form: new_system_form(hosts),
       key_edited: false,
       form_error: nil
     )}
  end

  defp write_event("save_system", %{"system" => params}, socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns
    attrs = system_attrs(params)

    case Systems.create(tenant_id, actor, attrs, endpoint_lines(params["endpoints"])) do
      {:ok, system} ->
        {:noreply,
         socket
         |> assign(modal: nil, form_error: nil, selected: MapSet.new())
         |> put_flash(:info, "System #{system.name} created.")
         |> load_registry()
         |> derive()}

      {:error, error} ->
        Logger.error("Systems: failed to create a system in #{tenant_id}: #{inspect(error)}")

        {:noreply,
         assign(socket,
           form_error: ErrorMessage.human(error),
           system_form: to_form(params, as: :system)
         )}
    end
  end

  defp write_event("open_add_to_system", _params, socket) do
    {:noreply,
     assign(socket,
       modal: :add_to_system,
       add_form: to_form(%{"system_id" => ""}, as: :add),
       form_error: nil
     )}
  end

  defp write_event("add_to_system", %{"add" => %{"system_id" => id}}, socket) do
    hosts = selected_hosts(socket)

    case Enum.find(socket.assigns.systems, &(&1.id == id)) do
      nil ->
        Logger.error("Systems: add_to_system named no system of the list: #{inspect(id)}")
        {:noreply, assign(socket, :form_error, "Choose a system.")}

      system ->
        case Systems.add_hosts(system, socket.assigns.current_user, hosts) do
          {:ok, endpoints} ->
            {:noreply,
             socket
             |> assign(modal: nil, form_error: nil, selected: MapSet.new())
             |> put_flash(:info, "Added #{plural(length(endpoints), "host")} to #{system.name}.")
             |> load_registry()
             |> derive()}

          {:error, error} ->
            Logger.error(
              "Systems: failed to add #{inspect(hosts)} to system #{system.id}: #{inspect(error)}"
            )

            {:noreply, assign(socket, :form_error, ErrorMessage.human(error))}
        end
    end
  end

  defp write_event("dismiss", _params, socket) do
    hosts = selected_hosts(socket)
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    case Systems.dismiss(tenant_id, actor, hosts) do
      {:ok, count} ->
        {:noreply,
         socket
         |> assign(:selected, MapSet.new())
         |> put_flash(:info, "Dismissed #{plural(count, "host")}.")
         |> load_registry()
         |> derive()}

      {:error, error} ->
        Logger.error(
          "Systems: failed to dismiss #{inspect(hosts)} in #{tenant_id}: #{inspect(error)}"
        )

        {:noreply, put_flash(socket, :error, "Could not dismiss: " <> ErrorMessage.human(error))}
    end
  end

  defp write_event("restore", %{"host" => host}, socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    case Systems.restore(tenant_id, actor, [host]) do
      {:ok, _count} ->
        {:noreply,
         socket
         |> put_flash(:info, "#{host} is back among the unassigned hosts.")
         |> load_registry()
         |> derive()}

      {:error, error} ->
        Logger.error("Systems: failed to restore #{host} in #{tenant_id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Could not restore: " <> ErrorMessage.human(error))}
    end
  end

  # ── data ────────────────────────────────────────────────────────────

  defp load_registry(%{assigns: %{tenant_id: nil}} = socket),
    do: assign(socket, :list_error, "Choose a tenant to see its systems.")

  defp load_registry(socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    with {:ok, systems} <- Systems.list(tenant_id, actor),
         {:ok, dismissed} <- Systems.dismissed_hosts(tenant_id, actor) do
      assign(socket, systems: systems, dismissed_hosts: dismissed, list_error: nil)
    else
      {:error, error} ->
        Logger.error("Systems: failed to read the systems of #{tenant_id}: #{inspect(error)}")

        assign(socket,
          systems: [],
          dismissed_hosts: [],
          list_error: "The systems could not be read: " <> ErrorMessage.human(error)
        )
    end
  end

  # The views of the traffic: per system, unassigned, dismissed. Hosts
  # selected that left the unassigned list leave the selection.
  defp derive(socket) do
    case socket.assigns.traffic do
      {:ok, rows} ->
        matcher = Systems.matcher_of(socket.assigns.systems)
        dismissed = MapSet.new(socket.assigns.dismissed_hosts, & &1.host)
        by_system = Traffic.by_system(rows, matcher)
        unassigned = Traffic.unassigned(rows, matcher, dismissed)
        hosts = MapSet.new(unassigned, & &1.host)

        assign(socket,
          system_stats: Map.new(by_system, fn {id, hosts} -> {id, Traffic.totals(hosts)} end),
          unassigned: unassigned,
          dismissed_traffic: Map.new(Traffic.dismissed(rows, matcher, dismissed), &{&1.host, &1}),
          selected: MapSet.intersection(socket.assigns.selected, hosts)
        )

      _loading_or_failed ->
        assign(socket,
          system_stats: %{},
          unassigned: [],
          dismissed_traffic: %{},
          selected: MapSet.new()
        )
    end
  end

  defp selected_hosts(socket),
    do: selected_hosts(socket.assigns.unassigned, socket.assigns.selected)

  @doc false
  # The selected hosts in the order of the list, busiest first.
  def selected_hosts(unassigned, selected),
    do: for(row <- unassigned, MapSet.member?(selected, row.host), do: row.host)

  defp suggested_key(name) do
    if String.trim(name || "") == "", do: "", else: Systems.suggest_key(name)
  end

  defp plural(1, noun), do: "1 #{noun}"
  defp plural(count, noun), do: "#{count} #{noun}s"

  @doc false
  # The figures of a system for the window: totals, or nil when there is
  # no traffic to show (loading or failed).
  def stats({:ok, _rows}, stats, system_id),
    do: Map.get(stats, system_id, %{hosts: 0, connections: 0, bytes_total: 0})

  def stats(_loading_or_failed, _stats, _system_id), do: nil

  @doc false
  def endpoint_patterns(system),
    do: system.endpoints |> Enum.map(& &1.host_pattern) |> Enum.uniq()
end
