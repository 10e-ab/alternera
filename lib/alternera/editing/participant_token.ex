defmodule Alternera.Editing.ParticipantToken do
  @moduledoc """
  The token an agent's editing-session participant is known by: which draft it is
  on and which participant it is. `Mcp.EditingTools` hands one out on
  `join_editing_session`, and `Assistant.ConversationServer` keeps the ones its
  agent joined. `Assistant` sits below `Mcp`, so the token lives here, below both.
  """

  require Logger

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions

  @doc "The token of `participant_id` on a draft."
  @spec encode(String.t(), :pipeline | :test, String.t(), String.t()) :: String.t()
  def encode(tenant_id, kind, document_id, participant_id) do
    Base.url_encode64("#{tenant_id}|#{kind}|#{document_id}|#{participant_id}", padding: false)
  end

  @doc "What a token holds: the draft's `{tenant_id, kind, document_id}` and the participant."
  @spec decode(String.t()) ::
          {:ok, {String.t(), :pipeline | :test, String.t()}, String.t()} | :error
  def decode(token) do
    with {:ok, raw} <- Base.url_decode64(token, padding: false),
         [tenant_id, kind, document_id, "mcp:" <> _ = participant_id] <-
           String.split(raw, "|", parts: 4),
         {:ok, kind} <- kind(kind) do
      {:ok, {tenant_id, kind, document_id}, participant_id}
    else
      _ -> :error
    end
  end

  @doc """
  The draft a `join_editing_session` token names, `{tenant_id, kind,
  document_id}`, read without checking that its session or participant still
  exists. The assistant's sidebar uses it to say which draft its agent
  changed.
  """
  @spec document(term()) :: {:ok, {String.t(), :pipeline | :test, String.t()}} | :error
  def document(token) when is_binary(token) do
    case decode(token) do
      {:ok, key, _participant_id} -> {:ok, key}
      :error -> :error
    end
  end

  def document(_token), do: :error

  @doc """
  Leaves the session participant a `join_editing_session` token names, without
  the agent: the assistant's conversation server releases the drafts its
  agent joined when the conversation's context is cleared, a new one is
  started or the tenant switched, so the editor does not keep showing an
  agent that will never call again (until its lease runs out). A session
  that no longer runs, or a participant already gone, is nothing to leave.
  """
  @spec release(String.t()) :: :ok
  def release(token) do
    with {:ok, key, participant_id} <- decode(token),
         pid when is_pid(pid) <- Sessions.lookup(key) do
      Session.leave(pid, participant_id)
    else
      :error -> Logger.warning("[Editing] release of an unreadable token refused")
      nil -> :ok
    end

    :ok
  catch
    :exit, reason ->
      Logger.warning(
        "[Editing] release of an agent's draft participant failed: #{inspect(reason)}"
      )

      :ok
  end

  defp kind("pipeline"), do: {:ok, :pipeline}
  defp kind("test"), do: {:ok, :test}
  defp kind("api_definition"), do: {:ok, :api_definition}
  defp kind("request_draft"), do: {:ok, :request_draft}
  defp kind(_kind), do: :error
end
