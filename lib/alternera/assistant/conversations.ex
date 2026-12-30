defmodule Alternera.Assistant.Conversations do
  @moduledoc """
  The assistant's conversations (spec 057): starting, listing and
  deleting them, finding or starting a conversation's server, and the
  retention sweep.

  A conversation's server (`Alternera.Assistant.ConversationServer`)
  runs while the sidebar shows it or a turn runs, registered by the
  conversation id; `open/2` is lookup-or-start, as `Editing.Sessions.open/2`.
  """

  require Logger

  alias Alternera.Assistant.Access
  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.ConversationKey
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.ConversationSupervisor
  alias Alternera.Assistant.Paths
  alias Alternera.SystemActor

  @registry Alternera.Assistant.ConversationRegistry

  @doc "The running server of a conversation, or nil."
  @spec lookup(String.t()) :: pid() | nil
  def lookup(conversation_id) do
    case Registry.lookup(@registry, conversation_id) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  @doc """
  Notes the request whose page the running turn was sent from, nil for any
  other page. Only the conversation's own server may: the note is its
  registry entry's value.
  """
  @spec put_page(String.t(), String.t() | nil) :: :ok
  def put_page(conversation_id, intake_id) do
    # `:error` for a process the conversation is not registered to (a
    # server a test starts by itself): it has no page then.
    _ = Registry.update_value(@registry, conversation_id, fn _page -> intake_id end)
    :ok
  end

  @doc "The request `put_page/2` noted, nil for none or when no server runs."
  @spec page(String.t()) :: String.t() | nil
  def page(conversation_id) do
    case Registry.lookup(@registry, conversation_id) do
      [{_pid, intake_id}] -> intake_id
      [] -> nil
    end
  end

  @doc """
  Starts a conversation for `user` working in `tenant_id`, on the backend
  `Assistant.Access.for_user/2` picks (kept for the conversation's life).
  Refused unless the tenant lets the user use the assistant and a backend
  is offered to them there (`Assistant.Access`). `opts[:intake_id]`, the
  intake the user started it on, is kept when the user may read that
  intake in `tenant_id` (`intake_id/3`).
  """
  @spec start(struct(), String.t(), keyword()) :: {:ok, Conversation.t()} | {:error, term()}
  def start(user, tenant_id, opts \\ []) do
    attrs =
      case Access.for_user(user, tenant_id) do
        nil -> %{tenant_id: tenant_id}
        backend -> %{tenant_id: tenant_id, backend: backend}
      end

    attrs =
      case intake_id(user, tenant_id, opts[:intake_id]) do
        nil -> attrs
        intake_id -> Map.put(attrs, :intake_id, intake_id)
      end

    case Conversation.start(attrs, actor: user) do
      {:ok, conversation} ->
        {:ok, conversation}

      {:error, error} = result ->
        Logger.warning(
          "Assistant conversation for user #{user.id} not started: #{inspect(error)}"
        )

        result
    end
  end

  @doc """
  `conversation` with `intake_id` as the intake it works on, when it had
  none and the user may read that intake in the conversation's tenant;
  otherwise `conversation` as it was. A conversation keeps the first
  intake it was used on: what it created before belongs to that one.
  """
  @spec attach_intake(Conversation.t(), struct(), String.t() | nil) :: Conversation.t()
  def attach_intake(%Conversation{intake_id: nil} = conversation, user, intake_id)
      when is_binary(intake_id) do
    case intake_id(user, conversation.tenant_id, intake_id) do
      nil ->
        conversation

      intake_id ->
        case Conversation.attach_intake(conversation, %{intake_id: intake_id}, actor: user) do
          {:ok, conversation} ->
            conversation

          {:error, error} ->
            Logger.warning(
              "Assistant conversation #{conversation.id} not tied to intake #{intake_id}: " <>
                inspect(error)
            )

            conversation
        end
    end
  end

  def attach_intake(conversation, _user, _intake_id), do: conversation

  # The intake's id when `user` may read it in `tenant_id`, else nil: a
  # page context names it, and the browser sends that.
  defp intake_id(_user, _tenant_id, nil), do: nil

  defp intake_id(user, tenant_id, intake_id) when is_binary(tenant_id) do
    case Ash.get(Alternera.Intakes.Intake, intake_id, actor: user, tenant: tenant_id) do
      {:ok, intake} ->
        intake.id

      {:error, error} ->
        Logger.warning("Intake #{intake_id} not tied to a conversation: #{inspect(error)}")
        nil
    end
  end

  defp intake_id(_user, _tenant_id, _intake_id), do: nil

  @doc "The user's conversations, most recently used first."
  @spec list_mine(struct()) :: [Conversation.t()]
  def list_mine(user) do
    case Conversation.mine(actor: user) do
      {:ok, conversations} ->
        conversations

      {:error, error} ->
        Logger.error("Assistant conversations of user #{user.id} not read: #{inspect(error)}")
        []
    end
  end

  @doc "One of the user's conversations, or an error."
  @spec get(String.t(), struct()) :: {:ok, Conversation.t()} | {:error, term()}
  def get(conversation_id, user) do
    case Ash.get(Conversation, conversation_id, actor: user) do
      {:ok, conversation} ->
        {:ok, conversation}

      {:error, error} = result ->
        Logger.warning("Assistant conversation #{conversation_id} not read: #{inspect(error)}")
        result
    end
  end

  @doc """
  The conversation's server, started when it is not running. `opts` go to
  `ConversationServer.start_link/1` (tests pass timeouts and the agent).
  """
  @spec open(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def open(conversation_id, opts \\ []), do: open(conversation_id, opts, 5)

  # The registry forgets a stopped server a moment after it stopped: tried
  # again a few times, 10 ms apart (the Editing.Sessions pattern).
  defp open(conversation_id, opts, attempts) do
    result =
      case lookup(conversation_id) do
        nil -> start_server(conversation_id, opts)
        pid -> {:ok, pid}
      end

    case result do
      {:ok, pid} when attempts > 1 ->
        if Process.alive?(pid) do
          result
        else
          Process.sleep(10)
          open(conversation_id, opts, attempts - 1)
        end

      other ->
        other
    end
  end

  defp start_server(conversation_id, opts) do
    # The opener's `$callers` and settings-cache instance go with the server:
    # under the test sandbox they let it reach the opener's database
    # connection and settings, and the licensing and availability test
    # overrides (both read through `$callers`).
    inherited = [
      callers: [self() | Process.get(:"$callers", [])],
      pdict: Alternera.SettingsCache.instance_pdict_entries()
    ]

    spec =
      {ConversationServer,
       opts
       |> Keyword.merge(inherited)
       |> Keyword.merge(
         conversation_id: conversation_id,
         name: {:via, Registry, {@registry, conversation_id}}
       )}

    case DynamicSupervisor.start_child(ConversationSupervisor, spec) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        {:ok, pid}

      {:error, reason} = error ->
        Logger.error(
          "Assistant server for conversation #{conversation_id} failed to start: #{inspect(reason)}"
        )

        error
    end
  end

  @doc """
  Deletes one of the user's conversations: stops its server, revokes its
  key (so the auth cache forgets it at once), destroys it with its
  messages, and removes an API backend's history files (`remove_history/1`).
  """
  @spec delete(String.t(), struct()) :: :ok | {:error, term()}
  def delete(conversation_id, user) do
    with {:ok, conversation} <- get(conversation_id, user) do
      stop_server(conversation_id)

      with :ok <- ConversationKey.revoke(conversation_id),
           :ok <- Conversation.destroy(conversation, actor: user) do
        remove_history(conversation_id)
      else
        {:error, error} = result ->
          Logger.error("Assistant conversation #{conversation_id} not deleted: #{inspect(error)}")
          result
      end
    end
  end

  @doc """
  Removes every conversation last used before `cutoff`, with its key,
  messages and history files, stopping a running server first. Returns how many went.
  """
  @spec sweep_stale(DateTime.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def sweep_stale(cutoff) do
    case Conversation.stale(cutoff, actor: SystemActor.new()) do
      {:ok, conversations} ->
        removed =
          Enum.count(conversations, fn conversation ->
            stop_server(conversation.id)

            with :ok <- ConversationKey.revoke(conversation.id),
                 :ok <- Conversation.destroy(conversation, actor: SystemActor.new()),
                 :ok <- remove_history(conversation.id) do
              true
            else
              {:error, error} ->
                Logger.error(
                  "Assistant conversation #{conversation.id} not swept: #{inspect(error)}"
                )

                false
            end
          end)

        {:ok, removed}

      {:error, error} = result ->
        Logger.error("Assistant retention sweep could not list conversations: #{inspect(error)}")
        result
    end
  end

  @doc """
  The ids of `user_id`'s conversations. Read before the user is deleted:
  the database's cascade then removes the rows without
  `delete/2` (`forget/1`).
  """
  @spec ids_of_user(String.t()) :: [String.t()]
  def ids_of_user(user_id) do
    require Ash.Query

    Conversation |> Ash.Query.filter(user_id == ^user_id) |> ids("user #{user_id}")
  end

  @doc "`ids_of_user/1` for the conversations held in a tenant, read before it is deleted."
  @spec ids_of_tenant(String.t()) :: [String.t()]
  def ids_of_tenant(tenant_id) do
    require Ash.Query

    Conversation |> Ash.Query.filter(tenant_id == ^tenant_id) |> ids("tenant #{tenant_id}")
  end

  defp ids(query, whose) do
    query
    |> Ash.Query.select([:id])
    |> Ash.read(actor: SystemActor.new())
    |> case do
      {:ok, conversations} ->
        Enum.map(conversations, & &1.id)

      {:error, error} ->
        Logger.error("Assistant conversations of #{whose} not read: #{inspect(error)}")
        []
    end
  end

  @doc """
  What a database cascade leaves of conversations it deleted: stops each
  running server, which would otherwise finish its turn for a user who is
  gone, and removes its history files, which hold every tool result the
  conversation read.
  """
  @spec forget([String.t()]) :: :ok
  def forget(conversation_ids) do
    Enum.each(conversation_ids, fn conversation_id ->
      stop_server(conversation_id)
      remove_history(conversation_id)
    end)
  end

  # The messages an API backend kept for the conversation, tool results
  # included (`Paths.history_dir/1`), and what an agent program printed to
  # its stderr, which may quote them. A failure is logged; the conversation
  # is already gone.
  defp remove_history(conversation_id) do
    for path <- [Paths.history_dir(conversation_id), Paths.stderr_path(conversation_id)] do
      with {:error, reason, failed} <- File.rm_rf(path) do
        Logger.error(
          "Assistant conversation #{conversation_id}: #{failed} not removed: #{inspect(reason)}"
        )
      end
    end

    :ok
  end

  defp stop_server(conversation_id) do
    case lookup(conversation_id) do
      nil -> :ok
      pid -> DynamicSupervisor.terminate_child(ConversationSupervisor, pid)
    end
  end
end
