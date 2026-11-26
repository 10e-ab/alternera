defmodule AlterneraProxy.Resource.UI do
  @moduledoc """
  The contract of a resource package's own UI: components a package ships
  for its resources, which the proxy draws in its generated Resources page,
  in place of it, at a page of the package's own, or as a Workbench tab.
  `docs/WRITING_RESOURCE_PLUGINS.md` ("Your own UI") is the guide; the
  declarations are the `ui` section of `alternera_resource` and the
  `alternera_ui` section of the domain (`AlterneraProxy.Resource.Info.ui/1`).

  ## Kinds

  | Kind | Declared as | Written as | Gets |
  |---|---|---|---|
  | Cell | `cell :field, M` | `use UI, :slot` | `value`, `record`, `field`, `ctx` |
  | Form field | `field :attribute, M` | `use UI, :slot` | `field` (a form field), `record`, `ctx`, `errors`, `options` |
  | Form | `form M` | `use UI, :component` | `form`, `record`, `fields`, `options`, `ctx` |
  | Panel | `panel :id, "Label", M` | `use UI, :component` | `record`, `ctx` |
  | Action | `action :id, "Label"` | Ash action or `use UI, :handler` | see `AlterneraProxy.Resource.UI.ActionHandler` |
  | View | `view :id, "Label", M` | `use UI, :component` | `records`, `count`, `truncated?`, `ctx` |
  | Screen | `screen M` | `use UI, :surface` | see "Surfaces" |
  | Package page | `page :id, "Label", M` (domain) | `use UI, :surface` | see "Surfaces" |
  | Workbench item | `workbench_item :id, "Label", M` | `use UI, :surface` | see "Surfaces" |

  Every component gets `ctx`, an `AlterneraProxy.Resource.UI.Context`, and
  must ignore assigns it does not know: the host only ever adds them within
  a contract version (`version/0`).

  ## Surfaces

  A screen, a package page and a Workbench item are the same thing to
  write: a LiveComponent that `use AlterneraProxy.Resource.UI, :surface`. It
  gets `id` (put it on the root element), `prefix` (put it before every DOM
  id it draws: the Workbench can draw two of a kind side by side), `ctx`,
  `params` (its own state, string keys, as `put_params/2` last left it) and
  `arg` (what a Workbench item was opened on; nil elsewhere). A Workbench
  item may also implement `AlterneraProxy.Resource.UI.Surface`'s optional
  callbacks (`load/2`, `title/1`, `request_close/1`), and then gets the
  loaded `state` too.

  A LiveComponent cannot receive messages or own the URL, so it asks the
  host, which is the same in every place:

    * `put_params/2`: keep state where a reload restores it (the URL on a
      page, the tab in the Workbench); the new `params` come back through
      `update/2`, as strings.
    * `notify/3`: a notification from the host, the one way a package
      sends one (an action's own outcome shows in its dialog instead).
    * `subscribe/2` and `broadcast/3`: messages between a package's
      components, scoped to the package and the tenant; one arrives through
      `update/2` as `%{message: {topic, message}}`, once, at each component
      that subscribed, until the reader leaves the page.
    * `open/2`: open a Workbench item, a record, a page or a resource.
    * `set_title/2`: the tab's title, or the page heading.
    * `records_changed/1`: what the host shows of the records is stale.

  ## Records

  Read and write through `AlterneraProxy.Resource.UI.Records` (the page's
  own way, through the host) or Ash directly with `opts/1`. Either way the
  call carries the context's tenant and actor, so the resource's policies
  decide; a package domain is `authorize: :always` by default, so a call
  cannot skip them. Work on the system's behalf uses `system_opts/1`.

  ## Look

  `use` imports `AlterneraProxy.UIKit` (`icon`, `callout`, `badge`,
  `copy_button`, `disclosure`) and `AlterneraProxy.Resource.UI.Components`
  (`button`, `card`, `empty`, `value`, `record_table`, `actions`,
  `action_button`). Write a status message as `<.callout>`, never as a
  tinted block.

  ## What the proxy draws

  The Resources page draws a screen, cells, panels, actions, views and
  package pages, and the Workbench draws Workbench items. Form fields and
  forms are declared and checked (`AlterneraProxy.Resource.UI.Check`) but
  not drawn yet.
  """

  alias AlterneraProxy.Resource.UI.Context
  alias AlterneraProxy.Resource.UI.Host
  alias Ash.Resource.Info, as: ResourceInfo

  @version 1

  @doc "The contract version this package implements."
  @spec version() :: pos_integer()
  def version, do: @version

  @kinds [:surface, :component, :slot, :handler]

  @doc false
  defmacro __using__(kind) when kind in @kinds do
    base =
      case kind do
        :slot ->
          quote do: use(Phoenix.Component)

        :handler ->
          quote do: @behaviour(AlterneraProxy.Resource.UI.ActionHandler)

        :surface ->
          quote do
            use Phoenix.LiveComponent
            @behaviour AlterneraProxy.Resource.UI.Surface
          end

        :component ->
          quote do: use(Phoenix.LiveComponent)
      end

    imports =
      if kind == :handler,
        do: nil,
        else:
          quote(
            do:
              (
                import AlterneraProxy.UIKit
                import AlterneraProxy.Resource.UI.Components
              )
          )

    quote do
      unquote(base)
      unquote(imports)
      alias AlterneraProxy.Resource.UI
      alias AlterneraProxy.Resource.UI.Records

      @doc false
      def __alternera_resource_ui__,
        do: %{kind: unquote(kind), version: unquote(@version)}
    end
  end

  @doc """
  What a module declares itself as (`use AlterneraProxy.Resource.UI, kind`):
  `{:ok, %{kind, version}}`, or `:error` for a module that is not a
  component of this contract (or is not loaded).
  """
  @spec kind(module()) :: {:ok, %{kind: atom(), version: pos_integer()}} | :error
  def kind(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__alternera_resource_ui__, 0),
      do: {:ok, module.__alternera_resource_ui__()},
      else: :error
  end

  @doc "The options an Ash call takes for the viewer: `[tenant:, actor:]`."
  @spec opts(Context.t()) :: keyword()
  def opts(%Context{tenant_id: tenant_id, actor: actor}), do: [tenant: tenant_id, actor: actor]

  @doc """
  The options an Ash call takes for work on the system's behalf in the
  context's tenant: the system actor, which every resource's policies let
  through. Use it only for what the viewer did not ask for directly (a
  count shown to everyone, a scheduled refresh), never to get round a
  refusal.
  """
  @spec system_opts(Context.t()) :: keyword()
  def system_opts(%Context{tenant_id: tenant_id}),
    do: [tenant: tenant_id, actor: %{system: true}]

  @doc """
  A record's id: the value of its resource's primary key (the first field
  of a composite one), as `{:id, id}` in `AlterneraProxy.Resource.UI.Records`
  and a button's `phx-value-record` take it.
  """
  @spec record_id(struct()) :: term()
  def record_id(%resource{} = record),
    do: Map.get(record, hd(ResourceInfo.primary_key(resource)))

  @doc """
  Keeps `params` where a reload restores them (the URL, the tab); they come
  back as `params`, with string keys and string values (`%{page: 2}` comes
  back as `%{"page" => "2"}`). A value is a string, a number, an atom or
  nil (nil and `""` leave the key out); anything else raises
  `ArgumentError` here, in the component, rather than in the host.
  """
  @spec put_params(Context.t(), map()) :: :ok
  def put_params(ctx, params) when is_map(params) do
    params =
      Map.new(params, fn
        {k, v} when is_binary(v) or is_number(v) or is_atom(v) ->
          {to_string(k), v}

        {k, v} ->
          raise ArgumentError,
                "put_params/2: #{inspect(k)} is #{inspect(v)}; a value is a string, a number, " <>
                  "an atom or nil"
      end)

    ask(ctx, {:put_params, params})
  end

  @doc """
  Sends a notification: `kind` is `:info`, `:success`, `:warning` or
  `:error`. The host shows it wherever the reader is, also after they
  moved on from the page that sent it.
  """
  @spec notify(Context.t(), :info | :success | :warning | :error, String.t()) :: :ok
  def notify(ctx, kind, message) when kind in [:info, :success, :warning, :error],
    do: ask(ctx, {:notify, kind, message})

  @doc """
  Receives what `broadcast/3` sends to `topic` in this package and tenant,
  through `update/2` as `%{message: {topic, message}}`. Pass the
  component's own socket: the host delivers to that component alone, once
  however often it subscribes, until the reader leaves the page (the
  Workbench tab closes).

      def handle_event("watch", _params, socket) do
        UI.subscribe(socket, "rates")
        {:noreply, socket}
      end
  """
  @spec subscribe(Phoenix.LiveView.Socket.t(), String.t()) :: :ok
  def subscribe(%Phoenix.LiveView.Socket{assigns: %{ctx: ctx, myself: myself}}, topic)
      when is_binary(topic),
      do: ask(ctx, {:subscribe, scoped(ctx, topic), myself})

  @doc "Sends `message` to the components subscribed to `topic`, in this package and tenant, on every node."
  @spec broadcast(Context.t(), String.t(), term()) :: :ok
  def broadcast(ctx, topic, message) when is_binary(topic),
    do: Host.impl().broadcast(scoped(ctx, topic), {topic, message})

  @doc """
  Opens something else: `{:page, page_id}` (a page of the package) or
  `{:resource, module}` (a resource's page). `{:workbench, item_id, arg}`
  and `{:record, resource, id}` are reserved for the Workbench; the
  Resources page answers them with an error notification until it opens them.
  """
  @spec open(Context.t(), tuple()) :: :ok
  def open(ctx, target) when is_tuple(target), do: ask(ctx, {:open, target})

  @doc "The Workbench tab's title, or the page's heading."
  @spec set_title(Context.t(), String.t()) :: :ok
  def set_title(ctx, title) when is_binary(title), do: ask(ctx, {:set_title, title})

  @doc "Tells the host that what it shows of the records (a count, the table) is stale."
  @spec records_changed(Context.t()) :: :ok
  def records_changed(ctx), do: ask(ctx, :records_changed)

  @doc false
  # The topic a host subscribes to for `topic`: scoped to the package and
  # the tenant, so a component hears only its own package in its own tenant.
  def scoped(%Context{package_id: package, tenant_id: tenant}, topic),
    do: "resource_ui:#{package}:#{tenant}:#{topic}"

  @buffer :alternera_resource_ui_requests

  # A component runs in the host's LiveView process: the host handles the
  # message in its `handle_info/2`. An action handler runs in a task of
  # its own (`with_requests/1`), where the requests wait until the task is
  # done and the runner passes them on.
  defp ask(%Context{key: key}, request) do
    message = {:alternera_resource_ui, key, request}

    case Process.get(@buffer) do
      nil -> send(self(), message)
      buffered -> Process.put(@buffer, [message | buffered])
    end

    :ok
  end

  @doc false
  # Runs `fun` keeping what it asks of the host: `{result, requests}`, the
  # requests as the messages to send to the host, in order.
  @spec with_requests((-> result)) :: {result, [tuple()]} when result: term()
  def with_requests(fun) do
    Process.put(@buffer, [])
    result = fun.()
    {result, @buffer |> Process.delete() |> Enum.reverse()}
  end
end
