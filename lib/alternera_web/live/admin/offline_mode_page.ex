defmodule AlterneraWeb.Admin.OfflineModePage do
  @moduledoc """
  Admin → Offline mode: the installation's Database offline mode
  (`Alternera.DatabaseOfflineMode`), the room its recording spool may take on
  each node, and what each node says of its database and its spool now.

  The form is read from the database on mount
  (`SystemSettings.read_database_offline_mode/0`) and saved with
  `SystemSettings.put_database_offline_mode/1`. The size is typed in GB and
  stored in bytes; a size nobody touched is saved as it was stored, not as its
  rounded text. With the public key in use (`DatabaseOfflineMode.public_key?/0`)
  the switch is disabled and reads off, as a stored switch then counts as off,
  and a save stores it as off.

  The state (`DatabaseHealth.Nodes.all/0`) asks the other nodes, so it is
  read in a task, every three seconds while the page is mounted and the
  browser tab is in view. This node's own is there from the first
  render. It is drawn by `node_states/1`.

  **Planned maintenance** declares the database offline
  (`DatabaseHealth.Declaration`), after a question that lists the persistent
  stores that stop or can only be read (`Components.StoresInOutage`), and
  ends that, which needs no database. Who
  does it is looked up again first (`SuperAdminNow`). The settings are the
  database's: while it is away the form shows what this node holds and a save
  is refused.

  The page edits in place like its neighbours: `AdminLive` is told the count
  of unsaved changes (`{:admin_page_dirty, count}`), and every message is a
  `notify_*` toast, since a component's own flash is dropped.
  `AdminLive.mount/3` is the authorization boundary.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.NotificationHelpers
  import AlterneraWeb.Components.EnabledSwitch, only: [enabled_switch: 1]
  import AlterneraWeb.Components.SettingRow, only: [setting_row: 1, settings_section: 1]
  import AlterneraWeb.Components.SaveBar, only: [save_bar: 1]

  require Logger

  alias Alternera.DatabaseOfflineMode
  alias Alternera.ErrorMessage
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Declaration
  alias Alternera.Proxy.DatabaseHealth.Nodes
  alias Alternera.Proxy.SignInCopy
  alias Alternera.StorageLimits
  alias Alternera.SystemSettings
  alias AlterneraWeb.Components.DatabaseBanner
  alias AlterneraWeb.Components.StoresInOutage
  alias AlterneraWeb.Components.TrustedRoots
  alias AlterneraWeb.OfflineGuard
  alias AlterneraWeb.SuperAdminNow

  @refresh_ms 3_000
  @gb 1_073_741_824

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:refreshing?, false)
     |> assign(:asked, nil)
     |> assign(:reported_dirty, 0)}
  end

  @impl true
  def update(%{refresh_status: true}, socket) do
    {:ok, socket |> assign(:refreshing?, false) |> refresh_status()}
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> assign(:leave_to, assigns[:leave_to])
      |> assign(:timezone, assigns[:timezone] || "Etc/UTC")
      |> assign(:tab_hidden, assigns[:tab_hidden] || false)
      |> assign_health()

    socket =
      if socket.assigns.initialized do
        socket
      else
        socket
        |> assign(:initialized, true)
        |> assign(:nodes, [Nodes.local()])
        |> load()
      end

    {:ok, refresh_status(socket)}
  end

  # One round at a time: `refreshing?` is set from the question until the next
  # round begins. A hidden browser tab ends the rounds; `update/2` begins them
  # again when it is shown.
  defp refresh_status(%{assigns: %{refreshing?: true}} = socket), do: socket

  defp refresh_status(socket) do
    if connected?(socket) and not socket.assigns.tab_hidden do
      socket
      |> assign(:refreshing?, true)
      |> start_async(:status, fn -> Nodes.all() end)
    else
      socket
    end
  end

  @impl true
  def handle_async(:status, result, socket) do
    # To this component's own cid, so nothing comes for a page that was left.
    send_update_after(socket.assigns.myself, %{refresh_status: true}, @refresh_ms)

    case result do
      {:ok, nodes} ->
        {:noreply, socket |> assign(:nodes, nodes) |> assign_health()}

      {:exit, reason} ->
        Logger.error(
          "[Admin.OfflineModePage] the nodes' state could not be read: #{inspect(reason)}"
        )

        {:noreply, socket}
    end
  end

  @impl true
  # Checks the size as typed; stores nothing.
  def handle_event("validate", %{"offline_mode" => params}, socket) do
    {:noreply, socket |> assign_form(params) |> report_dirty()}
  end

  def handle_event("save", %{"offline_mode" => params}, socket) do
    socket = assign_form(socket, params)

    case socket.assigns.size do
      {:ok, bytes} ->
        save(socket, %{enabled: socket.assigns.enabled?, spool_max_bytes: bytes})

      {:error, message} ->
        Logger.warning(
          "[Admin.OfflineModePage] rejected for #{socket.assigns.current_user.id}: " <>
            "#{inspect(params["spool_max_gb"])}: #{message}"
        )

        {:noreply,
         socket
         |> report_dirty()
         |> notify_error("Offline mode was not saved — check the size")}
    end
  end

  # The question before it: what it does to the persistent stores.
  def handle_event("ask_declare", _params, socket),
    do: {:noreply, assign(socket, :asked, StoresInOutage.rows())}

  def handle_event("cancel_declare", _params, socket),
    do: {:noreply, assign(socket, :asked, nil)}

  def handle_event("declare", _params, socket) do
    socket = assign(socket, :asked, nil)

    with {:ok, user} <- SuperAdminNow.fetch(socket.assigns.current_user),
         :ok <- Declaration.declare(by_name(user)) do
      {:noreply, socket |> assign_health() |> notify_success("The database is declared offline")}
    else
      :error ->
        {:noreply, notify_error(socket, "Only an administrator of the installation can do this")}

      {:error, :mode_off} ->
        Logger.warning("[Admin.OfflineModePage] not declared offline: the mode is off")

        {:noreply,
         socket |> assign_health() |> notify_error("Turn on Database offline mode first")}
    end
  end

  def handle_event("withdraw", _params, socket) do
    case SuperAdminNow.fetch(socket.assigns.current_user) do
      {:ok, user} ->
        :ok = Declaration.withdraw(by_name(user))

        {:noreply,
         socket |> assign_health() |> notify_success("Alternera uses the database again")}

      :error ->
        {:noreply, notify_error(socket, "Only an administrator of the installation can do this")}
    end
  end

  def handle_event("discard", _params, socket) do
    {:noreply, socket |> assign_saved(socket.assigns.saved) |> report_dirty()}
  end

  defp by_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp by_name(%{email: email}), do: to_string(email)

  defp assign_health(socket), do: assign(socket, :health, DatabaseHealth.status())

  defp save(socket, settings) do
    if SignInCopy.away?() do
      Logger.warning("[Admin.OfflineModePage] not saved: the database is away")
      {:noreply, socket |> report_dirty() |> notify_error(OfflineGuard.nothing_changed())}
    else
      store(socket, settings)
    end
  end

  defp store(socket, settings) do
    user_id = socket.assigns.current_user.id

    case SystemSettings.put_database_offline_mode(settings) do
      {:ok, saved} ->
        Logger.info("[Admin.OfflineModePage] saved by #{user_id}: #{inspect(saved)}")

        {:noreply,
         socket
         |> assign(:read_error?, false)
         |> assign_saved(saved)
         |> report_dirty()
         |> notify_success("Saved; applies now on every node")}

      {:error, :public_key} ->
        Logger.warning(
          "[Admin.OfflineModePage] not turned on for #{user_id}: the encryption key is not " <>
            "the installation's own"
        )

        {:noreply,
         socket
         |> assign(:public_key?, true)
         |> assign_saved(socket.assigns.saved)
         |> report_dirty()
         |> notify_error("Offline mode was not turned on: set CLOAK_KEY first")}

      {:error, error} ->
        Logger.error("[Admin.OfflineModePage] not saved for #{user_id}: #{inspect(error)}")

        {:noreply,
         socket
         |> report_dirty()
         |> notify_error("Offline mode was not saved: " <> ErrorMessage.human(error))}
    end
  end

  # Read from the database, not the snapshot, so that the form shows what is
  # stored. When the read fails (`read_database_offline_mode/0` logs it) the
  # form shows the snapshot and the page says so. While the database is away it
  # shows the snapshot too, which the banner explains.
  defp load(socket) do
    {saved, read_error?} =
      if SignInCopy.away?(),
        do: {DatabaseOfflineMode.settings(), false},
        else: read_saved()

    socket
    |> assign(:public_key?, DatabaseOfflineMode.public_key?())
    |> assign(:read_error?, read_error?)
    |> assign_saved(saved)
  end

  defp read_saved do
    case SystemSettings.read_database_offline_mode() do
      {:ok, settings} ->
        {settings, false}

      :error ->
        Logger.error(
          "[Admin.OfflineModePage] the saved setting could not be read; showing this " <>
            "node's snapshot"
        )

        {DatabaseOfflineMode.settings(), true}
    end
  end

  defp assign_saved(socket, saved) do
    socket
    |> assign(:saved, saved)
    |> assign_form(%{
      "enabled" => to_string(saved.enabled),
      "spool_max_gb" => gigabytes(saved.spool_max_bytes)
    })
  end

  defp assign_form(socket, params) do
    %{saved: saved, public_key?: public_key?} = socket.assigns
    text = params["spool_max_gb"] || gigabytes(saved.spool_max_bytes)
    size = parse_size(text, saved.spool_max_bytes)
    # A disabled switch posts nothing.
    enabled? = not public_key? and params["enabled"] == "true"
    saved_enabled? = not public_key? and saved.enabled

    changed =
      if(enabled? == saved_enabled?, do: [], else: ["enabled"]) ++
        if(size == {:ok, saved.spool_max_bytes}, do: [], else: ["spool_max_gb"])

    socket
    |> assign(:form, to_form(%{"spool_max_gb" => text}, as: :offline_mode))
    |> assign(:enabled?, enabled?)
    |> assign(:size, size)
    |> assign(:changed, changed)
  end

  defp parse_size(text, saved_bytes) do
    text = String.trim(text)

    cond do
      # The text of the stored size is rounded.
      text == gigabytes(saved_bytes) ->
        {:ok, saved_bytes}

      # At most seven digits, so the bytes fit the column.
      not Regex.match?(~r/\A\d{1,7}([.,]\d{1,6})?\z/, text) ->
        {:error, "must be a number of GB, such as 10 or 0.5"}

      true ->
        {number, ""} = text |> String.replace(",", ".") |> Float.parse()
        bytes = round(number * @gb)

        if bytes >= DatabaseOfflineMode.min_spool_bytes(),
          do: {:ok, bytes},
          else: {:error, "must be at least #{least_size()}"}
    end
  end

  defp gigabytes(bytes) do
    (bytes / @gb)
    |> :erlang.float_to_binary(decimals: 3)
    |> String.trim_trailing("0")
    |> String.trim_trailing(".")
  end

  defp least_size, do: StorageLimits.said(DatabaseOfflineMode.min_spool_bytes())

  # `AdminLive` asks before leaving while this is above zero.
  defp report_dirty(socket) do
    count = length(socket.assigns.changed)

    if count != socket.assigns.reported_dirty do
      send(self(), {:admin_page_dirty, count})
      assign(socket, :reported_dirty, count)
    else
      socket
    end
  end

  defp answers_words(:no, _user), do: "The database does not answer."
  defp answers_words(:all_along, _user), do: "The database answers."

  defp answers_words({:since, at}, user),
    do: "The database answers again since #{DatabaseBanner.clock(at, user)}."

  # -- the nodes' state --------------------------------------------------------

  attr :nodes, :list, required: true, doc: "what `DatabaseHealth.Nodes.all/0` answers"
  attr :timezone, :string, default: "Etc/UTC"

  @doc """
  What each node says: its database, its spool, the replay, and the file it can
  start from without the database (`Alternera.Proxy.NodeSnapshot`). A node where
  the mode is off says so, and its spool only while something is on disk.
  """
  def node_states(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <table id="offline-mode-nodes" class="alternera-table alternera-table-compact text-sm">
        <thead>
          <tr>
            <th>Node</th>
            <th>Database</th>
            <th>Recordings on disk</th>
            <th>Storing them</th>
            <th>File to start from</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={state <- @nodes} class="align-top" data-node={node_name(state)}>
            <td class="font-mono">{node_name(state)}</td>
            <%= case state do %>
              <% {_node, :no_answer} -> %>
                <td colspan="4" data-no-answer>This node did not answer.</td>
              <% %{database: database, spool: spool, replay: replay} -> %>
                <td data-database={if database.active, do: database.state, else: "off"}>
                  <%= if database.active do %>
                    <.alternera_badge color={database_colour(database.state)} variant="pill">
                      {database_word(database.state)}
                    </.alternera_badge>
                    <div
                      :if={database.state != :online}
                      class="mt-1 text-xs text-gray-600 dark:text-gray-300"
                    >
                      <span :if={database.since} class="whitespace-nowrap">
                        Since {TrustedRoots.format_time(database.since, @timezone)}
                      </span>
                      <div :if={database.reason} class="break-words">{database.reason}</div>
                    </div>
                  <% else %>
                    <span class="text-gray-600 dark:text-gray-300">
                      Not checked: offline mode is off
                    </span>
                  <% end %>
                </td>
                <%= if database.active or spool.bytes > 0 do %>
                  <td data-spool>
                    <div>{spool_used(spool)}</div>
                    <div class="text-xs text-gray-600 dark:text-gray-300">
                      {rows_waiting(spool.rows)}
                    </div>
                    <div
                      :if={database.active and spool.blocked}
                      data-blocked={spool.blocked}
                      class="mt-1 flex items-start gap-1 text-xs font-medium text-orange-700 dark:text-orange-300"
                    >
                      <.icon name="hero-exclamation-triangle" class="h-4 w-4 flex-shrink-0" />
                      <span>{blocked_words(spool.blocked)}</span>
                    </div>
                  </td>
                  <td data-replay>
                    <div>{replay_words(replay.state, spool.rows)}</div>
                    <div
                      :if={counts_words(replay) != ""}
                      class="text-xs text-gray-600 dark:text-gray-300"
                    >
                      {counts_words(replay)}
                    </div>
                  </td>
                <% else %>
                  <td>—</td>
                  <td>—</td>
                <% end %>
                <td data-start-file>
                  <.start_file start={state[:start]} database={database} timezone={@timezone} />
                </td>
            <% end %>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :start, :map, default: nil, doc: "nil from a node of a version that has no such file"
  attr :database, :map, required: true
  attr :timezone, :string, required: true

  defp start_file(%{start: start, database: %{active: active}} = assigns)
       when start == nil or not active,
       do: ~H"—"

  defp start_file(assigns) do
    ~H"""
    <%= if @start.saved_at do %>
      <div class="whitespace-nowrap">
        As of {TrustedRoots.format_time(@start.saved_at, @timezone)}
      </div>
      <div class="text-xs text-gray-600 dark:text-gray-300">
        {StorageLimits.said(@start.bytes)}, encrypted
      </div>
    <% else %>
      <div>None yet</div>
      <div class="text-xs text-gray-600 dark:text-gray-300">
        It is written when everything has been read.
      </div>
    <% end %>
    <div
      :if={@database.state != :online and match?({:snapshot, _at}, @start.source)}
      data-started-from-file
      class="mt-1 flex items-start gap-1 text-xs font-medium text-orange-700 dark:text-orange-300"
    >
      <.icon name="hero-exclamation-triangle" class="h-4 w-4 flex-shrink-0" />
      <span>
        Started without the database, from its file as of {TrustedRoots.format_time(
          elem(@start.source, 1),
          @timezone
        )}
      </span>
    </div>
    """
  end

  defp node_name({node, :no_answer}), do: to_string(node)
  defp node_name(%{node: node}), do: to_string(node)

  # Sky, orange and fuchsia stay apart with red-green colour blindness, and
  # the word says it anyway.
  defp database_colour(:online), do: "sky"
  defp database_colour(:cannot_save), do: "orange"
  defp database_colour(:offline), do: "fuchsia"

  defp database_word(:online), do: "Online"
  defp database_word(:cannot_save), do: "Answers, but cannot save"
  defp database_word(:offline), do: "Offline"

  defp spool_used(spool),
    do: "#{StorageLimits.said(spool.bytes)} of #{StorageLimits.said(spool.max_bytes)}"

  defp rows_waiting(0), do: "No rows waiting"
  defp rows_waiting(1), do: "1 row waiting"
  defp rows_waiting(rows), do: "#{format_integer(rows)} rows waiting"

  defp blocked_words(:limit), do: "Takes no more: the limit is reached"
  defp blocked_words(:disk_low), do: "Takes no more: the disk has too little free space"
  defp blocked_words(:write_failed), do: "Takes no more: writing to the disk failed"

  defp replay_words(:idle, 0), do: "Nothing to store"
  defp replay_words(:idle, _rows), do: "Starting"
  defp replay_words(:replaying, _rows), do: "Storing in the database"
  defp replay_words({:waiting, :database}, _rows), do: "Waiting for the database"

  defp replay_words({:waiting, :buffers}, _rows),
    do: "Waiting: recordings in memory are stored first"

  defp replay_words({:waiting, :pool}, _rows),
    do: "Waiting: every database connection for recordings is busy"

  defp replay_words({:waiting, :processor}, _rows), do: "Waiting: the processor is busy"

  defp counts_words(replay) do
    [
      replay.stored > 0 && "#{format_integer(replay.stored)} stored",
      replay.expired > 0 &&
        "#{format_integer(replay.expired)} past their retention or of a deleted tenant",
      replay.refused > 0 && "#{format_integer(replay.refused)} refused by the database"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end
end
