defmodule AlterneraWeb.Workbench do
  @moduledoc """
  The Workbench (`docs/design/WORKBENCH_DESIGN.md`): one place above
  whatever page is showing where the user keeps what they are working on,
  as tabs. `AlterneraWeb.WorkbenchLive` holds and draws them; this
  module is how the rest of the web layer reaches it.

  Behind `Alternera.Features.workbench_enabled?/0`, on by default. Off, nothing
  renders it and every page keeps its own dialogs.

  ## Opening an item

  An item is named by its key, `"<type>:<id>"` (`AlterneraWeb.Workbench.Item`):
  `"trace:<exchange id>"` (`Workbench.TraceItem`),
  `"test-execution:<execution id>"` (`Workbench.TestExecutionItem`),
  `"pipeline-executions:<exchange id>"` (`Workbench.PipelineExecutionsItem`),
  `"exchange:<exchange id>"` (`Workbench.ExchangeItem`),
  `"pipeline-flow:<pipeline id>"` (`Workbench.PipelineFlowItem`; a new
  pipeline's is `"pipeline-flow:new"`, seeded with a query,
  `"pipeline-flow:new?from_exchange=<id>"`, which opens as
  `"pipeline-flow:new:<uuid>"`), the test editor, `"test:<test id>"` or,
  for a test not saved yet, `"test:new"` with the seed as a query
  (`"test:new?type=spy&from_exchange=<id>"`,
  `Workbench.TestEditorItem.new_key/1`), which opens as `"test:new:<uuid>"`,
  and the pipeline test editor, `"pipeline-test:<test id>"` or, for a test
  not saved yet, `"pipeline-test:new?pipeline=<pipeline id>"`, which opens
  as `"pipeline-test:new:<uuid>"` (`Workbench.PipelineTestEditorItem`),
  and Replay, `"replay:<exchange id>"`, `"replay:<exchange id>?pipeline=<id>"`,
  `"replay:copy:<exchange id>?pipeline=<id>"`, `"replay:new?pipeline=<id>"`
  and a saved request, `"replay:saved:<saved request id>"`
  (`Workbench.ReplayItem`),
  and a comparison of two sets of pipelines, `"release-compare:<from>..<to>"`,
  each side `live`, `saved` or a release's id (`Workbench.ReleaseCompareItem`),
  a recorded request compared with a pipeline's run of it,
  `"flow-compare:<exchange id>"`, or with `:<pipeline id>` after it to name the
  pipeline (`Workbench.FlowCompareItem`), and many of them,
  `"flow-compare-many:<pipeline id>:<exchange id>"` (`Workbench.FlowBatchItem`),
  and a client's editor, `"client:<tenant id>:<client id>"` or
  `"client:<tenant id>:new"` (`Workbench.ClientItem`), and a reverse
  site's editor, `"reverse-site:<tenant id>:<site id>"` or
  `"reverse-site:<tenant id>:new"` (`Workbench.ReverseSiteItem`), and a
  pipeline trigger's editor, `"pipeline-trigger:<tenant id>:<trigger id>"`
  or `"pipeline-trigger:<tenant id>:new-<schedule|source>"`, with
  `:<pipeline id>` after it when one is picked (`Workbench.TriggerItem`), and
  a stored JSON Schema's editor, `"schema:<tenant id>:<schema id>"` or
  `"schema:<tenant id>:new"` (`Workbench.SchemaItem`), and its history,
  `"schema-history:<tenant id>:<schema id>"` (`Workbench.SchemaHistoryItem`),
  an API definition, `"api-definition:<tenant id>:<definition id>"`
  (`Workbench.ApiDefinitionItem`), and its history,
  `"api-definition-history:<tenant id>:<definition id>"`
  (`Workbench.ApiDefinitionHistoryItem`), and its docs,
  `"api-docs:<tenant id>:<definition id>"` (`Workbench.ApiDocsItem`), and a
  resource package's own item, `"resource-ui:<tenant id>:<owner>:<item id>"`
  with `?arg=<value>` (`Workbench.ResourceUiItem`).
  Two ways in:

    * **a link** marked `data-workbench-open="trace:<id>"`: the `Workbench`
      hook (assets/js/hooks/workbench.js) catches the click before
      LiveView does and pushes it to the Workbench. Without a Workbench on
      the page the element does what it did before.
    * **the server**: `open/2` from any LiveView or LiveComponent of the
      page. Every LiveView of a browser tab shares one websocket, and the
      Workbench registers in `AlterneraWeb.WorkbenchRegistry` under that
      socket's transport pid, so the page finds its own Workbench by its own
      `transport_pid/1`.

  The tab's tenant is the page's tenant at the time it opened, except for an
  item whose key names its tenant (`open/3` with `tenant: :key`).
  """

  import Phoenix.LiveView, only: [push_event: 3]

  require Logger

  alias AlterneraWeb.Workbench.ApiDefinitionHistoryItem
  alias AlterneraWeb.Workbench.ApiDefinitionItem
  alias AlterneraWeb.Workbench.ApiDocsItem
  alias AlterneraWeb.Workbench.ClientItem
  alias AlterneraWeb.Workbench.ExampleItem
  alias AlterneraWeb.Workbench.ExchangeItem
  alias AlterneraWeb.Workbench.FlowBatchItem
  alias AlterneraWeb.Workbench.FlowCompareItem
  alias AlterneraWeb.Workbench.PipelineExecutionsItem
  alias AlterneraWeb.Workbench.PipelineFlowItem
  alias AlterneraWeb.Workbench.PipelineTestEditorItem
  alias AlterneraWeb.Workbench.ReleaseCompareItem
  alias AlterneraWeb.Workbench.ReplayItem
  alias AlterneraWeb.Workbench.ResourceUiItem
  alias AlterneraWeb.Workbench.ReverseSiteItem
  alias AlterneraWeb.Workbench.SchemaHistoryItem
  alias AlterneraWeb.Workbench.SchemaItem
  alias AlterneraWeb.Workbench.TestEditorItem
  alias AlterneraWeb.Workbench.TestExecutionItem
  alias AlterneraWeb.Workbench.TraceItem
  alias AlterneraWeb.Workbench.TriggerItem

  @registry AlterneraWeb.WorkbenchRegistry

  @doc "The registry the Workbenches register in."
  @spec registry() :: atom()
  def registry, do: @registry

  @doc "Whether the Workbench is on (`Alternera.Features.workbench_enabled?/0`)."
  @spec enabled?() :: boolean()
  def enabled?, do: Alternera.Features.workbench_enabled?()

  @doc """
  The item module and id a key names: `{:ok, {module, id}}`, or `:error`
  for a key of no known type or with an id that type does not accept.
  """
  @spec parse_key(term()) :: {:ok, {module(), String.t()}} | :error
  def parse_key(key) when is_binary(key) do
    with [type, id] <- String.split(key, ":", parts: 2),
         {:ok, module} <- Map.fetch(item_types(), type),
         true <- module.valid_id?(id) do
      {:ok, {module, id}}
    else
      _not_an_item -> :error
    end
  end

  def parse_key(_key), do: :error

  @doc """
  The DOM id of the item `key` renders. One per tab: two tabs' components
  under one id are taken for one element by the client, which then keeps
  the first tab's body when the user switches to the second.
  """
  @spec item_dom_id(String.t()) :: String.t()
  def item_dom_id(key), do: "workbench-item-" <> String.replace(key, ~r/[^A-Za-z0-9_-]/, "-")

  @doc """
  The DOM id `id` for an element of a tab's footer (`Item.actions/1`) in
  pane `pane`: `id` itself in the first pane (and with one pane), with
  `-pane-<n>` after it in another, so the footers of two tabs of a kind,
  one in each pane, have ids of their own.
  """
  @spec pane_id(String.t(), non_neg_integer()) :: String.t()
  def pane_id(id, 0), do: id
  def pane_id(id, pane), do: "#{id}-pane-#{pane}"

  @doc """
  What an item drawn in pane `pane` puts before every DOM id of its body:
  `"p<n>-"`, the first pane's included, so two items of a kind, one in each
  pane (two pipeline editors), have ids of their own, and neither takes the
  ids of the page under the Workbench, which has the same editor without a
  prefix. The item hands it down to the components it draws (their
  `dom_prefix` attribute); the hooks inside find their elements under it.
  """
  @spec dom_prefix(non_neg_integer()) :: String.t()
  def dom_prefix(pane) when is_integer(pane) and pane >= 0, do: "p#{pane}-"

  @doc """
  Registers the calling Workbench under `transport_pid`. A second Workbench
  on one websocket (which a page never renders) is refused and logged.
  """
  @spec register(pid()) :: :ok | :error
  def register(transport_pid) do
    case Registry.register(@registry, transport_pid, nil) do
      {:ok, _owner} ->
        :ok

      {:error, {:already_registered, other}} ->
        Logger.warning(
          "[Workbench] A Workbench (#{inspect(other)}) is already registered for " <>
            "transport #{inspect(transport_pid)}; #{inspect(self())} is not"
        )

        :error
    end
  rescue
    # The registry is a child of the application; a dev server whose code
    # was reloaded without a restart does not have it yet.
    error in ArgumentError ->
      Logger.error("[Workbench] Could not register: #{Exception.message(error)}")
      :error
  end

  @doc """
  Asks the Workbench of the page that owns `socket` to open `key`, in the
  page's tenant (`:tenant_id`, else `:current_tenant_id`, of the socket's
  assigns). `{:error, :not_running}` when the page has no Workbench (yet:
  on a page load, the page can mount before the Workbench does). A key the
  Workbench cannot open is its to log.

  With `tenant: :key` the Workbench keeps its tenant: for an item whose key
  names its own tenant (`Workbench.ClientItem`,
  `Workbench.ReverseSiteItem`, `Workbench.TriggerItem`,
  `Workbench.SchemaItem`, `Workbench.SchemaHistoryItem`,
  `Workbench.ApiDefinitionItem`, `Workbench.ApiDefinitionHistoryItem`,
  `Workbench.ApiDocsItem`), opened from a page that
  shows a tenant other than the Workbench's (the tenant admin pages).
  """
  @spec open(Phoenix.LiveView.Socket.t(), String.t(), keyword()) :: :ok | {:error, :not_running}
  def open(socket, key, opts \\ []) do
    tenant_id =
      case Keyword.get(opts, :tenant, :page) do
        :page -> socket.assigns[:tenant_id] || socket.assigns[:current_tenant_id]
        :key -> nil
      end

    case lookup(Phoenix.LiveView.transport_pid(socket)) do
      {:ok, pid} ->
        send(pid, {:workbench_open, key, tenant_id})
        :ok

      :error ->
        {:error, :not_running}
    end
  end

  @doc """
  `open/2`, or when the Workbench is not running yet, the same request as a
  link makes it: an event the `Workbench` hook holds until the Workbench has
  mounted and then pushes to it.
  """
  @spec open_or_queue(Phoenix.LiveView.Socket.t(), String.t(), keyword()) ::
          Phoenix.LiveView.Socket.t()
  def open_or_queue(socket, key, opts \\ []) do
    case open(socket, key, opts) do
      :ok -> socket
      {:error, :not_running} -> push_event(socket, "workbench:open", %{item: key})
    end
  end

  @doc """
  Hands `message` to the tab `key` of the Workbench of the page that owns
  `socket` (`{:workbench_item, key, message}`), from the page or from
  inside the Workbench alike. Sent after `open/3` of the same key, it
  reaches the tab that open made. `{:error, :not_running}` without a
  Workbench.
  """
  @spec send_item(Phoenix.LiveView.Socket.t(), String.t(), term()) ::
          :ok | {:error, :not_running}
  def send_item(socket, key, message) do
    case lookup(Phoenix.LiveView.transport_pid(socket)) do
      {:ok, pid} ->
        send(pid, {:workbench_item, key, message})
        :ok

      :error ->
        {:error, :not_running}
    end
  end

  @doc """
  Publishes what the calling Workbench shows (`on_screen/1`) as its value
  in the registry. A Workbench that is not registered (refused, or the
  registry missing) publishes nothing.
  """
  @spec publish_on_screen(pid(), on_screen()) :: :ok
  def publish_on_screen(transport_pid, %{focused: _, shown: _} = on_screen) do
    _ = Registry.update_value(@registry, transport_pid, fn _old -> on_screen end)
    :ok
  rescue
    error in ArgumentError ->
      Logger.error("[Workbench] Could not publish its tabs: #{Exception.message(error)}")
      :ok
  end

  @typedoc """
  The tabs the Workbench draws: `focused` is the focused pane's selected
  tab, the one in front, and `shown` the other panes' selected tabs, in
  tree order. Minimised or empty, it shows none (`focused` nil, `shown`
  `[]`): the page is in front.
  """
  @type on_screen :: %{focused: String.t() | nil, shown: [String.t()]}

  @doc """
  What the Workbench of the page that owns `socket` shows (`t:on_screen/0`),
  or nil without a Workbench (the feature off, not mounted yet, or a socket
  that is not connected). Read by the assistant at send time
  (`AlterneraWeb.Live.Hooks.AssistantHook.page_context/1`): the
  Workbench is a LiveView of its own, so the page's assigns do not hold its
  tabs.
  """
  @spec on_screen(Phoenix.LiveView.Socket.t()) :: on_screen() | nil
  def on_screen(%Phoenix.LiveView.Socket{transport_pid: transport_pid}) do
    # The socket's own field, not `Phoenix.LiveView.transport_pid/1`, which
    # works only in the LiveView's process (a test reads a page's socket
    # from its own); nil until the socket is connected.
    with true <- enabled?(),
         true <- is_pid(transport_pid),
         [{_pid, %{focused: _, shown: _} = on_screen}] <-
           Registry.lookup(@registry, transport_pid) do
      on_screen
    else
      _no_workbench -> nil
    end
  rescue
    error in ArgumentError ->
      Logger.error("[Workbench] Could not read its tabs: #{Exception.message(error)}")
      nil
  end

  @doc """
  Moves the page behind the Workbench to `href` (a live navigation, done
  by the `Workbench` hook: a non-sticky LiveView that navigates stops), and
  minimises the Workbench when `minimise?`, so a dialog the page opens
  there shows.
  """
  @spec navigate(Phoenix.LiveView.Socket.t(), String.t(), boolean()) ::
          Phoenix.LiveView.Socket.t()
  def navigate(socket, href, minimise?) do
    if minimise?, do: send(self(), :workbench_minimise)
    push_event(socket, "workbench:navigate", %{href: href})
  end

  # The item types, by the type in their keys.
  defp item_types,
    do:
      Map.new(
        [
          TraceItem,
          TestExecutionItem,
          PipelineExecutionsItem,
          PipelineFlowItem,
          ExchangeItem,
          TestEditorItem,
          PipelineTestEditorItem,
          ReplayItem,
          ReleaseCompareItem,
          FlowCompareItem,
          FlowBatchItem,
          ClientItem,
          ReverseSiteItem,
          TriggerItem,
          SchemaItem,
          SchemaHistoryItem,
          ExampleItem,
          ApiDefinitionItem,
          ApiDefinitionHistoryItem,
          ApiDocsItem,
          ResourceUiItem
        ],
        &{&1.type(), &1}
      )

  defp lookup(transport_pid) do
    case Registry.lookup(@registry, transport_pid) do
      [{pid, _value}] -> {:ok, pid}
      [] -> :error
    end
  rescue
    error in ArgumentError ->
      Logger.error("[Workbench] Could not look up a Workbench: #{Exception.message(error)}")
      :error
  end
end
