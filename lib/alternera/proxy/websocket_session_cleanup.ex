defmodule Alternera.Proxy.WebSocketSessionCleanup do
  @moduledoc """
  Utility module for cleaning up stale WebSocket sessions.
  Sessions that are marked as "connected" but haven't had activity
  for an extended period are marked as closed.

  ⚠️ Known defect, NOT fixed here and not caused by the lookback window: a row
  older than 24 hours cannot be closed at all. `Ash.update` re-reads the record
  through the resource's PRIMARY read action, and
  `Preparations.LimitDefaultDateRange` clamps that read to the last 24 hours
  whenever it sees no explicit filter (the update's own filter is not attached
  at preparation time — the same blind spot `RequireTimeRange` works around
  with a `before_action` hook). The update therefore comes back
  `StaleRecord`, which `close_stale_session/2` treats as success — so the
  sweep's count over-reports and the row stays "connected".
  """

  require Logger
  require Ash.Query

  alias Alternera.Accounts.Tenant
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.{TrafficQuery, WebSocketRecorder, WebSocketSession}

  @doc """
  Clean up stale WebSocket sessions.

  A session is considered stale if it's been marked as "connected" or "connecting"
  for more than the specified number of minutes without any updates.

  ## Options
  - `:stale_after_minutes` - Number of minutes after which a connected session is considered stale (default: 5)
  - `:stale_before` - In place of it, a `DateTime`: a session not updated since is stale
  - `:tenant_id` - Specific tenant to clean up (if not provided, cleans all tenants)
  - `:lookback` - How far back to look for sessions to close. The bound is
    required: `websocket_sessions` sub-partitions are `RANGE (id)`, so a sweep
    filtered only on `updated_at` reads every partition and `RequireTimeRange`
    refuses it outright.
      * `:default` (the default) — ONE unit of the tenant's retention period
        (a day, a week or a month, following `partition_interval`; a day
        for an hourly tenant too). Right for
        the periodic tick, which runs hourly and so never needs to look
        further back than the gap since the last one.
      * `:retention_horizon` — the tenant's whole retention period, i.e. as
        far back as its rows can still exist. What the BOOT pass wants: it is
        the only thing that closes sessions its own previous run left open
        (`OrphanSweepWorker` covers DEAD and `NULL` instances, never a live
        instance's own rows), so anything it skips stays "connected" forever.
      * a `DateTime` — an explicit start, for tests.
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
    minutes = Keyword.get(opts, :stale_after_minutes, 5)
    stale_cutoff = opts[:stale_before] || DateTime.add(DateTime.utc_now(), -minutes, :minute)
    tenant_id = Keyword.get(opts, :tenant_id)
    instance_id = Keyword.get(opts, :instance_id)
    lookback = Keyword.get(opts, :lookback, :default)

    if tenant_id do
      cleanup_for_tenant(tenant_id, stale_cutoff, instance_id, lookback)
    else
      cleanup_all_tenants(stale_cutoff, instance_id, lookback)
    end
  end

  # Tenants come from the TENANTS table, not from a DISTINCT over
  # `websocket_sessions`: that scan needed a window of its own, and any window
  # narrower than a tenant's own would drop that tenant from the list before
  # its (wider) window was ever applied. The tenants table is small, and each
  # per-tenant read below is id-pruned.
  defp cleanup_all_tenants(stale_cutoff, instance_id, lookback) do
    query = Ash.Query.select(Tenant, [:id, :partition_interval, :websocket_sessions_retention])

    case Ash.read(query, actor: Alternera.SystemActor.new()) do
      {:ok, tenants} ->
        results =
          Enum.map(tenants, fn tenant ->
            cleanup_for_tenant(tenant.id, stale_cutoff, instance_id, lookback, tenant)
          end)

        total_cleaned =
          Enum.reduce(results, 0, fn
            {:ok, count}, acc -> acc + count
            {:error, _}, acc -> acc
          end)

        {:ok, total_cleaned}

      {:error, error} ->
        Logger.error("Failed to load tenants for WebSocket session cleanup: #{inspect(error)}")
        {:error, error}
    end
  end

  defp cleanup_for_tenant(tenant_id, stale_cutoff, instance_id, lookback, tenant \\ nil) do
    now = DateTime.utc_now()

    # Convert binary UUID to string for logging
    tenant_id_str = if is_binary(tenant_id), do: Ecto.UUID.cast!(tenant_id), else: tenant_id

    lookback_cutoff = lookback_cutoff(lookback, tenant_id_str, tenant, now)

    Logger.info(
      "Cleaning up WebSocket sessions for tenant #{tenant_id_str} that have been connected since before #{stale_cutoff} (started after #{lookback_cutoff})"
    )

    # Find sessions that are marked as connected/connecting but haven't been updated recently
    query =
      WebSocketSession
      |> Ash.Query.new()
      # The lookback is what makes this query prunable, and it has to be an ID
      # bound: sub-partitions are `RANGE (id)` over a time-ordered UUIDv7, so
      # `updated_at` (or `inserted_at`) satisfies `RequireTimeRange` while
      # still reading every partition.
      |> Ash.Query.filter(id >= ^UUIDv7.from_datetime(lookback_cutoff))
      |> Ash.Query.filter(status in ["connected", "connecting"])
      |> Ash.Query.filter(updated_at < ^stale_cutoff)
      |> scope_to_instance(instance_id)

    case Ash.read(query, actor: Alternera.SystemActor.new(), tenant: tenant_id) do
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

  defp lookback_cutoff(%DateTime{} = explicit_start, _tenant_id, _tenant, _now),
    do: explicit_start

  defp lookback_cutoff(:retention_horizon, tenant_id, tenant, now) do
    tenant = tenant || load_tenant(tenant_id)

    TrafficQuery.retention_horizon_start(
      Map.get(tenant || %{}, :partition_interval) || :week,
      Map.get(tenant || %{}, :websocket_sessions_retention) || 0,
      now
    )
  end

  defp lookback_cutoff(_default, tenant_id, %{partition_interval: interval}, now)
       when is_binary(tenant_id) and interval in [:hour, :day, :week, :month] do
    TrafficQuery.default_window_start(interval, now)
  end

  defp lookback_cutoff(_default, tenant_id, _tenant, now) do
    TrafficQuery.default_lookback_start(tenant_id, now)
  end

  defp load_tenant(tenant_id) do
    case Ash.get(Tenant, tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, tenant} ->
        tenant

      {:error, error} ->
        # Not fatal: the caller falls back to the default interval and a
        # keep-forever retention, i.e. the widest window it is allowed.
        Logger.warning(
          "[WebSocketSessionCleanup] could not load tenant #{tenant_id} for its retention " <>
            "window, using defaults: #{inspect(error)}"
        )

        nil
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
           actor: Alternera.SystemActor.new()
         ) do
      {:ok, updated_session} ->
        tenant_id_str =
          Alternera.StreamTypes.normalize_tenant_id(updated_session.tenant_id)

        stream_type = Alternera.StreamTypes.websocket_sessions(tenant_id_str)

        Alternera.StreamBuffer.add_message(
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
