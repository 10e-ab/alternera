defmodule Alternera.ListFixtures do
  @moduledoc """
  Row fixtures for the filterable list pages.

  Nine test files carry their own near-identical private `create_http_exchange`,
  each with slightly different defaults, so a change to the resource has to be
  found in nine places and a filter test can silently depend on a default its
  neighbour does not set. New list tests use these; the private copies are
  removed as each file is next edited rather than in one sweep.
  """

  alias Alternera.Proxy.CertificateError
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.InboundConnection
  alias Alternera.Proxy.OutboundConnection
  alias Alternera.Proxy.WebSocketMessage
  alias Alternera.Proxy.WebSocketSession

  @doc """
  Inserts one HTTP exchange for `tenant` and returns the created record.

  Defaults describe a plain completed GET so that a test only states the
  fields its filter actually looks at. Note that `:id` is a
  `uuid_v7_primary_key` and is *not* settable: the monitor's date-range
  filter bounds on that id, so a row's effective timestamp for that filter is
  always its insert time, whatever `:requested_at` says.
  """
  def create_http_exchange(tenant, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          tenant_id: tenant_id(tenant),
          method: "GET",
          url: "https://example.com/",
          status_code: 200,
          response_time_us: 1_000,
          client_ip: "127.0.0.1",
          client_protocol: "HTTP/1.1",
          upstream_protocol: "HTTP/1.1",
          direction: :forward,
          request_headers: %{"user-agent" => "test-client"},
          response_headers: %{"content-type" => "application/json"},
          query_params: %{},
          request_body_size: 0,
          response_body_size: 0,
          requested_at: DateTime.utc_now(),
          responded_at: DateTime.utc_now()
        },
        Map.new(attrs)
      )

    HttpExchange
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: attrs.tenant_id)
  end

  @doc """
  Rebuilds `record` in the shape the recorder broadcasts for a live row.

  A live exchange does not arrive as the database row: it arrives as a plain
  map carrying *previews* of the bodies rather than the stored text columns.
  `exchange_passes_filters?/4` reads `:request_text_body` first and falls back
  to `:request_body_preview`, so pushing the database struct straight back at
  the LiveView would quietly test the wrong branch. The id is preserved, which
  is what lets a test compare the live rows against the queried rows by id.

  Keep this a superset of every field the predicate reads, and in step with
  the payload `Alternera.Proxy.ExchangeBuffer` actually broadcasts — a
  field missing here does not raise, it just makes the row silently fail a
  filter that the database would have matched.
  """
  def broadcast_shape(record) do
    %{
      id: record.id,
      method: record.method,
      url: record.url,
      status_code: record.status_code,
      response_time_us: record.response_time_us,
      upstream_protocol: record.upstream_protocol,
      client_protocol: record.client_protocol,
      request_headers: record.request_headers,
      response_headers: record.response_headers,
      query_params: record.query_params,
      request_body_preview: record.request_text_body,
      response_body_preview: record.response_text_body,
      request_body_size: record.request_body_size,
      response_body_size: record.response_body_size,
      inbound_connection_id: record.inbound_connection_id,
      outbound_connection_id: record.outbound_connection_id,
      simulation_run_id: record.simulation_run_id,
      metadata: record.metadata,
      requested_at: record.requested_at,
      responded_at: record.responded_at,
      direction: record.direction,
      termination: record.termination,
      termination_phase: record.termination_phase,
      termination_reason: record.termination_reason,
      answered_by: record.answered_by,
      upstream: record.upstream,
      on_error: record.on_error,
      pipelines_applied: List.wrap(record.applied_pipeline_ids) != [],
      applied_pipeline_ids: List.wrap(record.applied_pipeline_ids)
    }
  end

  @doc """
  Removes every HTTP exchange belonging to `tenant`.

  Property tests reseed between runs inside a single sandboxed test, so they
  need a cheap reset that does not tear the sandbox down.
  """
  def delete_http_exchanges(tenant) do
    import Ecto.Query, only: [from: 2]

    Alternera.Repo.delete_all(
      from(e in "http_exchanges", where: e.tenant_id == type(^tenant_id(tenant), :binary_id))
    )

    :ok
  end

  @doc """
  Inserts one WebSocket session for `tenant` and returns the created record.

  The messages tab filters on the *session's* `upstream_url`, not on anything
  stored on the message, so a test that exercises the URL filter needs more
  than one session.
  """
  def create_ws_session(tenant, attrs \\ %{}) do
    attrs = Map.new(attrs)
    # `:create` forces "connecting" with `change set_attribute/2` and does not
    # accept the field, so a test that needs a closed session has to overwrite
    # it after the action's changes have run.
    {status, attrs} = Map.pop(attrs, :status)
    {disconnected_at, attrs} = Map.pop(attrs, :disconnected_at)
    # An id minted for an earlier moment dates the row there, as the
    # recorder's would; the create does not accept one.
    {id, attrs} = Map.pop(attrs, :id)
    # The close fields belong to the close action too.
    {close_code, attrs} = Map.pop(attrs, :close_code)
    {close_reason, attrs} = Map.pop(attrs, :close_reason)
    {bytes, attrs} = pop_bytes(attrs)

    attrs =
      Map.merge(
        %{
          tenant_id: tenant_id(tenant),
          session_id: "session-#{System.unique_integer([:positive])}",
          client_ip: "127.0.0.1",
          client_port: 12_345,
          upstream_url: "wss://app.example.test/socket",
          upstream_host: "app.example.test",
          upstream_port: 443,
          protocol: "wss",
          connected_at: DateTime.utc_now()
        },
        attrs
      )

    WebSocketSession
    |> Ash.Changeset.for_create(:create, attrs)
    |> force_attribute(:status, status)
    |> force_attribute(:disconnected_at, disconnected_at)
    |> force_attribute(:close_code, close_code)
    |> force_attribute(:close_reason, close_reason)
    |> force_attribute(:id, id)
    |> force_bytes(bytes)
    |> Ash.create!(authorize?: false, tenant: attrs.tenant_id)
  end

  defp force_attribute(changeset, _key, nil), do: changeset

  defp force_attribute(changeset, key, value),
    do: Ash.Changeset.force_change_attribute(changeset, key, value)

  # `bytes_sent` / `bytes_received` belong to the close action on every
  # connection-shaped resource, not to the create, so a test that wants a row
  # with traffic on it has them forced on after the create's changes ran.
  defp pop_bytes(attrs) do
    {sent, attrs} = Map.pop(attrs, :bytes_sent)
    {received, attrs} = Map.pop(attrs, :bytes_received)
    {{sent, received}, attrs}
  end

  defp force_bytes(changeset, {sent, received}) do
    changeset
    |> force_attribute(:bytes_sent, sent)
    |> force_attribute(:bytes_received, received)
  end

  @doc """
  Inserts one WebSocket message belonging to `session`.

  `payload_preview` defaults to the head of `payload_text`, which is what the
  recorder stores. Keeping the two consistent matters for filter tests: the
  query searches the full text while a live row carries only the preview, so
  a term that appears in one and not the other is a divergence by design
  rather than a defect.
  """
  def create_ws_message(tenant, session, attrs \\ %{}) do
    attrs = Map.new(attrs)
    text = Map.get(attrs, :payload_text, "hello world")

    attrs =
      Map.merge(
        %{
          session_id: session.id,
          direction: "client_to_server",
          message_type: "text",
          opcode: 1,
          payload_size: byte_size(text),
          payload_text: text,
          payload_preview: String.slice(text, 0, 1_024),
          sequence_number: System.unique_integer([:positive, :monotonic]),
          timestamp: DateTime.utc_now()
        },
        attrs
      )

    WebSocketMessage
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant_id(tenant))
  end

  @doc """
  Rebuilds `message` in the shape `WebSocketMessageBuffer` broadcasts.

  The live row carries the session's url inline (the tab has no session to
  join against yet) and a payload *preview* rather than the stored text, so
  pushing the database struct back would test a branch the real path never
  takes.
  """
  def ws_message_broadcast_shape(message, session) do
    %{
      id: message.id,
      session_id: message.session_id,
      direction: message.direction,
      message_type: message.message_type,
      payload_size: message.payload_size,
      payload_preview: message.payload_preview,
      sequence_number: message.sequence_number,
      timestamp: message.timestamp,
      is_truncated: message.is_truncated,
      is_masked: message.is_masked,
      is_compressed: message.is_compressed,
      is_fragmented: message.is_fragmented,
      opcode: message.opcode,
      session: %{upstream_url: session.upstream_url}
    }
  end

  @doc """
  Inserts one certificate (SSL) error for `tenant`.

  The SSL errors tab bounds its list query on the UUIDv7 id (insert time)
  while its live predicate compares `occurred_at`, so a test that wants the
  two to agree should leave `occurred_at` near now, as the recorder does.
  """
  def create_certificate_error(tenant, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          tenant_id: tenant_id(tenant),
          host: "api.example.test",
          port: 443,
          error_direction: :upstream,
          error_type: :unknown_ca,
          error_message: "unable to get local issuer certificate",
          occurred_at: DateTime.utc_now()
        },
        Map.new(attrs)
      )

    CertificateError
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: attrs.tenant_id)
  end

  @doc """
  Inserts one inbound connection for `tenant`.

  `close_reason` and `disconnected_at` are not on the create action — they
  belong to the close — so a test that wants a closed connection has them
  forced on afterwards.
  """
  def create_inbound_connection(tenant, attrs \\ %{}) do
    attrs = Map.new(attrs)
    {close_reason, attrs} = Map.pop(attrs, :close_reason)
    {disconnected_at, attrs} = Map.pop(attrs, :disconnected_at)
    {bytes, attrs} = pop_bytes(attrs)
    # The recorder writes the TLS facts; the create action does not take them.
    {tls_version, attrs} = Map.pop(attrs, :tls_version)
    {key_exchange, attrs} = Map.pop(attrs, :key_exchange)
    {offered_pq, attrs} = Map.pop(attrs, :client_offered_post_quantum)
    {client_id, attrs} = Map.pop(attrs, :client_id)
    {would_refuse, attrs} = Map.pop(attrs, :key_exchange_would_refuse)
    {sni_hostname, attrs} = Map.pop(attrs, :sni_hostname)

    attrs =
      Map.merge(
        %{
          tenant_id: tenant_id(tenant),
          connection_id: to_string(System.unique_integer([:positive])),
          connection_type: "https",
          client_ip: "127.0.0.1",
          client_port: 54_321,
          target_host: "api.example.test",
          target_port: 443,
          connected_at: DateTime.utc_now()
        },
        attrs
      )

    InboundConnection
    |> Ash.Changeset.for_create(:create, attrs)
    |> force_attribute(:close_reason, close_reason)
    |> force_attribute(:disconnected_at, disconnected_at)
    |> force_attribute(:tls_version, tls_version)
    |> force_attribute(:key_exchange, key_exchange)
    |> force_attribute(:client_offered_post_quantum, offered_pq)
    |> force_attribute(:client_id, client_id)
    |> force_attribute(:key_exchange_would_refuse, would_refuse)
    |> force_attribute(:sni_hostname, sni_hostname)
    |> force_bytes(bytes)
    |> Ash.create!(authorize?: false, tenant: attrs.tenant_id)
  end

  @doc """
  Rebuilds `connection` in the shape `ConnectionRecorder` broadcasts on open.

  A live row arrives as a plain map rather than the database row, and the
  recorder notes that both sides must carry every recorded field. An open
  connection has not closed yet, so `disconnected_at` and `close_reason` are
  nil — which is exactly what a close-reason filter has to reckon with.
  """
  def inbound_connection_broadcast_shape(connection) do
    %{
      id: to_string(connection.id),
      connection_id: connection.connection_id,
      # As the recorder sends it: the attribute is an Ash atom, the stored
      # column is text, and the recorder stringifies on the way out so a live
      # row can match the tab's Type filter.
      connection_type: to_string(connection.connection_type),
      client_ip: connection.client_ip,
      client_port: connection.client_port,
      target_host: connection.target_host,
      target_port: connection.target_port,
      tls_version: connection.tls_version,
      cipher_suite: connection.cipher_suite,
      alpn_protocol: connection.alpn_protocol,
      sni_hostname: connection.sni_hostname,
      tls_session_resumed: connection.tls_session_resumed,
      key_exchange: connection.key_exchange,
      client_offered_post_quantum: connection.client_offered_post_quantum,
      proxy_cert_fingerprint: connection.proxy_cert_fingerprint,
      proxy_cert_subject: connection.proxy_cert_subject,
      proxy_cert_valid_until: connection.proxy_cert_valid_until,
      server_cert_fingerprint: connection.server_cert_fingerprint,
      server_cert_subject: connection.server_cert_subject,
      server_cert_issuer: connection.server_cert_issuer,
      handshake_duration_us: connection.handshake_duration_us,
      auth_method: connection.auth_method,
      tls_to_proxy: connection.tls_to_proxy,
      client_cert_fingerprint: connection.client_cert_fingerprint,
      client_id: connection.client_id && to_string(connection.client_id),
      client_display_name: nil,
      local_ip: connection.local_ip,
      local_port: connection.local_port,
      instance_id: connection.instance_id,
      connected_at: connection.connected_at,
      disconnected_at: connection.disconnected_at,
      close_reason: connection.close_reason
    }
  end

  @doc """
  Inserts one outbound connection for `tenant`.

  As with the inbound one, `close_reason` and `disconnected_at` belong to the
  close rather than the create action, so a closed connection has them forced
  on afterwards.
  """
  def create_outbound_connection(tenant, attrs \\ %{}) do
    attrs = Map.new(attrs)
    {close_reason, attrs} = Map.pop(attrs, :close_reason)
    {disconnected_at, attrs} = Map.pop(attrs, :disconnected_at)
    {bytes, attrs} = pop_bytes(attrs)
    # Written by the recorder from the handshake; not on the create action.
    {key_exchange, attrs} = Map.pop(attrs, :key_exchange)
    {would_refuse, attrs} = Map.pop(attrs, :key_exchange_would_refuse)
    {offered, attrs} = Map.pop(attrs, :key_exchange_offered)

    attrs =
      Map.merge(
        %{
          tenant_id: tenant_id(tenant),
          pool_type: :http1,
          host: "api.example.test",
          port: 443,
          connection_type: :https,
          connected_at: DateTime.utc_now()
        },
        attrs
      )

    OutboundConnection
    |> Ash.Changeset.for_create(:create, attrs)
    |> force_attribute(:close_reason, close_reason)
    |> force_attribute(:disconnected_at, disconnected_at)
    |> force_attribute(:key_exchange, key_exchange)
    |> force_attribute(:key_exchange_would_refuse, would_refuse)
    |> force_attribute(:key_exchange_offered, offered)
    |> force_bytes(bytes)
    |> Ash.create!(authorize?: false, tenant: attrs.tenant_id)
  end

  @doc """
  Rebuilds `connection` in the shape `ConnectionRecorder` broadcasts on an
  outbound open: a plain map, with the pool and connection types stringified
  as the recorder sends them so a live row can match the tab's selects.
  """
  def outbound_connection_broadcast_shape(connection) do
    %{
      id: to_string(connection.id),
      pool_type: to_string(connection.pool_type),
      host: connection.host,
      port: connection.port,
      connection_type: to_string(connection.connection_type),
      tls_version: connection.tls_version,
      cipher_suite: connection.cipher_suite,
      alpn_protocol: connection.alpn_protocol,
      tls_session_resumed: connection.tls_session_resumed,
      key_exchange: connection.key_exchange,
      server_cert_fingerprint: connection.server_cert_fingerprint,
      server_cert_subject: connection.server_cert_subject,
      server_cert_issuer: connection.server_cert_issuer,
      server_cert_key_type: connection.server_cert_key_type,
      server_cert_key_size: connection.server_cert_key_size,
      handshake_duration_us: connection.handshake_duration_us,
      max_concurrent_streams: connection.max_concurrent_streams,
      initial_window_size: connection.initial_window_size,
      server_cert_san: connection.server_cert_san,
      connected_at: connection.connected_at,
      disconnected_at: connection.disconnected_at,
      close_reason: connection.close_reason
    }
  end

  @doc """
  Removes every inbound connection belonging to `tenant`.
  """
  def delete_inbound_connections(tenant) do
    import Ecto.Query, only: [from: 2]

    Alternera.Repo.delete_all(
      from(c in "inbound_connections",
        where: c.tenant_id == type(^tenant_id(tenant), :binary_id)
      )
    )

    :ok
  end

  @doc """
  Removes every certificate error belonging to `tenant`.
  """
  def delete_certificate_errors(tenant) do
    import Ecto.Query, only: [from: 2]

    Alternera.Repo.delete_all(
      from(e in "certificate_errors",
        where: e.tenant_id == type(^tenant_id(tenant), :binary_id)
      )
    )

    :ok
  end

  @doc """
  Removes every WebSocket session belonging to `tenant`.
  """
  def delete_ws_sessions(tenant) do
    import Ecto.Query, only: [from: 2]

    Alternera.Repo.delete_all(
      from(s in "websocket_sessions",
        where: s.tenant_id == type(^tenant_id(tenant), :binary_id)
      )
    )

    :ok
  end

  @doc """
  Removes every WebSocket message belonging to `tenant`'s sessions.
  """
  def delete_ws_messages(tenant) do
    import Ecto.Query, only: [from: 2]

    Alternera.Repo.delete_all(
      from(m in "websocket_messages",
        where: m.tenant_id == type(^tenant_id(tenant), :binary_id)
      )
    )

    :ok
  end

  defp tenant_id(%{id: id}), do: id
  defp tenant_id(id) when is_binary(id), do: id
end
