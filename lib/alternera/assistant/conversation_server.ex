defmodule Alternera.Assistant.ConversationServer do
  @moduledoc """
  One process per active assistant conversation (spec 057): it runs the
  conversation's turns one at a time, writes the transcript, holds the
  open permission card, and tells the sidebars that show it what happens.

  ## Turns

  `send_message/3` writes the user's `:user` row and starts a
  `Alternera.Assistant.Turn` (the agent's Port), built by
  `Alternera.Assistant.Agent.Claude` from the conversation, the user's
  working folder and the page context. The turn's events
  become `Alternera.Assistant.Message` rows (`:assistant`,
  `:tool_call`, `:result`, `:error`, `:system`); streamed text is only
  broadcast, and the `:assistant` row replaces it when the agent's
  authoritative message line arrives.

  The agent-side session id is minted on the first turn (`--session-id`)
  and stored once the agent confirms it; later turns `--resume` it. When the
  agent no longer knows it, the id is cleared and the next turn starts a
  fresh agent session, with a `:system` row saying so.

  ## The queue

  A message sent while a turn runs waits in the queue with the page
  context it was sent from, and gets its `:user` row only when its turn
  starts. The queue holds one message: another sent while it waits joins
  its end, after a blank line, and brings its page context, the newest
  place the user wrote from, up to 100,000 characters in all
  (`{:error, :queue_full}` beyond). `remove_queued/3` takes it out, and
  `take_queued/3` takes it out and returns its text for the user to edit.
  Each finished turn starts it, moving the conversation to the message's
  tenant first when they differ.

  A turn that was stopped or failed holds the queue instead: what waits was
  written before that happened. `resume_queue/2` releases it, and so does
  the next message sent, which joins its end so the order stands. A
  queued message that cannot start stays at the front of a held queue,
  with an `:error` row saying why. The queue lives in this process only, as
  proposals do: a server that stops loses it.

  ## The key

  The conversation's `ConversationKey` is minted when the first turn needs
  it, renewed when less than half its lifetime is left, and re-minted on a
  tenant switch. Its plaintext lives only in this process: a server that
  stops (idle, crash) mints a new key on its next turn.

  ## Sidebars

  A LiveView `attach/2`es (monitored) and receives `{:assistant,
  conversation_id, event}` on `topic/1`:

  * `{:turn_started, turn_id, row}` — the `:user` row
  * `{:text, turn_id, text}` — the answer streamed so far, whole, after each
    batch the turn sends (a sidebar that opens mid-answer catches up on the
    next one)
  * `{:message, turn_id, row}` / `{:message_updated, turn_id, row}`
  * `{:permission_requested, card}` / `{:permission_resolved, req_id, outcome, row}`
  * `{:turn_stopping, turn_id}` — Stop was asked for; the turn ends with its
    `:turn_finished` once the agent has gone (a few seconds at most)
  * `{:turn_finished, turn_id, row}` — the `:result` or `:error` row
  * `{:queue_changed, %{items: [%{id, text}], held?: boolean}}`
  * `{:background, turn_id, tasks}` — the turn's subagents still running in
    the background (`background_view/1`, `[]` when none): the turn goes on
    until they end, each end a `:system` row (finished, failed, stopped)
  * `{:conversation_changed, conversation}`
  * `{:suggestion, text}` — the message the user would likely send next
    (`Assistant.Completion.next_message/3`), or nil when it no longer fits
    (Clear context, a tenant switch)

  ## The suggested next message

  When a turn ends with an answer (not stopped, not failed), nothing is
  queued and a sidebar is attached, a task asks the conversation's backend
  for the message the user would likely send next, from the last
  `@suggestion_rows` rows of what they and the assistant said since the
  last Clear context; only when
  `Completion.next_message_available?/2` (the backend's `"suggest_next"`
  switch on, the backend still offered to the user). Its answer is kept only
  while it still belongs: no turn has started since, and it is that last
  turn's. The snapshot carries it to a sidebar attaching later (a page
  change); the next turn drops it. An empty answer is no suggestion.

  The server stops `:idle_ms` (10 min) after the last turn when no sidebar
  is attached.

  ## Form proposals (spec 058, R4)

  `propose/2` stores a form fill the agent prepared with
  `propose_form_values` (checked by `Alternera.Assistant.UiForms`),
  writes a `:proposal` row and returns at once: the agent's turn never
  waits on a browser. The row's card links to the form with
  `assistant_fill=<fill_param/2>`; when the user follows it, the page calls
  `take_proposal/4`, which hands the proposal out once, to the
  conversation's user, for the conversation's tenant, and marks its row
  `outcome: :opened` (broadcast as `{:message_updated, …}`). Proposals live in
  this process only (at most 20, oldest dropped) and go with it, as a
  tenant switch does; a link to one that is gone says so on the page.
  A picture proposal (`propose_picture`, `Mcp.PictureProposal`) is
  stored the same way, with the record's page as its row's
  `input_preview`: its card links there instead.

  ## Permission cards

  `ask_permission/3` is called from the agent's MCP request
  (`Alternera.Assistant.Permissions`); the reply waits until
  `answer_permission/4` or the card's timeout. At most one card is open.

  `AskUserQuestion` is not a permission: the agent asks the user to pick
  among options. Its card always opens (no session grant or auto-approval
  answers a question) and carries the questions, `card.questions`; the
  sidebar answers it with `{:answers, %{question => answer}}`, and the
  agent's call gets `{:ok, {:answered, answers}}`, which
  `Alternera.Mcp.AssistantTools` hands to the tool as its `answers`
  input.
  """

  use GenServer, restart: :temporary

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Accounts.User
  alias Alternera.Assistant.Access
  alias Alternera.Assistant.Agent.Claude
  alias Alternera.Assistant.Attachments
  alias Alternera.Assistant.AutoApprove
  alias Alternera.Assistant.Availability
  alias Alternera.Assistant.Backends
  alias Alternera.Assistant.Completion
  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Assistant.ContextWindow
  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.ConversationKey
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.Folders
  alias Alternera.Assistant.Message
  alias Alternera.Assistant.MigrationCard
  alias Alternera.Assistant.MigrationGuides
  alias Alternera.Assistant.PageContext
  alias Alternera.Assistant.Paths
  alias Alternera.Assistant.PermissionCard
  alias Alternera.Assistant.Permissions
  alias Alternera.Assistant.PipelineSaveCard
  alias Alternera.Assistant.Recording
  alias Alternera.Assistant.RequestWork
  alias Alternera.Assistant.SimulationCard
  alias Alternera.Assistant.SpecContext
  alias Alternera.Assistant.TenantConfig
  alias Alternera.Assistant.ToolScope
  alias Alternera.Assistant.Turn
  alias Alternera.Editing.Kind
  alias Alternera.Editing.ParticipantToken
  alias Alternera.LogSafe
  alias Alternera.Pipelines.RecipeIndex
  alias Alternera.Settings
  alias Alternera.SystemActor

  @idle_ms 10 * 60_000
  # The queued message, all the messages joined into it, at most: past it
  # a message is refused (`{:error, :queue_full}`) rather than grow the one
  # prompt the next turn sends without bound.
  @max_queued_chars 100_000
  @proxy_tool_prefix "mcp__alternera__"
  @ask_user_question "AskUserQuestion"
  @max_proposals 20
  @preview_chars 2048
  @title_length 120

  # --- API ---------------------------------------------------------------

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  @doc """
  The PubSub topic that hears `{:assistant_wrote, tenant_id}` when a turn of
  one of `user_id`'s conversations finishes after a tool that may write
  (`ToolScope.write_tool?/1`) ran without an error. The user's pages
  (`AssistantHook`) and Workbench subscribe, so what they show follows.
  """
  @spec user_topic(String.t()) :: String.t()
  def user_topic(user_id), do: "assistant:writes:#{user_id}"

  @doc "The PubSub topic a conversation's events go to."
  @spec topic(String.t()) :: String.t()
  def topic(conversation_id), do: "assistant:conversation:#{conversation_id}"

  @doc """
  Attaches a sidebar process (monitored; it keeps the server from idling
  out) and returns what a sidebar needs to catch up mid-turn:
  `%{turn_id, stopping?, streamed_text, pending_permission, queue}`.
  """
  @spec attach(pid(), pid()) :: {:ok, map()}
  def attach(server, sidebar), do: GenServer.call(server, {:attach, sidebar})

  @doc "Detaches a sidebar process."
  @spec detach(pid(), pid()) :: :ok
  def detach(server, sidebar), do: GenServer.cast(server, {:detach, sidebar})

  @doc """
  Sends the user's message as a new turn, or queues it, `{:ok, :queued}`,
  while a turn runs or a held queue waits. `{:error, :not_available}` when
  the assistant is off.
  """
  @spec send_message(pid(), String.t(), struct(), PageContext.t() | nil, [Attachments.t()]) ::
          :ok | {:ok, :queued} | {:error, term()}
  def send_message(server, text, user, page_context \\ nil, attachments \\ []),
    do:
      GenServer.call(
        server,
        {:send_message, {text, attachments}, user.id, page_context},
        15_000
      )

  @doc """
  Queues the message whether a turn runs or not. The sidebar calls it when
  the page's tenant differs and a turn kept the conversation from moving:
  the queue moves it, while `send_message/4` would start in the old tenant
  had that turn just ended.
  """
  @spec queue_message(pid(), String.t(), struct(), PageContext.t() | nil, [Attachments.t()]) ::
          {:ok, :queued} | {:error, term()}
  def queue_message(server, text, user, page_context \\ nil, attachments \\ []),
    do:
      GenServer.call(
        server,
        {:queue_message, {text, attachments}, user.id, page_context},
        15_000
      )

  @doc "Takes a message out of the queue. `{:error, :not_found}` once it has started."
  @spec remove_queued(pid(), struct(), String.t()) :: :ok | {:error, term()}
  def remove_queued(server, user, id),
    do: GenServer.call(server, {:remove_queued, id, user.id})

  @doc """
  Takes the queued message out and returns its text and attachments, for
  the user to edit and send again. `{:error, :not_found}` once it has
  started.
  """
  @spec take_queued(pid(), struct(), String.t()) ::
          {:ok, String.t(), [Attachments.t()]} | {:error, term()}
  def take_queued(server, user, id),
    do: GenServer.call(server, {:take_queued, id, user.id})

  @doc "Releases a held queue: its first message starts now, unless a turn runs."
  @spec resume_queue(pid(), struct()) :: :ok | {:error, term()}
  def resume_queue(server, user), do: GenServer.call(server, {:resume_queue, user.id}, 15_000)

  @doc """
  Leaves every shared draft the conversation's agent joined and has not
  left, so the editor stops listing it. The sidebar calls it on **New
  conversation**; clearing the context, a tenant switch and the server's
  idle stop do it themselves.
  """
  @spec leave_drafts(pid()) :: :ok
  def leave_drafts(server), do: GenServer.cast(server, :leave_drafts)

  @doc """
  Clears the agent's context: the next turn starts a fresh agent session,
  so the agent remembers nothing said before. The transcript stays and gets
  a `:context_cleared` row, which the sidebar draws as a separator. An API
  backend's history files go too. Refused during a turn
  (`{:error, :turn_in_progress}`) and for anyone but the conversation's user.
  """
  @spec clear_context(pid(), struct()) :: :ok | {:error, term()}
  def clear_context(server, user), do: GenServer.call(server, {:clear_context, user.id})

  @doc """
  Sets the model the conversation's next turns use: one the installation
  lists for its backend (`Backends.models/1`), or nil for the backend's
  default. Allowed during a turn; it applies from the next one.
  """
  @spec set_model(pid(), struct(), String.t() | nil) :: :ok | {:error, term()}
  def set_model(server, user, model), do: GenServer.call(server, {:set_model, user.id, model})

  @doc """
  Sets the reasoning level the conversation's next turns use: one its
  backend takes (`Backends.efforts/1`), or nil for the installation's
  default. Allowed during a turn; it applies from the next one.
  """
  @spec set_effort(pid(), struct(), String.t() | nil) :: :ok | {:error, term()}
  def set_effort(server, user, effort),
    do: GenServer.call(server, {:set_effort, user.id, effort})

  @doc """
  Sets the permission mode the conversation's next turns run in: one its
  backend offers (`Backends.permission_modes/1`), or nil for the default.
  Allowed during a turn; it applies from the next one.
  """
  @spec set_permission_mode(pid(), struct(), String.t() | nil) :: :ok | {:error, term()}
  def set_permission_mode(server, user, mode),
    do: GenServer.call(server, {:set_permission_mode, user.id, mode})

  @doc """
  Stops the running turn, if any; with a `turn_id`, only when that turn is
  still the running one. The sidebar's Stop passes the turn it showed, so a
  click that arrives after that turn ended does not stop the next one (a
  queued message that started meanwhile).
  """
  @spec stop_turn(pid(), String.t() | nil) :: :ok
  def stop_turn(server, turn_id \\ nil), do: GenServer.cast(server, {:stop_turn, turn_id})

  @doc "Moves the conversation to another tenant (refused during a turn)."
  @spec switch_tenant(pid(), String.t(), struct()) :: :ok | {:error, term()}
  def switch_tenant(server, tenant_id, user),
    do: GenServer.call(server, {:switch_tenant, tenant_id, user.id}, 15_000)

  @doc false
  @spec ask_permission(pid(), Permissions.request(), timeout()) ::
          {:ok, :allowed | {:answered, map()} | :denied | :timed_out} | {:error, term()}
  def ask_permission(server, request, timeout),
    do: GenServer.call(server, {:ask_permission, request}, timeout)

  @doc false
  @spec answer_permission(pid(), String.t(), Permissions.decision(), String.t()) ::
          :ok | {:error, term()}
  def answer_permission(server, req_id, decision, user_id),
    do: GenServer.call(server, {:answer_permission, req_id, decision, user_id})

  @doc false
  @spec take_allowed(pid(), String.t(), map()) :: boolean()
  def take_allowed(server, tool, args),
    do: GenServer.call(server, {:take_allowed, tool, args}, 15_000)

  @doc """
  Stores a checked form proposal (`UiForms.prepare/4`), writes its
  `:proposal` row and returns the proposal's id.
  """
  @spec propose(pid(), map()) :: {:ok, String.t()} | {:error, term()}
  def propose(server, prepared), do: GenServer.call(server, {:propose, prepared})

  @doc """
  Hands out a proposal once: to the conversation's user, for the tenant the
  conversation works in. `{:error, :not_found}` when the conversation's
  server is not running or the proposal was taken, dropped or never made.
  """
  @spec take_proposal(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :not_owner | :other_tenant}
  def take_proposal(conversation_id, proposal_id, user_id, tenant_id) do
    case Conversations.lookup(conversation_id) do
      nil -> {:error, :not_found}
      server -> GenServer.call(server, {:take_proposal, proposal_id, user_id, tenant_id})
    end
  catch
    :exit, reason ->
      Logger.warning(
        "Assistant proposal #{proposal_id} of conversation #{conversation_id} not taken: #{inspect(reason)}"
      )

      {:error, :not_found}
  end

  @doc "The `assistant_fill` parameter a proposal's link carries."
  @spec fill_param(String.t(), String.t()) :: String.t()
  def fill_param(conversation_id, proposal_id), do: conversation_id <> "." <> proposal_id

  @doc "`{conversation_id, proposal_id}` from an `assistant_fill` parameter, or `:error`."
  @spec parse_fill_param(term()) :: {:ok, {String.t(), String.t()}} | :error
  def parse_fill_param(param) when is_binary(param) do
    case Regex.run(~r/\A([0-9a-f\-]{36})\.([A-Za-z0-9_\-]{8,32})\z/, param) do
      [_, conversation_id, proposal_id] -> {:ok, {conversation_id, proposal_id}}
      nil -> :error
    end
  end

  def parse_fill_param(_param), do: :error

  @doc false
  # The conversation as the server holds it, for tests.
  def conversation(server), do: GenServer.call(server, :conversation)

  # --- Server ------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.put(:"$callers", Keyword.get(opts, :callers, []))
    Enum.each(Keyword.get(opts, :pdict, []), fn {k, v} -> Process.put(k, v) end)

    conversation_id = Keyword.fetch!(opts, :conversation_id)

    with {:ok, conversation} <- Ash.get(Conversation, conversation_id, actor: SystemActor.new()),
         {:ok, user} <- Ash.get(User, conversation.user_id, actor: SystemActor.new()) do
      state = %{
        conversation: conversation,
        user: user,
        key: nil,
        plaintext: nil,
        turn: nil,
        pending: nil,
        # Messages waiting for the running turn, oldest first.
        queue: [],
        queue_held?: false,
        # The join_editing_session tokens of the drafts the agent is in
        # (`leave_joined/1`).
        joined: MapSet.new(),
        # The `{tool, target}` pairs the user allowed for this session.
        session_grants: MapSet.new(),
        # The calls the user allowed that are asked about every time, until
        # each is made (`Permissions.take/3`) or the turn ends.
        allowed_calls: [],
        proposals: %{},
        # The specs handed over with the page (`specs_for/2`): `specs_now`
        # is the text for the turn being started, `specs_sent` the key of
        # the block the agent's context already holds.
        specs_now: nil,
        specs_sent: nil,
        # The suggested next message (`maybe_suggest/2`): `{turn_id, text}`.
        suggestion: nil,
        # The turn the last suggestion task was asked for.
        suggest_for: nil,
        # Off in the test config (`:assistant_suggest_next`), so a test's
        # turns run no extra request unless it asks for one.
        suggest?:
          Keyword.get(
            opts,
            :suggest?,
            Application.get_env(:alternera, :assistant_suggest_next, true)
          ),
        sidebars: %{},
        idle_timer: nil,
        idle_ms: Keyword.get(opts, :idle_ms, @idle_ms),
        turn_opts: Keyword.get(opts, :turn_opts, []),
        # Tests point an API backend at a fake provider.
        api_config: Keyword.get(opts, :api_config, %{}),
        extra_env: Keyword.get(opts, :extra_env, [])
      }

      {:ok, schedule_idle(state)}
    else
      {:error, error} ->
        Logger.error(
          "Assistant server for conversation #{conversation_id} could not load it: #{inspect(error)}"
        )

        {:stop, {:not_loaded, error}}
    end
  end

  # A crash report and `:sys.get_status/1` print the state: without the
  # conversation's key.
  @impl true
  def format_status(status) do
    LogSafe.status(status, fn
      %{plaintext: key} = state when is_binary(key) -> %{state | plaintext: LogSafe.redacted()}
      state -> state
    end)
  end

  @impl true
  def handle_call({:attach, pid}, _from, state) do
    state =
      if Map.has_key?(state.sidebars, pid),
        do: state,
        else: %{state | sidebars: Map.put(state.sidebars, pid, Process.monitor(pid))}

    snapshot = %{
      turn_id: state.turn && state.turn.id,
      stopping?: (state.turn && state.turn.stopping?) || false,
      streamed_text: (state.turn && IO.iodata_to_binary(state.turn.streamed)) || "",
      pending_permission: state.pending && state.pending.card,
      queue: queue_view(state),
      background: background_view(state.turn),
      suggestion: suggestion_text(state)
    }

    {:reply, {:ok, snapshot}, cancel_idle(state)}
  end

  def handle_call(
        {:send_message, _text, user_id, _ctx},
        _from,
        %{conversation: %{user_id: owner}} = state
      )
      when user_id != owner do
    Logger.error(
      "Assistant conversation #{state.conversation.id}: message from user #{user_id}, not its owner"
    )

    {:reply, {:error, :not_owner}, state}
  end

  def handle_call({:send_message, message, _user_id, ctx}, _from, %{turn: %{}} = state),
    do: enqueue(state, message, ctx)

  def handle_call({:send_message, message, _user_id, ctx}, _from, %{queue: [_ | _]} = state),
    do: enqueue(state, message, ctx)

  def handle_call({:send_message, {text, attachments}, _user_id, page_context}, _from, state) do
    text = String.trim(text)

    cond do
      text == "" and attachments == [] ->
        {:reply, {:error, :empty}, state}

      not Access.installation_on?() ->
        Logger.warning(
          "Assistant conversation #{state.conversation.id}: turn refused, the assistant is not available"
        )

        {:reply, {:error, :not_available}, state}

      true ->
        case start_turn(state, text, page_context, attachments) do
          {:ok, state} ->
            {:reply, :ok, cancel_idle(state)}

          {:error, reason, state} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call({:queue_message, message, user_id, ctx}, _from, state) do
    if user_id == state.conversation.user_id do
      enqueue(state, message, ctx)
    else
      Logger.error(
        "Assistant conversation #{state.conversation.id}: message from user #{user_id}, not its owner"
      )

      {:reply, {:error, :not_owner}, state}
    end
  end

  def handle_call({:remove_queued, _id, user_id}, _from, state)
      when user_id != state.conversation.user_id do
    Logger.error(
      "Assistant conversation #{state.conversation.id}: queue changed by user #{user_id}, not its owner"
    )

    {:reply, {:error, :not_owner}, state}
  end

  def handle_call({:remove_queued, id, _user_id}, _from, state) do
    case Enum.split_with(state.queue, &(&1.id == id)) do
      {[], _queue} ->
        {:reply, {:error, :not_found}, state}

      {_removed, queue} ->
        {:reply, :ok, put_queue(state, queue, state.queue_held? and queue != [])}
    end
  end

  def handle_call({:take_queued, _id, user_id}, _from, state)
      when user_id != state.conversation.user_id do
    Logger.error(
      "Assistant conversation #{state.conversation.id}: queue taken by user #{user_id}, not its owner"
    )

    {:reply, {:error, :not_owner}, state}
  end

  def handle_call({:take_queued, id, _user_id}, _from, state) do
    case Enum.split_with(state.queue, &(&1.id == id)) do
      {[], _queue} ->
        {:reply, {:error, :not_found}, state}

      {[item], queue} ->
        {:reply, {:ok, item.text, item.attachments},
         put_queue(state, queue, state.queue_held? and queue != [])}
    end
  end

  def handle_call({:resume_queue, user_id}, _from, state)
      when user_id != state.conversation.user_id do
    Logger.error(
      "Assistant conversation #{state.conversation.id}: queue resumed by user #{user_id}, not its owner"
    )

    {:reply, {:error, :not_owner}, state}
  end

  def handle_call({:resume_queue, _user_id}, _from, %{turn: %{}} = state),
    do: {:reply, :ok, state}

  # A held message whose image or PDF the model does not read would only
  # be refused again, with another error row: the user hears why, and it
  # stays held until edited or the model changed.
  def handle_call({:resume_queue, _user_id}, _from, %{queue: [item | _]} = state) do
    case attachments_read(state, item.attachments) do
      :ok -> {:reply, :ok, run_next(state)}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:resume_queue, _user_id}, _from, state),
    do: {:reply, :ok, run_next(state)}

  def handle_call({:set_model, user_id, model}, _from, state) do
    model = if model in [nil, ""], do: nil, else: model
    backend = state.conversation.backend

    cond do
      user_id != state.conversation.user_id ->
        Logger.error(
          "Assistant conversation #{state.conversation.id}: model change by user #{user_id}, not its owner"
        )

        {:reply, {:error, :not_owner}, state}

      model != nil and model not in Backends.models(backend, settings_source(state)) ->
        Logger.warning(
          "Assistant conversation #{state.conversation.id}: model #{inspect(model)} is not offered for #{backend}"
        )

        {:reply, {:error, :model_not_offered}, state}

      true ->
        case Conversation.set_model(state.conversation, %{model: model}, actor: SystemActor.new()) do
          {:ok, conversation} ->
            state = %{state | conversation: conversation}
            broadcast(state, {:conversation_changed, conversation})
            {:reply, :ok, state}

          {:error, error} ->
            Logger.error(
              "Assistant conversation #{state.conversation.id}: model not stored: #{inspect(error)}"
            )

            {:reply, {:error, error}, state}
        end
    end
  end

  def handle_call({:set_effort, user_id, effort}, _from, state) do
    effort = if effort in [nil, ""], do: nil, else: effort
    backend = state.conversation.backend

    cond do
      user_id != state.conversation.user_id ->
        Logger.error(
          "Assistant conversation #{state.conversation.id}: reasoning change by user #{user_id}, not its owner"
        )

        {:reply, {:error, :not_owner}, state}

      effort != nil and Backends.effective_effort(backend, effort) == nil ->
        Logger.warning(
          "Assistant conversation #{state.conversation.id}: reasoning #{inspect(effort)} is not offered for #{backend}"
        )

        {:reply, {:error, :effort_not_offered}, state}

      true ->
        case Conversation.set_effort(state.conversation, %{effort: effort},
               actor: SystemActor.new()
             ) do
          {:ok, conversation} ->
            state = %{state | conversation: conversation}
            broadcast(state, {:conversation_changed, conversation})
            {:reply, :ok, state}

          {:error, error} ->
            Logger.error(
              "Assistant conversation #{state.conversation.id}: reasoning not stored: #{inspect(error)}"
            )

            {:reply, {:error, error}, state}
        end
    end
  end

  def handle_call({:set_permission_mode, user_id, mode}, _from, state) do
    mode = if mode in [nil, ""], do: nil, else: mode
    backend = state.conversation.backend

    cond do
      user_id != state.conversation.user_id ->
        Logger.error(
          "Assistant conversation #{state.conversation.id}: permission mode change by user #{user_id}, not its owner"
        )

        {:reply, {:error, :not_owner}, state}

      mode != nil and Backends.effective_permission_mode(backend, mode) == nil ->
        Logger.warning(
          "Assistant conversation #{state.conversation.id}: permission mode #{inspect(mode)} is not offered for #{backend}"
        )

        {:reply, {:error, :permission_mode_not_offered}, state}

      true ->
        case Conversation.set_permission_mode(state.conversation, %{permission_mode: mode},
               actor: SystemActor.new()
             ) do
          {:ok, conversation} ->
            state = %{state | conversation: conversation}
            broadcast(state, {:conversation_changed, conversation})
            {:reply, :ok, state}

          {:error, error} ->
            Logger.error(
              "Assistant conversation #{state.conversation.id}: permission mode not stored: #{inspect(error)}"
            )

            {:reply, {:error, error}, state}
        end
    end
  end

  def handle_call({:clear_context, _user_id}, _from, %{turn: %{}} = state),
    do: {:reply, {:error, :turn_in_progress}, state}

  def handle_call({:clear_context, user_id}, _from, state) do
    if user_id != state.conversation.user_id do
      Logger.error(
        "Assistant conversation #{state.conversation.id}: context clear by user #{user_id}, not its owner"
      )

      {:reply, {:error, :not_owner}, state}
    else
      state = state |> drop_context("clear") |> leave_joined() |> drop_suggestion()
      row = append(state, %{kind: :context_cleared})
      broadcast(state, {:message, nil, row})
      Logger.info("Assistant conversation #{state.conversation.id}: context cleared")
      {:reply, :ok, state}
    end
  end

  def handle_call({:switch_tenant, _tenant_id, _user_id}, _from, %{turn: %{}} = state),
    do: {:reply, {:error, :turn_in_progress}, state}

  def handle_call({:switch_tenant, tenant_id, user_id}, _from, state) do
    if user_id != state.conversation.user_id do
      Logger.error(
        "Assistant conversation #{state.conversation.id}: tenant switch by user #{user_id}, not its owner"
      )

      {:reply, {:error, :not_owner}, state}
    else
      case do_switch_tenant(state, tenant_id) do
        {:ok, state} -> {:reply, :ok, drop_suggestion(state)}
        {:error, reason, state} -> {:reply, {:error, reason}, state}
      end
    end
  end

  def handle_call({:ask_permission, request}, from, state) do
    case PermissionCard.call_input(request.tool_name, request.input) do
      {:ok, input} ->
        permission_asked(%{request | input: input}, from, state)

      :error ->
        Logger.warning(
          "Assistant conversation #{state.conversation.id}: #{request.tool_name} refused " <>
            "without a card, its input is not an object"
        )

        {:reply, {:ok, {:refused, "The tool's input must be an object."}}, state}
    end
  end

  def handle_call({:answer_permission, _req_id, _decision, user_id}, _from, state)
      when user_id != state.conversation.user_id do
    {:reply, {:error, :not_owner}, state}
  end

  def handle_call(
        {:answer_permission, req_id, {:answers, answers}, _user_id},
        _from,
        %{pending: %{req_id: req_id, card: %{questions: [_ | _]}}} = state
      ) do
    Logger.info("Assistant conversation #{state.conversation.id}: question answered")
    note = "answered in the sidebar: " <> answers_summary(answers)

    {:reply, :ok, resolve_permission(state, :allowed, truncate(note), {:answered, answers})}
  end

  def handle_call({:answer_permission, _req_id, {:answers, _}, _user_id}, _from, state),
    do: {:reply, {:error, :not_a_question}, state}

  def handle_call(
        {:answer_permission, req_id, decision, _user_id},
        _from,
        %{pending: %{req_id: req_id}} = state
      ) do
    outcome = if decision == :deny, do: :denied, else: :allowed
    Logger.info("Assistant conversation #{state.conversation.id}: permission #{decision}")
    state = if decision == :allow_session, do: grant_session(state), else: state
    state = if outcome == :allowed, do: keep_allowed(state), else: state
    {:reply, :ok, resolve_permission(state, outcome, "#{outcome} in the sidebar")}
  end

  def handle_call({:answer_permission, _req_id, _decision, _user_id}, _from, state),
    do: {:reply, {:error, :unknown_request}, state}

  def handle_call({:take_allowed, tool, args}, _from, state) do
    call = {tool, args}

    {:reply, call in state.allowed_calls,
     %{state | allowed_calls: List.delete(state.allowed_calls, call)}}
  end

  def handle_call(:conversation, _from, state), do: {:reply, state.conversation, state}

  def handle_call({:propose, prepared}, _from, state) do
    proposal_id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    turn_id = state.turn && state.turn.id

    proposal =
      prepared
      |> Map.take([:form, :section, :label, :values, :changes, :path])
      |> Map.merge(%{
        id: proposal_id,
        tenant_id: state.conversation.tenant_id,
        at: System.monotonic_time()
      })

    row =
      append(state, %{
        turn_id: turn_id,
        kind: :proposal,
        tool_name: prepared.form,
        input_summary: fill_param(state.conversation.id, proposal_id),
        # A proposal that opens on a record's page (a picture) names it;
        # a settings form's opens on the tenant's Configuration tab.
        input_preview: prepared[:path],
        result_preview: truncate(prepared.label),
        text: Enum.map_join(prepared.changes, "\n", &"#{&1.field}: #{&1.old} → #{&1.new}")
      })

    case row do
      nil ->
        {:reply, {:error, :not_stored}, state}

      row ->
        proposal = Map.put(proposal, :message_id, row.id)

        Logger.info(
          "Assistant conversation #{state.conversation.id}: proposal for #{prepared.form} " <>
            "(#{length(prepared.changes)} fields)"
        )

        broadcast(state, {:message, turn_id, row})
        {:reply, {:ok, proposal_id}, put_proposal(state, proposal)}
    end
  end

  def handle_call({:take_proposal, _proposal_id, user_id, _tenant_id}, _from, state)
      when user_id != state.conversation.user_id do
    Logger.warning(
      "Assistant conversation #{state.conversation.id}: proposal asked for by user #{user_id}, not its owner"
    )

    {:reply, {:error, :not_owner}, state}
  end

  def handle_call({:take_proposal, proposal_id, _user_id, tenant_id}, _from, state) do
    case Map.pop(state.proposals, proposal_id) do
      {nil, _proposals} ->
        {:reply, {:error, :not_found}, state}

      {%{tenant_id: ^tenant_id} = proposal, proposals} ->
        mark_opened(state, proposal)
        {:reply, {:ok, proposal}, %{state | proposals: proposals}}

      {_other_tenant, _proposals} ->
        {:reply, {:error, :other_tenant}, state}
    end
  end

  @impl true
  def handle_cast({:detach, pid}, state), do: {:noreply, drop_sidebar(state, pid)}

  def handle_cast({:stop_turn, turn_id}, %{turn: %{id: id, pid: pid, stopping?: false}} = state)
      when turn_id in [nil, id] do
    Turn.stop(pid)
    broadcast(state, {:turn_stopping, id})
    {:noreply, put_in(state.turn.stopping?, true)}
  end

  def handle_cast({:stop_turn, turn_id}, %{turn: %{id: id}} = state)
      when turn_id not in [nil, id] do
    Logger.info(
      "Assistant conversation #{state.conversation.id}: stop for turn #{turn_id} ignored, " <>
        "turn #{id} is running"
    )

    {:noreply, state}
  end

  def handle_cast({:stop_turn, _turn_id}, state), do: {:noreply, state}

  def handle_cast(:leave_drafts, state), do: {:noreply, leave_joined(state)}

  @impl true
  def handle_info({:turn_event, pid, event}, %{turn: %{pid: pid}} = state),
    do: {:noreply, handle_turn_event(event, state)}

  def handle_info({:turn_done, pid, info}, %{turn: %{pid: pid}} = state),
    do: {:noreply, finish_turn(state, {:done, info})}

  def handle_info({:turn_error, pid, reason}, %{turn: %{pid: pid}} = state),
    do: {:noreply, finish_turn(state, {:error, reason})}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{turn: %{ref: ref}} = state) do
    # The turn sends its outcome before it stops; a DOWN with the turn still
    # current means it crashed.
    Logger.error(
      "Assistant conversation #{state.conversation.id}: turn process died: #{inspect(reason)}"
    )

    {:noreply, finish_turn(state, {:error, {:crashed, reason}})}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {:noreply, drop_sidebar(state, pid)}
  end

  def handle_info({:permission_timeout, req_id}, %{pending: %{req_id: req_id}} = state) do
    Logger.info("Assistant conversation #{state.conversation.id}: permission card timed out")
    {:noreply, resolve_permission(state, :timed_out, "no answer in time")}
  end

  def handle_info({:permission_timeout, _req_id}, state), do: {:noreply, state}

  # A suggestion for the turn that ended last, with none started since;
  # anything else came too late. Failures were logged by `Completion`.
  def handle_info({:suggestion, turn_id, result}, %{turn: nil, suggest_for: turn_id} = state) do
    case result do
      {:ok, text} when text != "" ->
        broadcast(state, {:suggestion, text})
        {:noreply, %{state | suggestion: {turn_id, text}, suggest_for: nil}}

      _none ->
        {:noreply, %{state | suggest_for: nil}}
    end
  end

  def handle_info({:suggestion, _turn_id, _result}, state), do: {:noreply, state}

  def handle_info(:idle, %{turn: nil, sidebars: sidebars} = state) when map_size(sidebars) == 0 do
    Logger.debug("Assistant conversation #{state.conversation.id}: idle, stopping")

    if state.queue != [] do
      Logger.warning(
        "Assistant conversation #{state.conversation.id}: stopped with #{length(state.queue)} held message(s), dropped"
      )
    end

    {:stop, :normal, leave_joined(state)}
  end

  def handle_info(:idle, state), do: {:noreply, %{state | idle_timer: nil}}

  # --- Turns ---------------------------------------------------------------

  defp start_turn(state, text, page_context, attachments) do
    with {:ok, state} <- reload_user(state),
         :ok <- may_use(state),
         :ok <- attachments_read(state, attachments),
         {:ok, state} <- ensure_key(state),
         {:ok, state} <- ensure_title(state, title_text(text, attachments)),
         {:ok, conversation} <- touch(state.conversation) do
      # Which request the turn's changes belong to, for the tools' side.
      :ok = RequestWork.put_page(conversation.id, page_context && page_context.intake_id)
      state = specs_for(%{state | conversation: conversation}, page_context)
      turn_id = Ecto.UUID.generate()

      place =
        case page_context do
          %PageContext{place: place} -> PageContext.place_label(place)
          _other -> nil
        end

      attachments = Attachments.store(attachments, conversation.id, SystemActor.new())

      user_row =
        append(state, %{
          turn_id: turn_id,
          kind: :user,
          text: text,
          place: place,
          attachments: Attachments.row_metadata(attachments)
        })

      resume? = is_binary(conversation.agent_session_id)
      session_id = conversation.agent_session_id || Ecto.UUID.generate()

      case spawn_turn(state, turn_id, {text, attachments}, page_context, session_id, resume?) do
        {:ok, pid} ->
          turn = %{
            id: turn_id,
            pid: pid,
            ref: Process.monitor(pid),
            session_id: session_id,
            resume?: resume?,
            streamed: [],
            tools: %{},
            # A tool that may write finished without an error
            # (`ToolScope.write_tool?/1`): the turn's end says so on the
            # user's topic (`user_topic/1`).
            wrote?: false,
            draft_calls: %{},
            model: nil,
            context_window: nil,
            context_tokens: nil,
            result: nil,
            stopping?: false,
            tasks: %{}
          }

          broadcast(state, {:turn_started, turn_id, user_row})
          {:ok, %{state | turn: turn, suggestion: nil, suggest_for: nil}}

        {:error, reason} ->
          row =
            append(state, %{
              turn_id: turn_id,
              kind: :error,
              text: error_text(spawn_failure(reason))
            })

          broadcast(state, {:turn_finished, turn_id, row})
          {:error, :spawn_failed, state}
      end
    else
      {:error, reason} ->
        Logger.error(
          "Assistant conversation #{state.conversation.id}: turn not started: #{inspect(reason)}"
        )

        {:error, reason, state}
    end
  end

  # --- The queue -----------------------------------------------------------

  defp enqueue(state, {text, attachments}, page_context) do
    text = String.trim(text)
    # Whether the model reads them is checked when the message's turn
    # starts: the conversation's model may change while it waits.
    fits =
      Attachments.check(queued_attachments(state.queue) ++ attachments, [:image, :pdf, :text])

    cond do
      text == "" and attachments == [] ->
        {:reply, {:error, :empty}, state}

      match?({:error, _}, fits) ->
        {:error, reason} = fits
        {:reply, {:error, {:attachments, reason}}, state}

      queued_length(state.queue) + String.length(text) > @max_queued_chars ->
        Logger.warning(
          "Assistant conversation #{state.conversation.id}: the queued message is full " <>
            "(#{@max_queued_chars} characters)"
        )

        {:reply, {:error, :queue_full}, state}

      true ->
        state =
          put_queue(
            state,
            join_queued(state.queue, text, attachments, page_context),
            state.queue_held?
          )

        {:reply, {:ok, :queued}, if(state.turn, do: state, else: run_next(state))}
    end
  end

  defp queued_length([%{text: text}]), do: String.length(text)
  defp queued_length(_none), do: 0

  defp queued_attachments([%{attachments: attachments}]), do: attachments
  defp queued_attachments(_none), do: []

  # The queue holds one message: a new one joins the end of what waits,
  # its attachments after the ones already there.
  defp join_queued([], text, attachments, page_context),
    do: [
      %{
        id: Ecto.UUID.generate(),
        text: text,
        attachments: attachments,
        page_context: page_context
      }
    ]

  defp join_queued([item], text, attachments, page_context) do
    [
      %{
        item
        | text: join_text(item.text, text),
          attachments: item.attachments ++ attachments,
          page_context: page_context || item.page_context
      }
    ]
  end

  defp join_text("", text), do: text
  defp join_text(waiting, ""), do: waiting
  defp join_text(waiting, text), do: waiting <> "\n\n" <> text

  defp run_next(%{queue: []} = state), do: state

  defp run_next(%{queue: [item | rest]} = state) do
    state = put_queue(state, rest, false)

    case start_queued(state, item) do
      {:ok, state} ->
        cancel_idle(state)

      # Its `:user` and `:error` rows are in the transcript.
      {:error, :spawn_failed, state} ->
        put_queue(state, state.queue, state.queue != [])

      {:error, reason, state} ->
        Logger.warning(
          "Assistant conversation #{state.conversation.id}: queued message not started: #{inspect(reason)}"
        )

        row = append(state, %{kind: :error, text: queued_failure(reason)})
        broadcast(state, {:message, nil, row})
        put_queue(state, [item | state.queue], true)
    end
  end

  defp start_queued(state, item) do
    if Access.installation_on?() do
      with {:ok, state} <- follow_tenant(state, item.page_context) do
        start_turn(state, item.text, item.page_context, item.attachments)
      end
    else
      {:error, :not_available, state}
    end
  end

  defp follow_tenant(state, %{tenant_id: tenant_id})
       when is_binary(tenant_id) and tenant_id != state.conversation.tenant_id,
       do: do_switch_tenant(state, tenant_id)

  defp follow_tenant(state, _page_context), do: {:ok, state}

  defp put_queue(state, queue, held?) do
    state = %{state | queue: queue, queue_held?: held?}
    broadcast(state, {:queue_changed, queue_view(state)})
    state
  end

  # What a sidebar shows: the page context and the attachments' bytes stay
  # here.
  defp queue_view(state) do
    items =
      Enum.map(state.queue, fn item ->
        %{id: item.id, text: item.text, attachments: Enum.map(item.attachments, & &1.name)}
      end)

    %{items: items, held?: state.queue_held?}
  end

  defp queued_failure(:not_available),
    do: "The queued message was not sent: the assistant is not available right now."

  defp queued_failure(:not_allowed),
    do: "The queued message was not sent: this tenant does not let you use the assistant."

  defp queued_failure({:backend_unusable, backend, problem}),
    do:
      "The queued message was not sent: #{Backends.label(backend)} cannot run there (#{backend_problem(problem)})."

  defp queued_failure({:attachments, reason}),
    do: "The queued message was not sent: " <> Attachments.error_text(reason)

  defp queued_failure(reason), do: "The queued message was not sent: #{inspect(reason)}"

  # A stopped or failed turn holds the queue (see the moduledoc).
  defp continue_queue?({:done, %{stopped?: true}}), do: false
  defp continue_queue?({:done, %{result: %{is_error: true}}}), do: false
  defp continue_queue?({:done, _info}), do: true
  defp continue_queue?({:error, _reason}), do: false

  # The tenant's rule, asked again on every turn: a member the tenant no
  # longer lets use the assistant gets no further turn in an open
  # conversation.
  defp may_use(state) do
    if Access.may_use?(state.user, state.conversation.tenant_id),
      do: :ok,
      else: {:error, :not_allowed}
  end

  # Whose settings the conversation's backend runs on now: the tenant's own
  # when it runs it, else the installation's.
  defp settings_source(state) do
    Access.settings_source(state.user, state.conversation.tenant_id, state.conversation.backend)
  end

  defp spawn_turn(state, turn_id, {text, attachments}, page_context, session_id, resume?) do
    backend = state.conversation.backend
    # Never a pointer at one of the assistant's own recorded model calls.
    page_context = PageContext.without_assistant_traffic(page_context)
    tenant_id = state.conversation.tenant_id

    case Access.problem(state.user, tenant_id, backend) do
      nil ->
        message = {text, attachments}

        if Backends.kind(backend) == :cli,
          do: spawn_cli_turn(state, turn_id, message, page_context, session_id, resume?),
          else: spawn_api_turn(state, backend, message, page_context, session_id, resume?)

      problem ->
        Logger.warning(
          "Assistant conversation #{state.conversation.id}: backend #{backend} not usable (#{problem})"
        )

        {:error, {:backend_unusable, backend, problem}}
    end
  end

  # A model API backend: the proxy runs the tool loop (`Turn.Api`). It has
  # no file or command tools, so the working folder plays no part.
  defp spawn_api_turn(state, backend, text, page_context, session_id, resume?) do
    source = settings_source(state)

    case Backends.api_config(backend, source) do
      {:ok, config} ->
        do_spawn_api_turn(state, backend, source, config, text, page_context, session_id, resume?)

      {:error, reason} ->
        {:error, {:backend_unusable, backend, reason}}
    end
  end

  defp do_spawn_api_turn(
         state,
         backend,
         source,
         config,
         {text, attachments},
         page_context,
         session_id,
         resume?
       ) do
    user = state.user
    tenant_id = state.conversation.tenant_id

    opts = [
      user_name: user.name || to_string(user.email),
      timezone: user.timezone,
      data_access: Settings.get_assistant_data_access(tenant_id),
      working_dir: nil,
      recipes: recipe_hint(text, tenant_id),
      migration_guides: migration_hint(text, tenant_id),
      specs: state.specs_now,
      request: request_briefing(state, true),
      notes: TenantConfig.get(tenant_id).notes
    ]

    # Where the user is rides on the message, not the system prompt, so the
    # prompt prefix (system prompt, then tools) is the same on every turn.
    page_context = page_context || PageContext.new(tenant_id: tenant_id)

    message =
      PageContext.api_message(page_context, Attachments.message_text(text, attachments), opts)

    spec = %{
      adapter: Backends.adapter(backend),
      config:
        config
        |> put_model(Backends.effective_model(backend, state.conversation.model, source))
        |> put_effort(Backends.effective_effort(backend, state.conversation.effort))
        |> Map.merge(state.api_config)
        # Through the proxy, recorded, when the installation records this
        # tenant's model calls.
        |> Recording.route(tenant_id),
      mcp_url: Paths.mcp_url(),
      key: state.plaintext,
      conversation_id: state.conversation.id,
      user_id: user.id,
      session_id: session_id,
      resume?: resume?,
      history_path: Paths.history_path(state.conversation.id, session_id),
      system_prompt: ContextOverrides.system_prompt(tenant_id, opts),
      message: message,
      attachments: attachments,
      # The page's area adds its tools to the compact profile's core,
      # unless the tenant turned that area off.
      area: page_area(tenant_id, page_context)
    }

    Turn.Api.start(
      self(),
      spec,
      Keyword.put(state.turn_opts, :label, "conversation #{state.conversation.id}")
    )
  end

  # The area of the page the user sends from, or nil when the tenant
  # turned it off (`Assistant.ContextSwitch`, item `area:<area>`).
  defp page_area(tenant_id, page_context) do
    case Turn.ToolProfile.area(page_context) do
      nil -> nil
      area -> if ContextOverrides.enabled?(tenant_id, "area:#{area}"), do: area
    end
  end

  # The specs of what the user is on (`PageContext.spec_subject/1`), read
  # as the user: the briefs in full with the first message from there and
  # whenever they changed, one line naming them after that, so a long
  # conversation on one pipeline carries its specs once. Whatever drops
  # the agent's context (`forget_specs/1`) sends them in full again.
  defp specs_for(state, page_context) do
    tenant_id = state.conversation.tenant_id

    specs =
      case PageContext.spec_subject(page_context) do
        {:pipeline, id} -> SpecContext.for_pipeline(tenant_id, state.user, id)
        {:spec, id} -> SpecContext.for_spec(tenant_id, state.user, id)
        nil -> nil
      end

    case specs do
      nil -> %{state | specs_now: nil}
      %{key: key, short: short} when key == state.specs_sent -> %{state | specs_now: short}
      %{key: key, full: full} -> %{state | specs_now: full, specs_sent: key}
    end
  end

  defp forget_specs(state), do: %{state | specs_sent: nil}

  # On every message, not the first alone: a later message often asks for
  # the change the first only led up to.
  defp recipe_hint(text, tenant_id),
    do: text |> RecipeIndex.hint(tenant_id) |> Enum.map(&{&1.slug, &1.title})

  # Only when the message names the platform of one of the tenant's or a
  # plugin's guides; nothing on any other message.
  defp migration_hint(text, tenant_id),
    do: text |> MigrationGuides.hint(tenant_id) |> Enum.map(&{&1.slug, &1.platform})

  defp put_model(config, nil), do: config
  defp put_model(config, model), do: Map.put(config, :model, model)

  defp put_effort(config, nil), do: config
  defp put_effort(config, effort), do: Map.put(config, :effort, effort)

  # What the turn is told of the request it works on: its drafts, and that
  # changes go there (`RequestWork.briefing/3`).
  defp request_briefing(state, names?) do
    case RequestWork.of_conversation(state.conversation.id) do
      {:ok, request} -> RequestWork.briefing(request, state.user, names?: names?)
      # Logged; every write is refused while it cannot be read.
      {:error, _message} -> nil
    end
  end

  defp spawn_cli_turn(state, turn_id, {text, attachments}, page_context, session_id, resume?) do
    user = state.user
    tenant_id = state.conversation.tenant_id
    # The installation's folders give the agent its file and command tools
    # on the proxy's machine: in a super admin's conversations only.
    {working_dir, extra_dirs} =
      if user.is_super_admin, do: Folders.configured(), else: {nil, []}

    # A turn with a folder holds file and command tools on the proxy's
    # machine, which no tenant admin may steer: it reads nothing a tenant's
    # admins wrote at the system prompt's authority. The shipped prompt
    # without the tenant's template and notes, and the hints from the
    # shipped and plugin recipes and guides only (the MCP endpoint answers
    # the same conversation's `tools/list` with the shipped descriptions,
    # `Folders.host_tools?/1`).
    context_tenant_id = if working_dir, do: nil, else: tenant_id

    opts = [
      user_name: user.name || to_string(user.email),
      timezone: user.timezone,
      data_access: Settings.get_assistant_data_access(tenant_id),
      working_dir: working_dir,
      recipes: recipe_hint(text, context_tenant_id),
      migration_guides: migration_hint(text, context_tenant_id),
      # A spec is the tenant's text too: not in a turn with a folder.
      specs: if(working_dir, do: nil, else: state.specs_now),
      # Nor what people called a request or a pipeline.
      request: request_briefing(state, working_dir == nil),
      notes: if(working_dir, do: nil, else: TenantConfig.get(tenant_id).notes)
    ]

    # Where the user is rides on the message, as on a model API: a resumed
    # session keeps the system prompt it started with, so a "where" line in
    # `--append-system-prompt` would name the first turn's page every turn.
    message =
      PageContext.api_message(
        page_context || PageContext.new(tenant_id: tenant_id),
        Attachments.message_text(text, attachments),
        opts
      )

    input = %{
      executable: Availability.executable(),
      session_id: session_id,
      resume?: resume?,
      mcp_url: Paths.mcp_url(),
      key: state.plaintext,
      message: message,
      attachments: attachments,
      cwd: working_dir || Paths.scratch_dir(),
      stdin_path: Paths.stdin_path(turn_id),
      stderr_path: Paths.stderr_path(state.conversation.id),
      working_dir: working_dir,
      extra_dirs: extra_dirs,
      # Only a super admin, who runs the installation, reaches the MCP
      # servers the proxy's OS account has configured for the agent, and
      # only in a turn that reads nothing a tenant's admins wrote, which
      # must not steer that account's tools.
      host_mcp_servers?: Folders.host_servers?(user),
      system_prompt: ContextOverrides.system_prompt(context_tenant_id, opts),
      model: Backends.effective_model("claude_code", state.conversation.model),
      permission_mode:
        Backends.effective_permission_mode("claude_code", state.conversation.permission_mode)
    }

    with :ok <- File.mkdir_p(Paths.scratch_dir()),
         :ok <- File.mkdir_p(Path.dirname(input.stdin_path)) do
      sink_argv(input)
      spec = Claude.spec(input)
      spec = %{spec | env: spec.env ++ state.extra_env}

      Turn.start(
        self(),
        spec,
        Keyword.put(state.turn_opts, :label, "conversation #{state.conversation.id}")
      )
    end
  end

  # Tests read the argv a turn was started with (folders, the system
  # prompt) and the message it was sent (the page context).
  defp sink_argv(input) do
    case Alternera.ScopedEnv.get(:assistant_argv_sink) do
      pid when is_pid(pid) ->
        send(pid, {:assistant_argv, Claude.argv(input)})
        send(pid, {:assistant_message, input.message})

      _ ->
        :ok
    end
  end

  defp handle_turn_event({:init, info}, state) do
    state = %{
      state
      | turn: %{state.turn | model: info[:model], context_window: info[:context_window]}
    }

    # The agent confirmed the session: store the id we minted, so the next
    # turn resumes it.
    if state.turn.resume? or state.conversation.agent_session_id == info.session_id do
      state
    else
      set_session(state, info.session_id || state.turn.session_id)
    end
  end

  defp handle_turn_event({:text, chunk}, state) do
    state = update_in(state.turn.streamed, &[&1 | chunk])
    broadcast(state, {:text, state.turn.id, IO.iodata_to_binary(state.turn.streamed)})
    state
  end

  defp handle_turn_event({:tool_started, _started}, state), do: state

  defp handle_turn_event({:assistant, %{text: text, tool_uses: uses} = message}, state) do
    # The last model call's usage is how full the context is now.
    state =
      case message[:usage] do
        n when is_integer(n) -> put_in(state.turn.context_tokens, n)
        _ -> state
      end

    state =
      if text != "" do
        row = append(state, %{turn_id: state.turn.id, kind: :assistant, text: text})
        broadcast(state, {:message, state.turn.id, row})
        put_in(state.turn.streamed, [])
      else
        state
      end

    Enum.reduce(uses, state, fn use, state ->
      row =
        append(state, %{
          turn_id: state.turn.id,
          kind: :tool_call,
          tool_name: use.name,
          tool_use_id: use.id,
          input_summary: truncate(summary(use.input)),
          input_preview: truncate(input_json(use.input))
        })

      broadcast(state, {:message, state.turn.id, row})
      state = remember_draft_call(state, use)
      if row, do: put_in(state.turn.tools[use.id], row), else: state
    end)
  end

  defp handle_turn_event({:tool_results, results}, state) do
    Enum.reduce(results, state, fn result, state ->
      state = note_draft(state, result)

      case Map.get(state.turn.tools, result.tool_use_id) do
        nil ->
          state

        row ->
          attrs = %{
            result_preview: truncate(pretty_json(result.content)),
            result_size: byte_size(result.content),
            is_error: result.is_error
          }

          case Message.finish_tool(row, attrs, actor: SystemActor.new()) do
            {:ok, row} ->
              broadcast(state, {:message_updated, state.turn.id, row})

              state =
                if not result.is_error and ToolScope.write_tool?(row.tool_name),
                  do: put_in(state.turn.wrote?, true),
                  else: state

              put_in(state.turn.tools[result.tool_use_id], row)

            {:error, error} ->
              Logger.error(
                "Assistant conversation #{state.conversation.id}: tool result not stored: #{inspect(error)}"
              )

              state
          end
      end
    end)
  end

  defp handle_turn_event({:result, result}, state), do: put_in(state.turn.result, result)

  # The API turn replaced a long history with the model's working note
  # (`Turn.Compaction`): the messages stay on screen, as after Clear
  # context, and a line says the agent now works from a summary.
  defp handle_turn_event({:compacted, _info}, state) do
    row =
      append(state, %{
        turn_id: state.turn.id,
        kind: :system,
        text:
          "The earlier messages no longer fitted, so the agent summarised them and works from the summary."
      })

    broadcast(state, {:message, state.turn.id, row})
    # The summary may not hold the specs: the next message carries them.
    forget_specs(state)
  end

  # A subagent started in the background (see `Turn`): the sidebar shows
  # it running until its end comes. One started in the foreground blocks
  # its tool call, whose card already shows it.
  defp handle_turn_event({:task_started, %{backgrounded?: true} = task}, state) do
    task = Map.put(task, :started_at, DateTime.utc_now())

    state =
      put_in(state.turn[:tasks], Map.put(Map.get(state.turn, :tasks, %{}), task.task_id, task))

    broadcast(state, {:background, state.turn.id, background_view(state.turn)})
    state
  end

  # Its end, whatever it was, is a line in the conversation: the agent's
  # own report reaches only the agent.
  defp handle_turn_event({:task_ended, ending}, state) do
    case Map.pop(Map.get(state.turn, :tasks, %{}), ending.task_id) do
      {nil, _tasks} ->
        state

      {task, tasks} ->
        state = put_in(state.turn[:tasks], tasks)

        row =
          append(state, %{
            turn_id: state.turn.id,
            kind: :system,
            text: task_end_text(task, ending)
          })

        broadcast(state, {:message, state.turn.id, row})
        broadcast(state, {:background, state.turn.id, background_view(state.turn)})
        state
    end
  end

  defp handle_turn_event(_event, state), do: state

  @doc false
  # The background tasks running in `turn`, oldest first, as the sidebar
  # shows them.
  def background_view(%{tasks: tasks}) when map_size(tasks) > 0 do
    tasks
    |> Map.values()
    |> Enum.sort_by(& &1.started_at, DateTime)
    |> Enum.map(&Map.take(&1, [:task_id, :description, :subagent_type, :started_at]))
  end

  def background_view(_turn), do: []

  @summary_chars 300

  @doc false
  def task_end_text(task, %{status: status} = ending) do
    name = task_name(task)

    case status do
      "completed" ->
        "Background agent #{name} finished."

      "failed" ->
        "Background agent #{name} failed" <> detail(ending.summary)

      "stopped" ->
        "Background agent #{name} was stopped" <>
          if(ending.reason == "worker_restart",
            do: ": its process restarted.",
            else: "."
          )

      other ->
        "Background agent #{name} ended (#{other})."
    end
  end

  defp task_name(%{description: description}) when is_binary(description),
    do: "“#{description}”"

  defp task_name(_task), do: "(no description)"

  defp detail(summary) when is_binary(summary) do
    case String.trim(summary) do
      "" ->
        "."

      text ->
        ": " <>
          String.slice(text, 0, @summary_chars) <>
          if(String.length(text) > @summary_chars, do: "…", else: "")
    end
  end

  defp detail(_summary), do: "."

  # The turn ended (stopped, failed, past its ceiling, crashed) with tasks
  # still running: the agent and they went with it.
  defp end_tasks(%{tasks: tasks} = turn, state) when map_size(tasks) > 0 do
    for task <- background_view(turn) do
      row =
        append(state, %{
          turn_id: turn.id,
          kind: :system,
          text:
            "Background agent #{task_name(task)} was stopped: the turn ended before it finished."
        })

      broadcast(state, {:message, turn.id, row})
    end

    broadcast(state, {:background, turn.id, []})
    :ok
  end

  defp end_tasks(_turn, _state), do: :ok

  defp finish_turn(state, outcome) do
    %{turn: turn} = state
    Process.demonitor(turn.ref, [:flush])

    state =
      if state.pending, do: resolve_permission(state, :denied, "the turn ended"), else: state

    state = %{state | allowed_calls: []}
    keep_streamed_text(state, turn)
    end_tasks(turn, state)

    {state, row} =
      case outcome do
        {:done, info} ->
          state = count_turn(state)

          row =
            append(state, %{
              turn_id: turn.id,
              kind: :result,
              outcome: result_outcome(info),
              is_error: info.result.is_error,
              text: result_text(info),
              stats: %{
                duration_ms: info.result.duration_ms,
                num_turns: info.result.num_turns,
                total_cost_usd: info.result.total_cost_usd,
                context_tokens: turn.context_tokens,
                # The backend's setting when it has one, else known by model.
                context_window: turn.context_window || ContextWindow.size(turn.model)
              }
            })

          {state, row}

        {:error, :unknown_session} ->
          state = set_session(state, nil)

          row =
            append(state, %{
              turn_id: turn.id,
              kind: :system,
              text:
                "The agent's side of this conversation is gone; your next message starts it afresh."
            })

          {state, row}

        {:error, reason} ->
          {state, append(state, %{turn_id: turn.id, kind: :error, text: error_text(reason)})}
      end

    broadcast(state, {:turn_finished, turn.id, row})
    if Map.get(turn, :wrote?), do: announce_write(state)
    state = schedule_idle(%{state | turn: nil})

    cond do
      state.queue == [] -> maybe_suggest(state, turn.id, outcome)
      continue_queue?(outcome) -> run_next(state)
      true -> put_queue(state, state.queue, true)
    end
  end

  # --- The suggested next message ---------------------------------------

  @suggestion_rows 24

  # After an answer, with a sidebar to show it in: a task of its own, so a
  # slow backend never holds the server. The task checks the switches
  # itself, as they read the tenant's settings.
  defp maybe_suggest(state, turn_id, {:done, %{result: %{is_error: false}} = info})
       when map_size(state.sidebars) > 0 do
    if Map.get(info, :stopped?) == true or not state.suggest? do
      state
    else
      server = self()
      user = state.user
      conversation = state.conversation

      {:ok, _pid} =
        Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
          send(server, {:suggestion, turn_id, suggest(user, conversation)})
        end)

      %{state | suggest_for: turn_id}
    end
  end

  defp maybe_suggest(state, _turn_id, _outcome), do: state

  defp suggest(user, conversation) do
    if Completion.next_message_available?(user, conversation) do
      case last_rows(conversation.id) do
        {:ok, rows} -> Completion.next_message(user, conversation, rows)
        {:error, _reason} = error -> error
      end
    else
      {:ok, ""}
    end
  end

  # The last `@suggestion_rows` rows of what the user and the assistant
  # said, oldest first, after the newest Clear context: what came before it
  # the agent no longer knows, and the user has moved on from it.
  defp last_rows(conversation_id) do
    Message
    |> Ash.Query.filter(
      conversation_id == ^conversation_id and kind in [:user, :assistant, :context_cleared]
    )
    |> Ash.Query.sort(seq: :desc)
    |> Ash.Query.limit(@suggestion_rows)
    |> Ash.read(actor: SystemActor.new())
    |> case do
      {:ok, rows} ->
        {:ok, rows |> Enum.take_while(&(&1.kind != :context_cleared)) |> Enum.reverse()}

      {:error, error} ->
        Logger.error(
          "Assistant conversation #{conversation_id}: rows for a suggestion not read: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # Clear context and a tenant switch: the suggestion was written for what
  # came before, and one still on its way is dropped when it comes.
  defp drop_suggestion(%{suggestion: nil, suggest_for: nil} = state), do: state

  defp drop_suggestion(state) do
    broadcast(state, {:suggestion, nil})
    %{state | suggestion: nil, suggest_for: nil}
  end

  defp suggestion_text(%{suggestion: {_turn_id, text}}), do: text
  defp suggestion_text(_state), do: nil

  # A turn that is stopped or fails mid-answer never gets the agent's
  # authoritative message line; what it streamed so far stays (FR-010).
  defp keep_streamed_text(state, turn) do
    case turn.streamed |> IO.iodata_to_binary() |> String.trim() do
      "" ->
        :ok

      text ->
        row = append(state, %{turn_id: turn.id, kind: :assistant, text: text})
        broadcast(state, {:message, turn.id, row})
    end
  end

  defp result_outcome(%{stopped?: true}), do: :stopped

  defp result_outcome(%{result: %{subtype: subtype}}) do
    case subtype do
      "success" -> :success
      "error_max_turns" -> :error_max_turns
      _ -> :error_during_execution
    end
  end

  defp result_text(%{stopped?: true}), do: "Stopped."
  defp result_text(%{result: %{errors: [_ | _] = errors}}), do: Enum.join(errors, "\n")
  defp result_text(_info), do: nil

  defp error_text({:permission_mode, mode}),
    do:
      "The agent started in permission mode #{inspect(mode)}, not the one this conversation picked, so the turn was stopped."

  defp error_text({:mcp_failed, _server, status}),
    do: "The agent could not reach the proxy's tools (#{status}), so the turn was stopped."

  defp error_text({:no_result, status, ""}),
    do: "The agent stopped without an answer (exit #{status})."

  defp error_text({:no_result, status, tail}),
    do: "The agent stopped without an answer (exit #{status}):\n" <> tail

  defp error_text({:history_not_written, reason}),
    do:
      "The conversation's history could not be written (#{inspect(reason)}), so the turn was stopped."

  defp error_text({:api_failed, message}), do: "The model API failed: #{message}"

  defp error_text({:backend_unusable, backend, problem}),
    do:
      "This conversation runs on #{Backends.label(backend)}, which cannot run now (#{backend_problem(problem)}). Start a new conversation, or ask an administrator."

  defp error_text(:ceiling),
    do:
      "The assistant was stopped: it wrote nothing for 30 minutes, or ran past the 4-hour limit of one answer."

  defp error_text({:spawn_failed, reason}),
    do: "The agent could not be started: #{inspect(reason)}"

  defp error_text(reason), do: "The turn failed: #{inspect(reason)}"

  defp spawn_failure({:backend_unusable, _backend, _problem} = reason), do: reason
  defp spawn_failure(reason), do: {:spawn_failed, reason}

  defp backend_problem(:disabled), do: "switched off"
  defp backend_problem(:not_found), do: "the CLI was not found"
  defp backend_problem(:no_key), do: "no API key"
  defp backend_problem(:no_model), do: "no model set"
  defp backend_problem(:not_shared), do: "the installation does not share it with tenants"
  defp backend_problem(:not_offered), do: "not offered in that tenant"
  defp backend_problem(:not_allowed), do: "this tenant does not let you use the assistant"
  defp backend_problem({:base_url, _reason}), do: "its address is refused"

  # --- Permission cards ----------------------------------------------------

  # `every_time?` is for a call no session grant covers
  # (`RequestWork.always_asks?/3`): the card then offers none.
  defp open_card(state, request, {title, target, change}, from, every_time? \\ false) do
    req_id = Ecto.UUID.generate()
    timeout = Permissions.timeout_ms()
    expires_at = DateTime.add(DateTime.utc_now(), timeout, :millisecond)

    row =
      append(state, %{
        turn_id: state.turn && state.turn.id,
        kind: :permission,
        tool_name: request.tool_name,
        tool_use_id: request[:tool_use_id],
        input_summary: truncate(row_summary(request, title, target)),
        outcome: :pending
      })

    card = %{
      req_id: req_id,
      tool: request.tool_name,
      title: title,
      target: target,
      change: change,
      expires_at: expires_at,
      every_time?: every_time?,
      message_id: row && row.id,
      questions: card_questions(request.tool_name, request.input)
    }

    timer = Process.send_after(self(), {:permission_timeout, req_id}, timeout)
    grant = PermissionCard.grant(request.tool_name, target, {request.input, change})
    pending = %{req_id: req_id, from: from, timer: timer, row: row, card: card, grant: grant}

    Logger.info(
      "Assistant conversation #{state.conversation.id}: permission asked for #{request.tool_name}"
    )

    broadcast(state, {:permission_requested, card})
    %{state | pending: pending}
  end

  # In a conversation on a request, a change that would go past its draft is
  # refused before anyone is asked to allow it, and one that says the person
  # asked for the pipeline itself is always asked about (`RequestWork`).
  defp ask_by_request(%{tool_name: @proxy_tool_prefix <> name} = request, from, state) do
    args = call_arguments(request.input)

    case RequestWork.of_conversation(state.conversation.id) do
      {:ok, work} ->
        cond do
          message = refused_by_request(work, name, args, state) ->
            Logger.warning(
              "Assistant conversation #{state.conversation.id}: #{name} refused: #{message}"
            )

            {:reply, {:ok, {:refused, message}}, state}

          not RequestWork.always_asks?(work, name, args) ->
            if Enum.any?(ToolScope.asks_by_argument(), &(Atom.to_string(&1) == name)),
              do: {:reply, {:ok, :allowed}, state},
              else: ask_grant_or_card(request, from, state)

          state.pending != nil ->
            {:reply, {:error, :pending}, state}

          true ->
            details = card_details(state, request.tool_name, request.input)
            state = open_card(state, request, details, from, true)
            {:noreply, put_in(state.pending[:asked_call], {name, args})}
        end

      # Logged by `of_conversation/1`.
      {:error, message} ->
        {:reply, {:ok, {:refused, message}}, state}
    end
  end

  defp ask_by_request(request, from, state), do: ask_grant_or_card(request, from, state)

  defp refused_by_request(work, name, args, %{user: user, conversation: %{tenant_id: tenant_id}}) do
    RequestWork.refusal(work, name, args) ||
      RequestWork.persons_step(name, args, user, tenant_id) ||
      RequestWork.unplanned(name, args, user, tenant_id) ||
      RequestWork.untested(name, args, user, tenant_id) ||
      MigrationCard.refusal(tenant_id, name, args)
  end

  # A JSON text was decoded when the question came (`PermissionCard.call_input/2`).
  defp call_arguments(%{"input" => %{} = args}), do: args
  defp call_arguments(_input), do: %{}

  # A question waits for the user's answer: nothing grants it.
  defp permission_asked(%{tool_name: @ask_user_question} = request, from, state) do
    if state.pending do
      {:reply, {:error, :pending}, state}
    else
      details = card_details(state, request.tool_name, request.input)
      {:noreply, open_card(state, request, details, from)}
    end
  end

  # Allowed for this session, then the user's auto-approval settings
  # (`AutoApprove`), come first: the agent's parallel calls arrive while a
  # card is open, and a granted one needs no card of its own.
  defp permission_asked(request, from, state) do
    if other_server_tool?(request.tool_name) and state.user.is_super_admin != true do
      # Another MCP server's tool is the proxy's OS account's, with that
      # account's credentials: a user who is not a super admin gets no card
      # to approve it with. Their turns load no such server (`Agent.Claude`,
      # `--strict-mcp-config`); this refuses one that arrives all the same.
      Logger.warning(
        "Assistant conversation #{state.conversation.id}: #{request.tool_name} denied " <>
          "without a card, only a super admin may use the host account's other MCP servers"
      )

      {:reply, {:ok, :denied}, state}
    else
      ask_by_request(request, from, state)
    end
  end

  defp keep_allowed(%{pending: %{asked_call: call}} = state),
    do: %{state | allowed_calls: [call | state.allowed_calls]}

  defp keep_allowed(state), do: state

  defp ask_grant_or_card(request, from, state) do
    {title, target, change} = details = card_details(state, request.tool_name, request.input)
    grant = PermissionCard.grant(request.tool_name, target, {request.input, change})

    if MapSet.member?(state.session_grants, grant) do
      record_allowed(state, request, title, target, "allowed for this session")
      {:reply, {:ok, :allowed}, state}
    else
      settings_or_card(state, request, details, from)
    end
  end

  defp other_server_tool?("mcp__" <> _ = tool),
    do: not String.starts_with?(tool, @proxy_tool_prefix)

  defp other_server_tool?(_tool), do: false

  # What Allow in this session covers (`PermissionCard.grant/3`): a proxy
  # tool whole, as each call names another pipeline or setting, except one
  # that sends a request or changes trust, access or routing, which is
  # allowed for the same call only; a command or a file only as it stands,
  # since allowing one command must not allow every command. Held by this
  # process only, so a grant ends with the server, and a tenant switch drops
  # it (`do_switch_tenant/2`).

  defp grant_session(%{pending: %{grant: grant}} = state),
    do: %{state | session_grants: MapSet.put(state.session_grants, grant)}

  # The user's settings are read only when no session grant matched: the
  # read costs a user row and the tenant's cached config.
  defp settings_or_card(state, request, {title, target, _change} = details, from) do
    case AutoApprove.allowed?(
           request.tool_name,
           state.conversation.user_id,
           state.conversation.tenant_id
         ) do
      {:ok, group} ->
        reason = "allowed by your settings (#{AutoApprove.label(group)})"
        record_allowed(state, request, title, target, reason)
        {:reply, {:ok, :allowed}, state}

      :card when state.pending != nil ->
        {:reply, {:error, :pending}, state}

      :card ->
        {:noreply, open_card(state, request, details, from)}
    end
  end

  # No card, but the transcript still says what ran and why.
  defp record_allowed(state, request, title, target, reason) do
    turn_id = state.turn && state.turn.id

    row =
      append(state, %{
        turn_id: turn_id,
        kind: :permission,
        tool_name: request.tool_name,
        tool_use_id: request[:tool_use_id],
        input_summary: truncate(row_summary(request, title, target)),
        outcome: :allowed,
        result_preview: reason
      })

    Logger.info("Assistant conversation #{state.conversation.id}: #{request.tool_name} #{reason}")

    broadcast(state, {:message, turn_id, row})
  end

  defp resolve_permission(%{pending: pending} = state, outcome, note, reply \\ nil) do
    Process.cancel_timer(pending.timer)
    GenServer.reply(pending.from, {:ok, reply || outcome})

    row =
      case pending.row &&
             Message.resolve_permission(pending.row, %{outcome: outcome, result_preview: note},
               actor: SystemActor.new()
             ) do
        {:ok, row} ->
          row

        {:error, error} ->
          Logger.error(
            "Assistant conversation #{state.conversation.id}: permission outcome not stored: #{inspect(error)}"
          )

          pending.row

        nil ->
          nil
      end

    broadcast(state, {:permission_resolved, pending.req_id, outcome, row})
    %{state | pending: nil}
  end

  # What the card shows: a title saying what the tool would do, the target
  # (a path, a command, a URL, the arguments) and, for an edit, the change
  # (contracts/mcp-tools.md).

  # Saving a draft: which draft, by name, rather than its opaque token. A
  # token of another tenant (the agent writes the arguments) is not read.
  defp card_details(state, @proxy_tool_prefix <> "commit_editing_session", %{"input" => args})
       when is_map(args) do
    title =
      with {:ok, {tenant_id, kind, document_id}} <- ParticipantToken.document(args["token"]),
           true <- tenant_id == state.conversation.tenant_id do
        PipelineSaveCard.itself(args) <>
          "Save the unsaved edits of " <> draft_label(state, tenant_id, kind, document_id)
      else
        _ -> "Save unsaved edits"
      end

    target = if args["close"] == true, do: "and leave the open editor", else: nil
    {title, target, draft_changes(state, args["token"])}
  end

  # A pipeline's text: the pipeline by name and the lines the save changes.
  defp card_details(state, @proxy_tool_prefix <> "save_pipeline_text", %{"input" => args})
       when is_map(args),
       do: PipelineSaveCard.details(state.conversation.tenant_id, args)

  defp card_details(state, @proxy_tool_prefix <> "discard_pipeline_draft", %{"input" => args})
       when is_map(args),
       do: PipelineSaveCard.discard_details(state.conversation.tenant_id, args)

  # Ids of differences, or an environment's name: the card says what they are.
  defp card_details(state, @proxy_tool_prefix <> tool = name, %{"input" => args} = input)
       when tool in [
              "compare_migration",
              "decide_migration_differences",
              "switch_migration",
              "update_migration"
            ] and is_map(args) do
    with nil <- MigrationCard.details(state.conversation.tenant_id, tool, args) do
      {target, change} = input |> PermissionCard.shown_arguments() |> PermissionCard.arguments()
      {proxy_title(name), target, change}
    end
  end

  # The card says how much is sent and what answers; the call only which one.
  defp card_details(state, @proxy_tool_prefix <> "start_simulation" = name, %{"input" => args})
       when is_map(args) do
    with nil <- SimulationCard.details(state.conversation.tenant_id, args) do
      {target, change} = PermissionCard.arguments(args)
      {proxy_title(name), target, change}
    end
  end

  # Playing a step sends a real request, and the call names only ids: the
  # card shows the step as the pipeline has it saved, which is what is sent.
  defp card_details(state, @proxy_tool_prefix <> "run_pipeline_step" = tool, %{"input" => args})
       when is_map(args) do
    {target, change} = PermissionCard.arguments(args)

    {proxy_title(tool), target,
     PermissionCard.played_step(state.conversation.tenant_id, args) || change}
  end

  # A proxy tool (a delete, a settings update): its own arguments, under
  # "input" and beside it, as "key: value" pairs, every one of them, and the
  # whole input below when a value is too long for its line
  # (`PermissionCard.arguments/1`). A draft's token says nothing to the user
  # and is left out.
  defp card_details(state, "mcp__" <> _ = tool, input) when is_map(input) do
    # The title says what the tool will do, so it reads what the tool reads.
    args = call_arguments(input)

    {target, change} =
      input
      |> PermissionCard.shown_arguments()
      |> Map.delete("token")
      |> PermissionCard.arguments()

    title =
      PipelineSaveCard.itself(args) <> proxy_title(tool) <> pipeline_named(state, tool, args)

    {title, target, change}
  end

  defp card_details(_state, @ask_user_question, input) do
    title =
      case card_questions(@ask_user_question, input) do
        [_one] -> "Answer a question"
        [_ | _] = questions -> "Answer #{length(questions)} questions"
        _none -> "Answer a question"
      end

    {title, nil, nil}
  end

  # A command is what Bash runs, whatever else its input carries.
  defp card_details(_state, tool, input) when is_map(input),
    do: {builtin_title(tool), builtin_target(tool, input), builtin_change(tool, input)}

  defp card_details(_state, tool, _input), do: {builtin_title(tool), nil, nil}

  defp builtin_target("Bash", %{"command" => command}) when is_binary(command), do: command

  defp builtin_target(_tool, input),
    do:
      input["file_path"] || input["notebook_path"] || input["command"] || input["url"] ||
        input["path"]

  defp builtin_change("Edit", input), do: %{old: input["old_string"], new: input["new_string"]}
  defp builtin_change("MultiEdit", input), do: %{edits: input["edits"]}
  defp builtin_change("Write", input), do: %{content: input["content"]}
  defp builtin_change("ExitPlanMode", input), do: %{content: input["plan"]}
  defp builtin_change(_tool, _input), do: nil

  # The questions an AskUserQuestion call asks, as the card shows them:
  # each with its header, whether several options may be picked, and its
  # options. Anything not shaped so is left out (the agent writes it).
  defp card_questions(@ask_user_question, %{"questions" => questions}) when is_list(questions) do
    for %{"question" => question} = item <- questions, is_binary(question) do
      options = if is_list(item["options"]), do: item["options"], else: []

      %{
        question: question,
        header: string_or_nil(item["header"]),
        multi_select?: item["multiSelect"] == true,
        options:
          for %{"label" => label} = option <- options, is_binary(label) do
            %{label: label, description: string_or_nil(option["description"])}
          end
      }
    end
  end

  defp card_questions(_tool, _input), do: nil

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_value), do: nil

  defp answers_summary(answers) do
    Enum.map_join(answers, "; ", fn {question, answer} -> "#{question} #{answer}" end)
  end

  # Which pipeline a delete is about: its id alone says nothing to the user.
  defp pipeline_named(
         state,
         @proxy_tool_prefix <> "delete_pipeline",
         %{"pipeline_id" => id}
       )
       when is_binary(id) do
    case document_name(state, state.conversation.tenant_id, :pipeline, id) do
      nil -> ""
      name -> " " <> name
    end
  end

  defp pipeline_named(_state, _tool, _args), do: ""

  # The transcript row of a card: a save, a pipeline's text or its delete says which;
  # anything else shows its target, or its arguments without one.
  defp row_summary(%{tool_name: tool}, title, target)
       when tool in [
              @proxy_tool_prefix <> "commit_editing_session",
              @proxy_tool_prefix <> "compare_migration",
              @proxy_tool_prefix <> "decide_migration_differences",
              @proxy_tool_prefix <> "delete_pipeline",
              @proxy_tool_prefix <> "discard_pipeline_draft",
              @proxy_tool_prefix <> "save_pipeline_text",
              @proxy_tool_prefix <> "start_simulation",
              @proxy_tool_prefix <> "switch_migration",
              @proxy_tool_prefix <> "update_migration"
            ],
       do: Enum.join(Enum.reject([title, target], &is_nil/1), " ")

  defp row_summary(_request, _title, target) when is_binary(target), do: target
  defp row_summary(request, _title, _target), do: summary(request.input)

  # What the draft a token names changes against the saved document; a
  # token of another tenant is not read.
  defp draft_changes(state, token) do
    with {:ok, {tenant_id, _kind, _document_id} = key} <- ParticipantToken.document(token),
         true <- tenant_id == state.conversation.tenant_id do
      PermissionCard.draft_changes(key)
    else
      _ -> nil
    end
  end

  defp draft_label(state, tenant_id, kind, document_id) do
    noun = if kind == :test, do: "test", else: "pipeline"

    case document_name(state, tenant_id, kind, document_id) do
      nil -> "the new " <> noun
      name -> noun <> " " <> name
    end
  end

  # "mcp__alternera__delete_pipeline" -> "Delete pipeline"
  defp proxy_title(@proxy_tool_prefix <> name),
    do: name |> String.replace("_", " ") |> String.capitalize()

  defp proxy_title(tool), do: "Use " <> tool

  defp builtin_title("mcp__" <> _ = tool), do: proxy_title(tool)
  defp builtin_title("Bash"), do: "Run a command"
  defp builtin_title("Edit"), do: "Edit a file"
  defp builtin_title("MultiEdit"), do: "Edit a file"
  defp builtin_title("Write"), do: "Write a file"
  defp builtin_title("NotebookEdit"), do: "Edit a notebook"
  defp builtin_title("WebFetch"), do: "Fetch a web page"
  defp builtin_title("ExitPlanMode"), do: "Carry out this plan"
  defp builtin_title(tool) when is_binary(tool), do: "Use " <> tool
  defp builtin_title(_tool), do: "Use a tool"

  # --- Conversation rows and records ---------------------------------------

  defp append(state, attrs) do
    case Message.append(Map.put(attrs, :conversation_id, state.conversation.id),
           actor: SystemActor.new()
         ) do
      {:ok, row} ->
        row

      {:error, error} ->
        Logger.error(
          "Assistant conversation #{state.conversation.id}: message not stored: #{inspect(error)}"
        )

        nil
    end
  end

  # The user may change while the server runs (their backend choice, a
  # super admin flag, a role); each turn reads them afresh.
  defp reload_user(state) do
    case Ash.get(User, state.user.id, actor: SystemActor.new()) do
      {:ok, user} -> {:ok, %{state | user: user}}
      {:error, error} -> {:error, {:user, error}}
    end
  end

  defp ensure_key(%{key: nil} = state), do: mint_key(state)

  defp ensure_key(%{key: key} = state) do
    half = div(ConversationKey.lifetime_seconds(), 2)

    if DateTime.diff(key.expires_at, DateTime.utc_now()) < half do
      case ConversationKey.renew(key) do
        {:ok, key} -> {:ok, %{state | key: key}}
        {:error, _error} -> mint_key(state)
      end
    else
      {:ok, state}
    end
  end

  defp mint_key(state) do
    case ConversationKey.mint(state.conversation, state.user) do
      {:ok, key, plaintext} -> {:ok, %{state | key: key, plaintext: plaintext}}
      {:error, reason} -> {:error, {:key, reason}}
    end
  end

  defp ensure_title(%{conversation: %{title: nil} = conversation} = state, text) do
    case Conversation.set_title(conversation, %{title: String.slice(text, 0, @title_length)},
           actor: SystemActor.new()
         ) do
      {:ok, conversation} ->
        broadcast(state, {:conversation_changed, conversation})
        {:ok, %{state | conversation: conversation}}

      {:error, error} ->
        Logger.error(
          "Assistant conversation #{conversation.id}: title not set: #{inspect(error)}"
        )

        {:ok, state}
    end
  end

  defp ensure_title(state, _text), do: {:ok, state}

  # A message of attachments alone is titled by their names.
  defp title_text("", [_ | _] = attachments), do: Enum.map_join(attachments, ", ", & &1.name)
  defp title_text(text, _attachments), do: text

  # The model the turn runs with must read each image and PDF: the
  # backend's setting, per model (`Backends.attachment_kinds/3`).
  defp attachments_read(_state, []), do: :ok

  defp attachments_read(state, attachments) do
    %{backend: backend, model: model} = state.conversation
    kinds = Backends.attachment_kinds(backend, model, settings_source(state))

    case Attachments.check(attachments, kinds) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Assistant conversation #{state.conversation.id}: attachments refused: #{inspect(reason)}"
        )

        {:error, {:attachments, reason}}
    end
  end

  defp touch(conversation) do
    case Conversation.touch(conversation, actor: SystemActor.new()) do
      {:ok, conversation} ->
        {:ok, conversation}

      {:error, error} ->
        Logger.error("Assistant conversation #{conversation.id}: not touched: #{inspect(error)}")
        {:ok, conversation}
    end
  end

  defp count_turn(state) do
    case Conversation.count_turn(state.conversation, actor: SystemActor.new()) do
      {:ok, conversation} ->
        %{state | conversation: conversation}

      {:error, error} ->
        Logger.error(
          "Assistant conversation #{state.conversation.id}: turn not counted: #{inspect(error)}"
        )

        state
    end
  end

  defp set_session(state, session_id) do
    case Conversation.set_agent_session(state.conversation, %{agent_session_id: session_id},
           actor: SystemActor.new()
         ) do
      {:ok, conversation} ->
        %{state | conversation: conversation}

      {:error, error} ->
        Logger.error(
          "Assistant conversation #{state.conversation.id}: agent session not stored: #{inspect(error)}"
        )

        state
    end
  end

  # What the agent remembers goes: the API backend's history files and the
  # agent session, so the next turn starts a fresh one. `why` names the
  # occasion in a log line.
  defp drop_context(state, why) do
    case File.rm_rf(Paths.history_dir(state.conversation.id)) do
      {:ok, _removed} ->
        :ok

      {:error, reason, path} ->
        Logger.error(
          "Assistant conversation #{state.conversation.id}: history #{path} not removed on #{why}: #{inspect(reason)}"
        )
    end

    state |> forget_specs() |> set_session(nil)
  end

  defp do_switch_tenant(state, tenant_id) do
    with :ok <- may_work_in(state, tenant_id),
         {:ok, tenant} <- Ash.get(Tenant, tenant_id, actor: SystemActor.new()),
         :ok <- ConversationKey.revoke(state.conversation.id),
         {:ok, conversation} <-
           Conversation.switch_tenant(state.conversation, %{tenant_id: tenant_id},
             actor: SystemActor.new()
           ),
         state = %{state | conversation: conversation, key: nil, plaintext: nil, proposals: %{}},
         {:ok, state} <- mint_key(state) do
      # A tenant switch is a context boundary: what the agent read in the
      # old tenant (tool results, recorded traffic, attachments) must not
      # reach the new tenant's backend, model server, recording, system
      # prompt or tools. So the agent's memory goes, as on Clear context,
      # and the transcript says so.
      state =
        %{state | session_grants: MapSet.new(), allowed_calls: []}
        |> leave_joined()
        |> drop_context("tenant switch")

      cleared = append(state, %{kind: :context_cleared})
      broadcast(state, {:message, nil, cleared})
      row = append(state, %{kind: :system, text: "Now working in tenant #{tenant.name}."})
      broadcast(state, {:message, nil, row})
      broadcast(state, {:conversation_changed, conversation})
      {:ok, state}
    else
      {:error, reason} ->
        Logger.error(
          "Assistant conversation #{state.conversation.id}: tenant switch to #{tenant_id} failed: #{inspect(reason)}"
        )

        {:error, reason, state}
    end
  end

  # A conversation moves only to a tenant that lets its user use the
  # assistant and offers them the backend it runs on.
  defp may_work_in(state, tenant_id) do
    cond do
      not Access.may_use?(state.user, tenant_id) ->
        {:error, :not_allowed}

      state.conversation.backend not in Access.usable(state.user, tenant_id) ->
        {:error, {:backend_unusable, state.conversation.backend, :not_offered}}

      true ->
        :ok
    end
  end

  # --- Drafts the agent joined ---------------------------------------------

  @join_tool "mcp__alternera__join_editing_session"
  @leave_tool "mcp__alternera__leave_editing_session"

  # Which draft a join or a leave is about, kept until its result says
  # whether it succeeded. The proxy's tools take their arguments under
  # "input", as `summary/1` reads them too. A join's token comes in its
  # result, so the call is only marked here.
  defp remember_draft_call(state, %{name: @join_tool, id: id}),
    do: put_in(state.turn.draft_calls[id], :join)

  defp remember_draft_call(state, %{name: @leave_tool, input: input, id: id}) do
    case input do
      %{"input" => %{"token" => token}} -> put_in(state.turn.draft_calls[id], {:left, token})
      _no_token -> state
    end
  end

  defp remember_draft_call(state, _use), do: state

  defp note_draft(state, %{is_error: true}), do: state

  defp note_draft(state, %{tool_use_id: id} = result) do
    case Map.get(state.turn.draft_calls, id) do
      :join -> note_join(state, result)
      {:left, token} -> %{state | joined: MapSet.delete(state.joined, token)}
      nil -> state
    end
  end

  # The token of a successful join, from the tool's JSON result.
  defp note_join(state, %{content: content}) do
    case Jason.decode(content) do
      {:ok, %{"token" => token}} when is_binary(token) ->
        %{state | joined: MapSet.put(state.joined, token)}

      other ->
        Logger.warning(
          "Assistant conversation #{state.conversation.id}: a join result without a token: #{inspect(other, limit: 5)}"
        )

        state
    end
  end

  # Leaves the drafts the agent joined (`ParticipantToken.release/1`).
  defp leave_joined(%{joined: joined} = state) do
    if MapSet.size(joined) > 0 do
      Enum.each(joined, &ParticipantToken.release/1)

      Logger.info(
        "Assistant conversation #{state.conversation.id}: left #{MapSet.size(joined)} joined draft(s)"
      )
    end

    %{state | joined: MapSet.new()}
  end

  # The card shows "Opened" instead of its button once the proposal was
  # handed out. A row that cannot be updated is logged; the proposal is
  # still gone, and its link says so.
  defp mark_opened(state, %{message_id: message_id}) do
    with {:ok, row} <- Ash.get(Message, message_id, actor: SystemActor.new()),
         {:ok, row} <- Message.mark_opened(row, actor: SystemActor.new()) do
      broadcast(state, {:message_updated, row.turn_id, row})
    else
      {:error, error} ->
        Logger.error(
          "Assistant conversation #{state.conversation.id}: proposal row #{message_id} " <>
            "not marked opened: #{inspect(error)}"
        )
    end
  end

  # Oldest dropped beyond @max_proposals: an agent that proposes in a loop
  # cannot grow the process.
  defp put_proposal(state, proposal) do
    proposals = Map.put(state.proposals, proposal.id, proposal)

    proposals =
      if map_size(proposals) > @max_proposals do
        {oldest, _} = Enum.min_by(proposals, fn {_id, p} -> p.at end)
        Map.delete(proposals, oldest)
      else
        proposals
      end

    %{state | proposals: proposals}
  end

  # A draft of a document not saved yet ("new:<uuid>") has no name to read.
  defp document_name(_state, _tenant_id, _kind, "new:" <> _), do: nil

  defp document_name(state, tenant_id, kind, document_id) do
    case Ash.get(Kind.module(kind).resource(), document_id,
           tenant: tenant_id,
           actor: SystemActor.new()
         ) do
      {:ok, record} ->
        Map.get(record, :name)

      {:error, error} ->
        Logger.warning(
          "Assistant conversation #{state.conversation.id}: #{kind} #{document_id} not read for its name: #{inspect(error)}"
        )

        nil
    end
  end

  # --- Helpers -------------------------------------------------------------

  # Every page and Workbench of the conversation's user, in any browser
  # tab, hears that a turn changed something (`user_topic/1`).
  defp announce_write(state) do
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      user_topic(state.conversation.user_id),
      {:assistant_wrote, state.conversation.tenant_id}
    )
  end

  defp broadcast(state, event) do
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      topic(state.conversation.id),
      {:assistant, state.conversation.id, event}
    )
  end

  defp drop_sidebar(state, pid) do
    case Map.pop(state.sidebars, pid) do
      {nil, _sidebars} ->
        state

      {ref, sidebars} ->
        Process.demonitor(ref, [:flush])
        schedule_idle(%{state | sidebars: sidebars})
    end
  end

  defp schedule_idle(%{turn: nil, sidebars: sidebars, idle_timer: nil} = state)
       when map_size(sidebars) == 0,
       do: %{state | idle_timer: Process.send_after(self(), :idle, state.idle_ms)}

  defp schedule_idle(state), do: state

  defp cancel_idle(%{idle_timer: nil} = state), do: state

  defp cancel_idle(state) do
    Process.cancel_timer(state.idle_timer)
    %{state | idle_timer: nil}
  end

  # The proxy's tools take their arguments under "input" (AshAi's shape);
  # the summary describes those.
  defp summary(%{"input" => inner} = input) when map_size(input) == 1 and is_map(inner),
    do: if(inner == %{}, do: "", else: summary(inner))

  defp summary(input) when is_map(input) do
    case input["file_path"] || input["command"] || input["url"] || input["pattern"] do
      value when is_binary(value) -> value
      _ -> input |> Map.keys() |> Enum.take(6) |> Enum.join(", ")
    end
  end

  defp summary(_input), do: ""

  # The input the agent sent, indented, for the card's Input: a proxy
  # tool's arguments without the `{"input": …}` the agent wraps them in.
  # Nothing for a call without arguments.
  defp input_json(%{"input" => inner} = input) when map_size(input) == 1 and is_map(inner),
    do: input_json(inner)

  defp input_json(input) when is_map(input) and map_size(input) > 0 do
    case Jason.encode(input, pretty: true) do
      {:ok, json} ->
        json

      {:error, error} ->
        Logger.warning("Assistant tool input not encoded: #{inspect(error)}")
        nil
    end
  end

  defp input_json(_input), do: nil

  # A JSON result is indented in full before the preview is cut, so the card
  # shows it formatted even when it is longer than the preview. Key order is
  # kept, as the body viewer's Prettify keeps it (`AlterneraWeb.JsonFormatter`).
  defp pretty_json(content) when is_binary(content) do
    with true <- String.starts_with?(String.trim_leading(content), ["{", "["]),
         {:ok, decoded} <- Jason.decode(content, objects: :ordered_objects),
         {:ok, pretty} <- Jason.encode(decoded, pretty: true) do
      pretty
    else
      _ -> content
    end
  end

  defp pretty_json(content), do: content

  defp truncate(nil), do: nil

  # The card's preview: at most @preview_chars characters (the attribute's
  # max_length), the full size goes beside it.
  defp truncate(text) when is_binary(text) do
    if String.length(text) <= @preview_chars,
      do: text,
      else: String.slice(text, 0, @preview_chars - 1) <> "…"
  end
end
