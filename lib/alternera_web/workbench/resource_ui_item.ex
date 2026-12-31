defmodule AlterneraWeb.Workbench.ResourceUiItem do
  @moduledoc """
  A resource package's own Workbench item (`workbench_item :id, "Label", M`
  in a resource's `ui` or a domain's `alternera_ui`) as a Workbench tab
  (`AlterneraWeb.Workbench.Item`): one item type for every package,
  which mounts the package's surface (`Alternera.Resource.UI`) and
  answers what it asks of its host.

  ## Keys

  `"resource-ui:<tenant id>:<owner>:<item id>"`, the owner a package's id
  (`finance`) for a domain's item or a resource's name
  (`finance.unit_of_measure`) for a resource's, and `?arg=<value>` after it
  for what the item was opened on (`UI.open(ctx, {:workbench, :converter,
  "KG"})`). Two args are two tabs. The tenant is in the key
  (`Workbench.open/3` with `tenant: :key`); `load/2` reads it as the
  signed-in user, refused without a role in that tenant.

  ## The tab

  The state holds the surface's context (`place: :workbench`, `key:
  {:workbench, tab key}`), its `params` and title, and the components that
  subscribed to a topic. A component runs in the Workbench's process, so
  its requests (`{:alternera_resource_ui, key, request}`) reach the
  Workbench, which offers them to the tabs (`handle_info/3`):

    * `put_params` becomes the tab's `params`, and the key a reload opens
      (`storage_key/1`) carries them as `p_<name>` query keys;
    * `flash` a toast, `set_title` the tab's title;
    * `subscribe` subscribes the Workbench's process to the topic (once:
      it unsubscribes first) and keeps the component; a broadcast goes to
      each tab's own components, and every tab sees it (the item answers
      `:unhandled` after delivering, so the Workbench offers it on);
    * `open` navigates the page behind, or opens another tab;
    * `records_changed` is nothing here: the tab shows no host table.

  A component asks under its context's key, the tab's key without the
  `p_` params, so a tab a reload restored still answers. A tab no longer
  drawn forgets its components and leaves each topic no other open tab
  hears (`deactivate/2`); an open tab of the same item and `arg` answers
  another open of it (`open_key/2`). A
  resource's item gets an `Alternera.Resource.UI.ActionRunner` beside
  it, so its action buttons work as on the Resources page.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  alias Alternera.Resource.Info
  alias Alternera.Resource.UI.ActionRunner
  alias Alternera.Resource.UI.Context, as: UIContext
  alias Alternera.Resources.Host
  alias Alternera.Resources.Registry
  alias Alternera.Resources.UIHost
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers
  alias AlterneraWeb.Workbench

  @log "[Workbench.ResourceUiItem]"

  # ---- Keys ------------------------------------------------------------------

  @doc """
  The key of the tab of `item_id` that `owner` (a package id or a resource
  name) declares, in `tenant_id`, opened on `arg` (nil for none).
  """
  @spec key(String.t(), String.t(), atom() | String.t(), term()) :: String.t()
  def key(tenant_id, owner, item_id, arg \\ nil) do
    base = "resource-ui:#{tenant_id}:#{owner}:#{item_id}"

    if arg in [nil, ""],
      do: base,
      else: base <> "?" <> URI.encode_query(%{"arg" => to_string(arg)})
  end

  @doc """
  The key of `item_id` as seen from a component's context: the context's
  resource's item when it declares one by that id, else its package's.
  `:error` when neither does.
  """
  @spec key_for(UIContext.t(), atom(), term()) :: {:ok, String.t()} | :error
  def key_for(%UIContext{} = ctx, item_id, arg) do
    resource_owner =
      with %{name: name, module: module} <- ctx.resource,
           true <- Enum.any?(Info.ui(module).workbench_items, &(&1.id == item_id)) do
        name
      else
        _no -> nil
      end

    cond do
      resource_owner ->
        {:ok, key(ctx.tenant_id, resource_owner, item_id, arg)}

      match?({:ok, _owner, _item}, find_item(ctx.package_id, to_string(item_id))) ->
        {:ok, key(ctx.tenant_id, ctx.package_id, item_id, arg)}

      true ->
        :error
    end
  end

  # ---- Item ------------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "resource-ui"

  @impl Workbench.Item
  def valid_id?(id), do: parse_id(id) != :error

  # `<tenant>:<owner>:<item>` and an optional query (`arg`, `p_<name>`).
  defp parse_id(id) do
    {path, query} =
      case String.split(id, "?", parts: 2) do
        [path, query] -> {path, URI.decode_query(query)}
        [path] -> {path, %{}}
      end

    with [tenant_id, owner, item_id] <- String.split(path, ":"),
         {:ok, _uuid} <- Ecto.UUID.cast(tenant_id),
         true <- owner != "" and item_id != "" do
      params = for {"p_" <> name, value} <- query, into: %{}, do: {name, value}

      {:ok,
       %{tenant_id: tenant_id, owner: owner, item_id: item_id, arg: query["arg"], params: params}}
    else
      _not_a_key -> :error
    end
  end

  @impl Workbench.Item
  def path(id) do
    {:ok, %{tenant_id: tenant_id, owner: owner, item_id: item_id} = parsed} = parse_id(id)
    params = for {name, value} <- parsed.params, do: {"p_" <> name, value}

    {"/resources/items/#{URI.encode(owner, &URI.char_unreserved?/1)}/" <>
       URI.encode(item_id, &URI.char_unreserved?/1),
     [{"arg", parsed.arg}] ++ params ++ [{"tenant_id", tenant_id}]}
  end

  @impl Workbench.Item
  def load(id, %{current_user: user} = load_ctx) do
    with {:ok, parsed} <- parse_id(id),
         true <- Alternera.Resources.available?() || {:error, "resources are not licensed"},
         true <-
           readable?(user, parsed.tenant_id) || {:error, "no role in tenant #{parsed.tenant_id}"},
         {:ok, owner, item} <- find_item(parsed.owner, parsed.item_id),
         ctx = context(user, load_ctx, parsed, owner),
         {:ok, surface_state} <- surface_load(item.module, parsed.arg, ctx) do
      {:ok,
       %{
         tenant_id: parsed.tenant_id,
         owner: parsed.owner,
         item: item,
         arg: parsed.arg,
         params: parsed.params,
         surface_state: surface_state,
         title: surface_title(item, surface_state),
         ctx: ctx,
         subscriptions: %{},
         asking: nil
       }}
    else
      :error -> {:error, "not a resource UI key"}
      {:error, reason} -> {:error, reason}
    end
  end

  # The surface's optional `load/2` and `title/1` (`Alternera.Resource.UI.Surface`).
  defp surface_load(module, arg, ctx) do
    if exports?(module, :load, 2) do
      case module.load(arg, ctx) do
        {:ok, state} -> {:ok, state}
        {:error, message} -> {:error, "#{inspect(module)}.load/2: #{message}"}
      end
    else
      {:ok, nil}
    end
  end

  defp surface_title(item, surface_state) do
    if exports?(item.module, :title, 1),
      do: item.module.title(surface_state),
      else: item.label
  end

  # An optional callback, asked whatever ran first: in development a module
  # loads on its first call, and `function_exported?/3` alone says false for
  # one not loaded yet.
  defp exports?(module, fun, arity),
    do: Code.ensure_loaded?(module) and function_exported?(module, fun, arity)

  defp readable?(user, tenant_id),
    do: Host.system_actor?(user) or Host.role_allows?(user, tenant_id, :read)

  # The owner's declared item: `{:ok, owner, item}` with `owner` the
  # resource's registry entry or `{:package, domain}`.
  defp find_item(owner, item_id) do
    case Registry.get(owner) do
      %{} = entry ->
        case Enum.find(entry.ui.workbench_items, &(to_string(&1.id) == item_id)) do
          nil -> {:error, "#{owner} declares no Workbench item #{item_id}"}
          item -> {:ok, entry, item}
        end

      nil ->
        with domain when is_atom(domain) and not is_nil(domain) <-
               Enum.find(Registry.domains(), &(&1.__resource_package__().id == owner)),
             %{} = item <-
               Enum.find(Info.package_ui(domain).workbench_items, &(to_string(&1.id) == item_id)) do
          {:ok, {:package, domain}, item}
        else
          nil -> {:error, "no package or resource #{owner} declares Workbench item #{item_id}"}
        end
    end
  end

  defp context(user, load_ctx, parsed, owner) do
    {package_id, resource} =
      case owner do
        {:package, domain} -> {domain.__resource_package__().id, nil}
        entry -> {entry.package_id, UIContext.resource(entry.module)}
      end

    tab_key = key(parsed.tenant_id, parsed.owner, parsed.item_id, parsed.arg)

    %UIContext{
      tenant_id: parsed.tenant_id,
      actor: user,
      package_id: package_id,
      resource: resource,
      timezone: TimezoneHelpers.user_timezone(user),
      path: load_ctx[:page_url],
      key: {:workbench, tab_key},
      can_write?: AlterneraWeb.ResourcesLive.can_write?(user, parsed.tenant_id),
      available?: Alternera.Resources.available?(),
      place: :workbench
    }
  end

  @impl Workbench.Item
  def title(%{title: title}), do: title

  @impl Workbench.Item
  def heading(%{title: title, item: item}),
    do: if(title == item.label, do: title, else: "#{item.label} · #{title}")

  @impl Workbench.Item
  def storage_key(%{tenant_id: tenant_id, owner: owner, item: item, arg: arg, params: params}) do
    query =
      Map.merge(
        if(arg in [nil, ""], do: %{}, else: %{"arg" => arg}),
        Map.new(params, fn {k, v} -> {"p_" <> k, v} end)
      )

    base = "resource-ui:#{tenant_id}:#{owner}:#{item.id}"
    if query == %{}, do: base, else: base <> "?" <> URI.encode_query(query)
  end

  # The open tab of the same item, opened on the same arg in the same
  # tenant, answers a request whatever params either key carries: a tab a
  # reload restored has them in its key, a Convert link does not.
  @impl Workbench.Item
  def open_key(id, tabs) do
    case parse_id(id) do
      {:ok, wanted} ->
        Enum.find_value(tabs, fn
          %{type: __MODULE__, key: key, state: %{} = state} ->
            if same_item?(state, wanted), do: key

          _other ->
            nil
        end)

      :error ->
        nil
    end
  end

  defp same_item?(state, wanted) do
    state.tenant_id == wanted.tenant_id and state.owner == wanted.owner and
      to_string(state.item.id) == wanted.item_id and blank(state.arg) == blank(wanted.arg)
  end

  defp blank(value) when value in [nil, ""], do: nil
  defp blank(value), do: value

  # A tab no longer drawn forgets its components, and the Workbench's
  # process leaves each topic no other open tab's components still hear
  # (one subscription per topic in the process, `request/2`).
  @impl Workbench.Item
  def deactivate(%{key: key, state: state}, tabs) do
    heard =
      for %{type: __MODULE__, key: other, state: %{subscriptions: subs}} <- tabs,
          other != key,
          {topic, cids} <- subs,
          MapSet.size(cids) > 0,
          into: MapSet.new(),
          do: topic

    for topic <- Map.keys(state.subscriptions), topic not in heard, do: UIHost.unsubscribe(topic)
    %{state | subscriptions: %{}}
  end

  # The surface's `request_close/1`, whose question the tab shows.
  @impl Workbench.Item
  def request_close(%{state: state}) do
    module = state.item.module

    with true <- exports?(module, :request_close, 1),
         {:ask, question} <- module.request_close(state.surface_state) do
      {:ask, %{state | asking: question}}
    else
      _close -> :close
    end
  end

  @impl Workbench.Item
  def closing?(state), do: state.asking != nil

  # A component asks under its context's key, the tab's key without the
  # params (`context/4`): a tab a reload restored has them in its own key.
  @impl Workbench.Item
  def handle_info(
        {:alternera_resource_ui, key, request},
        %{state: %{ctx: %UIContext{key: key}} = state},
        _ctx
      ),
      do: request(state, request)

  # Every tab delivers to its own components and lets the next tab see it.
  def handle_info({:alternera_resource_ui_broadcast, topic, message}, %{state: state}, _ctx) do
    for cid <- Map.get(state.subscriptions, topic, []), do: send_update(cid, message: message)
    :unhandled
  end

  def handle_info(_message, _tab, _ctx), do: :unhandled

  defp request(state, {:put_params, params}) do
    params = for {k, v} <- params, v not in [nil, ""], into: %{}, do: {k, to_string(v)}
    {:ok, %{state | params: params}, [:persist]}
  end

  defp request(state, {:notify, kind, message}), do: {:ok, state, [{:notify, kind, message}]}
  defp request(state, {:set_title, title}), do: {:ok, %{state | title: title}, []}
  defp request(state, :records_changed), do: {:ok, state, []}

  defp request(state, {:subscribe, topic, cid}) do
    # One subscription per topic in this process, however many tabs ask; a
    # topic it already hears is kept as it is, so no broadcast is missed.
    case if(UIHost.subscribed?(topic), do: :ok, else: UIHost.subscribe(topic)) do
      :ok ->
        recipients = state.subscriptions |> Map.get(topic, MapSet.new()) |> MapSet.put(cid)
        {:ok, %{state | subscriptions: Map.put(state.subscriptions, topic, recipients)}, []}

      {:error, error} ->
        Logger.error("#{@log} Subscribing to #{topic} failed: #{inspect(error)}")
        {:ok, state, [{:notify, :error, "Live updates could not start"}]}
    end
  end

  defp request(state, {:open, {:workbench, item_id, arg}}) do
    case key_for(state.ctx, item_id, arg) do
      {:ok, key} ->
        send(self(), {:workbench_open, key, nil})
        {:ok, state, []}

      :error ->
        Logger.warning("#{@log} #{state.owner} declares no Workbench item #{inspect(item_id)}")
        {:ok, state, [{:notify, :error, "That Workbench item does not exist"}]}
    end
  end

  defp request(state, {:open, {:resource, module}}) do
    case Enum.find(Registry.all(), &(&1.module == module)) do
      nil -> {:ok, state, [{:notify, :error, "That resource is not hosted here"}]}
      entry -> {:ok, state, [navigate(state, "/resources/#{entry.name}")]}
    end
  end

  defp request(state, {:open, {:page, page_id}}) do
    {:ok, state, [navigate(state, "/resources/#{state.ctx.package_id}/pages/#{page_id}")]}
  end

  defp request(state, {:open, target}) do
    Logger.warning("#{@log} Cannot open #{inspect(target)} from a Workbench tab")
    {:ok, state, [{:notify, :error, "The Workbench cannot open that"}]}
  end

  defp request(state, other) do
    Logger.warning("#{@log} Unknown request from a package component: #{inspect(other)}")
    {:ok, state, []}
  end

  # The page behind, in the tab's tenant (`?tenant_id=`), whatever tenant
  # the page showed: what the tab read is that tenant's.
  defp navigate(state, path) do
    href = AlterneraWeb.ResourcesLive.href(%{"tenant_id" => state.tenant_id}, path)
    {:push_event, "workbench:navigate", %{href: href}}
  end

  attr :state, :map, required: true
  attr :target, :string, required: true

  @impl Workbench.Item
  # Called with a plain map; the item's own buttons are its surface's.
  def actions(assigns) do
    ~H""
  end

  # ---- Component ---------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, pane: pane} = assigns

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:pane, assigns[:pane] || 0)
     |> assign(:state, tab.state)
     |> assign(:prefix, Workbench.dom_prefix(pane) <> "rui-")}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={Workbench.item_dom_id(@key, @pane)} data-workbench-item={@key} class="space-y-3">
      <.callout :if={@state.asking} id={@prefix <> "closing"} kind={:warning}>
        {@state.asking}
        <div class="mt-2 flex gap-2">
          <button
            type="button"
            id={@prefix <> "close-anyway"}
            class="alternera-btn alternera-btn-danger alternera-btn-sm"
            phx-click="close_anyway"
            phx-target={@myself}
          >
            Close anyway
          </button>
          <button
            type="button"
            id={@prefix <> "keep-open"}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            phx-click="keep_open"
            phx-target={@myself}
          >
            Keep open
          </button>
        </div>
      </.callout>
      <.live_component
        module={@state.item.module}
        id={@prefix <> "surface-" <> Integer.to_string(:erlang.phash2(@key))}
        prefix={@prefix}
        ctx={@state.ctx}
        params={@state.params}
        arg={@state.arg}
        state={@state.surface_state}
      />
      <.live_component
        :if={@state.ctx.resource}
        module={ActionRunner}
        id={@prefix <> "actions-" <> Integer.to_string(:erlang.phash2(@key))}
        ctx={@state.ctx}
      />
    </div>
    """
  end

  @impl Phoenix.LiveComponent
  def handle_event("close_anyway", _params, socket) do
    send(self(), {:workbench_close, socket.assigns.key})
    {:noreply, socket}
  end

  def handle_event("keep_open", _params, socket) do
    state = %{socket.assigns.state | asking: nil}
    send(self(), {:workbench_item_state, socket.assigns.key, state})
    {:noreply, assign(socket, :state, state)}
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "#{@log} Ignoring #{inspect(event)} (#{inspect(params)}): the surface has its own"
    )

    {:noreply, socket}
  end
end
