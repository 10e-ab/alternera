defmodule AlterneraWeb.Components.AssistantSidebar do
  @moduledoc """
  The assistant sidebar (spec 057, R8, contracts/sidebar-events.md): a fixed
  right panel that `AlterneraWeb.Layouts.app/1` renders, on every page,
  for a user the assistant is offered to in their current tenant
  (`Alternera.Assistant.Access.offered?/2`).

  ## State

  Nothing is loaded while the panel is closed or the socket is not
  connected. On opening it reads the user's conversations and shows the most
  recently used one (opening another touches it, so it stays the current one
  on the next page), unless New conversation was pressed after that one was
  last used (the user's `assistant_new_conversation_at`), when it shows none
  and the next message starts one. To show a conversation it opens the conversation's server
  (`Assistant.Conversations.open/2`, lookup-or-start), subscribes the
  LiveView to its topic (`Live.Hooks.AssistantHook.subscribe/1`), attaches
  (`ConversationServer.attach/2`, which returns the turn in progress, the
  text streamed so far and an open permission card) and reads the
  transcript (`Assistant.Message.for_conversation/2`). A page navigated to
  mid-turn therefore picks up where the last one was.

  ## Updates

  * `assistant_event: {conversation_id, event}` — from the LiveView's
    `:assistant_info` hook; rows are upserted by id, the permission card and
    the running turn are tracked (the rows are drawn through a stream, see
    "The transcript's rows" below). Streamed text never comes here: the hook
    pushes it straight to the `AssistantTranscript` JS hook on the
    `phx-update="ignore"` element, which renders the text of the current
    turn until the `:assistant` row replaces it.
  * `action: {:send, text, page_context}` — the form's submit, which goes to
    the LiveView first for its page context. Starts a conversation when
    there is none, moves the conversation to the page's tenant when they
    differ (FR-016), then `ConversationServer.send_message/4`. While a turn
    runs the server queues it, and the tenant move with it.

  The component's own events: stop, permission (allow, allow in this
  session, deny), remove from the queue and resume it, new, open and delete
  conversation, the conversation list toggle, and `history`, which replies
  with what the user sent before (`Message.history/1`) for the message
  box's Up and Down.

  The suggested next message the conversation's server sends
  (`{:suggestion, text}`, in the snapshot too) goes to the AssistantInput
  hook as `assistant:suggestion`; a turn that starts drops it.

  ## The transcript's rows

  `@messages` holds the conversation's rows for what needs the list (the
  context meter, the upsert), but the template never iterates it: the rows
  are drawn through the stream `:rows`, in `#assistant-rows`. The client
  merges a LiveComponent's diff so that every function component inside the
  component renders again, whatever the server sent; rows drawn with a
  `:for`, keyed or not, were therefore built and morphed again, all of
  them, on every update of the sidebar (an upload's progress, the
  conversation list opening), which took a second with a long conversation.
  Only a stream keeps the rows that did not change out of a patch.

  Which rows show is `show_row?/3`: a tool card follows the user's "Show
  tool calls", and a permission row is not drawn while its card is the
  pending one. Whatever changes `:messages`, `:pending`, the flag, or the
  conversation and its tenant (a row's links are made for the tenant) goes
  through `put_transcript/2` or `sync_rows/1`, which compares the rows to
  show with the ones drawn (`:drawn`) and sends the stream the difference:
  a reset for another conversation, tenant or flag, otherwise a delete for
  a row that left, an insert in its place for one that came and an update
  for one that changed.
  """

  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.Assistant.Access
  alias Alternera.Assistant.Attachments
  alias Alternera.Assistant.Backends
  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.Message
  alias Alternera.Assistant.Permissions
  alias AlterneraWeb.Assistant.AttachmentWriter
  alias AlterneraWeb.Assistant.Markdown
  alias AlterneraWeb.Components.AlterneraDetailsView
  alias AlterneraWeb.Live.Hooks.AssistantHook
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers

  @proxy_tool_prefix "mcp__alternera__"
  # The message's attachments (`Assistant.Attachments`): pasted, dropped or
  # picked in the browser, where the AssistantInput hook scales a large
  # picture down, then uploaded at once and checked by `AttachmentWriter`
  # as they arrive. They stay entries until the message is sent. A queued
  # message taken back to edit brings its attachments back as
  # `:held_attachments`, kept here rather than sent to the browser again.
  @upload :assistant_attachments
  # How many sent messages Up reaches back through, the longest one it
  # brings back, and the most the reply carries in all.
  @history_entries 100
  @history_entry_bytes 16_384
  @history_bytes 262_144

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:loaded?, false)
     |> assign(:open?, false)
     |> assign(:conversations, [])
     |> assign(:show_list?, false)
     |> assign(:new_conversation_at, nil)
     |> assign(:suggestion, nil)
     |> stream_configure(:rows, dom_id: &"assistant-msg-#{&1.id}")
     |> stream(:rows, [])
     |> assign(:drawn, {nil, []})
     |> reset_conversation()
     |> assign(:form, to_form(%{"text" => ""}, as: :assistant))
     |> assign(:held_attachments, [])
     |> allow_upload(@upload,
       accept: :any,
       max_entries: Attachments.max_count(),
       max_file_size: Attachments.max_file_bytes(),
       auto_upload: true,
       # Each chunk that arrives is a progress update, and each update a
       # patch of the sidebar, which costs the browser time in proportion
       # to the transcript: at the default 64 kB a pasted screenshot was
       # some forty patches in a row.
       chunk_size: 512_000,
       writer: fn _name, entry, _socket -> {AttachmentWriter, name: entry.client_name} end
     )}
  end

  defp reset_conversation(socket) do
    socket
    |> assign(:conversation, nil)
    |> assign(:server, nil)
    |> put_transcript(messages: [], pending: nil)
    |> assign(:turn_id, nil)
    |> assign(:stopping?, false)
    |> assign(:streamed_text, "")
    |> assign(:queue, %{items: [], held?: false})
    |> assign(:background, [])
    |> assign(:next_model, nil)
    |> assign(:next_effort, nil)
    |> assign(:next_permission_mode, nil)
    |> assign(:notice, nil)
    |> put_suggestion(nil)
  end

  @impl true
  def update(%{assistant_event: {conversation_id, event}}, socket) do
    case socket.assigns.conversation do
      %{id: ^conversation_id} -> {:ok, apply_event(socket, event)}
      _ -> {:ok, socket}
    end
  end

  def update(%{action: {:send, text, page_context}}, socket) do
    {:ok, send_text(socket, text, page_context)}
  end

  def update(assigns, socket) do
    user = assigns.current_user
    open? = Map.get(user, :assistant_sidebar_open) == true

    # A parent's re-render comes here with the same user: the rows are
    # drawn again only when "Show tool calls" itself changed.
    tools_before = show_tools?(socket)

    socket =
      socket
      |> assign(:current_user, user)
      |> assign(:open?, open?)

    socket = if show_tools?(socket) == tools_before, do: socket, else: sync_rows(socket)

    socket =
      cond do
        open? and not socket.assigns.loaded? and connected?(socket) -> load(socket)
        not open? and socket.assigns.loaded? -> unload(socket)
        true -> socket
      end

    {:ok, socket}
  end

  # --- Loading --------------------------------------------------------------

  defp load(socket) do
    conversations = Conversations.list_mine(socket.assigns.current_user)
    socket = socket |> assign(:loaded?, true) |> assign(:conversations, conversations)

    case conversations do
      [conversation | _] ->
        if used_since_new?(conversation, new_conversation_at(socket)),
          do: show(socket, conversation),
          else: socket

      [] ->
        socket
    end
  end

  # After New conversation the next page opens on a new conversation too,
  # until one is used again: a message sent or a conversation opened bumps
  # its `last_used_at` past the user's mark.
  defp used_since_new?(_conversation, nil), do: true

  defp used_since_new?(conversation, at),
    do: DateTime.compare(conversation.last_used_at, at) == :gt

  # The stored mark, or this page's own when New conversation was pressed
  # here: the page's `current_user` was read before it.
  defp new_conversation_at(socket) do
    [
      Map.get(socket.assigns.current_user, :assistant_new_conversation_at),
      socket.assigns.new_conversation_at
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  # Stored through the user's own preferences, as the open flag is; a
  # refused write is logged and only this page starts fresh.
  defp mark_new_conversation(socket) do
    user = socket.assigns.current_user
    at = DateTime.utc_now()

    case Ash.update(user, %{assistant_new_conversation_at: at},
           action: :update_assistant_preferences,
           actor: user
         ) do
      {:ok, _updated} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "[Assistant] new conversation of user #{user.id} not remembered: #{inspect(error)}"
        )
    end

    assign(socket, :new_conversation_at, at)
  end

  defp unload(socket) do
    socket
    |> leave()
    |> assign(:loaded?, false)
    |> assign(:conversations, [])
    |> assign(:show_list?, false)
  end

  defp leave(socket) do
    %{conversation: conversation, server: server} = socket.assigns

    if conversation, do: AssistantHook.unsubscribe(conversation.id)
    if server && Process.alive?(server), do: ConversationServer.detach(server, self())

    reset_conversation(socket)
  end

  defp show(socket, conversation) do
    socket = leave(socket)
    user = socket.assigns.current_user

    # Subscribed before attaching, so nothing between the snapshot and the
    # subscription is lost.
    AssistantHook.subscribe(conversation.id)

    with {:ok, server} <- Conversations.open(conversation.id),
         {:ok, snapshot} <- ConversationServer.attach(server, self()),
         {:ok, messages} <- Message.for_conversation(conversation.id, actor: user) do
      socket
      |> assign(:conversation, conversation)
      |> assign(:server, server)
      |> put_transcript(messages: messages, pending: snapshot.pending_permission)
      |> assign(:turn_id, snapshot.turn_id)
      |> assign(:stopping?, snapshot.stopping?)
      |> assign(:streamed_text, snapshot.streamed_text)
      |> assign(:queue, snapshot.queue)
      |> assign(:background, Map.get(snapshot, :background, []))
      |> put_suggestion(Map.get(snapshot, :suggestion))
    else
      {:error, error} ->
        Logger.error(
          "[Assistant] conversation #{conversation.id} could not be shown: #{inspect(error)}"
        )

        AssistantHook.unsubscribe(conversation.id)

        socket
        |> assign(:conversation, nil)
        |> assign(:notice, {:error, "This conversation could not be opened."})
    end
  end

  # --- Server events ----------------------------------------------------------

  defp apply_event(socket, {:turn_started, turn_id, row}) do
    socket
    |> assign(:turn_id, turn_id)
    |> assign(:stopping?, false)
    |> assign(:streamed_text, "")
    |> assign(:notice, nil)
    |> assign(:background, [])
    |> put_suggestion(nil)
    |> upsert(row)
  end

  defp apply_event(socket, {:message, _turn_id, row}), do: upsert(socket, row)

  defp apply_event(socket, {:suggestion, text}), do: put_suggestion(socket, text)
  defp apply_event(socket, {:message_updated, _turn_id, row}), do: upsert(socket, row)

  defp apply_event(socket, {:permission_requested, card}),
    do: put_transcript(socket, pending: card)

  defp apply_event(socket, {:permission_resolved, req_id, _outcome, row}) do
    case socket.assigns.pending do
      %{req_id: ^req_id} -> put_transcript(socket, pending: nil, row: row)
      _ -> upsert(socket, row)
    end
  end

  defp apply_event(socket, {:turn_stopping, turn_id}) do
    if socket.assigns.turn_id == turn_id, do: assign(socket, :stopping?, true), else: socket
  end

  defp apply_event(socket, {:turn_finished, _turn_id, row}) do
    socket
    |> assign(:turn_id, nil)
    |> assign(:stopping?, false)
    |> assign(:background, [])
    |> put_transcript(pending: nil, row: row)
  end

  # The turn's subagents still running in the background
  # (`ConversationServer.background_view/1`); each end comes as a row.
  defp apply_event(socket, {:background, turn_id, tasks}) do
    if socket.assigns.turn_id == turn_id, do: assign(socket, :background, tasks), else: socket
  end

  defp apply_event(socket, {:queue_changed, queue}), do: assign(socket, :queue, queue)

  defp apply_event(socket, {:conversation_changed, %Conversation{} = conversation}) do
    conversations =
      Enum.map(socket.assigns.conversations, fn
        %{id: id} when id == conversation.id -> conversation
        other -> other
      end)

    # A row's links are made for the conversation's tenant, so a move to
    # another tenant draws the rows again (`sync_rows/1`).
    socket
    |> assign(:conversation, conversation)
    |> assign(:conversations, conversations)
    |> sync_rows()
  end

  defp apply_event(socket, _event), do: socket

  # The newest `texts` whose sizes add up to `limit` bytes at most.
  defp within_bytes(texts, limit) do
    texts
    |> Enum.reduce_while({[], 0}, fn text, {kept, total} ->
      total = total + byte_size(text)
      if total > limit, do: {:halt, {kept, total}}, else: {:cont, {[text | kept], total}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # The suggested next message (`ConversationServer`): the AssistantInput
  # hook shows it in the empty box and Tab takes it; the hint names Tab.
  defp put_suggestion(socket, text) do
    if Map.get(socket.assigns, :suggestion) == text do
      socket
    else
      socket
      |> assign(:suggestion, text)
      |> push_event("assistant:suggestion", %{text: text})
    end
  end

  defp upsert(socket, row), do: put_transcript(socket, row: row)

  # The one place `:messages` and `:pending` are assigned, so the stream
  # follows them: `messages:` replaces the rows, `row:` upserts one by its
  # id (nil is no row), `pending:` sets the open permission card. The
  # stream is told once, after all of them.
  defp put_transcript(socket, changes) do
    changes
    |> Enum.reduce(socket, fn
      {:messages, messages}, acc -> assign(acc, :messages, messages)
      {:pending, pending}, acc -> assign(acc, :pending, pending)
      {:row, nil}, acc -> acc
      {:row, %Message{} = row}, acc -> assign(acc, :messages, upserted(acc.assigns.messages, row))
    end)
    |> sync_rows()
  end

  defp upserted(messages, row) do
    if Enum.any?(messages, &(&1.id == row.id)),
      do: Enum.map(messages, &if(&1.id == row.id, do: row, else: &1)),
      else: messages ++ [row]
  end

  # Brings the `:rows` stream to the rows that show now (`show_row?/3`),
  # from the ones drawn last (`:drawn`, with what they were drawn for).
  # Another conversation, tenant or "Show tool calls" draws them all again;
  # otherwise only the difference is sent: a row that no longer shows is
  # deleted, a new one is inserted where it stands among the rows that show
  # (a permission row whose card closed is not the last one), and a changed
  # one is updated where it is. The inserts go in the rows' order, so each
  # index is right when the client reaches it.
  defp sync_rows(socket) do
    %{messages: messages, pending: pending, conversation: conversation, drawn: drawn} =
      socket.assigns

    show_tools = show_tools?(socket)

    drawn_for =
      {conversation && conversation.id, conversation && conversation.tenant_id, show_tools}

    rows = Enum.filter(messages, &show_row?(&1, pending, show_tools))
    {was_for, was} = drawn
    socket = assign(socket, :drawn, {drawn_for, rows})

    cond do
      was_for != drawn_for and rows == [] and was == [] -> socket
      was_for != drawn_for -> stream(socket, :rows, rows, reset: true)
      true -> stream_changes(socket, was, rows)
    end
  end

  defp stream_changes(socket, was, rows) do
    before = Map.new(was, &{&1.id, &1})
    ids = MapSet.new(rows, & &1.id)
    last = length(rows) - 1

    socket =
      Enum.reduce(was, socket, fn row, acc ->
        if MapSet.member?(ids, row.id), do: acc, else: stream_delete(acc, :rows, row)
      end)

    rows
    |> Enum.with_index()
    |> Enum.reduce(socket, fn {row, index}, acc ->
      case Map.fetch(before, row.id) do
        {:ok, ^row} -> acc
        {:ok, _changed} -> stream_insert(acc, :rows, row)
        :error -> stream_insert(acc, :rows, row, at: if(index == last, do: -1, else: index))
      end
    end)
  end

  # Before the first `update/2` there is no user yet (`mount/1`).
  defp show_tools?(socket) do
    case socket.assigns[:current_user] do
      nil -> true
      user -> Map.get(user, :assistant_show_tools) != false
    end
  end

  # --- Sending ------------------------------------------------------------------

  defp send_text(socket, text, page_context) do
    case attachments(socket) do
      {:ok, attachments} ->
        if String.trim(text) == "" and attachments == [] do
          socket
        else
          message = {text, attachments}

          case prepare(socket, page_context) do
            {:ok, socket} -> deliver(socket, message, page_context)
            {:error, :turn_in_progress, socket} -> queue(socket, message, page_context)
            {:error, reason, socket} -> send_failed(socket, reason)
          end
        end

      {:error, notice} ->
        assign(socket, :notice, {:error, notice})
    end
  end

  # The attachments ready to go with the message, left as entries
  # (`:postpone`) until the message is accepted: a refused message keeps
  # them in the box, as it keeps its text.
  defp attachments(socket) do
    upload = socket.assigns.uploads[@upload]
    {_done, in_progress} = uploaded_entries(socket, @upload)

    cond do
      Enum.any?(upload.entries, &(upload_errors(upload, &1) != [])) ->
        {:error, "Remove the files that could not be attached first."}

      in_progress != [] ->
        {:error, "Wait for the attached files to finish uploading."}

      true ->
        uploaded =
          consume_uploaded_entries(socket, @upload, fn meta, _entry ->
            {:postpone, meta.attachment}
          end)

        {:ok, socket.assigns.held_attachments ++ uploaded}
    end
  end

  # Sent or queued: the server has the attachments now.
  defp drop_attachments(socket) do
    consume_uploaded_entries(socket, @upload, fn _meta, _entry -> {:ok, nil} end)
    assign(socket, :held_attachments, [])
  end

  defp prepare(socket, page_context) do
    with {:ok, socket} <- ensure_conversation(socket, page_context),
         {:ok, socket} <- ensure_tenant(socket, page_context) do
      {:ok, ensure_intake(socket, page_context)}
    end
  catch
    :exit, reason ->
      Logger.error("[Assistant] the conversation's server did not answer: #{inspect(reason)}")
      {:error, :server_exit, assign(socket, :server, nil)}
  end

  defp deliver(socket, {text, attachments}, page_context) do
    %{server: server, current_user: user} = socket.assigns

    accepted(
      socket,
      ConversationServer.send_message(server, text, user, page_context, attachments)
    )
  catch
    :exit, reason ->
      Logger.error("[Assistant] the conversation's server did not answer: #{inspect(reason)}")
      socket |> assign(:server, nil) |> send_failed(:server_exit)
  end

  # The page is in another tenant and a turn holds the conversation in this
  # one: the queue moves it when the message's turn comes.
  defp queue(socket, {text, attachments}, page_context) do
    %{server: server, current_user: user} = socket.assigns

    accepted(
      socket,
      ConversationServer.queue_message(server, text, user, page_context, attachments)
    )
  catch
    :exit, reason ->
      Logger.error("[Assistant] the conversation's server did not answer: #{inspect(reason)}")
      socket |> assign(:server, nil) |> send_failed(:server_exit)
  end

  defp accepted(socket, result) when result in [:ok, {:ok, :queued}],
    do:
      socket
      |> assign(:notice, nil)
      |> drop_attachments()
      |> push_event("assistant:sent", %{})

  defp accepted(socket, {:error, :empty}), do: socket
  defp accepted(socket, {:error, reason}), do: send_failed(socket, reason)

  defp send_failed(socket, reason) do
    Logger.error(
      "[Assistant] message of user #{socket.assigns.current_user.id} not sent: #{inspect(reason)}"
    )

    text =
      case reason do
        :not_available -> "The assistant is not available right now."
        :not_allowed -> "This tenant does not let you use the assistant."
        :queue_full -> "Too much is waiting already: send this once the assistant has answered."
        {:switch_tenant, reason} -> switch_refused_text(reason)
        {:attachments, reason} -> Attachments.error_text(reason)
        _ -> "The message could not be sent. See the server log for details."
      end

    assign(socket, :notice, {:error, text})
  end

  # The conversation could not follow the page into its tenant.
  defp switch_refused_text(:not_allowed),
    do:
      "The tenant this page is about does not let you use the assistant. " <>
        "Go back to a tenant that does, or ask its tenant admin."

  defp switch_refused_text({:backend_unusable, backend, _problem}),
    do:
      "This conversation runs on #{Backends.label(backend)}, which the tenant this page is " <>
        "about does not offer you. Start a new conversation here, or go back to its tenant."

  defp switch_refused_text(_reason),
    do: "The conversation could not move to this page's tenant. See the server log for details."

  # A new conversation starts in the tab's tenant: the one the sidebar was
  # offered in and whose backend and models the heading shows
  # (`assign_backend/1`). A page about another tenant (the tenant page names
  # the one it administers) then moves it there through `ensure_tenant/2`,
  # which the server refuses when that tenant does not let the user in.
  defp ensure_conversation(%{assigns: %{conversation: nil}} = socket, page_context) do
    user = socket.assigns.current_user

    %{
      next_model: next_model,
      next_effort: next_effort,
      next_permission_mode: next_permission_mode
    } = socket.assigns

    case Conversations.start(user, user.current_tenant_id, intake_id: intake_id(page_context)) do
      {:ok, conversation} ->
        socket =
          socket
          |> assign(:conversations, [conversation | socket.assigns.conversations])
          |> show(conversation)
          |> apply_next_model(next_model)
          |> apply_next_effort(next_effort)
          |> apply_next_permission_mode(next_permission_mode)

        if socket.assigns.server, do: {:ok, socket}, else: {:error, :not_opened, socket}

      {:error, error} ->
        {:error, error, socket}
    end
  end

  defp ensure_conversation(socket, _page_context) do
    server = socket.assigns.server

    if server && Process.alive?(server) do
      {:ok, socket}
    else
      # The server stopped (a crash): open it again and catch up.
      socket = show(socket, socket.assigns.conversation)
      if socket.assigns.server, do: {:ok, socket}, else: {:error, :not_opened, socket}
    end
  end

  # A model picked before the conversation existed (`show/2` resets the
  # assigns, so the caller read it first).
  defp apply_next_model(socket, nil), do: socket
  defp apply_next_model(%{assigns: %{server: nil}} = socket, _model), do: socket

  defp apply_next_model(socket, model) do
    %{server: server, current_user: user} = socket.assigns

    case ConversationServer.set_model(server, user, model) do
      :ok ->
        socket

      {:error, reason} ->
        Logger.warning(
          "[Assistant] picked model #{inspect(model)} not applied: #{inspect(reason)}"
        )

        assign(socket, :notice, {:error, "The model could not be set; the default is used."})
    end
  end

  # A reasoning level picked before the conversation existed, like the
  # model above.
  defp apply_next_effort(socket, nil), do: socket
  defp apply_next_effort(%{assigns: %{server: nil}} = socket, _effort), do: socket

  defp apply_next_effort(socket, effort) do
    %{server: server, current_user: user} = socket.assigns

    case ConversationServer.set_effort(server, user, effort) do
      :ok ->
        socket

      {:error, reason} ->
        Logger.warning(
          "[Assistant] picked reasoning level #{inspect(effort)} not applied: #{inspect(reason)}"
        )

        assign(
          socket,
          :notice,
          {:error, "The reasoning level could not be set; the default is used."}
        )
    end
  end

  # A permission mode picked before the conversation existed, like the
  # model above. The backend may have changed since the pick; one without
  # modes has no picker, so there is nothing to apply or to tell the user.
  defp apply_next_permission_mode(socket, nil), do: socket
  defp apply_next_permission_mode(%{assigns: %{server: nil}} = socket, _mode), do: socket

  defp apply_next_permission_mode(socket, mode) do
    %{server: server, current_user: user, conversation: conversation} = socket.assigns

    if Backends.permission_modes(conversation.backend) == [] do
      socket
    else
      case ConversationServer.set_permission_mode(server, user, mode) do
        :ok ->
          socket

        {:error, reason} ->
          Logger.warning(
            "[Assistant] picked permission mode #{inspect(mode)} not applied: #{inspect(reason)}"
          )

          assign(
            socket,
            :notice,
            {:error, "The permission mode could not be set; the default is used."}
          )
      end
    end
  end

  defp ensure_tenant(socket, %{tenant_id: tenant_id}) when is_binary(tenant_id) do
    %{conversation: conversation, server: server, current_user: user} = socket.assigns

    if conversation.tenant_id == tenant_id do
      {:ok, socket}
    else
      case ConversationServer.switch_tenant(server, tenant_id, user) do
        :ok -> {:ok, socket}
        {:error, :turn_in_progress} -> {:error, :turn_in_progress, socket}
        {:error, reason} -> {:error, {:switch_tenant, reason}, socket}
      end
    end
  end

  defp ensure_tenant(socket, _page_context), do: {:ok, socket}

  # A conversation used on an intake's page works on that intake from then
  # on (`Conversations.attach_intake/3`): what it creates is linked to it.
  defp ensure_intake(
         %{assigns: %{conversation: %{intake_id: nil} = conversation}} = socket,
         page_context
       ) do
    case intake_id(page_context) do
      nil ->
        socket

      intake_id ->
        user = socket.assigns.current_user
        assign(socket, :conversation, Conversations.attach_intake(conversation, user, intake_id))
    end
  end

  defp ensure_intake(socket, _page_context), do: socket

  defp intake_id(%{intake_id: intake_id}) when is_binary(intake_id), do: intake_id
  defp intake_id(_page_context), do: nil

  # --- Component events -----------------------------------------------------------

  @impl true
  # The turn the button was drawn for: the server stops it only while it is
  # still the running one. The browser already shows it stopping; the
  # server's `:turn_stopping` makes that the assign. A server that is gone
  # (a crash) never answers, so the sidebar opens the conversation again,
  # which drops the stale turn and its Stopping… line.
  def handle_event("stop", params, socket) do
    turn_id = params["turn"] || socket.assigns.turn_id

    case socket.assigns do
      %{server: server} when is_pid(server) ->
        if Process.alive?(server) do
          ConversationServer.stop_turn(server, turn_id)
          {:noreply, socket}
        else
          Logger.warning(
            "[Assistant] Stop: the conversation server for #{socket.assigns.conversation.id} " <>
              "is gone; opening the conversation again"
          )

          {:noreply, show(socket, socket.assigns.conversation)}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("remove_queued", %{"id" => id}, socket) do
    %{server: server, current_user: user} = socket.assigns

    socket =
      case server && ConversationServer.remove_queued(server, user, id) do
        {:error, :not_found} ->
          socket

        {:error, reason} ->
          Logger.warning("[Assistant] queued message not removed: #{inspect(reason)}")
          assign(socket, :notice, {:error, "The message could not be removed from the queue."})

        _removed ->
          socket
      end

    {:noreply, socket}
  end

  # Edit: the queued message goes back into the box, before what is typed
  # there, and leaves the queue, so it cannot start while it is edited.
  def handle_event("edit_queued", %{"id" => id}, socket) do
    %{server: server, current_user: user} = socket.assigns

    socket =
      case server && ConversationServer.take_queued(server, user, id) do
        {:ok, text, attachments} ->
          # The attachments stay here, beside the box's own entries; the
          # browser is sent the text alone.
          socket
          |> update(:held_attachments, &(&1 ++ attachments))
          |> push_event("assistant:edit", %{text: text})

        {:error, :not_found} ->
          assign(socket, :notice, {:error, "The queued message has already been sent."})

        {:error, reason} ->
          Logger.warning("[Assistant] queued message not taken for editing: #{inspect(reason)}")
          assign(socket, :notice, {:error, "The queued message could not be edited."})

        nil ->
          socket
      end

    {:noreply, socket}
  end

  # The message box's Up/Down history (the AssistantInput hook asks on the
  # first Up): what the user sent, newest first, across their
  # conversations, each text once. A message longer than
  # `@history_entry_bytes` (a pasted log) is left out, and the reply stops
  # at `@history_bytes`, so it stays small on the socket. A failed read is
  # an empty history.
  def handle_event("history", _params, socket) do
    user = socket.assigns.current_user

    entries =
      case Message.history(actor: user) do
        {:ok, rows} ->
          rows
          |> Enum.map(& &1.text)
          |> Enum.reject(&(byte_size(&1) > @history_entry_bytes))
          |> Enum.uniq()
          |> Enum.take(@history_entries)
          |> within_bytes(@history_bytes)

        {:error, error} ->
          Logger.error("[Assistant] history of user #{user.id} not read: #{inspect(error)}")
          []
      end

    {:reply, %{entries: entries}, socket}
  end

  # The upload form's change: the entries are checked as they upload
  # (`AttachmentWriter`), so there is nothing to validate here.
  def handle_event("attachments_validate", _params, socket), do: {:noreply, socket}

  def handle_event("attachment_remove", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, @upload, ref)}

  def handle_event("held_attachment_remove", %{"index" => index}, socket) do
    case Integer.parse(index) do
      {index, ""} -> {:noreply, update(socket, :held_attachments, &List.delete_at(&1, index))}
      _other -> {:noreply, socket}
    end
  end

  def handle_event("resume_queue", _params, socket) do
    %{server: server, current_user: user} = socket.assigns

    socket =
      case server && ConversationServer.resume_queue(server, user) do
        {:error, {:attachments, reason}} ->
          Logger.warning("[Assistant] queue not resumed: attachments refused: #{inspect(reason)}")

          assign(
            socket,
            :notice,
            {:error,
             Attachments.error_text(reason) <>
               " Edit the queued message, or pick a model that reads it."}
          )

        {:error, reason} ->
          Logger.warning("[Assistant] queue not resumed: #{inspect(reason)}")
          assign(socket, :notice, {:error, "The queue could not be resumed."})

        _resumed ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("permission", %{"req" => req_id, "decision" => decision}, socket)
      when decision in ["allow", "allow_session", "deny"] do
    %{conversation: conversation, current_user: user} = socket.assigns

    decision =
      case decision do
        "allow" -> :allow
        "allow_session" -> :allow_session
        "deny" -> :deny
      end

    socket =
      case conversation && Permissions.answer(conversation.id, req_id, decision, user) do
        :ok ->
          socket

        {:error, reason} ->
          Logger.warning("[Assistant] permission #{req_id} not answered: #{inspect(reason)}")
          assign(socket, :notice, {:error, "The answer did not reach the assistant."})

        nil ->
          socket
      end

    {:noreply, socket}
  end

  # A question card (AskUserQuestion): per question the picked option, or
  # options when several may be picked, and what was typed in Other; all
  # of it joined with commas, keyed by the question's text as the agent
  # reads it. A question left unanswered is left out.
  def handle_event("permission_answer", %{"req" => req_id} = params, socket) do
    %{conversation: conversation, current_user: user, pending: card} = socket.assigns
    answers = question_answers((card && card[:questions]) || [], params)

    socket =
      cond do
        answers == %{} ->
          assign(socket, :notice, {:error, "Pick an answer first."})

        conversation == nil ->
          socket

        true ->
          case Permissions.answer(conversation.id, req_id, {:answers, answers}, user) do
            :ok ->
              assign(socket, :notice, nil)

            {:error, reason} ->
              Logger.warning("[Assistant] question #{req_id} not answered: #{inspect(reason)}")
              assign(socket, :notice, {:error, "The answer did not reach the assistant."})
          end
      end

    {:noreply, socket}
  end

  # Before the first message there is no conversation yet: the pick is
  # kept and applied when the first message starts it.
  def handle_event("set_model", %{"model" => model}, %{assigns: %{conversation: nil}} = socket),
    do: {:noreply, assign(socket, :next_model, if(model == "", do: nil, else: model))}

  def handle_event("set_model", %{"model" => model}, socket) do
    %{server: server, current_user: user} = socket.assigns

    socket =
      case server && ConversationServer.set_model(server, user, model) do
        :ok ->
          socket

        {:error, reason} ->
          Logger.warning("[Assistant] model not changed: #{inspect(reason)}")
          assign(socket, :notice, {:error, "The model could not be changed."})

        nil ->
          socket
      end

    {:noreply, socket}
  end

  # Like the model: kept until the first message starts the conversation.
  def handle_event(
        "set_effort",
        %{"effort" => effort},
        %{assigns: %{conversation: nil}} = socket
      ),
      do: {:noreply, assign(socket, :next_effort, if(effort == "", do: nil, else: effort))}

  def handle_event("set_effort", %{"effort" => effort}, socket) do
    %{server: server, current_user: user} = socket.assigns

    socket =
      case server && ConversationServer.set_effort(server, user, effort) do
        :ok ->
          socket

        {:error, reason} ->
          Logger.warning("[Assistant] reasoning level not changed: #{inspect(reason)}")
          assign(socket, :notice, {:error, "The reasoning level could not be changed."})

        nil ->
          socket
      end

    {:noreply, socket}
  end

  # Like the model: kept until the first message starts the conversation.
  def handle_event(
        "set_permission_mode",
        %{"permission_mode" => mode},
        %{assigns: %{conversation: nil}} = socket
      ),
      do: {:noreply, assign(socket, :next_permission_mode, if(mode == "", do: nil, else: mode))}

  def handle_event("set_permission_mode", %{"permission_mode" => mode}, socket) do
    %{server: server, current_user: user} = socket.assigns

    socket =
      case server && ConversationServer.set_permission_mode(server, user, mode) do
        :ok ->
          socket

        {:error, reason} ->
          Logger.warning("[Assistant] permission mode not changed: #{inspect(reason)}")
          assign(socket, :notice, {:error, "The permission mode could not be changed."})

        nil ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("clear_context", _params, socket) do
    socket =
      case socket.assigns.server &&
             ConversationServer.clear_context(socket.assigns.server, socket.assigns.current_user) do
        :ok ->
          socket

        {:error, :turn_in_progress} ->
          assign(socket, :notice, :busy)

        {:error, reason} ->
          Logger.warning("[Assistant] context not cleared: #{inspect(reason)}")
          assign(socket, :notice, {:error, "The context could not be cleared."})

        nil ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("toggle_list", _params, socket) do
    {:noreply, assign(socket, :show_list?, not socket.assigns.show_list?)}
  end

  def handle_event("new_conversation", _params, socket) do
    # The old conversation's agent leaves the drafts it joined, or the
    # editor lists it until its lease runs out while the new one joins too.
    server = socket.assigns.server
    if server && Process.alive?(server), do: ConversationServer.leave_drafts(server)

    # The next message starts it: no empty conversations are stored. The
    # mark keeps the next page on it as well (`load/1`).
    {:noreply, socket |> leave() |> mark_new_conversation() |> assign(:show_list?, false)}
  end

  def handle_event("open_conversation", %{"id" => id}, socket) do
    user = socket.assigns.current_user

    socket =
      case Enum.find(socket.assigns.conversations, &(&1.id == id)) do
        nil ->
          Logger.warning("[Assistant] user #{user.id} opened unknown conversation #{id}")
          socket

        conversation ->
          conversation =
            case Conversation.touch(conversation, actor: user) do
              {:ok, touched} ->
                touched

              {:error, error} ->
                Logger.error("[Assistant] conversation #{id} not touched: #{inspect(error)}")
                conversation
            end

          socket
          |> assign(:conversations, [
            conversation | Enum.reject(socket.assigns.conversations, &(&1.id == id))
          ])
          |> show(conversation)
      end

    {:noreply, assign(socket, :show_list?, false)}
  end

  def handle_event("delete_conversation", %{"id" => id}, socket) do
    user = socket.assigns.current_user
    current? = match?(%{id: ^id}, socket.assigns.conversation)
    socket = if current?, do: leave(socket), else: socket

    socket =
      case Conversations.delete(id, user) do
        :ok ->
          assign(
            socket,
            :conversations,
            Enum.reject(socket.assigns.conversations, &(&1.id == id))
          )

        {:error, error} ->
          Logger.error("[Assistant] conversation #{id} not deleted: #{inspect(error)}")
          assign(socket, :notice, {:error, "The conversation could not be deleted."})
      end

    {:noreply, socket}
  end

  # --- Rendering --------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns = assign_backend(assigns)

    ~H"""
    <aside
      id="assistant-sidebar"
      class={[
        "fixed right-0 top-[var(--alternera-page-bar)] sm:top-0 bottom-0 z-30 w-full sm:w-[28rem] flex-col",
        "bg-white dark:bg-gray-900 border-l border-gray-200 dark:border-gray-700 shadow-lg",
        if(@open?, do: "flex", else: "hidden")
      ]}
      aria-label="Assistant"
      data-state={if @open?, do: "open", else: "closed"}
      data-palette-exclude
    >
      <%= if @open? do %>
        <header class="flex items-center gap-2 px-4 h-12 border-b border-gray-200 dark:border-gray-700 shrink-0">
          <.icon name="hero-sparkles" class="w-4 h-4 text-blue-600 dark:text-blue-400" />
          <h2 class="text-sm font-semibold text-gray-900 dark:text-white flex items-center gap-1">
            Assistant <.help_link topic={:assistant} />
          </h2>
          <div class="ml-auto flex items-center gap-1">
            <button
              type="button"
              id="assistant-conversations-toggle"
              phx-click="toggle_list"
              phx-target={@myself}
              class="alternera-icon-btn p-1.5 rounded-md dark:hover:text-white dark:hover:bg-gray-800"
              title="Conversations"
              aria-label="Conversations"
              aria-expanded={to_string(@show_list?)}
            >
              <.icon name="hero-queue-list" class="w-4 h-4" />
            </button>
            <button
              type="button"
              id="assistant-new-conversation"
              phx-click="new_conversation"
              phx-target={@myself}
              class="alternera-icon-btn p-1.5 rounded-md dark:hover:text-white dark:hover:bg-gray-800"
              title="New conversation"
              aria-label="New conversation"
            >
              <.icon name="hero-plus" class="w-4 h-4" />
            </button>
            <button
              type="button"
              id="assistant-close"
              phx-click="assistant_toggle"
              class="alternera-icon-btn p-1.5 rounded-md dark:hover:text-white dark:hover:bg-gray-800"
              title="Close the assistant"
              aria-label="Close the assistant"
            >
              <.icon name="hero-x-mark" class="w-4 h-4" />
            </button>
          </div>
        </header>

        <div
          :if={@conversation}
          id="assistant-conversation-heading"
          class="px-4 py-2 space-y-2 border-b border-gray-200 dark:border-gray-700 text-xs text-gray-600 dark:text-gray-300 shrink-0"
        >
          <%!-- The backend the conversation runs on. Its title is in the
               conversation list and its tenant is the page's, so neither
               is repeated here. --%>
          <div
            id="assistant-backend"
            data-backend={@conversation.backend}
            class="truncate text-gray-500 dark:text-gray-400"
          >
            {Backends.label(@conversation.backend)}
          </div>

          <%!-- The pickers, each labelled, in one column of full-width
               controls: a bare "Default (the model's own)" said nothing. --%>
          <div
            :if={pickers?(@conversation.backend, @backend_source)}
            id="assistant-pickers"
            class="grid grid-cols-[auto_minmax(0,1fr)] items-center gap-x-3 gap-y-1"
          >
            <.model_picker
              backend={@conversation.backend}
              source={@backend_source}
              value={@conversation.model}
              myself={@myself}
            />
            <.effort_picker
              backend={@conversation.backend}
              source={@backend_source}
              value={@conversation.effort}
              myself={@myself}
            />
            <.mode_picker
              backend={@conversation.backend}
              value={@conversation.permission_mode}
              myself={@myself}
            />
          </div>

          <div class="flex items-center gap-2 min-w-0">
            <%!-- Untargeted: the LiveView's hook saves it on the user and
                 replaces @current_user, as the sidebar's open state. --%>
            <.alternera_checkbox
              id="assistant-show-tools"
              name="assistant_show_tools"
              label="Show tool calls"
              checked={@current_user.assistant_show_tools}
              phx-click="assistant_toggle_tools"
              class="shrink-0 [&_span]:text-xs [&_span]:font-normal"
            />
            <span
              :if={context_usage(@messages)}
              id="assistant-context"
              title={context_title(context_usage(@messages))}
              class="ml-auto shrink-0 tabular-nums text-gray-500 dark:text-gray-400"
            >
              {context_label(context_usage(@messages))}
            </span>
            <.alternera_button
              :if={@turn_id == nil and @messages != []}
              type="button"
              id="assistant-clear-context"
              variant="outline"
              size="xs"
              phx-click="clear_context"
              phx-target={@myself}
              title="The agent forgets this conversation so far; the messages stay"
              class={if(context_usage(@messages), do: "shrink-0", else: "shrink-0 ml-auto")}
            >
              <.icon name="hero-arrow-path" class="w-3 h-3 mr-1" /> Clear context
            </.alternera_button>
          </div>
        </div>

        <ul
          :if={@show_list?}
          id="assistant-conversations"
          class="border-b border-gray-200 dark:border-gray-700 max-h-64 overflow-y-auto divide-y divide-gray-100 dark:divide-gray-800 shrink-0"
        >
          <li :if={@conversations == []} class="px-4 py-3 text-sm text-gray-500 dark:text-gray-400">
            No conversations yet.
          </li>
          <li
            :for={conversation <- @conversations}
            id={"assistant-conversation-item-#{conversation.id}"}
            class={[
              "flex items-center gap-2 px-4 py-2 text-sm",
              @conversation && @conversation.id == conversation.id &&
                "bg-gray-50 dark:bg-gray-800"
            ]}
          >
            <button
              type="button"
              id={"assistant-conversation-#{conversation.id}"}
              phx-click="open_conversation"
              phx-value-id={conversation.id}
              phx-target={@myself}
              class="flex-1 min-w-0 text-left truncate text-gray-800 dark:text-gray-200 hover:underline"
            >
              {conversation.title || "New conversation"}
            </button>
            <button
              type="button"
              id={"assistant-delete-#{conversation.id}"}
              phx-click="delete_conversation"
              phx-value-id={conversation.id}
              phx-target={@myself}
              data-confirm="Delete this conversation and its messages?"
              class="p-1 rounded text-gray-400 hover:text-red-600 dark:hover:text-red-400"
              title="Delete conversation"
              aria-label="Delete conversation"
            >
              <.icon name="hero-trash" class="w-4 h-4" />
            </button>
          </li>
        </ul>

        <div id="assistant-transcript" class="flex-1 overflow-y-auto px-4 py-3 space-y-3 text-sm">
          <div
            :if={@conversation == nil and @backend}
            id="assistant-new-heading"
            class="flex flex-wrap items-center gap-x-2 gap-y-1.5 min-w-0 text-xs text-gray-600 dark:text-gray-300"
          >
            <span class="shrink-0 whitespace-nowrap px-1.5 py-0.5 rounded bg-gray-100 dark:bg-gray-800">
              {Backends.label(@backend)}
            </span>
            <.model_picker
              backend={@backend}
              source={@backend_source}
              value={@next_model}
              myself={@myself}
            />
            <.effort_picker
              backend={@backend}
              source={@backend_source}
              value={@next_effort}
              myself={@myself}
            />
            <.mode_picker backend={@backend} value={@next_permission_mode} myself={@myself} />
          </div>
          <p
            :if={@conversation == nil}
            id="assistant-empty"
            class="text-gray-500 dark:text-gray-400"
          >
            Ask about what you see on this page: a pipeline, a test, an exchange. The assistant
            works through the proxy's own tools at your role in the current tenant.
          </p>

          <%!-- A stream, not a :for over @messages (keyed or not): the
               client renders every function component of a LiveComponent
               again on each of its diffs, so rows in a :for were all built
               and morphed again on any update of the sidebar. Only a
               stream keeps the rows that did not change out of a patch.
               The rows that show are chosen in sync_rows/1; each row's
               root carries the stream's DOM id, assistant-msg-<id>.
               The tags touch (phx-no-format keeps them so): white space
               inside would keep an empty container from being :empty, and
               it would add a gap above what follows. --%>
          <div
            id="assistant-rows"
            phx-update="stream"
            class="space-y-3 empty:hidden"
            phx-no-format
          ><.transcript_row
              :for={{_dom_id, row} <- @streams.rows}
              row={row}
              tenant_id={@conversation && @conversation.tenant_id}
            /></div>

          <div
            :if={@conversation}
            id={"assistant-stream-#{@conversation.id}"}
            phx-hook="AssistantTranscript"
            phx-update="ignore"
            data-turn={@turn_id}
            class="assistant-markdown text-gray-900 dark:text-gray-100 empty:hidden"
          >
            {if @streamed_text != "", do: Markdown.to_html(@streamed_text, @conversation.tenant_id)}
          </div>

          <.permission_card :if={@pending} card={@pending} myself={@myself} />

          <div :if={@turn_id} id="assistant-working">
            <%!-- One element per turn (its id carries the turn), so what the
                 Stop click set in the browser goes with the turn it stopped.
                 The click marks it stopping at once (data-stopping, the
                 button disabled) without waiting for the server; the
                 server's own `stopping?` (the `:turn_stopping` broadcast, or
                 a snapshot taken mid-stop) says the same for every sidebar. --%>
            <div
              id={"assistant-working-#{@turn_id}"}
              data-stopping={@stopping?}
              class="group flex items-center gap-2 text-xs text-gray-500 dark:text-gray-400"
            >
              <.icon name="hero-arrow-path" class="w-3.5 h-3.5 animate-spin" />
              <span id="assistant-working-label">
                <span class="group-data-[stopping]:hidden">Working…</span>
                <span class="hidden group-data-[stopping]:inline">Stopping…</span>
              </span>
              <.alternera_button
                type="button"
                id="assistant-stop"
                variant="danger-outline"
                size="xs"
                class="ml-auto"
                disabled={@stopping?}
                phx-click={
                  JS.push("stop", value: %{turn: @turn_id}, target: @myself)
                  |> JS.set_attribute({"data-stopping", "true"},
                    to: "#assistant-working-#{@turn_id}"
                  )
                  |> JS.set_attribute({"disabled", "disabled"})
                }
                title="Stop the assistant's answer"
              >
                <.icon name="hero-stop" class="w-3.5 h-3.5" /> Stop
              </.alternera_button>
            </div>
            <%!-- Subagents the agent left working in the background: the
                 turn goes on until they end (a message sent meanwhile waits
                 in the queue), and Stop ends them too. --%>
            <ul
              :if={@background != []}
              id="assistant-background"
              class="mt-1.5 space-y-1"
              aria-label="Background agents"
            >
              <li
                :for={task <- @background}
                id={"assistant-background-#{task.task_id}"}
                class="flex items-center gap-1.5 text-xs text-gray-600 dark:text-gray-300"
              >
                <span class="alternera-pill alternera-pill-round alternera-pill-blue shrink-0 text-[10px] font-semibold">
                  <.icon name="hero-arrow-path" class="w-3 h-3 mr-0.5 animate-spin" />Background agent
                </span>
                <span class="min-w-0 truncate" title={task.description}>
                  {task.description || task.subagent_type || "running"}
                </span>
              </li>
            </ul>
          </div>
        </div>

        <div class="border-t border-gray-200 dark:border-gray-700 px-4 py-3 space-y-2 shrink-0">
          <.queue_panel queue={@queue} running?={@turn_id != nil} myself={@myself} />
          <.callout :if={@notice == :busy} id="assistant-busy-notice" kind={:info} size={:sm}>
            Wait for the current answer, or stop it, first.
          </.callout>
          <.callout
            :if={match?({:error, _}, @notice)}
            id="assistant-error-notice"
            kind={:error}
            size={:sm}
          >
            {elem(@notice, 1)}
          </.callout>

          <%!-- The attachments' upload: its own form, as the message form is
               the LiveView's (for the page context) and an upload belongs to
               this component. Never shown: the AssistantInput hook hands it
               what is pasted, dropped or picked. --%>
          <form
            id="assistant-attachments-form"
            phx-change="attachments_validate"
            phx-target={@myself}
            class="hidden"
          >
            <.live_file_input upload={@uploads.assistant_attachments} tabindex="-1" />
          </form>

          <.form for={@form} id="assistant-form" phx-submit="assistant_send" class="space-y-2">
            <%!-- Where the user was in an editor, which the message carries:
                 the AssistantPlace hook owns the chip and the hidden field
                 (phx-update="ignore"), so moving around an editor costs no
                 round trip. Not a <.alternera_badge>: the hook shows and
                 hides it and writes its text. --%>
            <div id="assistant-place" phx-hook="AssistantPlace" phx-update="ignore">
              <input type="hidden" name="assistant[place]" value="" />
              <span
                data-place-chip
                hidden
                class="alternera-pill alternera-pill-indigo inline-flex max-w-full items-center gap-1"
              >
                <.icon name="hero-map-pin" class="w-3.5 h-3.5 shrink-0" />
                <span data-place-label class="truncate font-mono"></span>
                <button
                  type="button"
                  data-place-dismiss
                  class="shrink-0 rounded hover:text-gray-900 dark:hover:text-white"
                  aria-label="Do not tell the assistant where you are"
                >
                  <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
                </button>
              </span>
            </div>
            <%!-- A plain textarea rather than <.input>: the input component's
                 textarea has no padding and takes no class of its own.
                 phx-update="ignore": the form has no phx-change, so the server
                 never holds what is typed, and a patch would put the empty
                 value back whenever the box is not focused (a click on a
                 permission card's button, a streamed answer). The
                 AssistantInput hook owns the value: it keeps the draft across
                 pages and clears it once a message is sent. phx-target sends
                 the hook's `history` request to this component. --%>
            <.attachment_strip
              upload={@uploads.assistant_attachments}
              held={@held_attachments}
              myself={@myself}
            />
            <textarea
              id="assistant-input"
              name={@form[:text].name}
              rows="4"
              placeholder="Ask the assistant…"
              autocomplete="off"
              aria-label="Message to the assistant"
              phx-hook="AssistantInput"
              phx-update="ignore"
              phx-target={@myself}
              class="alternera-input block w-full min-h-[7rem] max-h-[40vh] overflow-y-auto resize-y leading-6 dark:text-zinc-100 placeholder:text-gray-400 dark:placeholder:text-gray-500 text-sm"
            >{Phoenix.HTML.Form.normalize_value("textarea", @form[:text].value)}</textarea>
            <div class="flex items-center justify-end gap-2">
              <%!-- Opens a file picker the AssistantInput hook owns, so a
                   picked picture is scaled down as a pasted one is. --%>
              <button
                type="button"
                id="assistant-attach"
                data-attach
                class="alternera-icon-btn shrink-0"
                title="Attach images, PDFs or text files (or paste or drop them in the box)"
                aria-label="Attach files"
              >
                <.icon name="hero-paper-clip" class="w-4 h-4" />
              </button>
              <p id="assistant-input-hint" class="mr-auto text-xs text-gray-500 dark:text-gray-400">
                <%!-- Hidden by CSS once the box holds text, where Tab moves on
                     (`.alternera-suggestion-hint` in app.css). --%>
                <span
                  :if={@suggestion && !@turn_id}
                  id="assistant-suggestion-hint"
                  class="alternera-suggestion-hint"
                >
                  Tab takes the suggestion ·
                </span>
                Enter to {if @turn_id, do: "queue", else: "send"}, Shift+Enter for a new line,
                ↑ for history
              </p>
              <.alternera_button type="submit" id="assistant-send" size="sm">
                {if @turn_id, do: "Queue", else: "Send"}
              </.alternera_button>
            </div>
          </.form>
        </div>
      <% end %>
    </aside>
    """
  end

  # The backend the heading shows and whose settings its pickers read: the
  # conversation's, or the one a new conversation would start on in the
  # user's current tenant (`Access.for_user/2`); the tenant's own settings
  # when the tenant runs it, else the installation's.
  defp assign_backend(assigns) do
    user = assigns.current_user

    {tenant_id, backend} =
      case assigns.conversation do
        nil -> {user.current_tenant_id, Access.for_user(user, user.current_tenant_id)}
        conversation -> {conversation.tenant_id, conversation.backend}
      end

    assigns
    |> assign(:backend, backend)
    |> assign(:backend_source, backend && Access.settings_source(user, tenant_id, backend))
  end

  # The open card stands in for its own row.
  attr :backend, :string, required: true
  attr :source, :any, required: true
  attr :value, :string, default: nil
  attr :myself, :any, required: true

  # The model a conversation uses: shown for the backend whenever its
  # settings (the tenant's or the installation's) list models for it.
  defp model_picker(assigns) do
    ~H"""
    <.form
      :if={Backends.models(@backend, @source) != []}
      for={%{}}
      id="assistant-model-form"
      phx-change="set_model"
      phx-target={@myself}
      class="contents"
    >
      <.picker_select
        id="assistant-model"
        name="model"
        label="Model"
        value={@value || ""}
        options={model_options(@backend, @source)}
      />
    </.form>
    """
  end

  defp model_options(backend, source) do
    [
      {"", "Default (#{Backends.default_model_label(backend, source)})"}
      | Enum.map(Backends.models(backend, source), &{&1, &1})
    ]
  end

  attr :backend, :string, required: true
  attr :source, :any, required: true
  attr :value, :string, default: nil
  attr :myself, :any, required: true

  # The reasoning level a conversation uses: shown for a backend that takes
  # one (the API backends; the coding agent has none to pick).
  defp effort_picker(assigns) do
    ~H"""
    <.form
      :if={Backends.efforts(@backend) != []}
      for={%{}}
      id="assistant-effort-form"
      phx-change="set_effort"
      phx-target={@myself}
      class="contents"
    >
      <.picker_select
        id="assistant-effort"
        name="effort"
        label="Reasoning"
        value={@value || ""}
        options={effort_options(@backend, @source)}
        title="Reasoning level for this conversation"
      />
    </.form>
    """
  end

  defp effort_options(backend, source),
    do: [
      {"", "Default (#{Backends.default_effort_label(backend, source)})"}
      | Backends.efforts(backend)
    ]

  attr :backend, :string, required: true
  attr :value, :string, default: nil
  attr :myself, :any, required: true

  # The permission mode a conversation's turns run in: shown for a backend
  # that has modes (the coding agent; the API backends have none to pick).
  # What a mode does is the CLI's; the first option is the default, so there
  # is no separate "Default" entry.
  defp mode_picker(assigns) do
    ~H"""
    <.form
      :if={Backends.permission_modes(@backend) != []}
      for={%{}}
      id="assistant-permission-mode-form"
      phx-change="set_permission_mode"
      phx-target={@myself}
      class="contents"
    >
      <.picker_select
        id="assistant-permission-mode"
        name="permission_mode"
        label="Permission mode"
        value={@value || "manual"}
        options={Backends.permission_modes(@backend)}
        title="How much the agent may do without asking, from the next turn. The proxy's deletes, settings and saves ask in every mode."
      />
    </.form>
    """
  end

  # Whether the heading draws any picker (`model_picker/1`, `effort_picker/1`,
  # `mode_picker/1` show only for a backend with something to pick).
  defp pickers?(backend, source) do
    Backends.models(backend, source) != [] or Backends.efforts(backend) != [] or
      Backends.permission_modes(backend) != []
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :options, :list, required: true
  attr :rest, :global, include: ~w(title)

  # One picker's row of the heading's two-column grid (its form is
  # `contents`): the label, then a full-width compact select.
  defp picker_select(assigns) do
    ~H"""
    <label for={@id} class="text-gray-500 dark:text-gray-400">{@label}</label>
    <select id={@id} name={@name} class="alternera-input-xs w-full min-w-0" {@rest}>
      <option :for={{value, label} <- @options} value={value} selected={@value == to_string(value)}>
        {label}
      </option>
    </select>
    """
  end

  # How full the context was at the end of the latest turn that reported it,
  # nothing once the context was cleared since (`ConversationServer` records it on the `:result` row; a row read back
  # from the database has string keys).
  defp context_usage(messages) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(&1.kind != :context_cleared))
    |> Enum.find_value(fn
      %{kind: :result, stats: %{} = stats} ->
        case stat(stats, :context_tokens) do
          tokens when is_integer(tokens) -> {tokens, stat(stats, :context_window)}
          _ -> nil
        end

      _row ->
        nil
    end)
  end

  defp stat(stats, key), do: Map.get(stats, key, Map.get(stats, Atom.to_string(key)))

  defp context_label({tokens, window}) when is_integer(window) and window > 0,
    do: "Context #{round(tokens * 100 / window)}%"

  defp context_label({tokens, _window}), do: "Context #{short_tokens(tokens)} tokens"

  defp context_title({tokens, window}) when is_integer(window) and window > 0,
    do: "#{delimit(tokens)} of #{delimit(window)} tokens in the model's context"

  defp context_title({tokens, _window}),
    do: "#{delimit(tokens)} tokens in the model's context (its size is not known)"

  defp short_tokens(n) when n >= 1_000_000, do: "#{Float.round(n / 1_000_000, 1)}M"
  defp short_tokens(n) when n >= 1_000, do: "#{round(n / 1_000)}K"
  defp short_tokens(n), do: Integer.to_string(n)

  defp delimit(n) do
    n
    |> Integer.to_string()
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.chunk_every(3)
    |> Enum.map_join(",", &Enum.join/1)
    |> String.reverse()
  end

  # Tool cards follow the user's "Show tool calls"; permission cards and
  # every other row always show.
  defp show_row?(%{kind: :permission, id: id}, %{message_id: id}, _show_tools), do: false
  defp show_row?(%{kind: :tool_call}, _pending, show_tools), do: show_tools != false
  defp show_row?(_row, _pending, _show_tools), do: true

  # Results are indented on the server when they are JSON (a preview may be
  # cut, so it is not parsed again here).
  defp json_preview?(preview) when is_binary(preview),
    do: String.starts_with?(String.trim_leading(preview), ["{", "["])

  defp json_preview?(_preview), do: false

  attr :row, Message, required: true
  attr :tenant_id, :string, default: nil

  defp transcript_row(%{row: %{kind: :context_cleared}} = assigns) do
    ~H"""
    <div
      id={"assistant-msg-#{@row.id}"}
      data-kind="context_cleared"
      role="separator"
      class="flex items-center gap-2 py-1 text-xs text-gray-500 dark:text-gray-400"
    >
      <span class="flex-1 border-t border-gray-300 dark:border-gray-600"></span>
      Context cleared: the agent remembers nothing above
      <span class="flex-1 border-t border-gray-300 dark:border-gray-600"></span>
    </div>
    """
  end

  defp transcript_row(%{row: %{kind: :user}} = assigns) do
    ~H"""
    <div id={"assistant-msg-#{@row.id}"} data-kind="user" class="flex flex-col items-end gap-1">
      <%!-- The text touches both tags: pre-wrap would show the template's
           line breaks and indentation as a gap around it. phx-no-format
           keeps the formatter from moving it back onto its own line. --%>
      <.sent_attachments
        :if={Map.get(@row, :attachments) not in [nil, []]}
        row_id={@row.id}
        attachments={@row.attachments}
      />
      <div
        :if={@row.text not in [nil, ""]}
        class="max-w-[85%] rounded-lg px-3 py-2 bg-blue-50 dark:bg-gray-800 text-gray-900 dark:text-gray-100 whitespace-pre-wrap"
        phx-no-format
      >{@row.text}</div>
      <%!-- Where in an editor the user was, as the message told the agent. --%>
      <.alternera_badge
        :if={Map.get(@row, :place)}
        id={"assistant-msg-#{@row.id}-place"}
        color="indigo"
        class="max-w-[85%] truncate font-mono"
        title="The assistant was told you were here"
      >
        <%!-- A literal span rather than <.icon>: this renders inside a
             stream row, where a static class is shared across the diff. --%>
        <span class="hero-map-pin w-3 h-3 mr-0.5" />{@row.place}
      </.alternera_badge>
    </div>
    """
  end

  # The agent's answer as markdown (`Assistant.Markdown`): an allowlist of
  # tags, everything escaped, and its `app:` links live where
  # `AppLinks.agent_link/2` accepts them for the conversation's tenant
  # (spec 058, R3); any other link stays as the text the agent wrote.
  #
  # Each fenced code block gets a copy button of its own (its code, without
  # the fences), and the answer one under it (its Markdown as written).
  defp transcript_row(%{row: %{kind: :assistant}} = assigns) do
    assigns = assign(assigns, :parts, answer_parts(assigns.row.text))

    ~H"""
    <div id={"assistant-msg-#{@row.id}"} data-kind="assistant" class="group/answer">
      <div class="assistant-markdown text-gray-900 dark:text-gray-100">
        <%= for {part, i} <- Enum.with_index(@parts) do %>
          <%= case part do %>
            <% {:code, fenced, code} -> %>
              <%!-- The button above the block, not on it: a long first
                   line would run under it. --%>
              <div id={"assistant-msg-#{@row.id}-code-#{i}"}>
                <div class="flex justify-end">
                  <.copy_button
                    id={"assistant-msg-#{@row.id}-copy-#{i}"}
                    text={code}
                    title="Copy this block"
                    size={:sm}
                  />
                </div>
                {Markdown.to_html(fenced, @tenant_id)}
              </div>
            <% {:prose, text} -> %>
              {Markdown.to_html(text, @tenant_id)}
          <% end %>
        <% end %>
      </div>
      <div :if={@row.text not in [nil, ""]} class="mt-1 flex">
        <.copy_button
          id={"assistant-msg-#{@row.id}-copy"}
          text={@row.text}
          title="Copy the answer"
          size={:sm}
        />
      </div>
    </div>
    """
  end

  defp transcript_row(%{row: %{kind: :tool_call}} = assigns) do
    ~H"""
    <div
      id={"assistant-msg-#{@row.id}"}
      data-kind="tool_call"
      data-error={to_string(@row.is_error)}
      class={[
        "rounded-md border border-gray-200 dark:border-gray-700 border-l-4 px-3 py-2 text-xs",
        "bg-white dark:bg-gray-900/60",
        if(@row.is_error, do: "border-l-red-500", else: "border-l-gray-400 dark:border-l-gray-500")
      ]}
    >
      <div class="flex items-center gap-1.5 font-medium text-gray-800 dark:text-gray-200">
        <%!-- Literal spans rather than <.icon>: this renders inside a
             stream row, where a static class is shared across the diff. --%>
        <span
          :if={@row.is_error}
          class="hero-exclamation-circle w-3.5 h-3.5 text-red-600 dark:text-red-400"
        />
        <span :if={!@row.is_error} class="hero-wrench-screwdriver w-3.5 h-3.5 text-gray-500" />
        <span class="font-mono">{tool_label(@row.tool_name)}</span>
        <span :if={@row.is_error} class="text-red-600 dark:text-red-400">failed</span>
      </div>
      <div
        :if={@row.input_summary}
        class="mt-0.5 font-mono text-gray-600 dark:text-gray-400 truncate"
      >
        {@row.input_summary}
      </div>
      <%!-- What the agent sent: rows written before the input was kept
           have only the summary above. --%>
      <details
        :if={Map.get(@row, :input_preview)}
        id={"assistant-input-#{@row.id}"}
        data-part="input"
        class="mt-1"
      >
        <summary class="cursor-pointer text-gray-500 dark:text-gray-400">Input</summary>
        <div class="mt-1">
          <AlterneraDetailsView.body_text_display
            content={@row.input_preview}
            body_id={"assistant-input-body-#{@row.id}"}
            record_id={@row.id}
            record_type="assistant_tool_input"
            is_json={json_preview?(@row.input_preview)}
            is_prettified={json_preview?(@row.input_preview)}
            format_controls={false}
          />
        </div>
      </details>
      <details
        :if={@row.result_preview}
        id={"assistant-result-#{@row.id}"}
        data-part="result"
        class="mt-1"
      >
        <summary class="cursor-pointer text-gray-500 dark:text-gray-400">
          Result{if @row.result_size,
            do: " (#{FormatHelpers.format_bytes(@row.result_size)})",
            else: ""}
        </summary>
        <div class="mt-1">
          <%!-- The monitor's body viewer, without its buttons: they reread a
               recorded body, which a tool result is not. Its hook colours
               JSON. --%>
          <AlterneraDetailsView.body_text_display
            content={@row.result_preview}
            body_id={"assistant-result-body-#{@row.id}"}
            record_id={@row.id}
            record_type="assistant_tool_result"
            is_json={json_preview?(@row.result_preview)}
            is_prettified={json_preview?(@row.result_preview)}
            format_controls={false}
          />
        </div>
      </details>
    </div>
    """
  end

  defp transcript_row(%{row: %{kind: :permission}} = assigns) do
    ~H"""
    <div
      id={"assistant-msg-#{@row.id}"}
      data-kind="permission"
      data-outcome={@row.outcome}
      class="text-xs text-gray-600 dark:text-gray-400 flex items-center gap-1.5"
    >
      <%!-- A literal span rather than <.icon>: this renders inside a
           stream row, where a static class is shared across the diff. --%>
      <span class="hero-shield-check w-3.5 h-3.5" />
      <span>
        <span class="font-mono">{tool_label(@row.tool_name)}</span>
        <span :if={@row.input_summary} class="font-mono">{@row.input_summary}</span>
        — {permission_note(@row)}
      </span>
    </div>
    """
  end

  # A form the agent prepared (spec 058, R4): each change old → new, and a
  # link that opens the form filled in on the tenant's Configuration tab.
  # The link carries only the proposal's id; the page fetches the values
  # from the conversation's server, once.
  defp transcript_row(%{row: %{kind: :proposal}} = assigns) do
    ~H"""
    <div
      id={"assistant-msg-#{@row.id}"}
      data-kind="proposal"
      class="rounded-md border border-gray-200 dark:border-gray-700 border-l-4 border-l-violet-500 bg-white dark:bg-gray-900/60 px-3 py-2 text-xs"
    >
      <div class="flex items-center gap-1.5 font-medium text-gray-800 dark:text-gray-200">
        <%!-- Literal spans rather than <.icon>, here and below: this
             renders inside a stream row, where a static class is shared
             across the diff. --%>
        <span class="hero-pencil-square w-3.5 h-3.5 text-violet-600 dark:text-violet-400" />
        <span>Prepared: {@row.result_preview || @row.tool_name}</span>
      </div>
      <ul class="mt-1 space-y-0.5 font-mono text-gray-700 dark:text-gray-300">
        <li :for={line <- String.split(@row.text || "", "\n", trim: true)}>{line}</li>
      </ul>
      <p
        :if={@row.outcome == :opened}
        id={"assistant-proposal-opened-#{@row.id}"}
        class="mt-2 inline-flex items-center gap-1 text-gray-600 dark:text-gray-400"
      >
        <span class="hero-check w-3 h-3" />
        {if @row.input_preview, do: "Opened in the picture dialog", else: "Opened in the form"}
      </p>
      <.link
        :if={@tenant_id && @row.input_summary && @row.outcome != :opened}
        id={"assistant-proposal-open-#{@row.id}"}
        navigate={proposal_path(@tenant_id, @row)}
        class="mt-2 inline-flex items-center gap-1 font-medium text-blue-700 dark:text-blue-400 hover:underline"
      >
        {if @row.input_preview,
          do: "Open the picture with these values",
          else: "Open the form with these values"} <span class="hero-arrow-right w-3 h-3" />
      </.link>
      <p :if={@row.outcome != :opened} class="mt-1 text-gray-500 dark:text-gray-400">
        {if @row.input_preview,
          do: "Nothing is saved until you save the picture.",
          else: "Nothing is saved until you save the form."}
      </p>
    </div>
    """
  end

  defp transcript_row(%{row: %{kind: :result, outcome: outcome}} = assigns)
       when outcome in [:success, :stopped] do
    ~H"""
    <div
      id={"assistant-msg-#{@row.id}"}
      data-kind="result"
      data-outcome={@row.outcome}
      class="text-xs text-gray-500 dark:text-gray-400"
    >
      {result_line(@row)}
    </div>
    """
  end

  defp transcript_row(%{row: %{kind: kind}} = assigns) when kind in [:result, :error] do
    ~H"""
    <.callout id={"assistant-msg-#{@row.id}"} data-kind={@row.kind} kind={:error} size={:sm}>
      <p class="whitespace-pre-wrap">{@row.text || "The turn ended with an error."}</p>
    </.callout>
    """
  end

  defp transcript_row(assigns) do
    ~H"""
    <.callout id={"assistant-msg-#{@row.id}"} data-kind="system" kind={:info} size={:sm}>
      {@row.text}
    </.callout>
    """
  end

  # An answer cut into its fenced code blocks (`{:code, fenced, code}`:
  # the block as written, and its code alone) and the prose between them
  # (`{:prose, text}`). Only a fence at the start of a line counts; one
  # inside a list item stays in the prose, with no button of its own.
  @fence ~r/^(`{3,}|~{3,})[^\n]*\n(.*?)^\1[ \t]*$/ms

  @doc false
  def answer_parts(nil), do: []

  def answer_parts(text) do
    @fence
    |> Regex.split(text, include_captures: true, trim: true)
    |> Enum.map(fn part ->
      case Regex.run(@fence, part) do
        [^part, _fence, code] -> {:code, part, String.trim_trailing(code, "\n")}
        _prose -> {:prose, part}
      end
    end)
    |> Enum.reject(&match?({:prose, text} when text == "", &1))
  end

  # A settings form opens on the tenant's Configuration tab; a picture on
  # its record's page (the row's `input_preview`, a path the server built
  # from the record's id), with the picture dialog filled in.
  defp proposal_path(_tenant_id, %{input_preview: "/" <> _ = path, input_summary: fill})
       when binary_part(path, 0, 9) == "/systems/" or binary_part(path, 0, 8) == "/people/",
       do: path <> "?" <> URI.encode_query(assistant_fill: fill)

  defp proposal_path(tenant_id, %{input_summary: fill}),
    do: ~p"/tenants/#{tenant_id}?#{[tenants_tab: "settings", assistant_fill: fill]}"

  attr :queue, :map, required: true
  attr :running?, :boolean, required: true
  attr :myself, :any, required: true

  # What waits for the running turn: one message, which later ones join.
  # Held after a stopped or failed turn, until the user sends it on.
  defp queue_panel(assigns) do
    ~H"""
    <div :if={@queue.items != []} id="assistant-queue" class="space-y-1">
      <div class="flex items-center gap-2 text-xs text-gray-500 dark:text-gray-400">
        <span id="assistant-queue-title" class="mr-auto">
          Queued{if @queue.held?, do: ", held until you send it on"}
        </span>
        <.alternera_button
          :if={@queue.held? and not @running?}
          type="button"
          id="assistant-queue-resume"
          variant="secondary"
          size="sm"
          phx-click="resume_queue"
          phx-target={@myself}
        >
          Send now
        </.alternera_button>
      </div>
      <div
        :for={item <- @queue.items}
        id={"assistant-queued-#{item.id}"}
        class="flex items-start gap-2 rounded-md bg-gray-50 dark:bg-gray-800 px-2 py-1 text-xs text-gray-800 dark:text-gray-200"
      >
        <div class="flex-1 min-w-0 space-y-1">
          <p
            :if={item.text != ""}
            class="max-h-40 overflow-y-auto whitespace-pre-wrap break-words"
          >
            {item.text}
          </p>
          <p
            :for={name <- Map.get(item, :attachments, [])}
            class="flex items-center gap-1 text-gray-600 dark:text-gray-300"
          >
            <.icon name="hero-paper-clip" class="w-3 h-3 shrink-0" />
            <span class="truncate">{name}</span>
          </p>
        </div>
        <button
          type="button"
          id={"assistant-queued-edit-#{item.id}"}
          phx-click="edit_queued"
          phx-value-id={item.id}
          phx-target={@myself}
          class="alternera-icon-btn shrink-0"
          title="Edit: move it back into the message box"
          aria-label="Edit the queued message"
        >
          <.icon name="hero-pencil-square" class="w-3.5 h-3.5" />
        </button>
        <button
          type="button"
          id={"assistant-queued-remove-#{item.id}"}
          phx-click="remove_queued"
          phx-value-id={item.id}
          phx-target={@myself}
          class="alternera-icon-btn shrink-0"
          title="Remove from the queue"
          aria-label="Remove from the queue"
        >
          <%!-- A spinner in place of the × while the server takes it out. --%>
          <.icon name="hero-x-mark" class="w-3.5 h-3.5 phx-click-loading:hidden" />
          <.icon
            name="hero-arrow-path"
            class="hidden w-3.5 h-3.5 animate-spin phx-click-loading:inline-block"
          />
        </button>
      </div>
    </div>
    """
  end

  attr :upload, :any, required: true
  attr :held, :list, required: true
  attr :myself, :any, required: true

  # What goes with the next message: a thumbnail for a picture, a chip for
  # any other file, a bar while it uploads, and why one was refused. The
  # files of a queued message taken back to edit come first, as chips.
  defp attachment_strip(assigns) do
    ~H"""
    <div :if={@upload.entries != [] or @held != []} id="assistant-attachments" class="space-y-1">
      <ul class="flex flex-wrap gap-2">
        <li
          :for={{attachment, index} <- Enum.with_index(@held)}
          id={"assistant-held-attachment-#{index}"}
          data-attachment-entry
          class="flex items-center gap-2 rounded-md border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900/60 py-1 pl-2 pr-1 max-w-[14rem] text-xs"
          title={attachment.name}
        >
          <.icon name={held_icon(attachment.kind)} class="w-4 h-4 shrink-0 text-gray-500" />
          <span class="truncate text-gray-800 dark:text-gray-200">{attachment.name}</span>
          <button
            type="button"
            id={"assistant-held-attachment-remove-#{index}"}
            phx-click="held_attachment_remove"
            phx-value-index={index}
            phx-target={@myself}
            class="alternera-icon-btn shrink-0"
            aria-label={"Remove #{attachment.name}"}
          >
            <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
          </button>
        </li>
        <li
          :for={entry <- @upload.entries}
          id={"assistant-attachment-#{entry.ref}"}
          data-attachment-entry
          data-error={to_string(upload_errors(@upload, entry) != [])}
          class={[
            "relative flex items-center gap-2 rounded-md border bg-white dark:bg-gray-900/60 text-xs",
            if(upload_errors(@upload, entry) != [],
              do:
                "border-gray-200 dark:border-gray-700 border-l-4 border-l-red-500 dark:border-l-red-500",
              else: "border-gray-200 dark:border-gray-700"
            ),
            if(image_entry?(entry), do: "p-1", else: "py-1 pl-2 pr-1 max-w-[14rem]")
          ]}
          title={entry.client_name}
        >
          <.live_img_preview
            :if={image_entry?(entry)}
            entry={entry}
            id={"assistant-attachment-preview-#{entry.ref}"}
            class="h-14 w-14 rounded object-cover"
          />
          <%= if not image_entry?(entry) do %>
            <.icon name={file_icon(entry.client_type)} class="w-4 h-4 shrink-0 text-gray-500" />
            <span class="truncate text-gray-800 dark:text-gray-200">{entry.client_name}</span>
          <% end %>
          <span
            :if={not entry.done? and upload_errors(@upload, entry) == []}
            class="absolute inset-x-1 bottom-0.5 h-0.5 rounded bg-gray-200 dark:bg-gray-700"
            aria-hidden="true"
          >
            <span class="block h-full rounded bg-blue-500" style={"width: #{entry.progress}%"} />
          </span>
          <button
            type="button"
            id={"assistant-attachment-remove-#{entry.ref}"}
            phx-click="attachment_remove"
            phx-value-ref={entry.ref}
            phx-target={@myself}
            class={[
              "alternera-icon-btn shrink-0",
              image_entry?(entry) &&
                "absolute -top-2 -right-2 rounded-full bg-white dark:bg-gray-800 shadow"
            ]}
            aria-label={"Remove #{entry.client_name}"}
          >
            <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
          </button>
        </li>
      </ul>
      <p
        :for={{entry, error} <- entry_errors(@upload)}
        id={"assistant-attachment-error-#{entry.ref}"}
        class="text-xs text-red-700 dark:text-red-400"
      >
        {entry.client_name}: {upload_error_text(error)}
      </p>
      <p :for={error <- upload_errors(@upload)} class="text-xs text-red-700 dark:text-red-400">
        {upload_error_text(error)}
      </p>
    </div>
    """
  end

  defp entry_errors(upload) do
    for entry <- upload.entries,
        error <- Enum.take(upload_errors(upload, entry), 1),
        do: {entry, error}
  end

  defp image_entry?(entry),
    do: entry.client_type in ["image/png", "image/jpeg", "image/gif", "image/webp"]

  defp file_icon("application/pdf"), do: "hero-document"
  defp file_icon(_type), do: "hero-document-text"

  defp held_icon(:image), do: "hero-photo"
  defp held_icon(:pdf), do: "hero-document"
  defp held_icon(_kind), do: "hero-document-text"

  defp upload_error_text({:writer_failure, reason}), do: Attachments.error_text(reason)

  defp upload_error_text(:too_large),
    do: Attachments.error_text({:too_large, :file, Attachments.max_file_bytes()})

  defp upload_error_text(:too_many_files),
    do: Attachments.error_text({:too_many, Attachments.max_count()})

  defp upload_error_text(_error), do: Attachments.error_text(:failed)

  attr :row_id, :string, required: true
  attr :attachments, :list, required: true

  # A sent message's attachments: a picture as a thumbnail that opens it
  # whole, any other file as a chip that downloads it
  # (`AssistantAttachmentController`). One that was not stored has no id
  # and is named only.
  defp sent_attachments(assigns) do
    ~H"""
    <ul
      id={"assistant-msg-#{@row_id}-attachments"}
      class="flex max-w-[85%] flex-wrap justify-end gap-2"
    >
      <li :for={attachment <- @attachments} title={attachment["name"]}>
        <%= cond do %>
          <% attachment["id"] == nil -> %>
            <span class="alternera-pill alternera-pill-gray inline-flex items-center gap-1">
              <%!-- A literal span rather than <.icon>: this renders inside
                   a stream row, where a static class is shared across the
                   diff. --%>
              <span class="hero-paper-clip w-3 h-3" />{attachment["name"]}
            </span>
          <% attachment["kind"] == "image" -> %>
            <a
              href={~p"/assistant/attachments/#{attachment["id"]}"}
              target="_blank"
              rel="noopener"
              class="block"
            >
              <img
                src={~p"/assistant/attachments/#{attachment["id"]}"}
                alt={attachment["name"]}
                loading="lazy"
                class="h-20 max-w-[10rem] rounded border border-gray-200 dark:border-gray-700 object-cover"
              />
            </a>
          <% true -> %>
            <a
              href={~p"/assistant/attachments/#{attachment["id"]}"}
              class="flex items-center gap-1 rounded-md border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900/60 px-2 py-1 text-xs text-gray-800 dark:text-gray-200 hover:underline"
            >
              <%!-- The two icons of file_icon/1, as literal spans rather
                   than <.icon> (a stream row, as above). --%>
              <span
                :if={attachment["media_type"] == "application/pdf"}
                class="hero-document w-4 h-4 shrink-0 text-gray-500"
              />
              <span
                :if={attachment["media_type"] != "application/pdf"}
                class="hero-document-text w-4 h-4 shrink-0 text-gray-500"
              />
              <span class="truncate max-w-[12rem]">{attachment["name"]}</span>
            </a>
        <% end %>
      </li>
    </ul>
    """
  end

  attr :card, :map, required: true
  attr :myself, :any, required: true

  defp permission_card(assigns) do
    ~H"""
    <div
      id="assistant-permission-card"
      data-req={@card.req_id}
      class="rounded-md bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-amber-500 px-3 py-2 space-y-2"
    >
      <div class="flex items-start gap-2">
        <.icon
          name="hero-hand-raised"
          class="w-4 h-4 mt-0.5 shrink-0 text-amber-600 dark:text-amber-400"
        />
        <div class="min-w-0">
          <p class="text-xs text-gray-500 dark:text-gray-400">
            {if @card[:questions], do: "The assistant asks you to", else: "Allow the assistant to"}
          </p>
          <p
            id="assistant-permission-title"
            class="text-sm font-medium text-gray-900 dark:text-gray-100 break-words"
          >
            {@card[:title] || tool_label(@card.tool)}
          </p>
          <p
            id="assistant-permission-tool"
            class="font-mono text-[11px] text-gray-400 dark:text-gray-500 break-all"
          >
            {tool_label(@card.tool)}
          </p>
        </div>
      </div>
      <div
        :if={@card.target}
        id="assistant-permission-target"
        class="font-mono text-xs text-gray-700 dark:text-gray-300 break-all"
      >
        {@card.target}
      </div>
      <.permission_change change={@card.change} />
      <.question_form :if={@card[:questions]} card={@card} myself={@myself} />
      <div :if={!@card[:questions]} class="flex items-center gap-2">
        <span class="text-xs text-gray-500 dark:text-gray-400">
          Denied automatically in
          <time
            id={"assistant-countdown-#{@card.req_id}"}
            phx-update="ignore"
            datetime={DateTime.to_iso8601(@card.expires_at)}
            data-countdown
          >{countdown(@card.expires_at)}</time>
        </span>
        <div class="ml-auto flex flex-wrap justify-end gap-2">
          <.alternera_button
            type="button"
            id="assistant-permission-deny"
            variant="secondary"
            size="sm"
            phx-click="permission"
            phx-value-req={@card.req_id}
            phx-value-decision="deny"
            phx-target={@myself}
          >
            Deny
          </.alternera_button>
          <.alternera_button
            :if={@card[:every_time?] != true}
            type="button"
            id="assistant-permission-allow-session"
            variant="secondary"
            size="sm"
            phx-click="permission"
            phx-value-req={@card.req_id}
            phx-value-decision="allow_session"
            phx-target={@myself}
            title="Don't ask again for this tool, or for this exact command or file, until the session ends"
          >
            Allow in this session
          </.alternera_button>
          <.alternera_button
            type="button"
            id="assistant-permission-allow"
            size="sm"
            phx-click="permission"
            phx-value-req={@card.req_id}
            phx-value-decision="allow"
            phx-target={@myself}
          >
            Allow
          </.alternera_button>
        </div>
      </div>
    </div>
    """
  end

  # The submitted question form as the agent reads it: question text =>
  # answer. The params come from the client, so anything but strings
  # where the form puts strings is left out rather than raising.
  defp question_answers(questions, params) do
    for {question, index} <- Enum.with_index(questions),
        key = Integer.to_string(index),
        picks = submitted(params["answers"], key) |> List.wrap() |> Enum.filter(&is_binary/1),
        other = submitted(params["other"], key),
        other = if(is_binary(other), do: String.trim(other), else: ""),
        answer = Enum.join(picks ++ if(other == "", do: [], else: [other]), ", "),
        answer != "",
        into: %{},
        do: {question.question, answer}
  end

  defp submitted(%{} = values, key), do: Map.get(values, key)
  defp submitted(_values, _key), do: nil

  attr :card, :map, required: true
  attr :myself, :any, required: true

  # AskUserQuestion's questions: each one's options as radio buttons, or
  # checkboxes when several may be picked, and an Other box for an answer
  # of the user's own. Answer sends them; Deny leaves the question
  # unanswered and the agent goes on without it.
  #
  # The form is a `to_form/2` form and the Other box an `<.input>`; the
  # options are plain radio buttons and checkboxes, since `<.input>` has no
  # radio type and its checkbox is a single on/off field, not one of a group
  # (`answers[i][]`).
  defp question_form(assigns) do
    assigns = assign(assigns, :form, to_form(%{"req" => assigns.card.req_id}))

    ~H"""
    <.form
      for={@form}
      id="assistant-question-form"
      phx-submit="permission_answer"
      phx-target={@myself}
      class="space-y-3"
    >
      <input type="hidden" name="req" value={@card.req_id} />
      <%!-- The agent's call held nothing that reads as a question: there
           is nothing to answer, so Deny alone is offered. --%>
      <p
        :if={@card.questions == []}
        id="assistant-question-unreadable"
        class="text-xs text-gray-500 dark:text-gray-400"
      >
        The question could not be read. Deny it, and the assistant goes on without an answer.
      </p>
      <fieldset
        :for={{question, index} <- Enum.with_index(@card.questions)}
        id={"assistant-question-#{index}"}
        class="space-y-1.5"
      >
        <legend class="text-sm text-gray-900 dark:text-gray-100 break-words">
          <.alternera_badge :if={question.header} color="indigo" class="mr-1">
            {question.header}
          </.alternera_badge>
          {question.question}
        </legend>
        <label
          :for={{option, option_index} <- Enum.with_index(question.options)}
          for={"assistant-question-#{index}-#{option_index}"}
          class="flex items-start gap-2 text-xs text-gray-800 dark:text-gray-200 cursor-pointer"
        >
          <input
            id={"assistant-question-#{index}-#{option_index}"}
            type={if question.multi_select?, do: "checkbox", else: "radio"}
            name={
              if question.multi_select?,
                do: "answers[#{index}][]",
                else: "answers[#{index}]"
            }
            value={option.label}
            class={[
              "mt-0.5 shrink-0",
              if(question.multi_select?, do: "alternera-check", else: "alternera-radio")
            ]}
          />
          <span class="min-w-0">
            <span class="font-medium">{option.label}</span>
            <span :if={option.description} class="block text-gray-500 dark:text-gray-400">
              {option.description}
            </span>
          </span>
        </label>
        <.input
          type="text"
          id={"assistant-question-#{index}-other"}
          name={"other[#{index}]"}
          value=""
          placeholder="Other: your own answer"
          aria-label="Your own answer"
          autocomplete="off"
          control_size="xs"
          class="w-full"
        />
      </fieldset>
      <div class="flex items-center gap-2">
        <span class="text-xs text-gray-500 dark:text-gray-400">
          Denied automatically in
          <time
            id={"assistant-countdown-#{@card.req_id}"}
            phx-update="ignore"
            datetime={DateTime.to_iso8601(@card.expires_at)}
            data-countdown
          >{countdown(@card.expires_at)}</time>
        </span>
        <div class="ml-auto flex flex-wrap justify-end gap-2">
          <.alternera_button
            type="button"
            id="assistant-permission-deny"
            variant="secondary"
            size="sm"
            phx-click="permission"
            phx-value-req={@card.req_id}
            phx-value-decision="deny"
            phx-target={@myself}
            title="Leave the question unanswered"
          >
            Deny
          </.alternera_button>
          <.alternera_button
            :if={@card.questions != []}
            type="submit"
            id="assistant-question-answer"
            size="sm"
          >
            Answer
          </.alternera_button>
        </div>
      </div>
    </.form>
    """
  end

  attr :change, :any, required: true

  defp permission_change(%{change: %{old: _old, new: _new}} = assigns) do
    ~H"""
    <div id="assistant-permission-diff" class="space-y-1 text-[11px] font-mono">
      <pre class="max-h-40 overflow-auto whitespace-pre-wrap rounded px-2 py-1 border-l-4 border-l-red-500 bg-gray-50 dark:bg-gray-800 text-gray-800 dark:text-gray-200">{@change.old}</pre>
      <pre class="max-h-40 overflow-auto whitespace-pre-wrap rounded px-2 py-1 border-l-4 border-l-green-500 bg-gray-50 dark:bg-gray-800 text-gray-800 dark:text-gray-200">{@change.new}</pre>
    </div>
    """
  end

  defp permission_change(%{change: %{content: _content}} = assigns) do
    ~H"""
    <pre
      id="assistant-permission-diff"
      class="max-h-48 overflow-auto whitespace-pre-wrap rounded px-2 py-1 border-l-4 border-l-green-500 bg-gray-50 dark:bg-gray-800 text-[11px] font-mono text-gray-800 dark:text-gray-200"
    >{@change.content}</pre>
    """
  end

  defp permission_change(%{change: %{edits: edits}} = assigns) when is_list(edits) do
    ~H"""
    <div id="assistant-permission-diff" class="space-y-2 text-[11px] font-mono">
      <div :for={edit <- @change.edits} class="space-y-1">
        <pre class="max-h-32 overflow-auto whitespace-pre-wrap rounded px-2 py-1 border-l-4 border-l-red-500 bg-gray-50 dark:bg-gray-800 text-gray-800 dark:text-gray-200">{edit["old_string"]}</pre>
        <pre class="max-h-32 overflow-auto whitespace-pre-wrap rounded px-2 py-1 border-l-4 border-l-green-500 bg-gray-50 dark:bg-gray-800 text-gray-800 dark:text-gray-200">{edit["new_string"]}</pre>
      </div>
    </div>
    """
  end

  defp permission_change(assigns), do: ~H""

  defp tool_label(nil), do: "tool"
  defp tool_label(@proxy_tool_prefix <> name), do: name
  defp tool_label(name), do: name

  # A call that ran with no card says why: allowed for this session, or by
  # the user's settings (`Assistant.AutoApprove`). A card's own note
  # ("allowed in the sidebar") stays the plain outcome.
  defp permission_note(%{outcome: :allowed, result_preview: "allowed " <> rest = note})
       when binary_part(rest, 0, 3) in ["for", "by "],
       do: note

  defp permission_note(row), do: permission_outcome(row.outcome)

  defp permission_outcome(:pending), do: "waiting for an answer"
  defp permission_outcome(:allowed), do: "allowed"
  defp permission_outcome(:denied), do: "denied"
  defp permission_outcome(:timed_out), do: "no answer in time, denied"
  defp permission_outcome(other), do: to_string(other)

  defp result_line(%{outcome: :stopped}), do: "Stopped."

  defp result_line(%{stats: %{} = stats}) do
    case stats["duration_ms"] || stats[:duration_ms] do
      ms when is_integer(ms) -> "Done in #{Float.round(ms / 1000, 1)} s."
      _ -> "Done."
    end
  end

  defp result_line(_row), do: "Done."

  # The server-rendered start of the countdown; the AssistantTranscript hook
  # ticks it every second from the `datetime` attribute.
  defp countdown(expires_at) do
    seconds = max(DateTime.diff(expires_at, DateTime.utc_now()), 0)

    "#{div(seconds, 60)}:#{seconds |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")}"
  end
end
