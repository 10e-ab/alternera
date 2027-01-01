defmodule AlterneraWeb.Live.Hooks.AssistantHook do
  @moduledoc """
  The LiveView side of the assistant sidebar (spec 057, R8,
  contracts/sidebar-events.md). `AlterneraWeb.LiveUserAuth` calls
  `attach/1` on every authenticated mount. Whether the assistant is offered
  to the user in their current tenant (`Alternera.Assistant.Access.offered?/2`:
  the installation's switch, the tenant's switch and its rule of who may use
  it, and a backend to run on) decides what the layout draws, and is asked
  again when an event arrives. The hooks are there either way: a tenant admin
  may turn the assistant on while the page is open, and its button appears
  (`AlterneraWeb.FeatureGate`).

  It assigns the default `:assistant_page_context` (tenant and page) and, on
  the connected mount, attaches three hooks to the LiveView:

    * `:assistant_info` (`handle_info`) — the conversation's events,
      `{:assistant, conversation_id, event}` from
      `Alternera.Assistant.ConversationServer.topic/1`. Streamed text
      (the answer so far) becomes `push_event("assistant:stream", %{turn,
      html})`, rendered with `Assistant.Markdown` as the finished message is, for the
      `AssistantTranscript` JS hook; an `:assistant` row also pushes
      `"assistant:reset"` (the row replaces the streamed text); every event
      but text is forwarded to `AlterneraWeb.Components.AssistantSidebar`
      with `send_update/3`.
    * `:assistant_events` (`handle_event`) — the three events the LiveView
      itself must answer: `"assistant_toggle"` (the page bar's button: persists
      `assistant_sidebar_open` and replaces `@current_user`, so the layout
      re-renders open or closed), `"assistant_toggle_tools"` (the sidebar's
      "Show tool calls", persisted as `assistant_show_tools` the same way) and `"assistant_send"` (the sidebar's form,
      sent untargeted so the page context comes from this LiveView's assigns,
      which a LiveComponent cannot read).

    * `:assistant_params` (`handle_params`) — the URL's path, kept as
      `:assistant_path`, and the open viewer modal (spec 066), read from
      the URL through `AlterneraWeb.ViewerModals` on every URL change
      and kept as `:assistant_modal` (`{name, id}` or `nil`).

  ## The page follows what the assistant changes

  The connected mount also subscribes to the user's
  `ConversationServer.user_topic/1`, which hears `{:assistant_wrote,
  tenant_id}` when a turn of any of the user's conversations finishes after
  a tool that may write (`ToolScope.write_tool?/1`) ran without an error,
  so every page of the user, in any browser tab and with the sidebar open or
  not, shows the change when it shows that tenant. A LiveView that defines `assistant_refresh/1` (taking and
  returning its socket) reads again what it shows, keeping what the user
  has open; any other page gets `"assistant:refresh"`, and `app.js` navigates
  it to its own URL, which mounts it again, unless something on it holds
  unsaved changes (an `UnsavedGuard` is drawn), and not before the
  attachments waiting above the message box have gone with a message (a
  mount drops them). The page refreshes once a
  turn, at its end, so a turn of many writes does not reload it each time.

  The conversation topic is subscribed by the sidebar through
  `subscribe/1` when it shows a conversation — the sidebar chooses which one
  — and `unsubscribe/1`d when it switches or closes; both run in the
  LiveView process, so the messages land in the `:assistant_info` hook.

  ## Page context

  `page_context/1` builds the context sent with a message: the default
  (tenant and the page, from the LiveView module), the tenant the tab is
  viewing now, the URL's path (`path`, without the query string), the open
  viewer modal from the URL (`modal`, `modal_id`), the Workbench's tab in
  focus and its other drawn tabs (`workbench_tab`, `workbench_shown`, from
  `AlterneraWeb.Workbench.on_screen/1`: the Workbench is a LiveView of
  its own on the same websocket, so it publishes them in its registry),
  and, when the LiveView defines `assistant_page_context/1` (taking its
  assigns, returning a keyword list of `PageContext` fields), what it says
  is selected. Computed at send time, so a selection never has to be kept
  in an assign. The modal comes from the URL on the server only, never
  from the page in the browser: the URL's other parameters can hold
  recorded traffic, so only the parameters `ViewerModals` lists are read.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, push_event: 3]

  require Logger

  alias Alternera.Assistant.Access
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.PageContext
  alias AlterneraWeb.Assistant.Markdown
  alias AlterneraWeb.Components.AssistantSidebar
  alias AlterneraWeb.ViewerModals
  alias AlterneraWeb.Workbench

  @component_id "assistant-sidebar"

  @doc """
  Whether the sidebar is offered to `user` now, in their current tenant. Not on
  a page opened while the database is away: a conversation is kept there. On
  one that was open before it stays, with what is typed in it.
  """
  @spec offered?(term()) :: boolean()
  def offered?(%{__metadata__: %{opened_offline: true}}), do: false

  def offered?(%{id: _, current_tenant_id: tenant_id} = user),
    do: Access.offered?(user, tenant_id)

  def offered?(_user), do: false

  @doc "The sidebar component's DOM and `send_update` id."
  def component_id, do: @component_id

  @doc "Assigns the default page context and attaches the hooks; see the moduledoc."
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    user = socket.assigns[:current_user]
    # The memberships this mount read answer the tenant's rule, here and in
    # the layout on every render after.
    Access.remember(user, user && user.current_tenant_id, socket.assigns[:mount_memberships])

    attach_for(user, socket)
  end

  defp attach_for(%{id: user_id}, socket) do
    socket = assign(socket, :assistant_page_context, default_context(socket))

    if connected?(socket) do
      # What the user's turns change, from any conversation, so the page
      # follows (see the moduledoc).
      Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.user_topic(user_id))

      socket
      |> attach_hook(:assistant_info, :handle_info, &handle_info/2)
      |> attach_hook(:assistant_events, :handle_event, &handle_event/3)
      |> attach_hook(:assistant_params, :handle_params, &handle_params/3)
    else
      socket
    end
  end

  defp attach_for(_no_user, socket), do: socket

  @doc "Subscribes the calling LiveView to a conversation's events."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(conversation_id),
    do: Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(conversation_id))

  @doc "Unsubscribes the calling LiveView from a conversation's events."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(conversation_id),
    do: Phoenix.PubSub.unsubscribe(Alternera.PubSub, ConversationServer.topic(conversation_id))

  @doc """
  The page context for a message sent from this LiveView; see the moduledoc.
  `place` is where in an editor the user was, as the browser sent it with
  the message (`PageContext.place/1` checks it).
  """
  @spec page_context(Phoenix.LiveView.Socket.t(), map() | nil) :: PageContext.t()
  def page_context(socket, place \\ nil) do
    base = socket.assigns[:assistant_page_context] || default_context(socket)

    selected =
      if function_exported?(socket.view, :assistant_page_context, 1),
        do: Map.new(socket.view.assistant_page_context(socket.assigns)),
        else: %{}

    modal =
      case socket.assigns[:assistant_modal] do
        {name, id} -> %{modal: name, modal_id: id}
        nil -> %{}
      end

    workbench =
      case Workbench.on_screen(socket) do
        # Minimised or empty, it covers nothing: an item's own page
        # (`ItemLive`) says which item is in front.
        %{focused: focused, shown: shown} ->
          %{workbench_tab: focused || selected[:workbench_tab], workbench_shown: shown}

        nil ->
          %{}
      end

    base
    |> Map.from_struct()
    |> Map.put(:tenant_id, tenant_id(socket) || base.tenant_id)
    |> Map.put(:path, socket.assigns[:assistant_path])
    |> Map.merge(modal)
    |> Map.merge(selected)
    |> Map.merge(workbench)
    |> Map.put(:place, place)
    |> PageContext.new()
  end

  # The form's `assistant[place]`: JSON the AssistantPlace hook wrote, or
  # empty without a place.
  defp place(json) when is_binary(json) and json != "" and byte_size(json) <= 4_000 do
    case Jason.decode(json) do
      {:ok, %{} = place} ->
        place

      {:ok, other} ->
        Logger.warning("[Assistant] place that is not an object dropped: #{inspect(other)}")
        nil

      {:error, error} ->
        Logger.warning("[Assistant] place that is not JSON dropped: #{inspect(error)}")
        nil
    end
  end

  defp place(_json), do: nil

  defp default_context(socket),
    do: PageContext.new(tenant_id: tenant_id(socket), page: page(socket.view))

  defp tenant_id(socket) do
    socket.assigns[:current_tenant_id] ||
      case socket.assigns[:current_user] do
        %{current_tenant_id: id} -> id
        _ -> nil
      end
  end

  # AlterneraWeb.SearchLive -> :search, AlterneraWeb.PipelinesLive.Index
  # -> :pipelines. A finite set of modules, so the atoms are bounded.
  defp page(view) when is_atom(view) and not is_nil(view) do
    case Module.split(view) do
      ["AlterneraWeb", name | _rest] ->
        name |> String.replace_suffix("Live", "") |> Macro.underscore() |> String.to_atom()

      _ ->
        nil
    end
  end

  defp page(_view), do: nil

  # --- Hooks ---------------------------------------------------------------

  defp handle_params(params, uri, socket) do
    modal = ViewerModals.from_params(socket.view, socket.assigns[:live_action], params)

    {:cont,
     socket
     |> assign(:assistant_path, URI.parse(uri).path)
     |> assign(:assistant_modal, modal)}
  end

  defp handle_info({:assistant, _conversation_id, {:text, turn_id, chunk}}, socket) do
    # The answer so far, rendered as the finished message will be, so the
    # formatting builds up while it streams.
    html =
      chunk
      |> Markdown.to_html(tenant_id(socket))
      |> Phoenix.HTML.safe_to_string()

    {:halt, push_event(socket, "assistant:stream", %{turn: turn_id, html: html})}
  end

  defp handle_info({:assistant, conversation_id, event}, socket) do
    socket =
      case event do
        {:message, turn_id, %{kind: :assistant}} ->
          push_event(socket, "assistant:reset", %{turn: turn_id})

        _ ->
          socket
      end

    Phoenix.LiveView.send_update(AssistantSidebar,
      id: @component_id,
      assistant_event: {conversation_id, event}
    )

    {:halt, socket}
  end

  # A turn of the user's changed something (`ConversationServer.user_topic/1`):
  # the page shows it when it shows that tenant.
  defp handle_info({:assistant_wrote, tenant_id}, socket) do
    if tenant_id == tenant_id(socket),
      do: {:halt, refresh_page(socket)},
      else: {:halt, socket}
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  # The page shows what the turn changed (see the moduledoc).
  defp refresh_page(socket) do
    if function_exported?(socket.view, :assistant_refresh, 1),
      do: socket.view.assistant_refresh(socket),
      else: push_event(socket, "assistant:refresh", %{})
  end

  defp handle_event(event, params, socket)
       when event in ["assistant_toggle", "assistant_toggle_tools", "assistant_send"] do
    # Off, or not for this user: a click on a button that is about to go.
    if offered?(socket.assigns[:current_user]),
      do: handle_offered(event, params, socket),
      else: {:halt, socket}
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp handle_offered("assistant_toggle", _params, socket) do
    {:halt, toggle(socket)}
  end

  defp handle_offered("assistant_toggle_tools", _params, socket) do
    {:halt, toggle_tools(socket)}
  end

  defp handle_offered("assistant_send", %{"assistant" => %{"text" => text} = form}, socket)
       when is_binary(text) do
    Phoenix.LiveView.send_update(AssistantSidebar,
      id: @component_id,
      action: {:send, text, page_context(socket, place(form["place"]))}
    )

    {:halt, socket}
  end

  defp handle_offered("assistant_send", params, socket) do
    Logger.warning("[Assistant] send without text ignored: #{inspect(Map.keys(params))}")
    {:halt, socket}
  end

  # The open flag is persisted through the user's own preferences action. A
  # refused write (logged) still flips it for this page, so the button works.
  defp toggle(socket) do
    user = socket.assigns.current_user
    open? = not user.assistant_sidebar_open

    stored =
      case Ash.update(user, %{assistant_sidebar_open: open?},
             action: :update_assistant_preferences,
             actor: user
           ) do
        {:ok, updated} ->
          updated.assistant_sidebar_open

        {:error, error} ->
          Logger.warning(
            "[Assistant] sidebar state of user #{user.id} not stored: #{inspect(error)}"
          )

          open?
      end

    # Only the flag: the socket's user carries the tab's tenant, which the
    # stored record does not.
    assign(socket, :current_user, %{user | assistant_sidebar_open: stored})
  end

  # The sidebar's "Show tool calls", saved the same way.
  defp toggle_tools(socket) do
    user = socket.assigns.current_user
    show? = user.assistant_show_tools == false

    stored =
      case Ash.update(user, %{assistant_show_tools: show?},
             action: :update_assistant_preferences,
             actor: user
           ) do
        {:ok, updated} ->
          updated.assistant_show_tools

        {:error, error} ->
          Logger.warning(
            "[Assistant] tool-call visibility of user #{user.id} not stored: #{inspect(error)}"
          )

          show?
      end

    assign(socket, :current_user, %{user | assistant_show_tools: stored})
  end
end
