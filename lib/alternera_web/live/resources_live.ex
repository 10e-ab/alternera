defmodule AlterneraWeb.ResourcesLive do
  @moduledoc """
  The Resources page (spec 069, slice S2): the records of the resources the
  build's resource packages define, for the current tenant.

    * `/resources` (`:index`) lists the hosted resources (`Resources.Registry`)
      grouped by package, each with its number of records.
    * `/resources/:package/pages/:page` (`:page`) shows a page a package
      declares in its domain (`alternera_ui`), listed under its package on
      the index.
    * `/resources/:resource` (`:show`, the full name `finance.currency`)
      shows a resource's records, the way the Search page shows traffic: a
      table of 50 a page (`ResourcesLive.Grid`) whose columns, order and
      widths are a table layout (`AlterneraWeb.Search.TableLayouts`),
      sorted by a clicked heading, or a tree grouped by columns
      (`ResourcesLive.Tree`); narrowed by a simple search in chosen columns
      or an advanced query (`Resources.Query`), which can be saved
      (`ResourcesLive.Search`). All of it is kept in the URL. A resource with
      a `screen` shows that LiveComponent instead (`view/1`).

  A package's own UI (`Alternera.Resource.UI`) runs here as its host:
  the screen gets `ctx` (`ui_ctx/2`), `params` (kept in the URL as `ui_*`
  keys) and `prefix`; what it asks of the host arrives as
  `{:alternera_resource_ui, key, request}` in `handle_info/2`. The
  resource's declared actions show as toolbar buttons (`on: :resource`), in
  each record's menu (`on: :record` and `:selection`) and as **Run on
  matching** (`on: :selection`, every record the search matches; a search
  matching more than 5000 is refused); an `Alternera.Resource.UI.ActionRunner` asks for their input
  and runs them.

  Every read and write goes through `Resources.Records` with the context
  `%{tenant_id, actor}`, so the resource's own policies decide in the end.
  The page shows the write controls (**New record**, **Edit**, **Delete**,
  **Restore**, **Import CSV**) only to a writer (`can_write?/2`: the system
  actor, or the tenant administrator role), and every write event checks
  that again, and the licence, on the server: a forged event is refused and
  logged.

  The record form is `ResourcesLive.RecordForm`; **History**, **Compare** and
  **Restore** are `ResourcesLive.History`; **Export CSV** is
  `AlterneraWeb.ResourceExportController`, **Import CSV** an upload,
  a preview (`Records.preview_csv/3`) and the import's report
  (`Records.import_csv/3`).

  When this node does not serve resources (`Alternera.Resources`:
  no `:resources` licence, or a licence gained after boot, which needs a
  restart) the page shows a callout saying which and reads nothing, and
  every event is refused.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.AdvancedSearch, only: [advanced_search: 1]

  import AlterneraWeb.Components.AlterneraExpandableTree,
    only: [tree_card: 1, group_name: 1, indent: 1, indent: 2]

  import AlterneraWeb.Components.ListToolbar, only: [organize_by: 1]
  import AlterneraWeb.Components.ListView, only: [view_toggle: 1]
  import AlterneraWeb.AlterneraEmptyState, only: [alternera_empty_state: 1]
  import AlterneraWeb.Components.DetailPanel, only: [detail_actions: 1]

  import AlterneraWeb.Search.TableLayoutComponents,
    only: [columns_button: 1, columns_modal: 1, save_columns_button: 1]

  alias Alternera.ExportImport.Picks
  alias Alternera.Resource.Info
  alias Alternera.Resource.UI.ActionRunner
  alias Alternera.Resource.UI.Actions, as: UIActions
  alias Alternera.Resource.UI.Context, as: UIContext
  alias Alternera.Resources.Host
  alias Alternera.Resources.Query
  alias Alternera.Resources.Records
  alias Alternera.Resources.Registry
  alias Alternera.Resources.UIHost
  alias AlterneraWeb.Components.VersionDiff
  alias AlterneraWeb.NotificationHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.ResourcesLive.Grid
  alias AlterneraWeb.ResourcesLive.History
  alias AlterneraWeb.ResourcesLive.RecordForm
  alias AlterneraWeb.ResourcesLive.Search
  alias AlterneraWeb.ResourcesLive.Tree
  alias AlterneraWeb.Search.TableLayouts
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ResourceUiItem
  alias Phoenix.HTML.Safe

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  # A reference select lists at most this many target records.
  @reference_options 200

  # A selection action run on every matching record takes at most this many.
  @matching_limit 5000

  @write_events ~w(new_record edit_record save_record delete_record restore_version
                   restore_deleted open_import preview_csv run_import)

  @table_layout_events TableLayouts.events()
  @builder_events Search.builder_events()

  @doc """
  Whether `user` may write the records of `tenant_id`: the system actor (a
  licensed super admin) or the tenant administrator role
  (`Resources.Host`).
  """
  @spec can_write?(map() | nil, String.t() | nil) :: boolean()
  def can_write?(nil, _tenant_id), do: false
  def can_write?(_user, nil), do: false

  def can_write?(user, tenant_id),
    do: Host.system_actor?(user) or Host.role_allows?(user, tenant_id, :write)

  @doc "What the show page draws for `entry`: its own `screen`, or the generated grid."
  @spec view(Registry.entry()) :: {:screen, module()} | :grid
  def view(%{screen: screen}) when is_atom(screen) and not is_nil(screen), do: {:screen, screen}
  def view(_entry), do: :grid

  # How long a write to the records shown waits before they are read
  # again, so a burst of writes is read once.
  @records_reload_ms 150

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Resources")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:current_tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:timezone, TimezoneHelpers.user_timezone(user))
     |> assign(:availability, Alternera.Resources.availability())
     |> assign(:licensed, Alternera.Resources.available?())
     |> assign(:can_write, can_write?(user, tenant_id))
     |> assign(
       :can_export,
       Picks.may_export?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> assign(:groups, [])
     |> assign(:entry, nil)
     |> assign(:records_reload, nil)
     |> assign(:grid, nil)
     |> assign(:records, [])
     |> assign(:count, 0)
     |> assign(:ref_labels, %{})
     |> assign(:list_error, nil)
     |> assign(:page_error, nil)
     |> assign(:target, nil)
     |> assign(:fields, %{})
     |> assign(:draft, nil)
     |> assign(:advanced_collapsed, false)
     |> assign(:search_in_open, false)
     |> assign(:search_in_rev, 0)
     |> assign(:simple_q, "")
     |> assign(:saved_searches, [])
     |> assign(:current_saved, nil)
     |> assign(:save_dialog, nil)
     |> assign(:save_form, to_form(%{}, as: :saved_search))
     |> assign(:table_layout_form, empty_table_layout_form())
     |> assign(:tree_groups, [])
     |> assign(:tree_records, [])
     |> assign(:tree_expanded, MapSet.new())
     |> assign(:tree_truncated, false)
     |> assign(:view_truncated, false)
     |> assign(:ui_ctx, nil)
     |> assign(:ui_params, %{})
     |> assign(:ui_subscriptions, %{})
     |> assign(:expanded_ids, MapSet.new())
     |> assign(:package_page, nil)
     |> assign(:package_pages, package_pages())
     |> assign(:package_items, package_items())
     |> assign(:not_found, nil)
     |> reset_panels()
     |> allow_upload(:csv, accept: ~w(.csv), max_entries: 1, max_file_size: 5_000_000)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    case socket.assigns.live_action do
      :index ->
        {:noreply, index(socket, nil)}

      :page ->
        show_page(socket, params)

      :show ->
        show(socket, params)
    end
  end

  # The list of resources; `not_found` says what the URL named that is not
  # here. It shows on the list itself, at that URL, rather than as a toast
  # after a redirect: a bookmark opens the page with no socket to push one.
  defp index(socket, not_found) do
    socket
    |> drop_ui_subscriptions()
    |> drop_records_subscription()
    |> assign(:entry, nil)
    |> assign(:ui_ctx, nil)
    |> assign(:package_page, nil)
    |> assign(:not_found, not_found)
    |> assign(:page_title, "Resources")
    |> load_groups()
  end

  defp show_page(socket, %{"package" => package, "page" => page_id} = params) do
    page =
      socket.assigns.package_pages
      |> Map.get(package, [])
      |> Enum.find(&(to_string(&1.id) == page_id))

    case page do
      nil ->
        Logger.warning("Resources page: unknown package page #{package}/#{page_id}")
        {:noreply, index(socket, "There is no page #{page_id} in #{package}.")}

      page ->
        # A patch of the same page (its params) keeps what it subscribed to.
        socket =
          if socket.assigns.package_page == {package, page},
            do: socket,
            else: drop_ui_subscriptions(socket)

        {:noreply,
         socket
         |> drop_records_subscription()
         |> assign(:entry, nil)
         |> assign(:not_found, nil)
         |> assign(:package_page, {package, page})
         |> assign(:ui_ctx, page_ctx(socket, package, page))
         |> assign(:ui_params, ui_params(params))
         |> assign(:page_title, page.label)}
    end
  end

  # The Workbench items each hosted package declares, by package id.
  defp package_items do
    for domain <- Registry.domains(),
        into: %{},
        do: {domain.__resource_package__().id, Info.package_ui(domain).workbench_items}
  end

  # The pages each hosted package declares, by package id.
  defp package_pages do
    for domain <- Registry.domains(),
        into: %{},
        do: {domain.__resource_package__().id, Info.package_ui(domain).pages}
  end

  defp show(socket, %{"resource" => name} = params) do
    case Registry.get(name) do
      nil ->
        Logger.warning("Resources page: unknown resource #{inspect(name)}")

        {:noreply, index(socket, "There is no resource #{name}.")}

      entry ->
        same? = socket.assigns.entry && socket.assigns.entry.name == entry.name
        socket = if same?, do: socket, else: open_entry(socket, entry)
        grid = Grid.parse(entry, params)
        previous = socket.assigns.grid

        # The draft follows the URL when the URL's query changes (a saved
        # search loaded, the browser's Back), and otherwise keeps what the
        # reader is editing through a sort or a page.
        socket =
          if !same? or is_nil(previous) or previous.query != grid.query or
               previous.mode != grid.mode,
             do: assign(socket, :draft, Search.draft(entry, grid)),
             else: socket

        {:noreply,
         socket
         |> assign(:page_title, entry.label)
         |> assign(:package_page, nil)
         |> assign(:not_found, nil)
         |> assign(:ui_params, ui_params(params))
         |> assign(:grid, grid)
         |> assign(
           :current_saved,
           Enum.find(socket.assigns.saved_searches, &(&1.id == grid.saved))
         )
         |> TableLayouts.sync_param(grid.layout)
         |> load_records()}
    end
  end

  # A resource opened: its fields, columns, layouts and saved searches.
  defp open_entry(socket, entry) do
    socket
    |> drop_ui_subscriptions()
    |> drop_records_subscription()
    |> subscribe_records(entry)
    |> reset_panels()
    |> assign(:entry, entry)
    |> assign(:ui_ctx, ui_ctx(socket, entry))
    |> assign(:expanded_ids, MapSet.new())
    |> assign(:grid, nil)
    |> assign(:target, Grid.layout_target(entry))
    |> assign(:fields, Query.fields(entry))
    |> assign(:advanced_collapsed, false)
    |> assign(:search_in_open, false)
    |> assign(:simple_q, "")
    |> assign(:tree_expanded, MapSet.new())
    |> assign(:save_dialog, nil)
    |> TableLayouts.init()
    |> assign(
      :saved_searches,
      Search.list(entry, socket.assigns.current_user, socket.assigns.tenant_id)
    )
  end

  # ---- A package's own UI ---------------------------------------------------

  @doc """
  The context a package's components get on this page for `entry`: the
  session's tenant and user, never a client's parameters.
  """
  @spec ui_ctx(Phoenix.LiveView.Socket.t(), Registry.entry()) :: UIContext.t()
  def ui_ctx(socket, entry) do
    %UIContext{
      tenant_id: socket.assigns.tenant_id,
      actor: socket.assigns.current_user,
      package_id: entry.package_id,
      resource: UIContext.resource(entry.module),
      timezone: socket.assigns.timezone,
      path: href(socket.assigns.tenant_query, "/resources/#{entry.name}"),
      key: {:resource_page, entry.name},
      can_write?: socket.assigns.can_write,
      available?: socket.assigns.licensed,
      place: :page
    }
  end

  defp page_ctx(socket, package, page) do
    %UIContext{
      tenant_id: socket.assigns.tenant_id,
      actor: socket.assigns.current_user,
      package_id: package,
      resource: nil,
      timezone: socket.assigns.timezone,
      path: href(socket.assigns.tenant_query, page_url(package, page)),
      key: {:package_page, package, page.id},
      can_write?: socket.assigns.can_write,
      available?: socket.assigns.licensed,
      place: :page
    }
  end

  @doc false
  def page_url(package, page), do: "/resources/#{package}/pages/#{page.id}"

  @doc false
  def page_dom_id(package, page), do: "resource-page-#{package}-#{page.id}"

  # A screen's params live in the URL as `ui_<name>` keys.
  defp ui_params(params) do
    for {"ui_" <> name, value} <- params, into: %{}, do: {name, value}
  end

  # The URL's `ui_<name>` keys for `params`; a blank value is left out.
  defp ui_query(params) do
    for {k, v} <- params, v not in [nil, ""], into: %{}, do: {"ui_" <> k, to_string(v)}
  end

  @impl true
  def handle_info({:alternera_resource_ui, key, request}, socket) do
    case {socket.assigns.ui_ctx, request} do
      {%{key: ^key}, _request} ->
        {:noreply, ui_request(socket, request)}

      # A toast says what an action that ran for the resource before
      # finished as: the reader sees it whatever the page shows now.
      {_other, {:notify, kind, message}} ->
        {:noreply, notify(socket, kind, message)}

      _other ->
        Logger.warning(
          "Resources page: dropped #{inspect(request)} from #{inspect(key)}, which is not mounted"
        )

        {:noreply, socket}
    end
  end

  # A write to the records shown, from any surface (another tab, the MCP
  # tools, the API, an import): the records are read again. A burst (an
  # import's rows) is read once, a moment after its first write.
  def handle_info({:resource_records_changed, name}, socket) do
    if (socket.assigns.entry && socket.assigns.entry.name == name) and
         is_nil(socket.assigns.records_reload) do
      ref = make_ref()
      Process.send_after(self(), {:reload_changed_records, ref}, @records_reload_ms)
      {:noreply, assign(socket, :records_reload, ref)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:reload_changed_records, ref}, %{assigns: %{records_reload: ref}} = socket) do
    socket = assign(socket, :records_reload, nil)
    {:noreply, if(socket.assigns.entry, do: reload(socket), else: socket)}
  end

  # A reload asked for before the page left that resource.
  def handle_info({:reload_changed_records, _ref}, socket), do: {:noreply, socket}

  # Only the components that subscribed to the topic hear it.
  def handle_info({:alternera_resource_ui_broadcast, topic, message}, socket) do
    for cid <- Map.get(socket.assigns.ui_subscriptions, topic, []),
        do: send_update(cid, message: message)

    {:noreply, socket}
  end

  # On the generated page the URL also holds the search, sort and page,
  # which the new params join rather than replace.
  defp ui_request(socket, {:put_params, params}) do
    ui = ui_query(params)

    {base, query} =
      case socket.assigns do
        %{package_page: {package, page}} ->
          {page_url(package, page), ui}

        %{entry: entry, grid: nil} ->
          {"/resources/#{entry.name}", ui}

        %{entry: entry, grid: grid} ->
          {"/resources/#{entry.name}", Map.merge(Grid.to_params(entry, grid), ui)}
      end

    push_patch(socket, to: page_path(socket, base, query))
  end

  defp ui_request(socket, {:notify, kind, message}), do: notify(socket, kind, message)

  # One PubSub subscription per topic, however many components (or how
  # often) ask; each component that asked is a recipient.
  defp ui_request(socket, {:subscribe, topic, cid}) do
    subscriptions = socket.assigns.ui_subscriptions

    result =
      if Map.has_key?(subscriptions, topic), do: :ok, else: UIHost.subscribe(topic)

    case result do
      :ok ->
        recipients = subscriptions |> Map.get(topic, MapSet.new()) |> MapSet.put(cid)
        assign(socket, :ui_subscriptions, Map.put(subscriptions, topic, recipients))

      {:error, error} ->
        Logger.error("Resources page: subscribing to #{topic} failed: #{inspect(error)}")
        NotificationHelpers.notify_error(socket, "Live updates could not start")
    end
  end

  defp ui_request(socket, {:set_title, title}), do: assign(socket, :page_title, title)
  defp ui_request(%{assigns: %{entry: nil}} = socket, :records_changed), do: socket
  defp ui_request(socket, :records_changed), do: reload(socket)

  defp ui_request(socket, {:open, {:page, page_id}}) do
    package = socket.assigns.ui_ctx.package_id

    case Enum.find(Map.get(socket.assigns.package_pages, package, []), &(&1.id == page_id)) do
      nil -> NotificationHelpers.notify_error(socket, "That page does not exist")
      page -> push_navigate(socket, to: page_path(socket, page_url(package, page)))
    end
  end

  defp ui_request(socket, {:open, {:resource, module}}) do
    case Enum.find(Registry.all(), &(&1.module == module)) do
      nil -> NotificationHelpers.notify_error(socket, "That resource is not hosted here")
      entry -> push_navigate(socket, to: page_path(socket, "/resources/#{entry.name}"))
    end
  end

  # A Workbench item of the resource or its package, in the key's tenant.
  defp ui_request(socket, {:open, {:workbench, item_id, arg}}) do
    with {:ok, key} <- ResourceUiItem.key_for(socket.assigns.ui_ctx, item_id, arg),
         :ok <- Workbench.open(socket, key, tenant: :key) do
      socket
    else
      :error ->
        Logger.warning("Resources page: no Workbench item #{inspect(item_id)} to open")
        NotificationHelpers.notify_error(socket, "That Workbench item does not exist")

      {:error, :not_running} ->
        Logger.warning("Resources page: no Workbench on the page to open #{inspect(item_id)} in")

        NotificationHelpers.notify_error(
          socket,
          "The Workbench is not open yet; reload the page and try again"
        )
    end
  end

  defp ui_request(socket, {:open, target}) do
    Logger.warning("Resources page: cannot open #{inspect(target)} yet")
    NotificationHelpers.notify_error(socket, "This page cannot open that")
  end

  defp ui_request(socket, request) do
    Logger.warning(
      "Resources page: unknown request from a package component: #{inspect(request)}"
    )

    socket
  end

  # The writes to the resource shown (`Records.subscribe/2`), so the page
  # follows what another surface changes.
  defp subscribe_records(socket, entry) do
    if connected?(socket) and socket.assigns.tenant_id do
      Records.subscribe(entry, socket.assigns.tenant_id)
    end

    socket
  end

  defp drop_records_subscription(%{assigns: %{entry: %{} = entry, tenant_id: tenant_id}} = socket)
       when is_binary(tenant_id) do
    Records.unsubscribe(entry, tenant_id)
    assign(socket, :records_reload, nil)
  end

  defp drop_records_subscription(socket), do: assign(socket, :records_reload, nil)

  @doc """
  After an assistant turn that wrote (`AssistantHook`). A resource's
  records already follow every write (`Records.subscribe/2`), so that page
  keeps what the user has open. The list of resources reads its counts
  again; a package's own page mounts again in the browser, as any page
  without this callback does.
  """
  @spec assistant_refresh(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assistant_refresh(%{assigns: %{entry: %{}}} = socket), do: socket
  def assistant_refresh(%{assigns: %{package_page: nil}} = socket), do: load_groups(socket)
  def assistant_refresh(socket), do: push_event(socket, "assistant:refresh", %{})

  # The reader left the page or the resource: its components are gone.
  defp drop_ui_subscriptions(socket) do
    for topic <- Map.keys(socket.assigns.ui_subscriptions), do: UIHost.unsubscribe(topic)
    assign(socket, :ui_subscriptions, %{})
  end

  # A toast, as the rest of the app shows one.
  defp notify(socket, :success, message), do: NotificationHelpers.notify_success(socket, message)
  defp notify(socket, :warning, message), do: NotificationHelpers.notify_warning(socket, message)
  defp notify(socket, :error, message), do: NotificationHelpers.notify_error(socket, message)
  defp notify(socket, _info, message), do: NotificationHelpers.notify_info(socket, message)

  # Every record the search matches, for a selection action:
  # `{:too_many, count}` past @matching_limit, rather than a part of them.
  defp matching_records(socket) do
    %{entry: entry, grid: grid} = socket.assigns

    with {:ok, opts} <- Grid.search_opts(entry, ctx(socket), grid) do
      Enum.reduce_while(Stream.iterate(0, &(&1 + 200)), {:ok, []}, fn offset, {:ok, acc} ->
        case Records.list(entry, ctx(socket), opts ++ [limit: 200, offset: offset]) do
          {:ok, %{count: count}} when count > @matching_limit ->
            {:halt, {:too_many, count}}

          {:ok, %{records: records, count: count}} ->
            acc = acc ++ records
            done? = records == [] or length(acc) >= count
            {if(done?, do: :halt, else: :cont), {:ok, acc}}

          {:error, _logged} = error ->
            {:halt, error}
        end
      end)
    end
  end

  # ---- Loading -------------------------------------------------------------

  defp ctx(socket), do: %{tenant_id: socket.assigns.tenant_id, actor: socket.assigns.current_user}

  defp readable?(socket), do: socket.assigns.licensed and socket.assigns.tenant_id != nil

  defp load_groups(socket) do
    if readable?(socket) do
      groups =
        Registry.all()
        |> Enum.chunk_by(& &1.package_id)
        |> Enum.map(fn [first | _] = entries ->
          %{package_id: first.package_id, resources: Enum.map(entries, &{&1, count(&1, socket)})}
        end)

      assign(socket, :groups, groups)
    else
      assign(socket, :groups, [])
    end
  end

  defp count(entry, socket) do
    case Records.list(entry, ctx(socket), limit: 1) do
      {:ok, %{count: count}} ->
        count

      {:error, error} ->
        Logger.error("Resources page: could not count #{entry.name}: #{inspect(error)}")
        nil
    end
  end

  defp load_records(%{assigns: %{entry: entry, grid: grid}} = socket) do
    if readable?(socket) and view(entry) == :grid,
      do: list_records(socket, entry, grid),
      else: empty_list(socket, nil)
  end

  defp empty_list(socket, error) do
    assign(socket,
      records: [],
      count: 0,
      ref_labels: %{},
      list_error: error,
      tree_groups: [],
      tree_records: [],
      tree_truncated: false,
      view_truncated: false
    )
  end

  defp list_records(socket, entry, grid) do
    with {:ok, opts} <- Grid.search_opts(entry, ctx(socket), grid),
         {:ok, records, count} <- read_records(socket, entry, grid, opts) do
      fields = Enum.map(Grid.columns(entry), & &1.field)
      ref_labels = Grid.reference_labels(entry, ctx(socket), records, fields)

      socket =
        assign(socket, records: records, count: count, ref_labels: ref_labels, list_error: nil)

      socket = assign(socket, :view_truncated, count > length(records))

      if grid.view == :tree do
        group_fields = Enum.map(grid.group_by, &String.to_existing_atom/1)
        {groups, loose} = Tree.build(records, group_fields, ref_labels)

        assign(socket,
          tree_groups: groups,
          tree_records: loose,
          tree_truncated: count > length(records)
        )
      else
        assign(socket, tree_groups: [], tree_records: [], tree_truncated: false)
      end
    else
      {:error, messages} when is_list(messages) ->
        empty_list(socket, "The search could not run: " <> Enum.join(messages, "; "))

      {:error, error} ->
        Logger.warning("Resources page: listing #{entry.name} failed: #{inspect(error)}")
        empty_list(socket, "The search could not run: " <> messages(error))
    end
  end

  # A page of the table, or up to `Tree.limit/0` records for the tree (a
  # declared view's own `limit` for it), read a page of `Records.list/3`'s
  # largest at a time.
  defp read_records(socket, entry, %{view: :table} = grid, opts) do
    case Records.list(entry, ctx(socket), opts ++ Grid.page_opts(grid)) do
      {:ok, %{records: records, count: count}} -> {:ok, records, count}
      {:error, _logged} = error -> error
    end
  end

  defp read_records(socket, entry, %{view: :tree}, opts),
    do: read_up_to(socket, entry, opts, Tree.limit())

  defp read_records(socket, entry, %{view: {:view, _id}} = grid, opts),
    do: read_up_to(socket, entry, opts, Grid.custom_view(entry, grid).limit)

  defp read_up_to(socket, entry, opts, limit) do
    Enum.reduce_while(Stream.iterate(0, &(&1 + 200)), {:ok, [], 0}, fn offset, {:ok, acc, _} ->
      case Records.list(entry, ctx(socket), opts ++ [limit: 200, offset: offset]) do
        {:ok, %{records: records, count: count}} ->
          acc = acc ++ records
          done? = records == [] or length(acc) >= min(count, limit)
          {if(done?, do: :halt, else: :cont), {:ok, Enum.take(acc, limit), count}}

        {:error, _logged} = error ->
          {:halt, error}
      end
    end)
  end

  defp reset_panels(socket) do
    socket
    |> assign(:form, nil)
    |> assign(:form_mode, nil)
    |> assign(:form_fields, [])
    |> assign(:form_record, nil)
    |> assign(:form_options, %{})
    |> assign(:form_errors, [])
    |> assign(:history, nil)
    |> assign(:show_deleted, false)
    |> assign(:deleted, [])
    |> assign(:deleted_actors, %{})
    |> assign(:import, nil)
  end

  defp empty_table_layout_form, do: to_form(%{"name" => "", "shared" => "false"})

  # ---- Events --------------------------------------------------------------

  @impl true
  def handle_event(event, params, socket) do
    user = socket.assigns.current_user

    cond do
      Alternera.Resources.availability() == {:error, :restart_needed} ->
        refuse(socket, event, "Resources need a restart of this node to start")

      not Alternera.Resources.available?() ->
        refuse(socket, event, "Licensing does not cover resources for this installation")

      is_nil(socket.assigns.entry) ->
        refuse(socket, event, "Open a resource first")

      event in @write_events and not can_write?(user, socket.assigns.tenant_id) ->
        refuse(socket, event, "Only a tenant administrator may change these records")

      true ->
        event(event, params, socket)
    end
  end

  defp refuse(socket, event, message) do
    Logger.warning(
      "Resources page: refused #{inspect(event)} for user #{socket.assigns.current_user.id} in " <>
        "tenant #{inspect(socket.assigns.tenant_id)}: #{message}"
    )

    {:noreply, put_flash(socket, :error, message)}
  end

  # The list

  defp event("sort", %{"field" => field}, socket) do
    %{entry: entry, grid: grid} = socket.assigns
    {:noreply, patch_grid(socket, Grid.toggle_sort(entry, grid, field))}
  end

  defp event("page", %{"page" => page}, socket) do
    %{entry: entry, grid: grid} = socket.assigns
    params = entry |> Grid.to_params(grid) |> Map.put("page", page)
    {:noreply, patch_grid(socket, Grid.parse(entry, params))}
  end

  # Table, Tree or a view the package declares (`view=<id>`, which Grid
  # reads back only for a declared view).
  defp event("set_view_mode", %{"mode" => mode}, socket) do
    %{entry: entry, grid: grid} = socket.assigns
    view = Grid.parse(entry, %{"view" => mode}).view
    {:noreply, patch_grid(socket, %{grid | view: view, page: 1})}
  end

  # The simple search

  defp event("simple_search", %{"q" => q}, socket),
    do: {:noreply, patch_grid(socket, %{socket.assigns.grid | q: q, page: 1})}

  defp event("toggle_search_in", _params, socket),
    do: {:noreply, assign(socket, :search_in_open, not socket.assigns.search_in_open)}

  defp event("close_search_in", _params, socket),
    do: {:noreply, assign(socket, :search_in_open, false)}

  defp event("set_search_in", params, socket) do
    %{entry: entry, grid: grid} = socket.assigns
    public = entry |> Grid.public_attributes() |> Enum.map(&to_string(&1.name))
    chosen = params |> Map.get("in", []) |> List.wrap() |> Enum.filter(&(&1 in public))

    # A search needs a column to look in; unticking the last one is refused.
    if chosen == [] do
      {:noreply,
       socket
       |> update(:search_in_rev, &(&1 + 1))
       |> put_flash(:error, "Choose at least one column to search in")}
    else
      {:noreply, patch_grid(socket, %{grid | search_in: chosen, page: 1})}
    end
  end

  # The advanced search's URL has no room for the simple text, so the page
  # keeps it aside (`simple_q`) and puts it back on the way to Simple.
  defp event("set_search_mode", %{"mode" => mode}, socket) do
    %{grid: grid, draft: draft} = socket.assigns

    {grid, socket} =
      case mode do
        "advanced" when grid.mode == :simple ->
          query = if Grid.searching?(%{grid | mode: :advanced, query: draft}), do: draft
          {%{grid | mode: :advanced, query: query, page: 1}, assign(socket, :simple_q, grid.q)}

        "advanced" ->
          {grid, socket}

        _ ->
          q = if grid.mode == :advanced, do: socket.assigns.simple_q, else: grid.q
          {%{grid | mode: :simple, query: nil, q: q, page: 1}, socket}
      end

    {:noreply, socket |> assign(:advanced_collapsed, false) |> patch_grid(grid)}
  end

  defp event("clear_search", _params, socket) do
    %{entry: entry, grid: grid} = socket.assigns

    {:noreply,
     socket
     |> assign(:draft, Search.draft(entry, %{query: nil}))
     |> patch_grid(%{grid | q: "", query: nil, page: 1})}
  end

  # The advanced search: the builder edits the draft, Search runs it.

  defp event("toggle_advanced_search", _params, socket),
    do: {:noreply, assign(socket, :advanced_collapsed, not socket.assigns.advanced_collapsed)}

  defp event("advanced_search", _params, socket) do
    %{grid: grid, draft: draft} = socket.assigns
    {:noreply, patch_grid(socket, %{grid | mode: :advanced, query: draft, page: 1})}
  end

  defp event("prevent_submit", _params, socket), do: {:noreply, socket}

  defp event(event, params, socket) when event in @builder_events do
    %{entry: entry, draft: draft} = socket.assigns
    {:noreply, assign(socket, :draft, Search.builder_event(entry, event, params, draft))}
  end

  # The tree

  defp event("add_group_key", %{"key" => key}, socket) when key != "" do
    %{entry: entry, grid: grid} = socket.assigns
    group_by = Enum.uniq(grid.group_by ++ [key])

    {:noreply,
     patch_grid(
       socket,
       Grid.parse(entry, Map.put(Grid.to_params(entry, grid), "group", Enum.join(group_by, ",")))
     )}
  end

  defp event("add_group_key", _params, socket), do: {:noreply, socket}

  defp event("remove_group_key", %{"key" => key}, socket) do
    grid = socket.assigns.grid
    {:noreply, patch_grid(socket, %{grid | group_by: List.delete(grid.group_by, key)})}
  end

  defp event("reorder_group_keys", %{"from" => from, "to" => to}, socket)
       when is_integer(from) and is_integer(to) do
    grid = socket.assigns.grid

    case Enum.at(grid.group_by, from) do
      nil ->
        {:noreply, socket}

      key ->
        group_by = grid.group_by |> List.delete_at(from) |> List.insert_at(to, key)
        {:noreply, patch_grid(socket, %{grid | group_by: group_by})}
    end
  end

  defp event("toggle_tree_group", %{"path" => path}, socket) do
    expanded = socket.assigns.tree_expanded

    expanded =
      if MapSet.member?(expanded, path),
        do: MapSet.delete(expanded, path),
        else: MapSet.put(expanded, path)

    {:noreply, assign(socket, :tree_expanded, expanded)}
  end

  defp event("expand_all_tree", _params, socket),
    do:
      {:noreply,
       assign(socket, :tree_expanded, MapSet.new(Tree.paths(socket.assigns.tree_groups)))}

  defp event("collapse_all_tree", _params, socket),
    do: {:noreply, assign(socket, :tree_expanded, MapSet.new())}

  # Saved searches

  defp event("load_saved_search", %{"id" => id}, socket) do
    %{entry: entry, saved_searches: searches} = socket.assigns

    case Enum.find(searches, &(&1.id == id)) do
      nil ->
        Logger.warning("Resources page: no saved search #{inspect(id)} to load")
        {:noreply, put_flash(socket, :error, "That saved search is no longer there")}

      saved ->
        {:noreply,
         push_patch(socket,
           to: page_path(socket, "/resources/#{entry.name}", Search.params(entry, saved))
         )}
    end
  end

  defp event("new_search", _params, socket) do
    %{entry: entry, grid: grid} = socket.assigns
    # A new search starts empty in the mode the reader is in.
    params = if grid.mode == :advanced, do: %{"mode" => "advanced"}, else: %{}

    {:noreply,
     socket
     |> assign(:draft, Search.draft(entry, %{query: nil}))
     |> push_patch(to: page_path(socket, "/resources/#{entry.name}", params))}
  end

  defp event("open_save_search", %{"as" => as}, socket) do
    saved = socket.assigns.current_saved

    form =
      if as == "update" and saved,
        do: %{
          "name" => saved.name,
          "description" => saved.description || "",
          "shared" => to_string(saved.shared)
        },
        else: %{"name" => "", "description" => "", "shared" => "false"}

    {:noreply,
     socket
     |> assign(:save_dialog, if(as == "update" and saved, do: :update, else: :new))
     |> assign(:save_form, to_form(form, as: :saved_search))}
  end

  defp event("close_save_search", _params, socket),
    do: {:noreply, assign(socket, :save_dialog, nil)}

  defp event("save_search", %{"saved_search" => form}, socket) do
    %{entry: entry, grid: grid, current_saved: current, save_dialog: dialog} = socket.assigns
    who = %{user: socket.assigns.current_user, tenant_id: socket.assigns.tenant_id}
    layout_id = TableLayouts.selected_id(socket)

    result =
      if dialog == :update and Search.owned?(current, who.user) do
        Search.update(entry, grid, current, form, who, layout_id)
      else
        Search.create(entry, grid, form, who, layout_id)
      end

    case result do
      {:ok, saved} ->
        searches = Search.list(entry, who.user, who.tenant_id)

        {:noreply,
         socket
         |> assign(:saved_searches, searches)
         |> assign(:save_dialog, nil)
         |> put_flash(:info, "Saved search \"#{saved.name}\"")
         |> patch_grid(%{grid | saved: saved.id})}

      {:error, error} ->
        {:noreply,
         socket
         |> assign(:save_form, to_form(form, as: :saved_search))
         |> put_flash(:error, "The search was not saved: " <> messages(error))}
    end
  end

  defp event("delete_saved_search", _params, socket) do
    %{entry: entry, grid: grid, current_saved: saved} = socket.assigns
    who = %{user: socket.assigns.current_user, tenant_id: socket.assigns.tenant_id}

    cond do
      is_nil(saved) ->
        {:noreply, socket}

      not Search.owned?(saved, who.user) ->
        refuse(socket, "delete_saved_search", "Only its owner may delete a saved search")

      true ->
        case Search.delete(saved, who) do
          :ok ->
            {:noreply,
             socket
             |> assign(:saved_searches, Search.list(entry, who.user, who.tenant_id))
             |> put_flash(:info, "Deleted saved search \"#{saved.name}\"")
             |> patch_grid(%{grid | saved: nil})}

          {:error, error} ->
            {:noreply,
             put_flash(socket, :error, "The search was not deleted: " <> messages(error))}
        end
    end
  end

  # Table layouts (`AlterneraWeb.Search.TableLayouts`): only a new
  # selection changes the URL, as on the Search page.

  defp event(event, params, socket) when event in @table_layout_events do
    layout_before = TableLayouts.selected_id(socket)
    url_before = TableLayouts.url_value(socket)
    socket = TableLayouts.handle_event(event, params, socket)

    socket =
      if event == "save_table_layout_as" and TableLayouts.selected_id(socket) != layout_before,
        do: assign(socket, :table_layout_form, empty_table_layout_form()),
        else: socket

    case TableLayouts.url_value(socket) do
      ^url_before -> {:noreply, socket}
      value -> {:noreply, patch_grid(socket, %{socket.assigns.grid | layout: value})}
    end
  end

  defp event("dismiss_error", _params, socket), do: {:noreply, assign(socket, :page_error, nil)}

  # The record form

  defp event("new_record", _params, socket), do: {:noreply, open_form(socket, :create, nil)}

  defp event("edit_record", %{"id" => id}, socket) do
    with_record(socket, id, fn record -> {:noreply, open_form(socket, :update, record)} end)
  end

  defp event("validate_record", %{"record" => params}, socket),
    do: {:noreply, assign(socket, :form, RecordForm.to_record_form(params))}

  defp event("save_record", %{"record" => params}, socket) do
    %{entry: entry, form_fields: fields, form_mode: mode, form_record: record} = socket.assigns
    values = RecordForm.submit_params(fields, params, mode)

    result =
      case mode do
        :create -> Records.create(entry, ctx(socket), values)
        :update -> Records.update(entry, ctx(socket), record, values)
      end

    case result do
      {:ok, _record} ->
        {:noreply,
         socket
         |> close_form()
         |> put_flash(:info, if(mode == :create, do: "Record created", else: "Record saved"))
         |> load_records()}

      {:error, error} ->
        Logger.warning(
          "Resources page: saving a #{entry.name} record was refused: #{inspect(error)}"
        )

        {on_fields, base} = RecordForm.split_errors(fields, Records.field_errors(error))

        {:noreply,
         socket
         |> assign(:form, RecordForm.to_record_form(params, on_fields))
         |> assign(:form_errors, base)}
    end
  end

  defp event("close_form", _params, socket), do: {:noreply, close_form(socket)}

  defp event("delete_record", %{"id" => id}, socket) do
    with_record(socket, id, fn record ->
      case Records.delete(socket.assigns.entry, ctx(socket), record) do
        :ok ->
          {:noreply,
           socket |> assign(:page_error, nil) |> put_flash(:info, "Record deleted") |> reload()}

        {:error, error} ->
          Logger.warning(
            "Resources page: deleting #{socket.assigns.entry.name} #{id} was refused: #{inspect(error)}"
          )

          {:noreply,
           assign(socket, :page_error, "The record was not deleted: " <> messages(error))}
      end
    end)
  end

  # History

  defp event("show_history", %{"id" => id}, socket), do: {:noreply, open_history(socket, id)}

  defp event("toggle_version", %{"version" => version_id}, socket) do
    update_history(socket, fn history ->
      selected =
        if version_id in history.selected,
          do: List.delete(history.selected, version_id),
          else: Enum.take([version_id | history.selected], 2)

      %{history | selected: selected}
    end)
  end

  defp event("compare_versions", _params, socket) do
    update_history(socket, fn history ->
      case Enum.map(history.selected, &find_version(history.rows, &1)) do
        [%{} = a, %{} = b] -> %{history | compare: History.ordered(a, b)}
        _ -> history
      end
    end)
  end

  defp event("close_compare", _params, socket),
    do: update_history(socket, &%{&1 | compare: nil})

  defp event("restore_version", %{"version" => version_id}, socket) do
    case socket.assigns.history && find_version(socket.assigns.history.rows, version_id) do
      %{} = version ->
        restore(socket, version, fn socket -> open_history(socket, version.version_source_id) end)

      _ ->
        Logger.warning("Resources page: restore of unknown version #{inspect(version_id)}")
        {:noreply, put_flash(socket, :error, "That version is not in the history shown")}
    end
  end

  defp event("close_history", _params, socket), do: {:noreply, assign(socket, :history, nil)}

  # Deleted records

  defp event("toggle_deleted", _params, socket) do
    if socket.assigns.show_deleted,
      do: {:noreply, assign(socket, :show_deleted, false)},
      else: {:noreply, socket |> assign(:show_deleted, true) |> load_deleted()}
  end

  defp event("restore_deleted", %{"version" => version_id}, socket) do
    case Enum.find(socket.assigns.deleted, &(to_string(&1.id) == version_id)) do
      %{} = version ->
        restore(socket, version, & &1)

      nil ->
        Logger.warning(
          "Resources page: restore of unknown deleted version #{inspect(version_id)}"
        )

        {:noreply, put_flash(socket, :error, "That record is not in the deleted list")}
    end
  end

  # CSV import

  defp event("open_import", _params, socket),
    do: {:noreply, assign(socket, :import, %{csv: nil, preview: nil, report: nil, error: nil})}

  defp event("validate_csv", _params, socket), do: {:noreply, socket}

  defp event("cancel_csv", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :csv, ref)}

  defp event("preview_csv", _params, socket) do
    contents =
      consume_uploaded_entries(socket, :csv, fn %{path: path}, _entry ->
        case File.read(path) do
          {:ok, csv} ->
            {:ok, {:ok, csv}}

          {:error, reason} ->
            Logger.error("Resources page: could not read the uploaded CSV: #{inspect(reason)}")
            {:ok, {:error, reason}}
        end
      end)

    case contents do
      [{:ok, csv}] -> {:noreply, preview(socket, csv)}
      [{:error, _reason}] -> {:noreply, import_error(socket, "The file could not be read")}
      [] -> {:noreply, import_error(socket, "Choose a CSV file first")}
    end
  end

  defp event("run_import", _params, socket) do
    case socket.assigns.import do
      %{csv: csv} when is_binary(csv) ->
        case Records.import_csv(socket.assigns.entry, ctx(socket), csv) do
          {:ok, report} ->
            {:noreply,
             socket
             |> assign(:import, %{socket.assigns.import | report: report, preview: nil})
             |> reload()}

          {:error, error} ->
            Logger.warning(
              "Resources page: CSV import into #{socket.assigns.entry.name} refused: #{inspect(error)}"
            )

            {:noreply, import_error(socket, file_error(error))}
        end

      _ ->
        Logger.warning("Resources page: run_import without a previewed file")
        {:noreply, import_error(socket, "Preview a file before importing it")}
    end
  end

  defp event("close_import", _params, socket), do: {:noreply, assign(socket, :import, nil)}

  # A resource with panels expands its rows on the server, so a panel
  # mounts (and reads) only for the rows open.
  defp event("toggle_expand", %{"id" => id}, socket) do
    expanded = socket.assigns.expanded_ids

    expanded =
      if MapSet.member?(expanded, id),
        do: MapSet.delete(expanded, id),
        else: MapSet.put(expanded, id)

    {:noreply, assign(socket, :expanded_ids, expanded)}
  end

  # A resource without panels opens its rows in the browser; the table's
  # RowExpander hook still reports each open and close, and there is nothing
  # on the server to keep in step.
  defp event(event, %{"id" => _id}, socket)
       when event in ["client_expanded_row", "client_collapsed_row"],
       do: {:noreply, socket}

  # The runner checks who may run the action, as it does for every button.
  defp event("run_on_matching", %{"action" => action_id}, socket) do
    action =
      Enum.find(socket.assigns.entry.ui.actions, &(to_string(&1.id) == action_id))

    with %{on: :selection} <- action,
         {:ok, [_ | _] = records} <- matching_records(socket) do
      send_update(ActionRunner,
        id: "resource-action-runner",
        run: {action.id, {:selection, records}}
      )

      {:noreply, socket}
    else
      {:ok, []} ->
        {:noreply, NotificationHelpers.notify_error(socket, "No records match the search")}

      {:too_many, count} ->
        Logger.warning(
          "Resources page: #{action_id} on #{count} matching records refused, past #{@matching_limit}"
        )

        {:noreply,
         NotificationHelpers.notify_error(
           socket,
           "The search matches #{count} records; narrow it to at most #{@matching_limit}"
         )}

      {:error, error} ->
        Logger.warning("Resources page: reading the matching records failed: #{inspect(error)}")
        {:noreply, NotificationHelpers.notify_error(socket, "The search could not run")}

      _not_selection ->
        Logger.warning("Resources page: #{inspect(action_id)} is not an action on a selection")
        {:noreply, NotificationHelpers.notify_error(socket, "No such action")}
    end
  end

  defp event(event, params, socket) do
    Logger.warning("Resources page: ignoring #{inspect(event)} (#{inspect(params)})")
    {:noreply, socket}
  end

  # ---- Event helpers -------------------------------------------------------

  defp patch_grid(socket, grid) do
    entry = socket.assigns.entry

    # A panel's own state (`ui_*`) stays through a sort, a page or a search.
    query = entry |> Grid.to_params(grid) |> Map.merge(ui_query(socket.assigns.ui_params))
    push_patch(socket, to: page_path(socket, "/resources/#{entry.name}", query))
  end

  defp page_path(socket, base, params \\ %{}), do: href(socket.assigns.tenant_query, base, params)

  @doc false
  # A page path with the per-tab tenant (`tenant_query`) and `params`.
  def href(tenant_query, base, params \\ %{}) do
    query = Map.merge(tenant_query, params)
    if query == %{}, do: base, else: base <> "?" <> URI.encode_query(query)
  end

  @doc false
  # A DOM id part for a resource name: `finance.currency` is `finance-currency`.
  def dom(name), do: String.replace(name, ".", "-")

  defp with_record(socket, id, fun) do
    case Records.get(socket.assigns.entry, ctx(socket), {:id, id}) do
      {:ok, record} ->
        fun.(record)

      {:error, error} ->
        Logger.warning(
          "Resources page: #{socket.assigns.entry.name} #{inspect(id)} not found: #{inspect(error)}"
        )

        {:noreply, socket |> put_flash(:error, "That record no longer exists") |> reload()}
    end
  end

  defp open_form(socket, mode, record) do
    entry = socket.assigns.entry
    fields = RecordForm.fields(entry, mode)

    socket
    |> assign(:form_mode, mode)
    |> assign(:form_fields, fields)
    |> assign(:form_record, record)
    |> assign(:form_options, reference_options(socket, fields, record))
    |> assign(:form_errors, [])
    |> assign(:form, RecordForm.to_record_form(RecordForm.params(fields, record)))
  end

  defp close_form(socket) do
    assign(socket,
      form: nil,
      form_mode: nil,
      form_record: nil,
      form_errors: [],
      form_options: %{}
    )
  end

  # A reference field's choices: the target's records by lookup key, the
  # record itself left out of a reference to its own resource.
  defp reference_options(socket, fields, record) do
    for %{kind: {:reference, target, _rel}, key: key} <- fields, into: %{} do
      own_id =
        record && target.module == socket.assigns.entry.module &&
          Map.get(record, Grid.primary_key(target))

      options =
        case Records.list(target, ctx(socket), limit: @reference_options) do
          {:ok, %{records: records}} ->
            for record <- records,
                id = Map.get(record, Grid.primary_key(target)),
                id != own_id,
                do: {Grid.key_of(target, record), id}

          {:error, error} ->
            Logger.error(
              "Resources page: could not list #{target.name} for a reference select: #{inspect(error)}"
            )

            []
        end

      {key, options}
    end
  end

  defp open_history(socket, record_id) do
    entry = socket.assigns.entry

    case Records.versions(entry, ctx(socket), record_id) do
      {:ok, versions} ->
        refs = History.reference_labels(entry, ctx(socket), versions)
        rows = History.rows(versions, refs)
        label = versions |> List.first() |> history_label(entry, record_id)

        assign(socket, :history, %{
          record_id: record_id,
          label: label,
          rows: rows,
          refs: refs,
          actors: History.actor_labels(versions),
          selected: [],
          compare: nil,
          errors: []
        })

      {:error, error} ->
        Logger.error(
          "Resources page: could not read the history of #{entry.name} #{inspect(record_id)}: #{inspect(error)}"
        )

        put_flash(socket, :error, "The history could not be read")
    end
  end

  defp history_label(nil, _entry, record_id), do: to_string(record_id)

  defp history_label(version, entry, record_id) do
    case entry.lookup_key && History.snapshot(version)[to_string(entry.lookup_key)] do
      nil -> to_string(record_id)
      key -> History.text(key)
    end
  end

  defp update_history(%{assigns: %{history: nil}} = socket, _fun), do: {:noreply, socket}

  defp update_history(socket, fun),
    do: {:noreply, assign(socket, :history, fun.(socket.assigns.history))}

  defp find_version(rows, version_id) do
    Enum.find_value(rows, fn %{version: version} ->
      if to_string(version.id) == version_id, do: version
    end)
  end

  # Restores `version`; `after_restore` refreshes what showed it.
  defp restore(socket, version, after_restore) do
    case Records.restore(socket.assigns.entry, ctx(socket), version) do
      {:ok, _record} ->
        {:noreply, socket |> put_flash(:info, "Version restored") |> reload() |> after_restore.()}

      {:error, error} ->
        Logger.warning(
          "Resources page: restoring version #{version.id} was refused: #{inspect(error)}"
        )

        message = "The version was not restored: " <> messages(error)

        socket =
          if socket.assigns.history,
            do: assign(socket, :history, %{socket.assigns.history | errors: [message]}),
            else: assign(socket, :page_error, message)

        {:noreply, socket}
    end
  end

  defp reload(socket) do
    socket = load_records(socket)
    if socket.assigns.show_deleted, do: load_deleted(socket), else: socket
  end

  defp load_deleted(socket) do
    case Records.deleted(socket.assigns.entry, ctx(socket)) do
      {:ok, versions} ->
        assign(socket, deleted: versions, deleted_actors: History.actor_labels(versions))

      {:error, error} ->
        Logger.error(
          "Resources page: could not list deleted #{socket.assigns.entry.name}: #{inspect(error)}"
        )

        assign(socket, deleted: [], page_error: "The deleted records could not be read")
    end
  end

  defp preview(socket, csv) do
    case Records.preview_csv(socket.assigns.entry, ctx(socket), csv) do
      {:ok, preview} ->
        assign(socket, :import, %{csv: csv, preview: preview, report: nil, error: nil})

      {:error, error} ->
        Logger.warning(
          "Resources page: CSV preview for #{socket.assigns.entry.name} refused: #{inspect(error)}"
        )

        import_error(socket, file_error(error))
    end
  end

  defp import_error(socket, message) do
    import = socket.assigns.import || %{csv: nil, preview: nil, report: nil, error: nil}
    assign(socket, :import, %{import | error: message, csv: nil, preview: nil})
  end

  defp file_error(:empty), do: "The file is empty."

  # The header is the uploaded file's, so at most 20 of its unknown columns
  # are named.
  defp file_error({:unknown_columns, columns}) do
    {named, rest} = Enum.split(columns, 20)
    more = if rest == [], do: "", else: " and #{length(rest)} more"
    "Unknown columns: #{Enum.join(named, ", ")}#{more}."
  end

  defp file_error({:unreadable, message}), do: "The file could not be read as CSV: #{message}"

  defp messages(error), do: error |> Records.field_errors() |> Enum.map_join("; ", &message/1)

  defp message(%{field: nil, message: message}), do: message
  defp message(%{field: field, message: message}), do: "#{Grid.heading(field)}: #{message}"

  # ---- Render helpers ------------------------------------------------------

  attr :groups, :list, required: true
  attr :tenant_query, :map, required: true
  attr :package_pages, :map, required: true
  attr :package_items, :map, required: true
  attr :tenant_id, :string, required: true

  # The hosted resources, a table per package under the package's name and
  # its own pages, drawn as the Admin page's lists are: the whole row opens
  # the resource.
  defp resource_index(assigns) do
    ~H"""
    <div id="resource-index" class="space-y-6">
      <p
        :if={@groups == []}
        id="resource-index-empty"
        class="text-sm text-gray-500 dark:text-gray-300"
      >
        This installation is built without resource packages.
      </p>
      <section
        :for={group <- @groups}
        id={"resource-package-#{group.package_id}"}
        data-palette-section={package_title(group.package_id)}
      >
        <div class="flex flex-wrap items-center justify-between gap-2 mb-3">
          <h2 class="text-lg font-semibold text-gray-900 dark:text-white">
            {package_title(group.package_id)}
          </h2>
          <div
            :if={
              Map.get(@package_pages, group.package_id, []) != [] or
                Map.get(@package_items, group.package_id, []) != []
            }
            id={"resource-package-pages-#{group.package_id}"}
            class="flex flex-wrap items-center gap-2"
          >
            <.link
              :for={page <- Map.get(@package_pages, group.package_id, [])}
              id={"resource-page-link-#{group.package_id}-#{page.id}"}
              navigate={href(@tenant_query, page_url(group.package_id, page))}
              title={page.description}
              class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            >
              <.icon name="hero-squares-2x2" class="w-4 h-4 mr-1" /> {page.label}
            </.link>
            <%!-- The package's Workbench items open as tabs (the Workbench
                  hook takes `data-workbench-open`). --%>
            <button
              :for={item <- Map.get(@package_items, group.package_id, [])}
              type="button"
              id={"resource-item-link-#{group.package_id}-#{item.id}"}
              data-workbench-open={ResourceUiItem.key(@tenant_id, group.package_id, item.id)}
              title={item.description}
              class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            >
              <.icon name="hero-rectangle-stack" class="w-4 h-4 mr-1" /> {item.label}
            </button>
          </div>
        </div>
        <.alternera_simple_table
          id={"resource-table-#{group.package_id}"}
          rows={group.resources}
          row_id={fn {entry, _count} -> dom(entry.name) end}
          row_navigate={fn {entry, _count} -> href(@tenant_query, "/resources/#{entry.name}") end}
          row_label={fn {entry, _count} -> entry.label end}
          empty_message="This package defines no resources."
        >
          <:col :let={{entry, _count}} label="Resource" class="w-72">
            <span class="text-sm font-medium text-gray-900 dark:text-white">{entry.label}</span>
            <div class="text-xs font-mono text-gray-500 dark:text-gray-300 truncate">
              {entry.name}
            </div>
          </:col>
          <:col :let={{entry, _count}} label="Description" class="hidden md:block">
            <span class="text-gray-600 dark:text-gray-300">{entry.description}</span>
          </:col>
          <:col :let={{_entry, count}} label="Records" class="w-28 text-right">
            <span data-count>{if count, do: count, else: "?"}</span>
          </:col>
        </.alternera_simple_table>
      </section>
    </div>
    """
  end

  attr :grid, :map, required: true
  attr :count, :integer, required: true
  attr :records, :list, required: true
  slot :inner_block, required: true

  # The search panel's last line, as the Search page's: how many records
  # show of how many match, and the panel's buttons on the right.
  defp search_footer(assigns) do
    ~H"""
    <div class="flex items-center justify-between flex-wrap gap-2">
      <span
        id="resource-search-status"
        class="text-sm text-gray-600 dark:text-gray-300 whitespace-nowrap"
      >
        <%= if @grid.view == :table do %>
          Showing {length(@records)} of {@count} records
        <% else %>
          {@count} records
        <% end %>
      </span>
      <div data-palette-section="Actions" class="flex items-center gap-2">
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  # A package's id as a heading: `finance` reads Finance.
  defp package_title(package_id), do: Phoenix.Naming.humanize(package_id)

  attr :entry, :map, required: true
  attr :record, :any, required: true
  attr :field, :atom, required: true
  attr :ref_labels, :map, required: true
  attr :ui_ctx, UIContext, required: true

  # A field's value: the package's own cell component when it declares one
  # for the field, else the generated text.
  defp resource_cell(assigns) do
    case Map.get(assigns.entry.ui.cells, assigns.field) do
      nil ->
        ~H"{Grid.cell(@record, @field, @ref_labels)}"

      module ->
        cell = %{
          value: Map.get(assigns.record, assigns.field),
          record: assigns.record,
          field: assigns.field,
          ctx: assigns.ui_ctx
        }

        case render_cell(module, cell) do
          {:ok, html} ->
            assigns = assign(assigns, :html, html)
            ~H"{@html}"

          :error ->
            ~H"{Grid.cell(@record, @field, @ref_labels)}"
        end
    end
  end

  # A package's cell, rendered here to HTML so that one that raises (on a
  # template expression too) shows the generated text in its place, logged,
  # instead of taking the page down. A cell is a function component: it
  # draws plain HTML, never a LiveComponent.
  @doc false
  def render_cell(module, cell) do
    html = module.render(cell) |> Safe.to_iodata() |> IO.iodata_to_binary()
    {:ok, Phoenix.HTML.raw(html)}
  rescue
    error ->
      Logger.error(
        "Resources page: cell #{inspect(module)} for #{inspect(cell.field)} raised: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      :error
  end

  attr :entry, :map, required: true
  attr :record, :any, required: true
  attr :can_write, :boolean, required: true

  attr :prefix, :string,
    required: true,
    doc: "the ids' start: `record` in the table, `tree-record` in the tree"

  attr :ui_ctx, UIContext, required: true

  # A record's Edit, History and Delete, in the table's row and the tree's,
  # and the actions its package declares for a record.
  defp record_actions(assigns) do
    assigns = with_record_actions(assigns)

    ~H"""
    <.actions_menu
      id={"#{@prefix}-actions-#{@id}"}
      palette_scope={Grid.key_of(@entry, @record)}
      fixed
      trigger_class="alternera-icon-btn"
    >
      <:trigger>
        <.icon name="hero-ellipsis-vertical" class="w-4 h-4" />
        <span class="sr-only">Actions for {Grid.key_of(@entry, @record)}</span>
      </:trigger>
      <:group>
        <button
          :if={@can_write}
          type="button"
          id={"#{@prefix}-edit-#{@id}"}
          phx-click="edit_record"
          phx-value-id={@id}
          class="alternera-menu-item"
        >
          <.icon name="hero-pencil-square" class="w-4 h-4 mr-2" /> <span>Edit</span>
        </button>
        <button
          type="button"
          id={"#{@prefix}-history-#{@id}"}
          phx-click="show_history"
          phx-value-id={@id}
          class="alternera-menu-item"
        >
          <.icon name="hero-clock" class="w-4 h-4 mr-2" /> <span>History</span>
        </button>
      </:group>
      <:group :if={@ui_actions != []}>
        <button
          :for={action <- @ui_actions}
          type="button"
          id={"#{@prefix}-ui-#{action.id}-#{@id}"}
          phx-click="run"
          phx-target={"#" <> ActionRunner.dom_id(@ui_ctx)}
          phx-value-action={action.id}
          phx-value-record={@id}
          title={action.description}
          class="alternera-menu-item"
        >
          <.icon name={action.icon || "hero-bolt"} class="w-4 h-4 mr-2" />
          <span>{action.label}</span>
        </button>
      </:group>
      <:group :if={@can_write}>
        <button
          type="button"
          id={"#{@prefix}-delete-#{@id}"}
          phx-click="delete_record"
          phx-value-id={@id}
          data-confirm={"Delete #{Grid.key_of(@entry, @record)}?"}
          class="alternera-menu-item alternera-menu-item-danger"
        >
          <.icon name="hero-trash" class="w-4 h-4 mr-2" /> <span>Delete</span>
        </button>
      </:group>
    </.actions_menu>
    """
  end

  # The record's id and the package's actions offered on it.
  defp with_record_actions(assigns) do
    ui_actions =
      for action <- assigns.entry.ui.actions,
          action.on in [:record, :selection],
          UIActions.offered?(action, assigns.record, assigns.ui_ctx),
          do: action

    assigns
    |> assign(:id, Map.get(assigns.record, Grid.primary_key(assigns.entry)))
    |> assign(:ui_actions, ui_actions)
  end

  attr :entry, :map, required: true
  attr :record, :any, required: true
  attr :can_write, :boolean, required: true
  attr :ui_ctx, UIContext, required: true

  # An open record's actions, as /tests lays out a test's: Edit, History,
  # the package's actions, Delete last, as buttons on the right where the
  # panel has room and an Actions menu where it has not (the `@container`
  # on the expanded panel decides).
  defp record_detail_actions(assigns) do
    assigns = with_record_actions(assigns)
    id = assigns.id
    key = Grid.key_of(assigns.entry, assigns.record)

    package_actions =
      for action <- assigns.ui_actions do
        %{
          key: "ui-#{action.id}",
          label: action.label,
          icon: action.icon || "hero-bolt",
          tone: :secondary,
          navigate: nil,
          attrs: [
            "phx-click": "run",
            "phx-target": "#" <> ActionRunner.dom_id(assigns.ui_ctx),
            "phx-value-action": action.id,
            "phx-value-record": id,
            title: action.description
          ]
        }
      end

    actions =
      [
        assigns.can_write &&
          %{
            key: "edit",
            label: "Edit",
            icon: "hero-pencil",
            tone: :primary,
            navigate: nil,
            attrs: ["phx-click": "edit_record", "phx-value-id": id]
          },
        %{
          key: "history",
          label: "History",
          icon: "hero-clock",
          tone: :secondary,
          navigate: nil,
          attrs: ["phx-click": "show_history", "phx-value-id": id]
        }
      ] ++
        package_actions ++
        [
          assigns.can_write &&
            %{
              key: "delete",
              label: "Delete",
              icon: "hero-trash",
              tone: :danger,
              navigate: nil,
              attrs: [
                "phx-click": "delete_record",
                "phx-value-id": id,
                "data-confirm": "Delete #{key}?"
              ]
            }
        ]

    assigns =
      assigns
      |> assign(:key, key)
      |> assign(:actions, Enum.filter(actions, & &1))

    ~H"""
    <div id={"record-details-actions-#{@id}"} class="flex items-start justify-end gap-3 mb-3">
      <.detail_actions
        id={"record-details-menu-#{@id}"}
        prefix="record"
        item_id={@id}
        palette_scope={@key}
        actions={@actions}
      />
    </div>
    """
  end

  attr :entry, :map, required: true
  attr :groups, :list, required: true
  attr :records, :list, required: true
  attr :expanded, :any, required: true
  attr :ref_labels, :map, required: true
  attr :can_write, :boolean, required: true
  attr :ui_ctx, UIContext, required: true
  attr :depth, :integer, required: true

  # A level of the tree: its groups, each with a count and, open, the level
  # below; or the records of the innermost group.
  defp tree_nodes(assigns) do
    ~H"""
    <div
      :for={group <- @groups}
      id={"resource-tree-group-#{Tree.dom(group.path)}"}
    >
      <%!-- The whole row is the button: it holds nothing else to press. --%>
      <button
        type="button"
        id={"resource-tree-toggle-#{Tree.dom(group.path)}"}
        phx-click="toggle_tree_group"
        phx-value-path={group.path}
        aria-expanded={to_string(MapSet.member?(@expanded, group.path))}
        class={["alternera-tree-row w-full text-left", @depth == 0 && "alternera-tree-root"]}
      >
        <span class="flex min-w-0 items-center gap-2" style={indent(@depth)}>
          <.disclosure_chevron open={MapSet.member?(@expanded, group.path)} class="text-gray-400" />
          <%!-- An empty value reads "(no <field>)" as on /tests and /pipelines. --%>
          <.group_name
            key={group.label}
            value={
              if group.value == Tree.empty(),
                do: "(no #{String.downcase(group.label)})",
                else: to_string(group.value)
            }
            missing={group.value == Tree.empty()}
          />
        </span>
        <span class="alternera-tree-number" title={"#{group.count} record(s)"}>{group.count}</span>
        <span></span>
      </button>
      <div :if={MapSet.member?(@expanded, group.path)} class="pb-1">
        <.tree_nodes
          entry={@entry}
          groups={group.groups}
          records={group.records}
          expanded={@expanded}
          ref_labels={@ref_labels}
          can_write={@can_write}
          ui_ctx={@ui_ctx}
          depth={@depth + 1}
        />
      </div>
    </div>
    <div
      :for={record <- @records}
      id={"resource-tree-record-#{Map.get(record, Grid.primary_key(@entry))}"}
      class="flex items-center gap-3 pr-3 py-1.5 text-sm hover:bg-gray-50 dark:hover:bg-gray-700/50"
      style={indent(@depth, 24)}
    >
      <span class="font-mono font-medium text-gray-900 dark:text-white">
        {Grid.key_of(@entry, record)}
      </span>
      <span
        :for={field <- Enum.reject(@entry.list_fields, &(&1 == @entry.lookup_key))}
        class="truncate text-gray-600 dark:text-gray-300"
      >
        {Grid.cell(record, field, @ref_labels)}
      </span>
      <span class="ml-auto">
        <.record_actions
          entry={@entry}
          record={record}
          can_write={@can_write}
          ui_ctx={@ui_ctx}
          prefix="tree-record"
        />
      </span>
    </div>
    """
  end

  attr :pair, :any, required: true
  attr :refs, :map, default: %{}
  attr :timezone, :string, required: true

  # Two versions side by side, older first (**Compare**).
  defp comparison(assigns) do
    {older, newer} = assigns.pair

    assigns =
      assign(assigns,
        older: older,
        newer: newer,
        rows: History.compare(older, newer, assigns.refs)
      )

    ~H"""
    <div id="history-comparison" class="alternera-card p-4">
      <div class="mb-3 flex items-center gap-2">
        <h3 class="text-sm font-semibold text-gray-900 dark:text-white">Comparison</h3>
        <span class="flex-1"></span>
        <button
          type="button"
          id="history-close-compare"
          phx-click="close_compare"
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Close
        </button>
      </div>
      <table class="alternera-table alternera-table-compact text-sm">
        <thead>
          <tr>
            <th>Field</th>
            <th>{History.action(@older)} {time(@older.version_inserted_at, @timezone)}</th>
            <th>{History.action(@newer)} {time(@newer.version_inserted_at, @timezone)}</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows} id={"compare-#{row.field}"} data-differs={to_string(row.differs?)}>
            <td class="font-mono">
              {row.field}
              <.alternera_badge :if={row.differs?} color="amber">differs</.alternera_badge>
            </td>
            <td class={["font-mono", row.differs? && "font-semibold"]}>{History.text(row.a)}</td>
            <td class={["font-mono", row.differs? && "font-semibold"]}>{History.text(row.b)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  @doc false
  def action_color(%{version_action_type: :create}), do: "green"
  def action_color(%{version_action_type: :destroy}), do: "red"
  def action_color(_version), do: "blue"

  @doc false
  def time(timestamp, timezone), do: FormatHelpers.format_timestamp(timestamp, timezone)

  @doc false
  def deleted_key(entry, version) do
    case entry.lookup_key && History.snapshot(version)[to_string(entry.lookup_key)] do
      nil -> to_string(version.version_source_id)
      key -> History.text(key)
    end
  end

  @doc false
  def sort_field(%{sort: {field, _dir}}), do: String.to_existing_atom(field)
  def sort_field(_grid), do: nil

  @doc false
  def sort_direction(%{sort: {_field, dir}}), do: dir
  def sort_direction(_grid), do: :asc

  @doc false
  # The placeholder's list of the columns a simple search looks in.
  def search_in_text(entry, search_in) do
    labels = Map.new(Grid.columns(entry), &{to_string(&1.field), &1.label})
    Enum.map_join(search_in, ", ", &Map.get(labels, &1, &1))
  end

  @doc false
  # The columns the tree does not group by yet.
  def unused_group_keys(entry, grid),
    do: Enum.reject(Grid.columns(entry), &(to_string(&1.field) in grid.group_by))

  @doc false
  def errors_of(row), do: Enum.map_join(row.errors, "; ", &message/1)

  @doc false
  def upload_error(:too_large), do: "The file is larger than 5 MB."
  def upload_error(:not_accepted), do: "Choose a .csv file."
  def upload_error(:too_many_files), do: "Choose one file."
  def upload_error(error), do: inspect(error)
end
