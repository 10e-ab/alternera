defmodule Alternera.Mcp.SessionStore do
  # Sessions expire after 4 hours
  @ttl_hours 4
  @ttl_seconds @ttl_hours * 3_600

  # Refuse new sessions once the table reaches this size
  @max_sessions 10_000

  @moduledoc """
  ETS-backed store for MCP session state.
  Tracks the active tenant per session across multiple HTTP requests.

  A session belongs to the user whose key first wrote it (`owner`, the
  user's id): the `Mcp-Session-Id` header alone names no session. Another
  user presenting the same id reads nothing, changes nothing and deletes
  nothing, so a leaked or guessed id cannot move someone else's session to
  another tenant or drop it back to its key's default.

  Every MCP request that resolves a tenant writes its session again, so an
  entry's timestamp is its last activity. Sessions expire after #{@ttl_hours}
  hours of inactivity. An expired entry is dropped when its session id is
  read again, when a new session arrives at a full table (every expired entry
  is swept before the new one is refused), and a session the client ends with
  `DELETE /mcp` is removed at once (`AlterneraWeb.Plugs.McpNormalizeInput`).

  The table is bounded to #{@max_sessions} entries because the
  `MCP-Session-ID` header value is client-controlled. The bound applies to
  new session ids only: a session already in the table is always refreshed.
  """

  require Logger

  @table :mcp_session_store

  @doc "Initialize the ETS table. Called during application startup."
  def init do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    :ok
  end

  @doc "The entry cap."
  def max_sessions, do: @max_sessions

  @doc "Seconds of inactivity after which a session expires."
  def ttl_seconds, do: @ttl_seconds

  @doc """
  The active tenant of `owner`'s session: `{:ok, tenant_id}`, or
  `{:error, :not_found}` when there is none, it expired, or the session is
  another owner's.
  """
  def get_tenant(session_id, owner), do: get_tenant(@table, session_id, owner)

  @doc false
  def get_tenant(_table, nil, _owner), do: {:error, :not_found}

  def get_tenant(table, session_id, owner) do
    case :ets.lookup(table, session_id) do
      [{^session_id, row_owner, tenant_id, inserted_at}] ->
        cond do
          expired?(inserted_at, now()) ->
            :ets.delete(table, session_id)
            {:error, :not_found}

          row_owner != owner ->
            {:error, :not_found}

          true ->
            {:ok, tenant_id}
        end

      [] ->
        {:error, :not_found}
    end
  end

  @doc """
  Set the active tenant of `owner`'s session and refresh its activity
  timestamp.

  Returns `{:error, :at_capacity}` (and logs a warning) when the session is new
  and the table is full of unexpired sessions, and `{:error, :not_owner}`
  (logged) when the session id is another owner's unexpired session, which
  is left as it is.
  """
  def set_tenant(session_id, owner, tenant_id),
    do: set_tenant(@table, session_id, owner, tenant_id)

  @doc false
  def set_tenant(_table, nil, _owner, _tenant_id), do: :ok

  def set_tenant(table, session_id, owner, tenant_id) do
    case :ets.lookup(table, session_id) do
      [{^session_id, row_owner, _tenant_id, inserted_at}] when row_owner != owner ->
        if expired?(inserted_at, now()) do
          :ets.insert(table, {session_id, owner, tenant_id, now()})
          :ok
        else
          Logger.warning(
            "MCP SessionStore: #{inspect(owner)} presented a session id of another owner; " <>
              "its tenant was not changed"
          )

          {:error, :not_owner}
        end

      [_own_row] ->
        :ets.insert(table, {session_id, owner, tenant_id, now()})
        :ok

      [] ->
        if has_room?(table) do
          :ets.insert(table, {session_id, owner, tenant_id, now()})
          :ok
        else
          # The session id is a secret of its client: not in the log.
          Logger.warning(
            "MCP SessionStore at capacity (#{@max_sessions} unexpired sessions) — " <>
              "refusing a new session of #{inspect(owner)}"
          )

          {:error, :at_capacity}
        end
    end
  end

  # The size check and the insert are not atomic, so concurrent new sessions
  # can overshoot the cap by a few entries; it bounds growth, not an exact
  # count. The sweep scans the whole table, but only a NEW session id arriving
  # at a full table pays for it (~10k rows, well under a millisecond).
  defp has_room?(table) do
    :ets.info(table, :size) < @max_sessions or
      (sweep_expired(table) > 0 and :ets.info(table, :size) < @max_sessions)
  end

  @doc "Delete every expired session. Returns the number deleted."
  def sweep_expired(table \\ @table) do
    cutoff = now() - @ttl_seconds
    :ets.select_delete(table, [{{:_, :_, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
  end

  @doc "Delete `owner`'s session entry; another owner's is left as it is."
  def delete(session_id, owner), do: delete(@table, session_id, owner)

  @doc false
  def delete(_table, nil, _owner), do: :ok

  def delete(table, session_id, owner) do
    :ets.match_delete(table, {session_id, owner, :_, :_})
    :ok
  end

  defp expired?(inserted_at, now), do: now - inserted_at > @ttl_seconds

  defp now, do: System.monotonic_time(:second)
end
