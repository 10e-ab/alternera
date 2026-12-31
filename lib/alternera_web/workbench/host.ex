defmodule AlterneraWeb.Workbench.Host do
  @moduledoc """
  What every place that shows an item (`AlterneraWeb.Workbench.Item`) does
  with it: reads it (`load/2`), names it (`heading/1`), draws its body and
  its buttons (`body/1`, `actions/1`), hands it messages
  (`handle_info/3`), subscribes to what its tenant's items hear of
  (`follow_tenant/1`) and asks whether leaving it would lose something
  (`unsaved?/1`, `keeps_draft?/1`).

  Two places do: a tab of the Workbench (`AlterneraWeb.WorkbenchLive`) and
  the item's own page (`AlterneraWeb.ItemLive`). An item is one module
  either way and is not told which of them it is in but by its `pane`: a
  pane's index in the Workbench, `:page` on its page, which gives its DOM
  ids a prefix of their own (`Workbench.dom_prefix/1`), since the Workbench
  can be over the page.
  """

  use Phoenix.Component

  import AlterneraWeb.NotificationHelpers

  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.Triggers
  alias Alternera.TenantFeatures
  alias AlterneraWeb.FeatureSurfaces
  alias AlterneraWeb.LiveUserAuth
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.Item

  @typedoc "An item that has been read: what `body/1`, `actions/1` and an item's callbacks take."
  @type tab :: %{
          key: String.t(),
          type: module(),
          tenant_id: String.t() | nil,
          title: String.t(),
          state: term()
        }

  @doc """
  Reads the item `key` names, as `ctx.current_user` in `ctx.tenant_id`.
  `{:error, {:turned_off, name}}` when the tenant turned its feature off;
  any other error is a reason for the log, which the caller writes.
  """
  @spec load(String.t(), Item.ctx()) :: {:ok, tab()} | {:error, term()}
  def load(key, %{current_user: user, tenant_id: tenant_id} = ctx) do
    with {:ok, {module, id}} <- parse(key),
         :ok <- feature_on(tenant_id, key),
         {:ok, state} <- module.load(id, ctx),
         :ok <- item_tenant_permitted(user, state, tenant_id) do
      key = if Item.implements?(module, :key, 1), do: module.key(state), else: key

      {:ok,
       %{key: key, type: module, tenant_id: tenant_id, title: module.title(state), state: state}}
    end
  end

  @doc "The item's full name: `Item.heading/1`, else its label."
  @spec heading(tab()) :: String.t()
  def heading(%{type: module, state: state, title: title}),
    do: if(Item.implements?(module, :heading, 1), do: module.heading(state), else: title)

  @doc """
  Offers `message` to the item: `Item.handle_info/3`'s answer, the item's
  new state and what it asks of the place it is in, or `:unhandled`.
  """
  @spec handle_info(term(), tab(), map()) :: {:ok, term(), [term()]} | :unhandled
  def handle_info(message, %{type: module} = tab, ctx) do
    if Item.implements?(module, :handle_info, 3),
      do: module.handle_info(message, tab, ctx),
      else: :unhandled
  end

  @doc "Whether the item holds changes not saved: it would ask before closing (`Item.request_close/1`)."
  @spec unsaved?(tab()) :: boolean()
  def unsaved?(%{type: module} = tab),
    do:
      Item.implements?(module, :request_close, 1) and
        match?({:ask, _state}, module.request_close(tab))

  @doc "Whether those changes are kept on the server when the item is left (`Item.keeps_draft?/1`)."
  @spec keeps_draft?(tab()) :: boolean()
  def keeps_draft?(%{type: module} = tab),
    do: Item.implements?(module, :keeps_draft?, 1) and module.keeps_draft?(tab)

  @doc """
  Subscribes the calling process to what `tenant_id`'s items hear of: its
  pipelines, requests' drafts, triggers, registry schemas, API definitions
  and pipeline tests, whoever changes them.
  """
  @spec follow_tenant(String.t()) :: :ok
  def follow_tenant(tenant_id),
    do: Enum.each(topics(tenant_id), &Phoenix.PubSub.subscribe(Alternera.PubSub, &1))

  @doc "Ends `follow_tenant/1`."
  @spec unfollow_tenant(String.t()) :: :ok
  def unfollow_tenant(tenant_id),
    do: Enum.each(topics(tenant_id), &Phoenix.PubSub.unsubscribe(Alternera.PubSub, &1))

  defp topics(tenant_id) do
    [
      "pipelines:#{tenant_id}",
      RequestDraft.topic(tenant_id),
      Triggers.tenant_topic(tenant_id),
      SchemaRegistry.topic(tenant_id),
      ApiDefinitions.topic(tenant_id),
      "pipeline_tests:#{tenant_id}"
    ]
  end

  @doc "The toast of an item's `{:notify, level, message}`."
  @spec notify(Phoenix.LiveView.Socket.t(), atom(), String.t()) :: Phoenix.LiveView.Socket.t()
  def notify(socket, :success, message), do: notify_success(socket, message)
  def notify(socket, :error, message), do: notify_error(socket, message)
  def notify(socket, :warning, message), do: notify_warning(socket, message)
  def notify(socket, _info, message), do: notify_info(socket, message)

  attr :tab, :map, required: true
  attr :pane, :any, required: true, doc: "the pane's index, or `:page`"
  attr :in_frame?, :boolean, default: false, doc: "the frame shows the item's `title_center/1`"
  attr :current_user, :any, required: true
  attr :timezone, :string, required: true
  attr :return_to, :string, default: nil
  attr :shown, :list, default: [], doc: "for a search: the keys the other panes show"

  @doc "The item itself: its module, as the live component it is."
  def body(assigns) do
    ~H"""
    <.live_component
      module={@tab.type}
      id={"workbench-item:" <> @tab.key}
      tab={@tab}
      pane={@pane}
      in_frame?={@in_frame?}
      current_user={@current_user}
      timezone={@timezone}
      return_to={@return_to}
      shown={@shown}
    />
    """
  end

  attr :tab, :map, required: true
  attr :pane, :any, required: true, doc: "the pane's index, or `:page`"

  @doc "The item's buttons (`Item.actions/1`), the main one first."
  def actions(assigns) do
    ~H"""
    {@tab.type.actions(%{
      state: @tab.state,
      target: "#" <> Workbench.item_dom_id(@tab.key, @pane),
      pane: @pane
    })}
    """
  end

  defp parse(key) do
    case Workbench.parse_key(key) do
      {:ok, item} -> {:ok, item}
      :error -> {:error, "not a Workbench item"}
    end
  end

  # An item of a feature the tenant turned off does not open
  # (`Alternera.TenantFeatures`); one open when it was stays until closed.
  defp feature_on(tenant_id, key) do
    case FeatureSurfaces.tab_off(tenant_id, key) do
      nil -> :ok
      feature -> {:error, {:turned_off, TenantFeatures.get(feature).name}}
    end
  end

  # Several items (a trigger, a client, a reverse site, a schema, an
  # example, an API definition) read their tenant out of the key, which the
  # browser sends, rather than from `ctx.tenant_id`. A saved record is read
  # with the user as actor and refused by the policies, but a `new` key reads
  # no record, and the tab it built answered tenant-scoped reads (compiled
  # versions, whether a pipeline is served, the body-transformation setting)
  # for any tenant id the client wrote. An item of a tenant other than
  # the page's opens only for a user who may work in it.
  defp item_tenant_permitted(user, %{tenant_id: item_tenant}, tenant_id)
       when is_binary(item_tenant) and item_tenant != tenant_id do
    # Membership and an enabled tenant, as the page's own tenant is
    # resolved (`LiveUserAuth`): a suspended tenant's item opens no tab.
    case LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => item_tenant}, user) do
      {:ok, _tenant} ->
        :ok

      {:error, reason} ->
        {:error, "user #{user.id} may not open tenant #{item_tenant}: #{reason}"}
    end
  end

  defp item_tenant_permitted(_user, _state, _tenant_id), do: :ok
end
