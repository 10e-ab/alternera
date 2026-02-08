defmodule ReactiveProxy.Proxy.ConnectionRecorder do
  @moduledoc """
  Async recording of inbound and outbound proxy connections.

  All database writes happen via `Task.start/1` using `TrafficRepo` so they
  never block the connection handler or pool operations. Connection volume is
  orders of magnitude lower than exchange volume, so no buffering/batching
  is needed.
  """

  require Logger

  alias ReactiveProxy.StreamTypes
  alias ReactiveProxy.TrafficRepo

  # --- Inbound connections (client → proxy) ---

  @doc """
  Record a new inbound connection. Returns the generated UUID.
  The INSERT happens asynchronously via Task.start.
  """
  @spec record_inbound_open(map()) :: binary()
  def record_inbound_open(attrs) do
    id = Ecto.UUID.generate()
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

    Task.start(fn ->
      try do
        TrafficRepo.insert_all("inbound_connections", [db_record])
      rescue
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
  """
  @spec record_inbound_close(binary(), atom(), map()) :: :ok
  def record_inbound_close(id, close_reason \\ :normal, stats \\ %{}) when is_binary(id) do
    now = DateTime.utc_now()
    reason_str = stringify_reason(close_reason)

    Task.start(fn ->
      try do
        import Ecto.Query

        dumped_id = Ecto.UUID.dump!(id)

        # Get tenant_id for broadcasting
        tenant_id =
          from(c in "inbound_connections",
            where: c.id == ^dumped_id,
            select: c.tenant_id
          )
          |> TrafficRepo.one()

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
          broadcast_inbound_event(
            Ecto.UUID.cast!(tenant_id),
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
    id = Ecto.UUID.generate()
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

    Task.start(fn ->
      try do
        TrafficRepo.insert_all("outbound_connections", [db_record])
      rescue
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
  """
  @spec record_outbound_close(binary(), atom(), map()) :: :ok
  def record_outbound_close(id, close_reason \\ :normal, stats \\ %{}) when is_binary(id) do
    now = DateTime.utc_now()
    reason_str = stringify_reason(close_reason)

    Task.start(fn ->
      try do
        import Ecto.Query

        dumped_id = Ecto.UUID.dump!(id)

        # Get tenant_id for broadcasting
        tenant_id =
          from(c in "outbound_connections",
            where: c.id == ^dumped_id,
            select: c.tenant_id
          )
          |> TrafficRepo.one()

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
          broadcast_outbound_event(
            Ecto.UUID.cast!(tenant_id),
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
        error ->
          Logger.error("[ConnectionRecorder] Failed to record outbound close: #{inspect(error)}")
      end
    end)

    :ok
  end

  # --- Helpers ---

  defp dump_uuid(nil), do: nil

  defp dump_uuid(uuid) when is_binary(uuid) do
    case Ecto.UUID.dump(uuid) do
      {:ok, dumped} -> dumped
      :error -> nil
    end
  end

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
