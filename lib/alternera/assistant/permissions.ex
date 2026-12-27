defmodule Alternera.Assistant.Permissions do
  @moduledoc """
  The permission cards of the assistant sidebar (spec 057, C5).

  `ask/2` is called from the MCP request process of the agent's
  `assistant_permission` call (`Alternera.Mcp.AssistantTools`) and
  blocks until the conversation's user answers the card, or the card
  times out after `timeout_ms/0` (600 s). The pending request lives in
  the conversation's `Alternera.Assistant.ConversationServer`, which
  shows the card, records it as a `:permission` message and replies to the
  blocked call. `answer/4` is the sidebar's click.

  The agent's own limit on the call sits above ours: `Agent.Claude` sets
  the MCP server entry's `"timeout"` to 660 s, so the card always times
  out first and the agent reads a deny, never a transport error.
  """

  require Logger

  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer

  @default_timeout_ms 600_000

  @type request :: %{
          tool_name: String.t(),
          input: map(),
          tool_use_id: String.t() | nil,
          user_id: String.t()
        }

  @typedoc """
  The user's answer: `:allow_session` also allows a proxy tool, or the same
  command or file of any other tool, without a card for the rest of the
  session (the conversation's server, until it stops or the conversation
  changes tenant).
  """
  @type decision :: :allow | :allow_session | :deny | {:answers, %{String.t() => String.t()}}

  @doc "How long a card waits for an answer, in milliseconds."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms,
    do: Alternera.ScopedEnv.get(:assistant_permission_timeout_ms, @default_timeout_ms)

  @doc "The card's waiting time in whole minutes, for messages."
  @spec timeout_minutes() :: pos_integer()
  def timeout_minutes, do: max(div(timeout_ms(), 60_000), 1)

  @doc """
  Shows a card in the conversation's sidebar and waits for the answer:
  `{:ok, :allowed | :denied | :timed_out}`, `{:error, :pending}` when
  another card is open, `{:error, :not_running}` when the conversation has
  no server (it crashed or stopped mid-turn). `{:ok, {:refused, text}}`: no
  card was shown, for a change that goes in a request's draft
  (`Assistant.RequestWork`); the text says which call does it.
  """
  @spec ask(String.t(), request()) ::
          {:ok, :allowed | {:answered, map()} | :denied | :timed_out | {:refused, String.t()}}
          | {:error, term()}
  def ask(conversation_id, request) do
    case Conversations.lookup(conversation_id) do
      nil ->
        {:error, :not_running}

      pid ->
        try do
          ConversationServer.ask_permission(pid, request, timeout_ms() + 5_000)
        catch
          :exit, reason ->
            Logger.error(
              "Assistant permission for conversation #{conversation_id} lost its server: #{inspect(reason)}"
            )

            {:error, {:server_exit, reason}}
        end
    end
  end

  @doc """
  The user's answer to the open card `req_id`. Only the conversation's own
  user may answer; anyone else gets `{:error, :not_owner}`. A question card
  (`AskUserQuestion`) is answered with `{:answers, %{question => answer}}`.
  """
  @spec answer(String.t(), String.t(), decision(), %{id: String.t()}) ::
          :ok | {:error, term()}
  def answer(conversation_id, req_id, {:answers, answers} = decision, user)
      when is_map(answers),
      do: do_answer(conversation_id, req_id, decision, user)

  def answer(conversation_id, req_id, decision, user)
      when decision in [:allow, :allow_session, :deny],
      do: do_answer(conversation_id, req_id, decision, user)

  @doc """
  Uses up the user's Allow of a call `RequestWork.always_asks?/3` names: true
  once for each card allowed, for that tool with those very arguments, in the
  turn it was asked in.
  """
  @spec take(String.t(), String.t(), map()) :: boolean()
  def take(conversation_id, tool, args) do
    case Conversations.lookup(conversation_id) do
      nil -> false
      pid -> ConversationServer.take_allowed(pid, tool, args)
    end
  catch
    :exit, reason ->
      Logger.error(
        "Assistant conversation #{conversation_id}: what the user allowed not read: #{inspect(reason)}"
      )

      false
  end

  defp do_answer(conversation_id, req_id, decision, user) do
    result =
      case Conversations.lookup(conversation_id) do
        nil -> {:error, :not_running}
        pid -> ConversationServer.answer_permission(pid, req_id, decision, user.id)
      end

    case result do
      :ok ->
        :ok

      {:error, reason} = error ->
        Logger.warning(
          "Assistant permission #{req_id} of conversation #{conversation_id} not answered: #{inspect(reason)}"
        )

        error
    end
  end
end
