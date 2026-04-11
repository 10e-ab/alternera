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

  ## Returns
  - `{:ok, count}` - Number of sessions cleaned up
  - `{:error, reason}` - Error details
  """
  def cleanup_stale_sessions(opts \\ []) do
    stale_after_minutes = Keyword.get(opts, :stale_after_minutes, 5)
    tenant_id = Keyword.get(opts, :tenant_id)

    if tenant_id do
      cleanup_for_tenant(tenant_id, stale_after_minutes)
    else
      cleanup_all_tenants(stale_after_minutes)
    end
  end

  defp cleanup_all_tenants(stale_after_minutes) do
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
            cleanup_for_tenant(tenant_id, stale_after_minutes)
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

  defp cleanup_for_tenant(tenant_id, stale_after_minutes) do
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

    case Ash.read(query, actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id) do
      {:ok, stale_sessions} ->
        count = length(stale_sessions)

        if count > 0 do
          Logger.info("Found #{count} stale WebSocket sessions to clean up")

          # Track successfully cleaned session IDs for memory cleanup
          {results, cleaned_session_ids} =
            Enum.map_reduce(stale_sessions, [], fn session, acc ->
              Logger.debug(
                "Closing stale session: #{session.session_id} (connected at #{session.connected_at})"
              )

              changeset =
                Ash.Changeset.for_update(session, :close_session, %{
                  close_code: 1006,
                  # Abnormal closure
                  close_reason: "Stale session cleanup"
                })

              case Ash.update(changeset,
                     tenant: session.tenant_id,
                     actor: ReactiveProxy.SystemActor.new()
                   ) do
                {:ok, updated_session} ->
                  # Broadcast session update via StreamBuffer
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
                  # Session was already modified/closed by another process — not an error
                  Logger.debug(
                    "Stale session #{session.session_id} already updated, skipping"
                  )

                  {:ok, [session.session_id | acc]}

                {:error, error} ->
                  Logger.error(
                    "Failed to close stale session #{session.session_id}: #{inspect(error)}"
                  )

                  {{:error, error}, acc}
              end
            end)

          failures = Enum.count(results, &match?({:error, _}, &1))

          if failures > 0 do
            Logger.warning("Failed to close #{failures} out of #{count} stale sessions")
          end

          # Clean up in-memory state for successfully cleaned sessions
          if cleaned_session_ids != [] do
            try do
              WebSocketRecorder.cleanup_stale_memory(cleaned_session_ids)
            catch
              :exit, {:noproc, _} ->
                # WebSocketRecorder might not be running in tests
                Logger.debug("WebSocketRecorder not running, skipping memory cleanup")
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
end
