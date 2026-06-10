defmodule ReactiveProxy.Proxy.ConnectionRecorder do
  @moduledoc """
  Async recording of inbound and outbound proxy connections.

  All database writes happen via `Task.start/1` using `TrafficRepo` so they
  never block the connection handler or pool operations. Connection volume is
  orders of magnitude lower than exchange volume, so no buffering/batching
  is needed.
  """

  require Logger
  import Ecto.Query

  alias ReactiveProxy.StreamTypes
  alias ReactiveProxy.TrafficRepo

  # --- Inbound connections (client → proxy) ---

  @doc """
  Record a new inbound connection. Returns the generated UUID.
  The INSERT happens asynchronously via Task.start.
  """
  @spec record_inbound_open(map()) :: binary()
  def record_inbound_open(attrs) do
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    db_record =
      %{
        id: Ecto.UUID.dump!(id),
        connection_id: attrs[:connection_id],
        connection_type: to_string(attrs[:connection_type]),
        client_ip: attrs[:client_ip],
        client_port: attrs[:client_port],
        target_host: attrs[:target_host],
        target_port: attrs[:target_port],
        connected_at: now,
        tenant_id: dump_uuid(attrs[:tenant_id]),
        inserted_at: now,
        updated_at: now
      }
      |> maybe_put(:tls_version, attrs[:tls_version])
      |> maybe_put(:cipher_suite, attrs[:cipher_suite])
      |> maybe_put(:alpn_protocol, attrs[:alpn_protocol])
      |> maybe_put(:sni_hostname, attrs[:sni_hostname])
      |> maybe_put(:proxy_cert_fingerprint, attrs[:proxy_cert_fingerprint])
      |> maybe_put(:proxy_cert_subject, attrs[:proxy_cert_subject])
      |> maybe_put(:proxy_cert_valid_until, attrs[:proxy_cert_valid_until])
      |> maybe_put(:handshake_duration_us, attrs[:handshake_duration_us])
      |> maybe_put(:server_cert_fingerprint, attrs[:server_cert_fingerprint])
      |> maybe_put(:server_cert_subject, attrs[:server_cert_subject])
      |> maybe_put(:server_cert_issuer, attrs[:server_cert_issuer])
      |> maybe_put(:auth_method, attrs[:auth_method])

    spawn_writer(fn ->
      try do
        TrafficRepo.insert_all("inbound_connections", [db_record])
      rescue
        error in DBConnection.ConnectionError ->
          reraise error, __STACKTRACE__

        error ->
          Logger.error(
            "[ConnectionRecorder] Failed to insert inbound connection: #{inspect(error)}"
          )
      end
    end)

    # Broadcast for real-time UI — include all fields the table select expects
    broadcast_inbound_event(
      attrs[:tenant_id],
      {:inbound_open,
       %{
         id: id,
         connection_id: attrs[:connection_id],
         connection_type: attrs[:connection_type],
         client_ip: attrs[:client_ip],
         client_port: attrs[:client_port],
         target_host: attrs[:target_host],
         target_port: attrs[:target_port],
         tls_version: attrs[:tls_version],
         cipher_suite: attrs[:cipher_suite],
         alpn_protocol: attrs[:alpn_protocol],
         sni_hostname: attrs[:sni_hostname],
         proxy_cert_fingerprint: attrs[:proxy_cert_fingerprint],
         proxy_cert_subject: attrs[:proxy_cert_subject],
         server_cert_fingerprint: attrs[:server_cert_fingerprint],
         server_cert_subject: attrs[:server_cert_subject],
         server_cert_issuer: attrs[:server_cert_issuer],
         handshake_duration_us: attrs[:handshake_duration_us],
         auth_method: attrs[:auth_method],
         connected_at: now,
         disconnected_at: nil,
         close_reason: nil
       }}
    )

    id
  end

  @doc """
  Record inbound connection close with optional stats.

  When `tenant_id` is provided in stats (as `:tenant_id`), the SELECT query
  to look up the tenant is skipped — saving one DB round-trip per close.

  **Note:** `stats[:tenant_id]` must be a string UUID (as returned by
  `Ecto.UUID.generate/0` or `Ecto.UUID.cast!/1`), not a raw binary UUID.
  """
  @spec record_inbound_close(binary(), atom(), map()) :: :ok
  def record_inbound_close(id, close_reason \\ :normal, stats \\ %{}) when is_binary(id) do
    now = DateTime.utc_now()
    reason_str = stringify_reason(close_reason)
    # Allow callers to pass tenant_id to skip the SELECT query
    known_tenant_id = stats[:tenant_id]

    spawn_writer(fn ->
      try do
        dumped_id = Ecto.UUID.dump!(id)

        # Use caller-provided tenant_id if available, otherwise SELECT from DB
        tenant_id =
          if known_tenant_id do
            dump_uuid(known_tenant_id)
          else
            from(c in "inbound_connections",
              where: c.id == ^dumped_id,
              select: c.tenant_id
            )
            |> TrafficRepo.one()
          end

        updates =
          [
            disconnected_at: now,
            close_reason: reason_str,
            updated_at: now
          ]
          |> maybe_add_stat(:total_request_count, stats[:request_count])
          |> maybe_add_stat(:bytes_sent, stats[:bytes_sent])
          |> maybe_add_stat(:bytes_received, stats[:bytes_received])

        from(c in "inbound_connections", where: c.id == ^dumped_id)
        |> TrafficRepo.update_all(set: updates)

        # Broadcast close event for real-time UI
        if tenant_id do
          tenant_id_str = ensure_string_uuid(known_tenant_id, tenant_id)

          broadcast_inbound_event(
            tenant_id_str,
            {:inbound_close,
             %{
               id: id,
               disconnected_at: now,
               close_reason: reason_str,
               total_request_count: stats[:request_count],
               bytes_sent: stats[:bytes_sent],
               bytes_received: stats[:bytes_received]
             }}
          )
        end
      rescue
        error in DBConnection.ConnectionError ->
          reraise error, __STACKTRACE__

        error ->
          Logger.error("[ConnectionRecorder] Failed to record inbound close: #{inspect(error)}")
      end
    end)

    :ok
  end

  # --- Outbound connections (proxy → upstream) ---

  @doc """
  Record a new outbound connection. Returns the generated UUID.
  """
  @spec record_outbound_open(map()) :: binary()
  def record_outbound_open(attrs) do
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    db_record =
      %{
        id: Ecto.UUID.dump!(id),
        pool_type: to_string(attrs[:pool_type]),
        host: attrs[:host],
        port: attrs[:port],
        connection_type: to_string(attrs[:connection_type]),
        tls_version: attrs[:tls_version],
        cipher_suite: attrs[:cipher_suite],
        alpn_protocol: attrs[:alpn_protocol],
        server_cert_fingerprint: attrs[:server_cert_fingerprint],
        server_cert_subject: attrs[:server_cert_subject],
        server_cert_issuer: attrs[:server_cert_issuer],
        server_cert_valid_from: attrs[:server_cert_valid_from],
        server_cert_valid_until: attrs[:server_cert_valid_until],
        server_cert_key_type: attrs[:server_cert_key_type],
        server_cert_key_size: attrs[:server_cert_key_size],
        handshake_duration_us: attrs[:handshake_duration_us],
        max_concurrent_streams: attrs[:max_concurrent_streams],
        connected_at: now,
        tenant_id: dump_uuid(attrs[:tenant_id]),
        inserted_at: now,
        updated_at: now
      }
      |> maybe_put(:initial_window_size, attrs[:initial_window_size])
      |> maybe_put(:server_cert_san, attrs[:server_cert_san])

    spawn_writer(fn ->
      try do
        TrafficRepo.insert_all("outbound_connections", [db_record])
      rescue
        error in DBConnection.ConnectionError ->
          reraise error, __STACKTRACE__

        error ->
          Logger.error(
            "[ConnectionRecorder] Failed to insert outbound connection: #{inspect(error)}"
          )
      end
    end)

    # Broadcast for real-time UI — include all fields the table select expects
    broadcast_outbound_event(
      attrs[:tenant_id],
      {:outbound_open,
       %{
         id: id,
         pool_type: attrs[:pool_type],
         host: attrs[:host],
         port: attrs[:port],
         connection_type: attrs[:connection_type],
         tls_version: attrs[:tls_version],
         cipher_suite: attrs[:cipher_suite],
         alpn_protocol: attrs[:alpn_protocol],
         server_cert_fingerprint: attrs[:server_cert_fingerprint],
         server_cert_subject: attrs[:server_cert_subject],
         server_cert_issuer: attrs[:server_cert_issuer],
         server_cert_key_type: attrs[:server_cert_key_type],
         server_cert_key_size: attrs[:server_cert_key_size],
         handshake_duration_us: attrs[:handshake_duration_us],
         max_concurrent_streams: attrs[:max_concurrent_streams],
         initial_window_size: attrs[:initial_window_size],
         server_cert_san: attrs[:server_cert_san],
         connected_at: now,
         disconnected_at: nil,
         close_reason: nil
       }}
    )

    id
  end

  @doc """
  Record outbound connection close with optional stats.

  When `tenant_id` is provided in stats (as `:tenant_id`), the SELECT query
  to look up the tenant is skipped — saving one DB round-trip per close.
  """
  @spec record_outbound_close(binary(), atom(), map()) :: :ok
  def record_outbound_close(id, close_reason \\ :normal, stats \\ %{}) when is_binary(id) do
    now = DateTime.utc_now()
    reason_str = stringify_reason(close_reason)
    known_tenant_id = stats[:tenant_id]

    spawn_writer(fn ->
      try do
        dumped_id = Ecto.UUID.dump!(id)

        # Use caller-provided tenant_id if available, otherwise SELECT from DB
        tenant_id =
          if known_tenant_id do
            dump_uuid(known_tenant_id)
          else
            from(c in "outbound_connections",
              where: c.id == ^dumped_id,
              select: c.tenant_id
            )
            |> TrafficRepo.one()
          end

        updates =
          [
            disconnected_at: now,
            close_reason: reason_str,
            updated_at: now
          ]
          |> maybe_add_stat(:total_request_count, stats[:request_count])
          |> maybe_add_stat(:bytes_sent, stats[:bytes_sent])
          |> maybe_add_stat(:bytes_received, stats[:bytes_received])
          |> maybe_add_stat(:connection_reuse_count, stats[:connection_reuse_count])

        from(c in "outbound_connections", where: c.id == ^dumped_id)
        |> TrafficRepo.update_all(set: updates)

        # Broadcast close event for real-time UI
        if tenant_id do
          tenant_id_str = ensure_string_uuid(known_tenant_id, tenant_id)

          broadcast_outbound_event(
            tenant_id_str,
            {:outbound_close,
             %{
               id: id,
               disconnected_at: now,
               close_reason: reason_str,
               total_request_count: stats[:request_count],
               bytes_sent: stats[:bytes_sent],
               bytes_received: stats[:bytes_received],
               connection_reuse_count: stats[:connection_reuse_count]
             }}
          )
        end
      rescue
        error in DBConnection.ConnectionError ->
          reraise error, __STACKTRACE__

        error ->
          Logger.error("[ConnectionRecorder] Failed to record outbound close: #{inspect(error)}")
      end
    end)

    :ok
  end

  # --- Helpers ---

  # Spawns an async DB-writer process that explicitly carries the caller's
  # `$callers` chain. In production this is a harmless no-op; under the Ecto SQL
  # sandbox (tests) it lets the spawned process resolve the owner connection via
  # allowance-by-caller, so writes are visible to the test's checked-out
  # connection. `Task.start/1` already propagates `$callers`, so this is a plain
  # refactor of the previous `Task.start` writers — a single named helper that
  # makes the sandbox-visibility contract explicit at every write site, not a
  # behavior change.
  # Connection rows must not be silently lost to transient pool pressure
  # (checkout queue drops under load, sandbox owner contention in tests).
  # A fresh checkout attempt after a short backoff usually lands; anything
  # still failing after the backoff schedule is logged here.
  @writer_backoffs_ms [50, 150, 400, 1000]

  defp spawn_writer(fun) when is_function(fun, 0) do
    callers = [self() | Process.get(:"$callers", [])]

    spawn(fn ->
      Process.put(:"$callers", callers)
      run_writer_with_retry(fun, @writer_backoffs_ms)
    end)

    :ok
  end

  defp run_writer_with_retry(fun, backoffs) do
    fun.()
  rescue
    error in DBConnection.ConnectionError ->
      case backoffs do
        [delay | rest] ->
          Process.sleep(delay)
          run_writer_with_retry(fun, rest)

        [] ->
          Logger.error(
            "[ConnectionRecorder] Async write failed after retries: #{inspect(error)}"
          )
      end
  end

  defp dump_uuid(nil), do: nil

  defp dump_uuid(uuid) when is_binary(uuid) do
    case Ecto.UUID.dump(uuid) do
      {:ok, dumped} ->
        dumped

      :error ->
        Logger.error("[ConnectionRecorder] Invalid UUID passed to dump_uuid: #{inspect(uuid)}")
        nil
    end
  end

  # Converts tenant_id to string UUID for broadcasting.
  # Two cases:
  #   known_tenant_id set  → caller passed a string UUID; use it directly.
  #                          (tenant_id here is the dumped binary from dump_uuid/1,
  #                          not the original string — so we cannot use it.)
  #   known_tenant_id nil  → tenant_id is raw binary from the DB; cast it to string.
  # The byte_size guard additionally rejects accidental 16-byte binary UUIDs from
  # callers, which would otherwise pass is_binary/1 and silently produce garbage topics.
  defp ensure_string_uuid(known_tenant_id, _db_tenant_id)
       when is_binary(known_tenant_id) and byte_size(known_tenant_id) == 36,
       do: known_tenant_id

  defp ensure_string_uuid(_known, db_tenant_id), do: Ecto.UUID.cast!(db_tenant_id)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_add_stat(updates, _key, nil), do: updates
  defp maybe_add_stat(updates, _key, 0), do: updates
  defp maybe_add_stat(updates, key, value), do: updates ++ [{key, value}]

  defp stringify_reason(reason) when is_atom(reason), do: to_string(reason)
  defp stringify_reason(reason) when is_binary(reason), do: reason
  defp stringify_reason({:shutdown, reason}) when is_atom(reason), do: to_string(reason)
  defp stringify_reason(reason), do: inspect(reason)

  # --- StreamBuffer broadcasts ---

  defp broadcast_inbound_event(nil, _message), do: :ok

  defp broadcast_inbound_event(tenant_id, message) do
    tenant_id_str = StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = StreamTypes.inbound_connections(tenant_id_str)
    ReactiveProxy.StreamBuffer.add_message(stream_type, message, %{tenant_id: tenant_id_str})
  rescue
    _ -> :ok
  end

  defp broadcast_outbound_event(nil, _message), do: :ok

  defp broadcast_outbound_event(tenant_id, message) do
    tenant_id_str = StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = StreamTypes.outbound_connections(tenant_id_str)
    ReactiveProxy.StreamBuffer.add_message(stream_type, message, %{tenant_id: tenant_id_str})
  rescue
    _ -> :ok
  end
end
