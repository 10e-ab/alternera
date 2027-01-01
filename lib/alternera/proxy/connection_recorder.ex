defmodule Alternera.Proxy.ConnectionRecorder do
  @moduledoc """
  Async recording of inbound and outbound proxy connections.

  A row and the changes to it are queued in `ConnectionBuffer`, which writes
  them in batches. Without the buffer (`connection_buffer_enabled: false`, or
  its flusher gone) each write runs on a process of its own, in order per row
  (`spawn_followup_writer/3`). Neither blocks the connection handler or pool
  operations, but for a new client connection while the buffer is past its
  watermark (`ConnectionBuffer.hold_producer/1`).
  """

  require Logger
  import Ecto.Query

  alias Alternera.Proxy.ConnectionBuffer
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Proxy.RecordingTasks
  alias Alternera.Proxy.Representable
  alias Alternera.SSL.KeyExchange
  alias Alternera.SSL.KeyExchangePolicy
  alias Alternera.StreamTypes
  alias Alternera.TrafficRepo

  # What a peer writes in its handshake, with the most characters kept of it.
  # `server_cert_san` is long in an ordinary certificate.
  @peer_text [
    sni_hostname: 255,
    alpn_protocol: 255,
    proxy_cert_subject: 1_000,
    server_cert_subject: 1_000,
    server_cert_issuer: 1_000,
    server_cert_san: 20_000
  ]

  # The peer chooses these bytes. A NUL or a byte that is not UTF-8 would
  # lose the row (PostgreSQL refuses it) and take down an open Connections
  # tab (its diff is JSON), so each is written as `\xHH`, for the row and
  # the broadcast alike.
  defp printable(attrs) do
    Enum.reduce(@peer_text, attrs, fn {field, most}, attrs ->
      case attrs do
        %{^field => text} when is_binary(text) ->
          Map.put(attrs, field, text |> Representable.term() |> String.slice(0, most))

        _absent ->
          attrs
      end
    end)
  end

  # --- Inbound connections (client → proxy) ---

  @doc """
  Record a new inbound connection. Returns the generated UUID, or nil when the
  database is away, the buffer is full and the tenant's `database_outage_policy`
  lets its traffic pass unrecorded. The row is written after this returns.

  The caller puts either answer in `auth_info.inbound_connection_id`: a key
  that is there says the connection has been through here, nil or not, and
  later steps of the same connection do not record it again
  (`recorded_inbound/2`).
  """
  @spec record_inbound_open(map()) :: binary() | nil
  def record_inbound_open(attrs) do
    tenant_id = attrs[:tenant_id]

    if is_binary(tenant_id) and ConnectionBuffer.available?() and
         ConnectionBuffer.hold_producer(tenant_id) == :shed,
       do: nil,
       else: do_record_inbound_open(attrs)
  end

  defp do_record_inbound_open(attrs) do
    attrs = printable(attrs)
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()
    would_refuse = inbound_would_refuse(attrs)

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
        instance_id: Alternera.InstanceIdentity.id(),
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
      |> maybe_put(:local_ip, attrs[:local_ip])
      |> maybe_put(:local_port, attrs[:local_port])
      |> maybe_put(:tls_session_resumed, attrs[:tls_session_resumed])
      |> maybe_put(:key_exchange, attrs[:key_exchange])
      |> maybe_put(:client_offered_post_quantum, attrs[:client_offered_post_quantum])
      |> maybe_put(:key_exchange_would_refuse, would_refuse)
      |> maybe_put(:client_id, dump_uuid(attrs[:client_id]))
      # Feature 029 (secure ingress): proxy-leg TLS + pinned client cert.
      |> maybe_put(:tls_to_proxy, attrs[:tls_to_proxy])
      |> maybe_put(:client_cert_fingerprint, attrs[:client_cert_fingerprint])

    write_open(:inbound, id, db_record, attrs[:tenant_id])

    # Broadcast for real-time UI — include all fields the table select expects
    broadcast_inbound_event(
      attrs[:tenant_id],
      {:inbound_open,
       %{
         id: id,
         connection_id: attrs[:connection_id],
         # Callers pass an atom (:https, :http2). The row above stores it as
         # text, so the list query returns a string; a live row carrying the
         # atom could never match the tab's Type filter, which compares
         # against the select's string value.
         connection_type: to_string(attrs[:connection_type]),
         client_ip: attrs[:client_ip],
         client_port: attrs[:client_port],
         target_host: attrs[:target_host],
         target_port: attrs[:target_port],
         tls_version: attrs[:tls_version],
         cipher_suite: attrs[:cipher_suite],
         alpn_protocol: attrs[:alpn_protocol],
         sni_hostname: attrs[:sni_hostname],
         tls_session_resumed: attrs[:tls_session_resumed],
         key_exchange: attrs[:key_exchange],
         client_offered_post_quantum: attrs[:client_offered_post_quantum],
         key_exchange_would_refuse: would_refuse,
         proxy_cert_fingerprint: attrs[:proxy_cert_fingerprint],
         proxy_cert_subject: attrs[:proxy_cert_subject],
         server_cert_fingerprint: attrs[:server_cert_fingerprint],
         server_cert_subject: attrs[:server_cert_subject],
         server_cert_issuer: attrs[:server_cert_issuer],
         handshake_duration_us: attrs[:handshake_duration_us],
         auth_method: attrs[:auth_method],
         # Feature 029: without these keys live rows would diverge from
         # DB-loaded rows (both sides must carry every recorded field).
         tls_to_proxy: attrs[:tls_to_proxy],
         client_cert_fingerprint: attrs[:client_cert_fingerprint],
         # display_name is broadcast-only (live rows show the name without a
         # DB roundtrip); persisted rows resolve it via a clients join.
         client_id: attrs[:client_id],
         client_display_name: attrs[:client_display_name],
         local_ip: attrs[:local_ip],
         local_port: attrs[:local_port],
         connected_at: now,
         disconnected_at: nil,
         close_reason: nil
       }}
    )

    id
  end

  @doc """
  The inbound row of a connection: what an earlier step of it left in
  `auth_info.inbound_connection_id`, or the answer of `record` when no step
  has recorded the connection yet. A connection that was shed has the key
  with nil: recording it again would count it twice, or write a row without
  the facts of its TLS handshake.
  """
  @spec recorded_inbound(map(), (-> binary() | nil)) :: binary() | nil
  def recorded_inbound(%{inbound_connection_id: id}, _record), do: id
  def recorded_inbound(_auth_info, record), do: record.()

  @doc """
  Insert a TLS-leg inbound row whose recording was DEFERRED at handshake
  (feature 029): with no client certificate there is no tenant yet, and
  `inbound_connections.tenant_id` is NOT NULL — an insert at handshake would
  be rejected by the database and the row silently lost. The TLS accept path
  instead carries the handshake-time transport facts as `{:pending, attrs}`
  and calls this once per-request auth has named the tenant (mirroring the
  plain leg, which also records only after auth). An already-recorded id
  (or nil) passes through unchanged.
  """
  @spec materialize_pending_inbound(
          {:pending, map()} | binary() | nil,
          binary(),
          String.t() | nil,
          map() | nil
        ) :: binary() | nil
  def materialize_pending_inbound({:pending, attrs}, tenant_id, auth_method, auth_info) do
    record_inbound_open(
      attrs
      |> Map.put(:tenant_id, tenant_id)
      |> Map.put(:auth_method, auth_method)
      |> Map.merge(client_attrs(auth_info))
    )
  end

  def materialize_pending_inbound(inbound_id, _tenant_id, _auth_method, _auth_info),
    do: inbound_id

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

    fields =
      [
        disconnected_at: now,
        close_reason: reason_str,
        updated_at: now
      ]
      |> maybe_add_stat(:total_request_count, stats[:request_count])
      |> maybe_add_stat(:bytes_sent, stats[:bytes_sent])
      |> maybe_add_stat(:bytes_received, stats[:bytes_received])
      |> maybe_add_stat(:streams_refused_count, stats[:streams_refused])
      |> maybe_add_refusal_reasons(stats[:streams_refused_reasons])
      # Diagnostics: nil-skipping (not zero-skipping — 0ms is a real value)
      |> maybe_add_field(:time_to_first_request_ms, stats[:time_to_first_request_ms])
      |> maybe_add_field(:idle_ms_at_close, stats[:idle_ms_at_close])
      |> maybe_add_field(:client_max_concurrent_streams, stats[:client_max_concurrent_streams])
      |> maybe_add_field(:client_initial_window_size, stats[:client_initial_window_size])
      |> maybe_add_field(:close_initiator, stats[:close_initiator])
      |> maybe_add_field(:goaway_error_code, stats[:goaway_error_code])
      # A TLS-leg row is opened at handshake, before the CONNECT names a
      # target; a tunnel that is refused or fails to dial closes it with
      # the target it asked for.
      |> maybe_add_field(:target_host, stats[:target_host])
      |> maybe_add_field(:target_port, stats[:target_port])

    event =
      {:inbound_close,
       %{
         id: id,
         disconnected_at: now,
         close_reason: reason_str,
         total_request_count: stats[:request_count],
         bytes_sent: stats[:bytes_sent],
         bytes_received: stats[:bytes_received]
       }}

    write_close(:inbound, id, known_tenant_id, fields, event)
    :ok
  end

  @doc """
  One-shot flush of the client-advertised HTTP/2 SETTINGS onto the inbound
  row, as soon as the client's SETTINGS frame arrives — so ACTIVE
  connections show them in the Monitor, not just closed ones (the close
  write carries them again, harmlessly). Never touches a closed row.
  """
  @spec update_inbound_client_settings(binary(), integer() | nil, integer() | nil) :: :ok
  def update_inbound_client_settings(id, max_streams, window_size) when is_binary(id) do
    updates =
      []
      |> maybe_add_field(:client_max_concurrent_streams, max_streams)
      |> maybe_add_field(:client_initial_window_size, window_size)

    if updates != [] do
      updates = updates ++ [updated_at: DateTime.utc_now()]

      if not buffered?(:inbound, id, {:open_only, Map.new(updates), "inbound settings"}) do
        spawn_followup_writer(id, "inbound client-settings flush", fn ->
          dumped_id = Ecto.UUID.dump!(id)

          from(c in "inbound_connections",
            where: c.id == ^dumped_id and is_nil(c.disconnected_at)
          )
          |> TrafficRepo.update_all(set: updates)
        end)
      end
    end

    :ok
  end

  @doc """
  Mid-life flush of a connection's stream-refusal counters (H2 inbound).

  Long-lived H2 connections would otherwise only surface their refusals at
  disconnect. Called debounced from the codec (at most one write per
  connection per flush interval, and only when refusals occurred), with the
  ABSOLUTE totals so far — the write is idempotent, not incremental.
  """
  @spec update_inbound_stream_refusals(binary(), non_neg_integer(), map()) :: :ok
  def update_inbound_stream_refusals(id, count, reasons) when is_binary(id) do
    fields = %{
      streams_refused_count: count,
      streams_refused_reasons: reasons,
      updated_at: DateTime.utc_now()
    }

    if not buffered?(:inbound, id, {:open_only, fields, "inbound stream refusals"}),
      do: write_stream_refusals(id, count, fields)

    :ok
  end

  defp write_stream_refusals(id, count, fields) do
    spawn_followup_writer(id, "inbound stream-refusal flush", fn ->
      dumped_id = Ecto.UUID.dump!(id)

      # Writers are independent unordered spawns (with sleep-backoff retries),
      # so a delayed flush can execute AFTER the close write or a later flush.
      # Guard against stale last-write-wins overwrites: never touch a closed
      # row (the close write carries the final totals) and never lower the
      # counter (counts are monotonic within a connection).
      from(c in "inbound_connections",
        where:
          c.id == ^dumped_id and is_nil(c.disconnected_at) and
            c.streams_refused_count < ^count
      )
      |> TrafficRepo.update_all(set: Map.to_list(fields))
    end)
  end

  @doc """
  Stamp a connection's authentication outcome once it is actually
  established.

  The TLS leg (feature 029) opens its inbound row at handshake time, but a
  client whose `auth_match` is `:all` with `:password` selected still
  owes credentials on the first request head — until those arrive, the row
  must not claim the connection was authenticated. Called only on success,
  so a connection that never authenticates keeps an unattributed row.
  """
  @spec update_inbound_auth(binary(), String.t() | nil, map() | nil) :: :ok
  def update_inbound_auth(id, auth_method, auth_info) when is_binary(id) do
    # inbound_connections carries only client_id (no display name), and
    # raw table writes take dumped UUIDs — exactly like record_inbound_open/1.
    client_id = auth_info |> client_attrs() |> Map.get(:client_id)

    updates =
      []
      |> maybe_add_field(:auth_method, auth_method)
      |> maybe_add_field(:client_id, dump_uuid(client_id))

    updates = if updates != [], do: updates ++ [updated_at: DateTime.utc_now()], else: []

    if updates != [] and
         not buffered?(:inbound, id, {:open_only, Map.new(updates), "inbound auth stamp"}) do
      spawn_followup_writer(id, "inbound auth stamp", fn ->
        dumped_id = Ecto.UUID.dump!(id)

        {updated, _} =
          from(c in "inbound_connections",
            where: c.id == ^dumped_id and is_nil(c.disconnected_at)
          )
          |> TrafficRepo.update_all(set: updates)

        # Ordered behind the insert, so zero rows is not a race any more: the
        # row is gone, or already closed. Either way this connection's
        # attribution is lost and the row will read as unauthenticated —
        # never let that happen silently.
        if updated == 0 do
          Logger.warning(
            "[ConnectionRecorder] inbound auth stamp matched no open row for #{id}; " <>
              "the connection will be recorded without its client"
          )
        end
      end)
    end

    :ok
  end

  # --- Outbound connections (proxy → upstream) ---

  @doc """
  Record a new outbound connection. Returns the generated UUID, or `nil` when
  the dial carries no tenant to attribute the row to.

  `outbound_connections.tenant_id` is the partition key and NOT NULL, so a
  dial with no tenant — or with a non-UUID id, which `dump_uuid/1` reports
  and nils — can only produce a row the database rejects with 23502. Skipping
  the write buys nothing back (the row is unrecoverable either way) and costs
  one guaranteed-poison insert per connection; the inbound side defers its
  insert until auth names a tenant for the same reason. Both callers already
  treat a nil record id as "nothing to close".
  """
  @spec record_outbound_open(map()) :: binary() | nil
  def record_outbound_open(attrs) do
    case dump_uuid(attrs[:tenant_id]) do
      nil -> nil
      tenant_id -> do_record_outbound_open(attrs, tenant_id)
    end
  end

  defp do_record_outbound_open(attrs, tenant_id) do
    attrs = printable(attrs)
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()
    would_refuse = outbound_would_refuse(attrs)
    # The groups the dial's hello offered, read from its socket by the
    # connector (`KeyExchange.offered_names/1`): what the handshake ran
    # with, whatever set it (the tenant's policy, a plugin's own options).
    offered = attrs[:key_exchange_offered]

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
        tenant_id: tenant_id,
        instance_id: Alternera.InstanceIdentity.id(),
        inserted_at: now,
        updated_at: now
      }
      |> maybe_put(:initial_window_size, attrs[:initial_window_size])
      |> maybe_put(:tcp_connect_duration_us, attrs[:tcp_connect_duration_us])
      |> maybe_put(:server_cert_san, attrs[:server_cert_san])
      |> maybe_put(:tls_session_resumed, attrs[:tls_session_resumed])
      |> maybe_put(:key_exchange, attrs[:key_exchange])
      |> maybe_put(:key_exchange_would_refuse, would_refuse)
      |> maybe_put(:key_exchange_offered, offered)

    write_open(:outbound, id, db_record, attrs[:tenant_id])

    # Broadcast for real-time UI — include all fields the table select expects
    broadcast_outbound_event(
      attrs[:tenant_id],
      {:outbound_open,
       %{
         id: id,
         # Stringified for the same reason as the inbound broadcast above:
         # the stored row is text, and the tab's Pool Type and Type filters
         # compare against the select's string value.
         pool_type: to_string(attrs[:pool_type]),
         host: attrs[:host],
         port: attrs[:port],
         connection_type: to_string(attrs[:connection_type]),
         tls_version: attrs[:tls_version],
         cipher_suite: attrs[:cipher_suite],
         alpn_protocol: attrs[:alpn_protocol],
         tls_session_resumed: attrs[:tls_session_resumed],
         key_exchange: attrs[:key_exchange],
         key_exchange_would_refuse: would_refuse,
         key_exchange_offered: offered,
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

    fields =
      [
        disconnected_at: now,
        close_reason: reason_str,
        updated_at: now
      ]
      |> maybe_add_stat(:total_request_count, stats[:request_count])
      |> maybe_add_stat(:bytes_sent, stats[:bytes_sent])
      |> maybe_add_stat(:bytes_received, stats[:bytes_received])
      |> maybe_add_stat(:connection_reuse_count, stats[:connection_reuse_count])
      |> maybe_add_field(:goaway_error_code, stats[:goaway_error_code])

    event =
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

    write_close(:outbound, id, known_tenant_id, fields, event)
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
  # Connection rows must not be silently lost to transient failures — not just
  # pool-checkout drops (DBConnection.ConnectionError), but any transient
  # SQLSTATE class (deadlock, resource exhaustion, shutdown — see
  # RecordingRetry.classify/1). A fresh attempt after a short backoff usually
  # lands; only permanent data rejections (poison) and exhausted retries are
  # given up on, and both are logged loudly (L1.6,
  # docs/design/WS_RECORDER_DROP_RETHINK.md). The ladder itself is
  # RecordingRetry.direct_backoffs_ms/0 — one policy for every direct writer,
  # tunable by config, rather than a fourth private copy of the same list.

  # id -> pid of the writer inserting that row. Owned by
  # `RecordingBufferTables`; see `spawn_open_writer/3`.
  @open_writer_table :connection_recorder_open_writers

  # How long a follow-up writer waits for its row's insert to finish before
  # giving up on ordering and running anyway. Sized above the insert writer's
  # own worst case (5 attempts, each able to sit in the DBConnection queue up
  # to `queue_target`, plus 1.6s of backoff sleeps).
  @open_writer_wait_ms 30_000

  @doc false
  @spec ets_table_specs() :: [{atom(), list()}]
  def ets_table_specs do
    [{@open_writer_table, [:named_table, :public, :set, {:write_concurrency, true}]}]
  end

  # A new row: queued in the buffer, or inserted from a process of its own. A
  # row without a tenant is one the database refuses (the partition key is
  # NOT NULL), so it is kept out of a batch it would only hold up.
  defp write_open(table, id, db_record, tenant_id) do
    queued? =
      is_binary(db_record.tenant_id) and ConnectionBuffer.available?() and
        ConnectionBuffer.open(table, db_record, tenant_id) == :ok

    if not queued? do
      spawn_open_writer(id, "#{table} connection insert", fn ->
        # on_conflict: :nothing — the id is client-generated (UUIDv7), so a retry
        # after an insert that landed but whose ack was lost must be a no-op, not
        # a unique_violation misclassified as poison.
        TrafficRepo.insert_all(pg_table(table), [db_record], on_conflict: :nothing)
      end)
    end
  end

  # Whether a change to the row of `id` was left to the buffer. A row that
  # still waits there has its changes there too, flusher or not; one that a
  # writer of its own is inserting keeps to that path, which waits for it.
  defp buffered?(table, id, change) do
    dumped_id = Ecto.UUID.dump!(id)

    (ConnectionBuffer.waiting?(dumped_id) or
       (ConnectionBuffer.available?() and not open_writer?(id))) and
      ConnectionBuffer.change(table, dumped_id, change) == :ok
  end

  defp write_close(table, id, known_tenant_id, fields, event) do
    fields = Map.new(fields)
    tenant_id = dump_uuid(known_tenant_id)

    if not buffered?(table, id, {:close, fields, tenant_id, event}) do
      spawn_followup_writer(id, "#{table} connection close", fn ->
        dumped_id = Ecto.UUID.dump!(id)
        tenant_id = tenant_id || read_tenant(table, dumped_id)
        updated = close_row(pg_table(table), dumped_id, tenant_id, Map.to_list(fields))

        # This runs AFTER the insert writer finished (spawn_followup_writer/3),
        # so no row means the row is never coming: its insert was permanently
        # rejected (already logged) or its partition was dropped under a
        # long-lived connection. Nothing to retry — say so once and carry on to
        # the broadcast, which the live Monitor row needs either way.
        log_missing_row(updated, pg_table(table), id)
        if tenant_id, do: broadcast(table, Ecto.UUID.cast!(tenant_id), event)
      end)
    end

    :ok
  end

  defp read_tenant(table, dumped_id) do
    TrafficRepo.one(from(c in pg_table(table), where: c.id == ^dumped_id, select: c.tenant_id))
  end

  defp pg_table(:inbound), do: "inbound_connections"
  defp pg_table(:outbound), do: "outbound_connections"

  # Writes a close on the connection's row and returns how many rows it found.
  # The tables are partitioned by tenant, then by id: an update that names the
  # tenant goes to one partition, one by id alone to a partition of every
  # tenant. The id alone still decides when the caller's tenant finds no row.
  defp close_row(table, id, nil, updates) do
    {updated, _} = TrafficRepo.update_all(from(c in table, where: c.id == ^id), set: updates)
    updated
  end

  defp close_row(table, id, tenant_id, updates) do
    query = from(c in table, where: c.id == ^id and c.tenant_id == ^tenant_id)

    case TrafficRepo.update_all(query, set: updates) do
      {0, _} -> close_row(table, id, nil, updates)
      {updated, _} -> updated
    end
  end

  # A follow-up writer runs after its insert writer, so a zero-row UPDATE is
  # final information rather than a lost race: the insert was permanently
  # rejected (already logged loudly) or the row's partition was dropped under
  # a connection that outlived its retention. Neither is retriable, and
  # neither is the caller's fault — one line at info, no error, no backoff.
  defp log_missing_row(0, table, id) do
    Logger.info(
      "[ConnectionRecorder] #{table} row #{id} no longer exists; close not recorded " <>
        "(insert rejected, or the partition was dropped under a long-lived connection)"
    )
  end

  defp log_missing_row(_updated, _table, _id), do: :ok

  # The INSERT writer for `id`. Registered before it can run so every later
  # writer for the same row can wait for it — see `spawn_followup_writer/3`.
  #
  # The registration cannot be done inside the spawned process: a close that
  # follows the open by microseconds (an SSRF-refused CONNECT, an immediate
  # econnrefused) could look up the id before the insert process was even
  # scheduled, find nothing, and run out of order — the exact race this
  # exists to close. So the caller registers the pid and only then releases
  # the writer, which deregisters itself when it is done, whatever the
  # outcome.
  defp spawn_open_writer(id, label, fun) when is_binary(id) do
    clients = [self() | Process.get(:"$callers", [])]
    table = open_writer_table()
    slot = RecordingTasks.enter()

    pid =
      spawn(fn ->
        Process.put(:"$callers", clients)

        receive do
          :run ->
            try do
              run_writer_with_retry(label, fun)
            after
              if table, do: :ets.delete(table, id)
              RecordingTasks.leave(slot)
            end
        end
      end)

    if table, do: :ets.insert(table, {id, pid})
    send(pid, :run)
    :ok
  end

  # A writer that UPDATES an existing row: it runs only once that row's
  # insert writer has finished.
  #
  # Open and close (and the auth stamp, and the mid-life flushes) are
  # independent spawns, so without this a close could win the race and update
  # nothing — leaving the row "open" forever, silently, because a zero-row
  # UPDATE is indistinguishable from success. Waiting means a zero-row result
  # is now MEANINGFUL: the insert is finished, so the row either exists or
  # never will (permanently rejected insert, or a partition dropped under a
  # long-lived connection). Callers report that themselves; nothing retries a
  # row that is not coming.
  defp spawn_followup_writer(id, label, fun) when is_binary(id) do
    clients = [self() | Process.get(:"$callers", [])]
    slot = RecordingTasks.enter()

    spawn(fn ->
      Process.put(:"$callers", clients)

      try do
        await_open_writer(id, label)
        run_writer_with_retry(label, fun)
      after
        RecordingTasks.leave(slot)
      end
    end)

    :ok
  end

  defp open_writer?(id) do
    table = open_writer_table()
    table != nil and :ets.member(table, id)
  end

  defp await_open_writer(id, label) do
    with table when table != nil <- open_writer_table(),
         [{^id, pid}] <- :ets.lookup(table, id) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      after
        @open_writer_wait_ms ->
          Process.demonitor(ref, [:flush])

          Logger.warning(
            "[ConnectionRecorder] #{label} waited #{@open_writer_wait_ms}ms for the row's " <>
              "insert and gave up; running unordered"
          )
      end
    else
      _ -> :ok
    end
  end

  # nil when the table does not exist — RecordingBufferTables owns it, and a
  # standalone/unit context may not have started it. Writers then behave as
  # they did before ordering existed rather than crashing the data plane.
  defp open_writer_table do
    case :ets.whereis(@open_writer_table) do
      :undefined -> nil
      _tid -> @open_writer_table
    end
  end

  defp run_writer_with_retry(label, fun) do
    case RecordingRetry.run_with_retry(fun) do
      {:ok, result} ->
        result

      {:error, class, error} ->
        RecordingRetry.log_lost_row("[ConnectionRecorder]", label, class, error)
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

  # `true` when the key exchange policy for the host is Require in
  # report-only mode and the connection is not post-quantum, else `nil` (no
  # column written). An outbound row names its host; an inbound one its SNI,
  # else the host it was for. An inbound leg the policy cannot act on is
  # never marked: passthrough (the client's TLS is with the upstream) and the
  # secure ingress's own TLS (its tenant is known only after the handshake).
  defp outbound_would_refuse(attrs),
    do: would_refuse(attrs[:tenant_id], :upstream, attrs[:host], attrs)

  defp inbound_would_refuse(%{connection_type: :passthrough}), do: nil
  defp inbound_would_refuse(%{tls_to_proxy: true}), do: nil

  # The reverse door passes the mode its handshake ran under: a site's own
  # setting is known only there (`KeyExchangePolicy.site_mode/3`).
  defp inbound_would_refuse(%{key_exchange_mode: mode} = attrs) when is_atom(mode) do
    if KeyExchangePolicy.would_refuse?(
         mode,
         KeyExchange.kind(attrs[:tls_version], attrs[:key_exchange])
       ),
       do: true
  end

  defp inbound_would_refuse(attrs),
    do:
      would_refuse(attrs[:tenant_id], :client, attrs[:sni_hostname] || attrs[:target_host], attrs)

  defp would_refuse(tenant_id, direction, host, attrs) when is_binary(tenant_id) do
    mode = KeyExchangePolicy.mode(tenant_id, direction, host)

    if KeyExchangePolicy.would_refuse?(
         mode,
         KeyExchange.kind(attrs[:tls_version], attrs[:key_exchange])
       ),
       do: true
  end

  defp would_refuse(_tenant_id, _direction, _host, _attrs), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Like maybe_add_stat but only skips nil — 0 is a legitimate recorded value
  # for timing fields (a request within the same millisecond as connect).
  defp maybe_add_field(updates, _key, nil), do: updates
  defp maybe_add_field(updates, key, value), do: updates ++ [{key, value}]

  # RFC 9113 §7 error code names, for goaway_error_code recording (used by
  # both the inbound codec and the upstream holder).
  @h2_error_names %{
    0x0 => "NO_ERROR",
    0x1 => "PROTOCOL_ERROR",
    0x2 => "INTERNAL_ERROR",
    0x3 => "FLOW_CONTROL_ERROR",
    0x4 => "SETTINGS_TIMEOUT",
    0x5 => "STREAM_CLOSED",
    0x6 => "FRAME_SIZE_ERROR",
    0x7 => "REFUSED_STREAM",
    0x8 => "CANCEL",
    0x9 => "COMPRESSION_ERROR",
    0xA => "CONNECT_ERROR",
    0xB => "ENHANCE_YOUR_CALM",
    0xC => "INADEQUATE_SECURITY",
    0xD => "HTTP_1_1_REQUIRED"
  }

  @doc "RFC 9113 §7 name for an HTTP/2 error code (hex string for unknown codes)."
  @spec h2_error_name(non_neg_integer()) :: String.t()
  def h2_error_name(code) when is_integer(code) do
    Map.get(@h2_error_names, code, "0x" <> Integer.to_string(code, 16))
  end

  @doc """
  Local (proxy-side) address attrs for `record_inbound_open/1` — which
  listener address the client actually connected to. Useful with IP-bound
  tenants (multiple listener addresses on one host). `%{}` if unavailable.
  """
  @spec local_addr_attrs(term()) :: map()
  def local_addr_attrs(nil), do: %{}

  def local_addr_attrs(socket) do
    sockname = if is_port(socket), do: :inet.sockname(socket), else: :ssl.sockname(socket)

    case sockname do
      {:ok, {ip, port}} -> %{local_ip: ip |> :inet.ntoa() |> to_string(), local_port: port}
      _ -> %{}
    end
  end

  @doc """
  Client attribution attrs for `record_inbound_open/1`, from the
  Authenticator's `auth_info` map (which carries `:client_id` alongside
  `:display_name`). Merge like `local_addr_attrs/1`. `%{}` when auth never
  resolved a user, so the row's fields stay nil (unknown), never fabricated.
  """
  @spec client_attrs(map() | nil) :: map()
  def client_attrs(%{client_id: client_id} = auth_info)
      when is_binary(client_id) do
    %{
      client_id: client_id,
      client_display_name: Map.get(auth_info, :display_name)
    }
  end

  def client_attrs(_), do: %{}

  @doc """
  Kernel-maintained wire-level byte counters for an open socket, as a stats
  map for `record_*_close/3` (`%{bytes_sent: n, bytes_received: n}`).

  Must be called BEFORE the socket is closed. Returns `%{}` when the socket
  is nil or already dead (the row then keeps its default, same as before).

  For TLS sockets these are ciphertext bytes — TLS records and handshake
  included — so they run slightly above payload-level counts.
  """
  @spec socket_byte_stats(term(), :tcp | :tls) :: map()
  def socket_byte_stats(nil, _transport), do: %{}

  def socket_byte_stats(socket, transport) do
    case read_socket_stats(socket, transport) do
      {:ok, stats} ->
        %{
          bytes_sent: Keyword.get(stats, :send_oct, 0),
          bytes_received: Keyword.get(stats, :recv_oct, 0)
        }

      _ ->
        %{}
    end
  end

  # Stats are best-effort, but a RAISE would take the whole connection-close
  # path with it and leave the row never closed. Only the transport call is
  # guarded, and only for the ways a transport can fail to answer: a custom
  # `cb_info` module that does not export `getstat/2` raises rather than
  # returning `{:error, _}` (the class of defect that made TlsInTlsCb's
  # missing `shutdown/2` a fatal TLS alert). Anything else still crashes
  # loudly, and the stacktrace is logged so the culprit is locatable.
  defp read_socket_stats(socket, transport) do
    case transport do
      :tcp -> :inet.getstat(socket, [:send_oct, :recv_oct])
      :tls -> :ssl.getstat(socket, [:send_oct, :recv_oct])
    end
  rescue
    e in [UndefinedFunctionError, FunctionClauseError, ArgumentError] ->
      Logger.warning(
        "[ConnectionRecorder] socket byte stats unavailable on #{inspect(transport)}: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      :error
  end

  defp maybe_add_stat(updates, _key, nil), do: updates
  defp maybe_add_stat(updates, _key, 0), do: updates
  defp maybe_add_stat(updates, key, value), do: updates ++ [{key, value}]

  defp maybe_add_refusal_reasons(updates, reasons) when is_map(reasons) and map_size(reasons) > 0,
    do: updates ++ [{:streams_refused_reasons, reasons}]

  defp maybe_add_refusal_reasons(updates, _), do: updates

  defp stringify_reason(reason) when is_atom(reason), do: to_string(reason)
  defp stringify_reason(reason) when is_binary(reason), do: reason
  defp stringify_reason({:shutdown, reason}) when is_atom(reason), do: to_string(reason)
  defp stringify_reason(reason), do: inspect(reason)

  # --- StreamBuffer broadcasts ---

  @doc false
  # The live event of a connection, for the buffer as well.
  @spec broadcast(:inbound | :outbound, String.t() | nil, tuple()) :: :ok
  def broadcast(:inbound, tenant_id, event), do: broadcast_inbound_event(tenant_id, event)
  def broadcast(:outbound, tenant_id, event), do: broadcast_outbound_event(tenant_id, event)

  defp broadcast_inbound_event(nil, _message), do: :ok

  defp broadcast_inbound_event(tenant_id, message) do
    tenant_id_str = StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = StreamTypes.inbound_connections(tenant_id_str)
    Alternera.StreamBuffer.add_message(stream_type, message, %{tenant_id: tenant_id_str})
  rescue
    e ->
      Logger.warning(
        "[ConnectionRecorder] failed to broadcast inbound event for tenant #{inspect(tenant_id)}: #{inspect(e)}"
      )

      :ok
  end

  defp broadcast_outbound_event(nil, _message), do: :ok

  defp broadcast_outbound_event(tenant_id, message) do
    tenant_id_str = StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = StreamTypes.outbound_connections(tenant_id_str)
    Alternera.StreamBuffer.add_message(stream_type, message, %{tenant_id: tenant_id_str})
  rescue
    e ->
      Logger.warning(
        "[ConnectionRecorder] failed to broadcast outbound event for tenant #{inspect(tenant_id)}: #{inspect(e)}"
      )

      :ok
  end
end
