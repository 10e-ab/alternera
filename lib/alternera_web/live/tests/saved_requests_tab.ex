defmodule AlterneraWeb.Tests.SavedRequestsTab do
  @moduledoc """
  The Tests page's **Saved requests** tab: the tenant's requests saved in
  Replay (`Alternera.Testing.SavedRequest`), to open there again or delete.

  The rows leave the URL out: it is part of the encrypted content, which may
  hold credentials, and the list never reads that.

  The page offers the tab where the tenant has the Simulator on
  (`Alternera.TenantFeatures`) to the roles that may replay
  (`AlterneraWeb.TestWriteAccess`). Both are asked again on every open and
  delete, since an event can be pushed by hand and either can change while
  the page is open. With the switch turned off under an open tab, the tab
  says so in place of its list.

  The list follows what is saved in Replay (`SavedRequest.subscribe/1`): the
  page passes the message on as a `changed:` update.

  A row opens in Replay: a Workbench tab, or with the Workbench off the
  tab's own dialog.
  """
  use AlterneraWeb, :live_component

  import AlterneraWeb.AlterneraEmptyState, only: [alternera_empty_state: 1]
  import AlterneraWeb.NotificationHelpers

  require Ash.Query
  require Logger

  alias Alternera.Intakes.Submissions
  alias Alternera.TenantFeatures
  alias Alternera.Testing.SavedRequest
  alias AlterneraWeb.Components.ReplayModal
  alias AlterneraWeb.PipelinesLive.ReplayHost
  alias AlterneraWeb.TestWriteAccess
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ReplayItem
  alias Phoenix.LiveView.JS

  @turned_off "The simulator is turned off for this tenant."
  @gone "That saved request is gone."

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
       masking: nil,
       # No row expands: a click opens it in Replay.
       expanded_rows: MapSet.new()
     )
     |> stream(:saved_requests, [])}
  end

  @impl true
  def update(%{changed: tenant_id}, socket) do
    {:ok, if(tenant_id == socket.assigns.tenant_id, do: load(socket), else: socket)}
  end

  def update(assigns, socket) do
    before = {socket.assigns[:tenant_id], socket.assigns[:on?]}
    socket = socket |> assign(assigns) |> follow(elem(before, 0))
    socket = assign(socket, :on?, on?(socket))
    now = {socket.assigns.tenant_id, socket.assigns.on?}

    {:ok, if(now == before, do: socket, else: socket |> assign_masking() |> load())}
  end

  # The page's process subscribes: a component has none.
  defp follow(%{assigns: %{tenant_id: tenant_id}} = socket, before) do
    if connected?(socket) and tenant_id != before do
      if before, do: SavedRequest.unsubscribe(before)
      # A tab left and opened again is a new component in the same process.
      SavedRequest.unsubscribe(tenant_id)
      SavedRequest.subscribe(tenant_id)
    end

    socket
  end

  # What the tab's own Replay dialog masks with; the Workbench reads its own.
  defp assign_masking(socket) do
    %{current_user: user, tenant_id: tenant_id, on?: on?} = socket.assigns

    if on? and not Workbench.enabled?(),
      do: assign(socket, :masking, ReplayHost.attrs(%{}, user, tenant_id)),
      else: assign(socket, :masking, nil)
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

  def handle_event("open_saved_request", %{"id" => id}, socket) do
    with :ok <- may_replay(socket, "open"),
         {:ok, saved} <- fetch(socket, id) do
      {:noreply, open(socket, saved.id)}
    else
      {:error, message} -> {:noreply, refuse(socket, message)}
    end
  end

  def handle_event("delete_saved_request", %{"id" => id}, socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    with :ok <- may_replay(socket, "delete"),
         {:ok, saved} <- fetch(socket, id),
         :ok <- destroy(saved, user, tenant_id) do
      {:noreply, socket |> notify_success("Saved request deleted") |> load()}
    else
      {:error, message} -> {:noreply, refuse(socket, message)}
    end
  end

  defp destroy(saved, user, tenant_id) do
    case SavedRequest.destroy(saved, actor: user, tenant: tenant_id) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Failed to delete saved request #{saved.id}: #{inspect(error)}")
        {:error, "The saved request could not be deleted."}
    end
  end

  defp open(socket, id) do
    if Workbench.enabled?() do
      Workbench.open_or_queue(socket, ReplayItem.key_for(%{saved: id}))
    else
      %{current_user: user, tenant_id: tenant_id} = socket.assigns

      send_update(ReplayModal,
        id: "saved-requests-replay-modal",
        open_saved: id,
        current_user: user,
        tenant_id: tenant_id
      )

      socket
    end
  end

  # The list is read again: what was refused may no longer be what it shows.
  defp refuse(socket, message), do: socket |> notify_error(message) |> load()

  defp on?(socket), do: TenantFeatures.on?(socket.assigns.tenant_id, :simulator)

  defp may_replay(socket, what) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    if on?(socket) do
      case TestWriteAccess.check(user, tenant_id) do
        :granted ->
          :ok

        access ->
          TestWriteAccess.log_refusal("SavedRequestsTab #{what}", user, tenant_id, access)
          {:error, TestWriteAccess.refusal_message(access, "#{what} a saved request")}
      end
    else
      Logger.warning(
        "SavedRequestsTab #{what} refused in tenant #{inspect(tenant_id)}: the simulator is off"
      )

      {:error, @turned_off}
    end
  end

  # Without its content, as the list reads it.
  defp fetch(socket, id) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %SavedRequest{} = saved} <-
           SavedRequest
           |> Ash.Query.for_read(:list, %{}, actor: user, tenant: tenant_id)
           |> Ash.Query.filter(id == ^id)
           |> Ash.read_one() do
      {:ok, saved}
    else
      {:error, error} ->
        Logger.error("Failed to read a saved request of tenant #{tenant_id}: #{inspect(error)}")
        {:error, "The saved request could not be read."}

      _none ->
        Logger.warning("Saved request #{inspect(id)} is not in tenant #{tenant_id}")
        {:error, @gone}
    end
  end

  defp load(%{assigns: %{on?: false}} = socket), do: put_rows(socket, [])

  defp load(socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case SavedRequest.list(actor: user, tenant: tenant_id, load: [:created_by]) do
      {:ok, saved} ->
        socket |> assign(:load_error, nil) |> put_rows(saved)

      {:error, error} ->
        Logger.error("Failed to list saved requests of tenant #{tenant_id}: #{inspect(error)}")

        socket
        |> assign(:load_error, "The saved requests could not be read.")
        |> put_rows([])
    end
  end

  defp put_rows(socket, saved) do
    %{current_user: user, tenant_id: tenant_id, find: find} = socket.assigns

    # The policy asks for a role in the tenant, so one row answers for all.
    can_delete? =
      saved != [] and Ash.can?({hd(saved), :destroy}, user, tenant: tenant_id)

    rows = saved |> Enum.map(&row(&1, can_delete?)) |> Enum.filter(&found?(&1, find))

    socket
    |> assign(total: length(saved), shown: length(rows))
    |> stream(:saved_requests, rows, reset: true)
  end

  defp row(saved, can_delete?) do
    %{
      id: saved.id,
      name: saved.name,
      method: saved.method,
      sent_as: sent_as(saved),
      way: way(saved.send_mode),
      saved_by: Submissions.user_name(saved.created_by),
      updated_at: saved.updated_at,
      can_delete?: can_delete?
    }
  end

  defp sent_as(%{mode: :as_recorded}), do: "As recorded"
  defp sent_as(%{pipeline_id: nil}), do: "Prepared by a pipeline, none chosen"
  defp sent_as(%{pipeline: %{name: name}}), do: "Prepared by #{name}"
  defp sent_as(_unreadable_pipeline), do: "Prepared by a pipeline"

  defp way(:proxy), do: "Through the proxy"
  defp way(:direct), do: "Direct to upstream"

  defp found?(row, find) do
    case find |> String.trim() |> String.downcase() do
      "" -> true
      find -> String.contains?(String.downcase("#{row.name}\n#{row.sent_as}"), find)
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="saved-requests-tab">
      <div class="flex justify-end">
        <.help_link topic={:tests_saved_requests} />
      </div>
      <.callout :if={!@on?} id="saved-requests-turned-off" kind={:info}>
        The simulator is turned off for this tenant. Its saved requests are kept.
      </.callout>
      <div :if={@on?}>
        <.alternera_filter_panel
          id="saved-requests-filter-form"
          collapsed={@filters_collapsed}
          active_filter_count={if(String.trim(@find) == "", do: 0, else: 1)}
          displayed_count={@shown}
          total_count={@total}
          item_type="saved requests"
          filter_description="Filter saved requests by name and pipeline"
          toggle_event="toggle_filters"
          clear_event="clear_filters"
          filter_event="filter_change"
          refresh_event="refresh"
          target={@myself}
        >
          <:action>
            <.refresh_button id="saved-requests-refresh" phx-click="refresh" phx-target={@myself} />
          </:action>
          <.alternera_filter_text_input
            id="saved-requests-find"
            label="Search"
            name="find"
            value={@find}
            placeholder="Search by name or pipeline"
            phx-debounce="150"
          />
        </.alternera_filter_panel>

        <.callout :if={@load_error} id="saved-requests-error" kind={:error} class="mb-4">
          {@load_error}
        </.callout>

        <div :if={@total == 0 and !@load_error} id="saved-requests-empty">
          <.alternera_empty_state
            variant="card"
            icon="hero-bookmark"
            message="No saved requests"
            description="Open a recorded request in Replay and choose Save request to send it again later."
          />
        </div>

        <div :if={@total > 0} data-palette-section="Saved requests">
          <%!-- A row click opens the request in Replay, so no chevron
               promises it expands. --%>
          <.alternera_expandable_table
            id="saved-requests-table"
            rows={@streams.saved_requests}
            row_id={& &1.id}
            row_label={& &1.name}
            empty_message="No saved requests match the filter"
            timezone={@timezone}
            expanded_ids={@expanded_rows}
            expand_event="open_saved_request"
            expand_target={@myself}
            chevron={false}
          >
            <:col :let={row} label="Name">
              <div class="truncate font-medium" title={row.name}>{row.name}</div>
            </:col>
            <:col :let={row} label="Method" class="w-24 font-mono text-xs">{row.method}</:col>
            <:col :let={row} label="Sent as">
              <div id={"saved-request-sent-as-#{row.id}"} class="truncate" title={row.sent_as}>
                {row.sent_as}
              </div>
            </:col>
            <:col :let={row} label="Way" class="hidden md:block w-40">
              <span id={"saved-request-way-#{row.id}"}>{row.way}</span>
            </:col>
            <:col :let={row} label="Saved by" class="hidden xl:block w-44">
              <div class="truncate" title={row.saved_by}>{row.saved_by}</div>
            </:col>
            <:col label="Updated" class="w-56" type="datetime" field={:updated_at}></:col>
            <:row_action :let={row}>
              <%!-- An empty phx-click: the closest binding to a click on the
                   menu, so the row's own click never sees it. --%>
              <span data-no-expand phx-click={%JS{}}>
                <.row_menu row={row} myself={@myself} />
              </span>
            </:row_action>
            <:expanded></:expanded>
          </.alternera_expandable_table>
        </div>

        <%!-- Replay's dialog, the tab's while the Workbench is off. --%>
        <.live_component
          :if={@masking}
          module={ReplayModal}
          id="saved-requests-replay-modal"
          current_user={@current_user}
          tenant_id={@tenant_id}
          tenant_admin={@masking.tenant_admin}
          masking_enabled={@masking.masking_enabled}
          masking_permitted={@masking.masking_permitted}
          mask_headers={@masking.mask_headers}
          mask_query_params={@masking.mask_query_params}
        />
      </div>
    </div>
    """
  end

  attr :row, :map, required: true
  attr :myself, :any, required: true

  defp row_menu(assigns) do
    ~H"""
    <.actions_menu
      id={"saved-request-menu-#{@row.id}"}
      palette_scope={@row.name}
      fixed
      trigger_class="alternera-icon-btn p-1"
    >
      <:trigger>
        <%!-- Written out rather than <.icon>: a stream row re-sends a dynamic class. --%>
        <span class="hero-ellipsis-vertical w-4 h-4" aria-hidden="true" />
        <span class="sr-only">Actions for {@row.name}</span>
      </:trigger>
      <:group>
        <button
          type="button"
          id={"saved-request-open-#{@row.id}"}
          phx-click="open_saved_request"
          phx-value-id={@row.id}
          phx-target={@myself}
          class="alternera-menu-item"
        >
          <span
            class="hero-arrow-path-rounded-square w-4 h-4 mr-2 text-blue-600 dark:text-blue-400"
            aria-hidden="true"
          />
          <span>Open in Replay</span>
        </button>
      </:group>
      <:group :if={@row.can_delete?}>
        <button
          type="button"
          id={"saved-request-delete-#{@row.id}"}
          phx-click="delete_saved_request"
          phx-value-id={@row.id}
          phx-target={@myself}
          data-confirm={"Delete the saved request #{@row.name}? The credentials it holds are deleted with it. This cannot be undone."}
          class="alternera-menu-item alternera-menu-item-danger"
        >
          <span class="hero-trash w-4 h-4 mr-2" aria-hidden="true" /> <span>Delete</span>
        </button>
      </:group>
    </.actions_menu>
    """
  end
end
