defmodule Alternera.Assistant.Paths do
  @moduledoc """
  Where the assistant's coding agent works and what it writes (spec 057):

  * `scratch_dir/0` — the agent's working folder when the user set none:
    `<assistant_dir>/scratch`, empty. With no folder the agent has no file
    tools, so nothing is written there.
  * `stdin_path/1` — one turn's prompt line, `<assistant_dir>/turns/<turn_id>.json`,
    removed when the turn ends.
  * `stderr_path/1` — the agent's stderr, appended per conversation to
    `<log_dir>/assistant/<conversation_id>.stderr.log`; it goes with the
    conversation, like the history below.
  * `history_dir/1` — a conversation on an API backend
    (`Alternera.Assistant.Turn.Api`): its messages, one JSON file per
    agent session, `<assistant_dir>/history/<conversation_id>/<session_id>.json`.
    A CLI agent keeps its own; this is the API backend's equivalent, and it
    goes with the conversation (`Assistant.Conversations.delete/2` and
    `sweep_stale/1`).
  * `mcp_url/0` — the proxy's own MCP endpoint as the agent on the same
    machine reaches it: `http://127.0.0.1:<endpoint http port>/mcp`, or
    `config :alternera, :assistant_mcp_url` when set.

  `assistant_dir` is `storage_paths[:assistant_dir]` (`priv/assistant`,
  `ASSISTANT_DIR` at runtime); `log_dir` the logger's (`logs`, `LOG_DIR`).
  """

  alias Alternera.EndpointConfig

  @doc "The agent's working folder when the user set none."
  @spec scratch_dir() :: String.t()
  def scratch_dir, do: Path.expand(Path.join(assistant_dir(), "scratch"))

  @doc """
  The folder the coding agent's one-shot suggestion runs read their prompt
  from (`Agent.Claude.suggest/5`), one short-lived file per run.
  """
  @spec suggest_dir() :: String.t()
  def suggest_dir, do: Path.expand(Path.join(assistant_dir(), "suggest"))

  @doc "The file one turn's prompt line is read from."
  @spec stdin_path(String.t()) :: String.t()
  def stdin_path(turn_id),
    do: Path.expand(Path.join([assistant_dir(), "turns", turn_id <> ".json"]))

  @doc "The file a conversation's agent stderr is appended to."
  @spec stderr_path(String.t()) :: String.t()
  def stderr_path(conversation_id),
    do: Path.expand(Path.join([log_dir(), "assistant", conversation_id <> ".stderr.log"]))

  @doc "The folder a conversation's API-backend history files are kept in."
  @spec history_dir(String.t()) :: String.t()
  def history_dir(conversation_id),
    do: Path.expand(Path.join([assistant_dir(), "history", conversation_id]))

  @doc "The history file of one agent session of a conversation on an API backend."
  @spec history_path(String.t(), String.t()) :: String.t()
  def history_path(conversation_id, session_id),
    do: Path.join(history_dir(conversation_id), session_id <> ".json")

  @doc "The proxy's MCP endpoint as the local agent reaches it."
  @spec mcp_url() :: String.t()
  def mcp_url do
    case Alternera.ScopedEnv.get(:assistant_mcp_url) do
      url when is_binary(url) ->
        url

      _ ->
        case Keyword.get(EndpointConfig.http() || [], :port) do
          port when is_integer(port) -> "http://127.0.0.1:#{port}/mcp"
          _ -> EndpointConfig.url() <> "/mcp"
        end
    end
  end

  defp assistant_dir do
    (Alternera.ScopedEnv.get(:storage_paths) || [])[:assistant_dir] ||
      "priv/assistant"
  end

  defp log_dir do
    Keyword.get(Application.get_env(:alternera, :log_rotation, []), :log_dir, "logs")
  end
end
