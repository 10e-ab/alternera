defmodule ReactiveProxy.Proxy.WebSocketSessionCleanup do
  @moduledoc """
  Utility module for cleaning up stale WebSocket sessions.
  Sessions that are marked as "connected" but haven't had activity
  for an extended period are marked as closed.
  """

  require Logger
  require Ash.Query

  alias Ecto.Adapters.SQL
  alias ReactiveProxy.Proxy.{WebSocketRecorder, WebSocketSession}
  alias ReactiveProxy.Repo

  @doc """
  Clean up stale WebSocket sessions.

  A session is considered stale if it's been marked as "connected" or "connecting"
  for more than the specified number of minutes without any updates.

  ## Options
  - `:stale_after_minutes` - Number of minutes after which a connected session is considered stale (default: 5)
  - `:tenant_id` - Specific tenant to clean up (if not provided, cleans all tenants)
  - `:instance_id` - When set, only sessions owned by this instance are
    considered. This scopes the sweep to the caller's own sessions so, in a
    multi-instance deployment, one instance never closes another instance's
    live sessions. Sessions owned by DEAD instances (and legacy `NULL`-instance
    rows) are handled by the cluster-wide `OrphanSweepWorker` instead.

  ## Returns
  - `{:ok, count}` - Number of sessions cleaned up
  - `{:error, reason}` - Error details
  """
  def cleanup_stale_sessions(opts \\ []) do
    stale_after_minutes = Keyword.get(opts, :stale_after_minutes, 5)
    tenant_id = Keyword.get(opts, :tenant_id)
    instance_id = Keyword.get(opts, :instance_id)

    if tenant_id do
      cleanup_for_tenant(tenant_id, stale_after_minutes, instance_id)
    else
      cleanup_all_tenants(stale_after_minutes, instance_id)
    end
  end

  defp cleanup_all_tenants(stale_after_minutes, instance_id) do
    # Get all distinct tenant_ids from websocket_sessions
    case SQL.query(
           Repo,
           "SELECT DISTINCT tenant_id FROM websocket_sessions WHERE tenant_id IS NOT NULL",
           []
         ) do
      {:ok, %{rows: rows}} ->
        tenant_ids = Enum.map(rows, fn [tenant_id] -> tenant_id end)
        Logger.info("Found #{length(tenant_ids)} tenants with WebSocket sessions")

        results =
          Enum.map(tenant_ids, fn tenant_id ->
            cleanup_for_tenant(tenant_id, stale_after_minutes, instance_id)
          end)

        total_cleaned =
          Enum.reduce(results, 0, fn
            {:ok, count}, acc -> acc + count
            {:error, _}, acc -> acc
          end)

        {:ok, total_cleaned}

      {:error, error} ->
        Logger.error("Failed to query tenant IDs: #{inspect(error)}")
        {:error, error}
    end
  end

  defp cleanup_for_tenant(tenant_id, stale_after_minutes, instance_id) do
    stale_cutoff = DateTime.add(DateTime.utc_now(), -stale_after_minutes, :minute)

    # Convert binary UUID to string for logging
    tenant_id_str = if is_binary(tenant_id), do: Ecto.UUID.cast!(tenant_id), else: tenant_id

    Logger.info(
      "Cleaning up WebSocket sessions for tenant #{tenant_id_str} that have been connected since before #{stale_cutoff}"
    )

    # Find sessions that are marked as connected/connecting but haven't been updated recently
    query =
      WebSocketSession
      |> Ash.Query.new()
      |> Ash.Query.filter(status in ["connected", "connecting"])
      |> Ash.Query.filter(updated_at < ^stale_cutoff)
      |> scope_to_instance(instance_id)

    case Ash.read(query, actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id) do
      {:ok, stale_sessions} ->
        count = length(stale_sessions)

        if count > 0 do
          Logger.info("Found #{count} stale WebSocket sessions to clean up")

          # Track successfully cleaned session IDs for memory cleanup
          {results, cleaned_session_ids} =
            Enum.map_reduce(stale_sessions, [], &close_stale_session/2)

          failures = Enum.count(results, &match?({:error, _}, &1))

          if failures > 0 do
            Logger.warning("Failed to close #{failures} out of #{count} stale sessions")
          end

          # Clean up in-memory state for successfully cleaned sessions
          if cleaned_session_ids != [] do
            try do
              WebSocketRecorder.cleanup_stale_memory(cleaned_session_ids)
            catch
              # Any exit, not just :noproc: the recorder lives in a
              # one_for_one supervisor and can be mid-restart ({:shutdown,_},
              # :killed) or alive-but-blocked on a DB flush ({:timeout,_})
              # when this call lands. Memory cleanup is best-effort — the
              # recorder rebuilds its in-memory map empty on restart anyway —
              # so never crash this worker over it.
              :exit, reason ->
                Logger.warning(
                  "WebSocketRecorder unavailable, skipping memory cleanup: #{inspect(reason)}"
                )
            end
          end

          {:ok, count - failures}
        else
          Logger.info("No stale WebSocket sessions found")
          {:ok, 0}
        end

      {:error, error} ->
        Logger.error("Failed to query stale sessions: #{inspect(error)}")
        {:error, error}
    end
  end

  # When an instance_id is given, restrict the sweep to that instance's own
  # sessions (multi-instance safety). When nil, the sweep is unscoped — used
  # only by callers that explicitly want a cross-instance sweep.
  defp scope_to_instance(query, nil), do: query

  defp scope_to_instance(query, instance_id) do
    Ash.Query.filter(query, instance_id == ^instance_id)
  end

  defp close_stale_session(session, acc) do
    Logger.debug(
      "Closing stale session: #{session.session_id} (connected at #{session.connected_at})"
    )

    changeset =
      Ash.Changeset.for_update(session, :close_session, %{
        close_code: 1006,
        close_reason: "Stale session cleanup"
      })

    case Ash.update(changeset,
           tenant: session.tenant_id,
           actor: ReactiveProxy.SystemActor.new()
         ) do
      {:ok, updated_session} ->
        tenant_id_str =
          ReactiveProxy.StreamTypes.normalize_tenant_id(updated_session.tenant_id)

        stream_type = ReactiveProxy.StreamTypes.websocket_sessions(tenant_id_str)

        ReactiveProxy.StreamBuffer.add_message(
          stream_type,
          {:websocket_session_updated, updated_session},
          %{tenant_id: tenant_id_str}
        )

        {:ok, [session.session_id | acc]}

      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} ->
        Logger.debug("Stale session #{session.session_id} already updated, skipping")
        {:ok, [session.session_id | acc]}

      {:error, error} ->
        Logger.error("Failed to close stale session #{session.session_id}: #{inspect(error)}")

        {{:error, error}, acc}
    end
  end
end
