defmodule ReactiveProxyWeb.WorkbenchLive do
  @moduledoc """
  The Workbench (a spike, `docs/WORKBENCH_DESIGN.md`, `ReactiveProxyWeb.Workbench`):
  tabs above whatever page is showing, kept while the user moves between
  pages.

  ## Where it lives

  The root layout renders it with `live_render(@conn, …)` for a signed-in
  user on a page of the `:authenticated_routes` live_session, outside the
  page's own LiveView. It is a root LiveView of its own: a live navigation
  replaces only the page's LiveView (`replaceMain` in LiveView's client), so
  this one is not remounted and its process keeps the tabs. A navigation to
  another live_session is a full page load, which mounts it again; so is a
  reload. LiveView does not run the live_session's `on_mount` hooks on this
  view's connected mount (it is not mounted at the router), so the user is
  checked here (`on_mount/4` below).

  Because it is not marked sticky, a `push_navigate` from this process would
  stop it. It never navigates itself: the `Workbench` hook does, on the
  client (`Workbench.navigate/3`).

  ## State

  `ReactiveProxyWeb.Workbench.Tabs`: the tabs, the selected key and whether
  it is minimised. Only the selected tab's item component is rendered; the
  others keep their state here. Nothing is in the URL or in the history:
  the hook mirrors the keys (`Tabs.to_storage/1`) to sessionStorage under
  the user's id on every change, and hands them back on mount, when each
  tab is read again.

  A lone tab's frame is centred; from the second tab on it is pinned
  (`pinned?`, rendered as `reactive_modal`'s `pin` and as `data-pinned` on
  the hook's element, which is there while minimised too). The hook keeps
  the frame's top-left corner where the lone tab's was, also across a
  reload, until the Workbench is empty again.

  ## Items that ask before closing

  An item may ask before its tab closes (`Item.request_close/1`, the test
  editor with unsaved changes): the tab's ×, the frame's Close, its
  backdrop and Escape then select that tab and show the item's question
  instead, and the tab closes when the item says so
  (`{:workbench_close, key}`). Close all closes the tabs in order up to the
  first one that asks, which is selected with its question; the tabs after
  it stay open.

  A request for a tab that is open selects it; what the request carries
  beside its key goes to the item first (`Item.reopen/2`: another preview
  exchange for an open pipeline editor).

  A message this view does not know is the items' (`Item.handle_info/3`):
  the selected tab is offered it first, then the others. A tab that stops
  being drawn (another one selected, closed, minimised, cleared) is told
  (`Item.deactivate/1`), so an editor's editing session is left while its
  draft stays.

  ## Replay

  The exchange item's Replay (`Workbench.ExchangeItem`) opens
  `Components.ReplayModal`, the monitor's Replay dialog, hosted here: the
  item sends `{:workbench_replay, attrs}` (the exchange, its tab's tenant
  and the masking that tab reads under), this view renders the component
  after its frame, so the dialog's modal lies over it, and opens it with
  `send_update/3` as the HTTP tab does. While it is open the frame has no
  Escape or backdrop of its own (both would close the selected tab under
  the dialog); the dialog says when it closes (`notify_close`) and the
  component goes. A tenant switch or a cleared Workbench drops it too.

  ## Tenant

  The page's tenant is per browser tab and lives in the page's URL
  (`?tenant_id=`, else the user's own), which this view never sees: the
  hook sends the URL after every navigation. A tab carries the tenant it
  opened in; a page that switches tenant clears the Workbench.
  """

  use ReactiveProxyWeb, :live_view

  require Logger

  import ReactiveProxyWeb.NotificationHelpers

  alias ReactiveProxyWeb.Components.ReplayModal
  alias ReactiveProxyWeb.LiveUserAuth
  alias ReactiveProxyWeb.Workbench
  alias ReactiveProxyWeb.Workbench.Item
  alias ReactiveProxyWeb.Workbench.Tabs

  on_mount {ReactiveProxyWeb.LiveSessionAuth, :default}
  on_mount {__MODULE__, :user}

  @doc """
  The Workbench's user check. A Workbench without a signed-in user (or with
  the feature off) renders nothing and does nothing; it never redirects,
  which would move the page it sits on. A user who must change their
  password first gets none either.
  """
  def on_mount(:user, _params, _session, socket) do
    user = socket.assigns[:current_user]

    active? =
      Workbench.enabled?() and not is_nil(user) and Map.get(user, :must_change_password) != true

    {:cont, assign(socket, :active?, active?)}
  end

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:tabs, Tabs.new())
      |> assign(:page_url, nil)
      |> assign(:page_tenant_param, nil)
      |> assign(:page_tenant_id, nil)
      |> assign(:replay, nil)
      |> assign(:mounted_at, System.system_time(:millisecond))

    socket =
      if socket.assigns.active? do
        user = socket.assigns.current_user

        if connected?(socket) do
          _ = Workbench.register(transport_pid(socket))
          Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "user_status:#{user.id}")
        end

        socket
        |> assign(:page_tenant_id, user.current_tenant_id)
        |> assign(:timezone, Map.get(user, :timezone) || "UTC")
      else
        socket
      end

    {:ok, socket, layout: false}
  end

  @impl true
  def render(%{active?: false} = assigns) do
    ~H"""
    <div id="workbench-off" hidden></div>
    """
  end

  def render(assigns) do
    assigns = assign(assigns, :selected, Tabs.selected(assigns.tabs))

    ~H"""
    <div
      id="workbench"
      phx-hook="Workbench"
      data-user-id={@current_user.id}
      data-mounted-at={@mounted_at}
      data-pinned={to_string(@tabs.pinned?)}
      data-pin-at-top={to_string(Tabs.at_top?(@tabs))}
    >
      <button
        :if={@selected && @tabs.minimised?}
        type="button"
        id="workbench-pill"
        phx-click="restore"
        aria-label={"Restore the Workbench (#{length(@tabs.tabs)} open)"}
        class="rp-btn rp-btn-secondary rp-btn-sm fixed bottom-4 right-4 z-[60] shadow-lg"
      >
        <.icon name="hero-briefcase" class="w-4 h-4 mr-1.5" /> Workbench · {length(@tabs.tabs)}
      </button>

      <.reactive_modal
        :if={@selected && !@tabs.minimised?}
        id="workbench-modal"
        title={if(own_heading?(@selected), do: "", else: heading(@selected))}
        aria_label={heading(@selected)}
        float_header={own_heading?(@selected)}
        size="full"
        pin={@tabs.pinned?}
        on_cancel={if(@replay, do: nil, else: "close_selected")}
      >
        <:tab_bar>
          <nav aria-label="Workbench tabs" class="flex min-w-0 flex-wrap items-center gap-1">
            <ol id="workbench-tabs" class="flex min-w-0 flex-1 flex-wrap items-center gap-1">
              <li
                :for={{tab, index} <- Enum.with_index(@tabs.tabs)}
                id={"workbench-tab-#{index}"}
                data-workbench-tab={tab.key}
                data-selected={to_string(tab.key == @tabs.selected)}
                class={[
                  "flex min-w-0 max-w-[16rem] items-center rounded border text-xs",
                  if(tab.key == @tabs.selected,
                    do:
                      "border-blue-300 bg-blue-50 text-blue-800 dark:border-blue-700 dark:bg-blue-900/30 dark:text-blue-200",
                    else:
                      "border-gray-200 bg-white text-gray-700 hover:bg-gray-50 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700"
                  )
                ]}
              >
                <button
                  type="button"
                  id={"workbench-tab-#{index}-select"}
                  phx-click="select"
                  phx-value-key={tab.key}
                  aria-current={if(tab.key == @tabs.selected, do: "page")}
                  title={heading(tab)}
                  class="min-w-0 truncate px-2 py-1 text-left font-medium"
                >
                  {tab.title}
                </button>
                <button
                  type="button"
                  id={"workbench-tab-#{index}-close"}
                  phx-click="close"
                  phx-value-key={tab.key}
                  aria-label={"Close #{tab.title}"}
                  title={"Close #{tab.title}"}
                  class="shrink-0 rounded px-1 py-1 text-gray-500 hover:text-gray-900 dark:text-gray-400 dark:hover:text-gray-100"
                >
                  <.icon name="hero-x-mark" class="size-3.5" />
                </button>
              </li>
            </ol>
            <button
              type="button"
              id="workbench-minimise"
              phx-click="minimise"
              title="Minimise Workbench"
              class="rp-btn rp-btn-secondary rp-btn-xs shrink-0"
            >
              Minimise
            </button>
            <button
              type="button"
              id="workbench-close-all"
              phx-click="close_all"
              class="rp-btn rp-btn-secondary rp-btn-xs shrink-0"
            >
              Close all
            </button>
          </nav>
        </:tab_bar>
        <:body>
          <.live_component
            module={@selected.type}
            id={"workbench-item:" <> @selected.key}
            tab={@selected}
            current_user={@current_user}
            timezone={@timezone}
            return_to={@page_url}
          />
        </:body>
        <:actions>
          {@selected.type.actions(%{
            state: @selected.state,
            target: "#" <> Workbench.item_dom_id(@selected.key)
          })}
          <button
            :if={not item_closing?(@selected)}
            type="button"
            id="workbench-close"
            phx-click="close_selected"
            class="rp-btn rp-btn-secondary w-full sm:w-auto"
          >
            Close
          </button>
        </:actions>
      </.reactive_modal>

      <%!-- After the frame, so the dialog's modal lies over it. --%>
      <.live_component
        :if={@replay}
        module={ReplayModal}
        id="workbench-replay-modal"
        current_user={@current_user}
        tenant_admin={@replay.tenant_admin}
        tenant_id={@replay.tenant_id}
        masking_enabled={@replay.masking_enabled}
        masking_permitted={@replay.masking_permitted}
        mask_headers={@replay.mask_headers}
        mask_query_params={@replay.mask_query_params}
        notify_close={true}
      />
    </div>
    """
  end

  # ---- From the hook --------------------------------------------------------

  # The hook's first word after mounting: the page's URL and what this
  # browser tab kept of the tabs before a reload (nil when nothing). The
  # tabs of another tenant than the page's are dropped; the rest are read
  # again, and a tab that no longer opens is dropped with its reason logged.
  # A tab opened before this word (a deep link the page sent through the
  # registry) is kept after them and stays selected, rather than replacing
  # what was stored.
  @impl true
  def handle_event("init", params, %{assigns: %{active?: true}} = socket) do
    socket = put_page(socket, params["url"])
    stored = params["stored"]

    socket =
      if is_map(stored),
        do: restore(socket, stored),
        else: socket

    {:noreply, persist(socket)}
  end

  # The page moved (a live navigation or patch). A switch of tenant clears
  # the Workbench: its tabs were read in the tenant the page left.
  def handle_event("page", %{"url" => url}, %{assigns: %{active?: true}} = socket) do
    {:noreply, put_page(socket, url)}
  end

  # A link marked `data-workbench-open`, in the page's tenant.
  def handle_event("open", %{"item" => key}, %{assigns: %{active?: true}} = socket) do
    {:noreply, open_item(socket, key, socket.assigns.page_tenant_id)}
  end

  def handle_event("select", %{"key" => key}, socket),
    do: {:noreply, change(socket, &Tabs.select(&1, key))}

  def handle_event("close", %{"key" => key}, socket),
    do: {:noreply, request_close(socket, key)}

  # The frame's ×, its Close button, its backdrop and Escape: the selected
  # tab closes (or its item asks first). Escape does nothing while
  # minimised: the frame, which listens for it, is not on the page then.
  def handle_event("close_selected", _params, socket) do
    case socket.assigns.tabs.selected do
      nil -> {:noreply, socket}
      key -> {:noreply, request_close(socket, key)}
    end
  end

  # Every tab closes, in order, up to the first whose item asks; that one is
  # selected with its question, and it and the tabs after it stay open.
  def handle_event("close_all", _params, socket) do
    tabs = socket.assigns.tabs.tabs

    asking =
      Enum.find_value(tabs, fn tab ->
        case ask_close(tab) do
          :close -> nil
          {:ask, state} -> {tab.key, state}
        end
      end)

    case asking do
      nil ->
        {:noreply, change(socket, &Tabs.close_all/1)}

      {key, state} ->
        before = Enum.take_while(tabs, &(&1.key != key))

        socket =
          socket
          |> assign(:tabs, Tabs.put_state(socket.assigns.tabs, key, state))
          |> change(fn tabs ->
            before
            |> Enum.reduce(tabs, &Tabs.close(&2, &1.key))
            |> Tabs.select(key)
            |> Tabs.restore()
          end)

        {:noreply, socket}
    end
  end

  def handle_event("minimise", _params, socket),
    do: {:noreply, change(socket, &Tabs.minimise/1)}

  def handle_event("restore", _params, socket),
    do: {:noreply, change(socket, &Tabs.restore/1)}

  def handle_event(event, params, socket) do
    Logger.warning(
      "[Workbench] Ignoring #{inspect(event)} (#{inspect(params)}) " <>
        if(socket.assigns.active?, do: "", else: "on an inactive Workbench")
    )

    {:noreply, socket}
  end

  # ---- From the page and the items -----------------------------------------

  # `Workbench.open/2` from a LiveView of the page, in the page's tenant.
  @impl true
  def handle_info({:workbench_open, key, tenant_id}, %{assigns: %{active?: true}} = socket) do
    socket =
      if tenant_id && tenant_id != socket.assigns.page_tenant_id,
        do: switch_tenant(socket, tenant_id),
        else: socket

    {:noreply, open_item(socket, key, socket.assigns.page_tenant_id)}
  end

  # The selected item's component changed its state (a member opened).
  def handle_info({:workbench_item_state, key, state}, socket),
    do: {:noreply, assign(socket, :tabs, Tabs.put_state(socket.assigns.tabs, key, state))}

  # An item closes its own tab: its question was answered with a close.
  def handle_info({:workbench_close, key}, socket),
    do: {:noreply, change(socket, &Tabs.close(&1, key))}

  # The exchange item's Replay: the Replay dialog, hosted here, rendered
  # with the tab's tenant and masking and then opened on the exchange (the
  # update reaches the component after this render has mounted it).
  def handle_info({:workbench_replay, %{exchange_id: exchange_id} = replay}, socket) do
    send_update(ReplayModal,
      id: "workbench-replay-modal",
      open_exchange: exchange_id,
      current_user: socket.assigns.current_user,
      tenant_id: replay.tenant_id,
      masking_enabled: replay.masking_enabled,
      masking_permitted: replay.masking_permitted,
      mask_headers: replay.mask_headers,
      mask_query_params: replay.mask_query_params
    )

    {:noreply, assign(socket, :replay, replay)}
  end

  def handle_info({ReplayModal, :closed, _id}, socket),
    do: {:noreply, assign(socket, :replay, nil)}

  # An item moved the page behind to one of its dialogs (`Workbench.navigate/3`).
  def handle_info(:workbench_minimise, socket),
    do: {:noreply, change(socket, &Tabs.minimise/1)}

  # The account was disabled or its sessions revoked: the page goes to
  # sign-in (LiveUserAuth) and nothing of the Workbench may survive it.
  def handle_info(message, socket) when message in [:user_disabled, :sessions_revoked] do
    Logger.info("[Workbench] #{message} for the signed-in user; clearing the Workbench")

    {:noreply,
     socket
     |> assign(:replay, nil)
     |> change(&Tabs.close_all/1)
     |> push_event("workbench:clear", %{})}
  end

  def handle_info({:workbench_open, key, _tenant_id}, socket) do
    Logger.warning("[Workbench] Ignoring an open of #{inspect(key)} on an inactive Workbench")
    {:noreply, socket}
  end

  # Anything else is the items' (`Item.handle_info/3`).
  def handle_info(message, socket) do
    case route_to_items(socket, message) do
      {:ok, socket} ->
        {:noreply, socket}

      :unhandled ->
        Logger.debug("[Workbench] No tab takes #{inspect(message, limit: 20)}")
        {:noreply, socket}
    end
  end

  # ---- Helpers ---------------------------------------------------------------

  defp change(socket, fun) do
    before = socket.assigns.tabs

    socket
    |> assign(:tabs, before |> fun.() |> deactivate_left(before))
    |> persist()
  end

  # The tab drawn before a change, when the change stops drawing it, lets go
  # of what its component held (`Item.deactivate/1`).
  defp deactivate_left(tabs, before) do
    left = Tabs.shown(before)

    with true <- not is_nil(left) and left != Tabs.shown(tabs),
         %{type: module} = tab <- Tabs.get(before, left),
         true <- implements?(module, :deactivate, 1) do
      state = module.deactivate(tab)
      if Tabs.open?(tabs, left), do: Tabs.put_state(tabs, left, state), else: tabs
    else
      _drawn_or_nothing_to_let_go -> tabs
    end
  end

  # Closes `key`, unless its item asks first: then the tab is selected (and
  # the Workbench shown) with the item's question.
  defp request_close(socket, key) do
    case Tabs.get(socket.assigns.tabs, key) do
      nil ->
        socket

      tab ->
        case ask_close(tab) do
          :close ->
            change(socket, &Tabs.close(&1, key))

          {:ask, state} ->
            socket
            |> assign(:tabs, Tabs.put_state(socket.assigns.tabs, key, state))
            |> change(&(&1 |> Tabs.select(key) |> Tabs.restore()))
        end
    end
  end

  defp ask_close(%{type: module} = tab) do
    if implements?(module, :request_close, 1), do: module.request_close(tab), else: :close
  end

  # The frame's heading and the tab's tooltip (`Item.heading/1`, else the label).
  defp heading(%{type: module, state: state, title: title}),
    do: if(implements?(module, :heading, 1), do: module.heading(state), else: title)

  # An item with a heading of its own (an editor): no frame title above it.
  defp own_heading?(%{type: module}),
    do: implements?(module, :own_heading?, 0) and module.own_heading?()

  defp item_closing?(%{type: module, state: state}),
    do: implements?(module, :closing?, 1) and module.closing?(state)

  # A message for the items: the selected tab first, then the others.
  defp route_to_items(socket, message) do
    %{tabs: tabs, current_user: user} = socket.assigns
    shown = Tabs.shown(tabs)
    {selected, others} = Enum.split_with(tabs.tabs, &(&1.key == tabs.selected))

    Enum.reduce_while(selected ++ others, :unhandled, fn %{type: module} = tab, :unhandled ->
      ctx = %{current_user: user, tenant_id: tab.tenant_id, shown?: tab.key == shown}

      with true <- implements?(module, :handle_info, 3),
           {:ok, state, effects} <- module.handle_info(message, tab, ctx) do
        {:halt, {:ok, apply_effects(socket, tab.key, state, effects)}}
      else
        _not_this_tab -> {:cont, :unhandled}
      end
    end)
  end

  # The tab's new state, then what its item asked for, in order.
  defp apply_effects(socket, key, state, effects) do
    socket = assign(socket, :tabs, Tabs.put_state(socket.assigns.tabs, key, state))

    {socket, _key} =
      Enum.reduce(effects, {socket, key}, fn
        :close, {socket, key} ->
          {change(socket, &Tabs.close(&1, key)), key}

        {:rekey, new_key}, {socket, key} ->
          {change(socket, &Tabs.rekey(&1, key, new_key)), new_key}

        {:notify, level, message}, {socket, key} ->
          {notify(socket, level, message), key}

        {:push_event, event, payload}, {socket, key} ->
          {push_event(socket, event, payload), key}

        :persist, {socket, key} ->
          {persist(socket), key}
      end)

    socket
  end

  defp notify(socket, :success, message), do: notify_success(socket, message)
  defp notify(socket, :error, message), do: notify_error(socket, message)
  defp notify(socket, :warning, message), do: notify_warning(socket, message)
  defp notify(socket, _info, message), do: notify_info(socket, message)

  defp implements?(module, function, arity), do: Item.implements?(module, function, arity)

  defp persist(socket) do
    push_event(socket, "workbench:persist", Tabs.to_storage(socket.assigns.tabs))
  end

  defp open_item(socket, key, tenant_id) do
    case open_key(socket.assigns.tabs, key) do
      nil -> load_and_open(socket, key, tenant_id)
      open -> socket |> reopen(open, key) |> change(&Tabs.open(&1, %{key: open}))
    end
  end

  # The open tab `open` answers the request `key`; what the request carries
  # beside the key (`Item.reopen/2`) goes into its state.
  defp reopen(socket, open, key) do
    %{type: module} = tab = Tabs.get(socket.assigns.tabs, open)

    with true <- implements?(module, :reopen, 2),
         {:ok, {^module, id}} <- Workbench.parse_key(key) do
      assign(socket, :tabs, Tabs.put_state(socket.assigns.tabs, open, module.reopen(id, tab)))
    else
      _nothing_more -> socket
    end
  end

  # The open tab that shows `key` already: the tab of that key, or the one
  # its item names (`Item.open_key/2`).
  defp open_key(tabs, key) do
    if Tabs.open?(tabs, key) do
      key
    else
      case Workbench.parse_key(key) do
        {:ok, {module, id}} ->
          if implements?(module, :open_key, 2), do: module.open_key(id, tabs.tabs)

        :error ->
          nil
      end
    end
  end

  defp load_and_open(socket, key, tenant_id) do
    case load_tab(socket, key, tenant_id) do
      {:ok, tab} ->
        change(socket, &Tabs.open(&1, tab))

      {:error, reason} ->
        Logger.warning("[Workbench] Could not open #{inspect(key)}: #{reason}")
        socket
    end
  end

  defp load_tab(socket, key, tenant_id) do
    with {:ok, {module, id}} <- parse(key),
         ctx = %{current_user: socket.assigns.current_user, tenant_id: tenant_id},
         {:ok, state} <- module.load(id, ctx) do
      key = if implements?(module, :key, 1), do: module.key(state), else: key

      {:ok,
       %{key: key, type: module, tenant_id: tenant_id, title: module.title(state), state: state}}
    end
  end

  defp parse(key) do
    case Workbench.parse_key(key) do
      {:ok, item} -> {:ok, item}
      :error -> {:error, "not a Workbench item"}
    end
  end

  # The tabs kept across a reload, read again in their order.
  defp restore(socket, stored) do
    tenant_id = socket.assigns.page_tenant_id

    tabs =
      (stored["items"] || [])
      |> Enum.flat_map(fn
        %{"key" => key, "tenant_id" => ^tenant_id} ->
          case load_tab(socket, key, tenant_id) do
            {:ok, tab} ->
              [tab]

            {:error, reason} ->
              Logger.warning("[Workbench] Not restoring #{inspect(key)}: #{reason}")
              []
          end

        item ->
          Logger.info(
            "[Workbench] Not restoring #{inspect(item)}: not of the page's tenant " <>
              inspect(tenant_id)
          )

          []
      end)
      |> Enum.uniq_by(& &1.key)

    state =
      Tabs.restored(
        tabs,
        stored["selected"],
        stored["minimised"] == true,
        stored["pinned"] == true
      )

    # The tabs opened before the restore, after the stored ones, the last
    # of them selected (it is what the user just asked for).
    current = socket.assigns.tabs

    state =
      current.tabs
      |> Enum.reject(&Tabs.open?(state, &1.key))
      |> Enum.reduce(state, &Tabs.open(&2, &1))
      |> then(&if(current.selected, do: Tabs.select(&1, current.selected), else: &1))

    assign(socket, :tabs, state)
  end

  # The page's URL, and from it the page's tenant: its `tenant_id`
  # parameter as `LiveUserAuth` resolves it, else the user's own. Read again
  # only when the parameter changes.
  defp put_page(socket, url) when is_binary(url) do
    uri = URI.parse(url)
    param = uri.query |> Kernel.||("") |> URI.decode_query() |> Map.get("tenant_id")
    path = uri.path || "/"
    socket = assign(socket, :page_url, path <> if(uri.query, do: "?" <> uri.query, else: ""))

    if param == socket.assigns.page_tenant_param do
      socket
    else
      tenant_id = resolve_tenant(socket.assigns.current_user, param)

      socket
      |> assign(:page_tenant_param, param)
      |> switch_tenant(tenant_id)
    end
  end

  defp put_page(socket, url) do
    Logger.warning("[Workbench] Ignoring a page URL that is not one: #{inspect(url)}")
    socket
  end

  defp switch_tenant(socket, tenant_id) do
    if tenant_id == socket.assigns.page_tenant_id do
      socket
    else
      socket =
        if Tabs.empty?(socket.assigns.tabs) do
          socket
        else
          Logger.info(
            "[Workbench] The page switched from tenant #{inspect(socket.assigns.page_tenant_id)} " <>
              "to #{inspect(tenant_id)}; clearing the Workbench"
          )

          change(socket, &Tabs.close_all/1)
        end

      socket
      |> assign(:replay, nil)
      |> assign(:page_tenant_id, tenant_id)
    end
  end

  defp resolve_tenant(user, param) when param in [nil, ""], do: user.current_tenant_id

  defp resolve_tenant(user, param) do
    case LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => param}, user) do
      {:ok, tenant} ->
        tenant.id

      {:error, reason} ->
        # The page itself refuses it the same way and falls back to the
        # user's own tenant (LiveUserAuth logs that too).
        Logger.warning(
          "[Workbench] The page's tenant_id #{inspect(param)} is refused (#{reason}); " <>
            "using the user's own"
        )

        user.current_tenant_id
    end
  end
end
