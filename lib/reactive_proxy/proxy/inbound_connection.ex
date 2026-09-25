defmodule ReactiveProxy.Proxy.InboundConnection do
  @moduledoc """
  Represents a client TCP connection to the proxy (inbound).

  Created when a client connects, updated with TLS info after SSL handshake,
  and closed when the client disconnects. One inbound connection may serve
  many HTTP exchanges via keep-alive or HTTP/2 multiplexing.
  """

  use Ash.Resource,
    domain: ReactiveProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    primary_read_warning?: false,
    extensions: [AshJsonApi.Resource]

  postgres do
    table "inbound_connections"
    repo ReactiveProxy.Repo

    references do
      reference :tenant, on_delete: :delete
    end

    custom_indexes do
      # Sweeps filter `instance_id = me AND disconnected_at IS NULL` frequently on
      # this large partitioned table (OrphanSweepWorker ~1min cluster-wide,
      # ConnectionCleanupWorker on boot + hourly). Partial index confines them to
      # the small "still open" subset instead of scanning full partitions.
      index [:instance_id, :disconnected_at],
        where: "disconnected_at IS NULL",
        name: "inbound_connections_open_by_instance_idx"

      # The monitor's time window selects connections that were ALIVE during it,
      # not ones opened in it (ConnectionsTab.base_connection_query/4). The id
      # floor prunes weekly partitions for connections opened inside the window;
      # this index serves the other two branches — still open, or closed inside
      # the window — which otherwise seq scan every retained partition
      # (measured on 96k rows: 682ms, against 1.1ms with this index).
      index [:disconnected_at], name: "inbound_connections_disconnected_at_idx"
    end
  end

  json_api do
    derive_filter? false
    derive_sort? false
    type "inbound_connection"

    routes do
      base "/tenants/:tenant_id/inbound-connections"
      index :api_read
      get :read
    end

    default_fields [
      :id,
      :connection_id,
      :connection_type,
      :client_ip,
      :target_host,
      :target_port,
      :tls_version,
      :alpn_protocol,
      :sni_hostname,
      :connected_at,
      :disconnected_at,
      :close_reason,
      :handshake_duration_us,
      :total_request_count,
      :bytes_sent,
      :bytes_received,
      :client_cert_fingerprint,
      :tls_to_proxy,
      :inserted_at
    ]
  end

  code_interface do
    define :create
    define :read
    define :close, args: [:disconnected_at, :close_reason]
    define :update_tls_info
    define :for_tenant, args: [:tenant_id]
  end

  actions do
    read :read do
      primary? true

      pagination offset?: true,
                 keyset?: true,
                 required?: false,
                 default_limit: 100,
                 max_page_size: 250

      prepare ReactiveProxy.Proxy.Preparations.LimitDefaultDateRange
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
      prepare ReactiveProxy.Proxy.Preparations.LimitDefaultDateRange
    end

    create :create do
      primary? true

      accept [
        :connection_id,
        :connection_type,
        :client_ip,
        :client_port,
        :target_host,
        :target_port,
        :connected_at,
        :handshake_duration_us,
        :tenant_id,
        :server_cert_fingerprint,
        :server_cert_subject,
        :server_cert_issuer,
        :auth_method,
        :client_cert_fingerprint,
        :tls_to_proxy
      ]
    end

    update :update_tls_info do
      accept [
        :tls_version,
        :cipher_suite,
        :alpn_protocol,
        :sni_hostname,
        :proxy_cert_fingerprint,
        :proxy_cert_subject,
        :proxy_cert_valid_until,
        :handshake_duration_us,
        :connection_type,
        :server_cert_fingerprint,
        :server_cert_subject,
        :server_cert_issuer,
        :client_cert_fingerprint,
        :tls_to_proxy
      ]
    end

    update :close do
      accept [
        :total_request_count,
        :bytes_sent,
        :bytes_received,
        :streams_refused_count,
        :streams_refused_reasons
      ]

      argument :disconnected_at, :utc_datetime_usec do
        allow_nil? false
      end

      # Free text, like the attribute: see its comment for why this is not an
      # enum.
      argument :close_reason, :string do
        allow_nil? true
      end

      change set_attribute(:disconnected_at, arg(:disconnected_at))
      change set_attribute(:close_reason, arg(:close_reason))
    end

    read :for_tenant do
      argument :tenant_id, :uuid do
        allow_nil? false
      end

      filter expr(tenant_id == ^arg(:tenant_id))

      prepare fn query, _context ->
        Ash.Query.sort(query, id: :desc)
      end

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id)))
    end

    policy action_type([:create, :update]) do
      forbid_if always()
    end
  end

  preparations do
    # Partitioned traffic table: every read must be able to prune partitions.
    # See ReactiveProxy.Proxy.Errors.TimeRangeRequired.
    prepare ReactiveProxy.Proxy.Preparations.RequireTimeRange
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :connection_id, :string do
      description "Internal connection ID from ConnectionTracker"
      allow_nil? false
    end

    attribute :connection_type, :atom do
      description "Detected protocol type"
      constraints one_of: [:http, :https, :http2, :websocket, :passthrough]
      allow_nil? false
    end

    attribute :client_ip, :string do
      description "Client IP address"
      allow_nil? false
    end

    attribute :client_port, :integer do
      description "Client port number"
    end

    attribute :target_host, :string do
      description "Target hostname (for CONNECT tunnels / HTTPS)"
    end

    attribute :target_port, :integer do
      description "Target port (for CONNECT tunnels / HTTPS)"
    end

    # TLS info (client <-> proxy handshake)
    attribute :tls_version, :string do
      description "TLS version negotiated with client (e.g. 'TLS 1.3')"
    end

    attribute :cipher_suite, :string do
      description "Cipher suite negotiated with client"
    end

    attribute :alpn_protocol, :string do
      description "ALPN negotiated protocol (e.g. 'h2', 'http/1.1')"
    end

    attribute :sni_hostname, :string do
      description "SNI hostname from client TLS ClientHello"
    end

    # Proxy certificate served to client
    attribute :proxy_cert_fingerprint, :string do
      description "SHA-256 fingerprint of cert served to client"
    end

    attribute :proxy_cert_subject, :string do
      description "Subject of the proxy certificate served"
    end

    attribute :proxy_cert_valid_until, :utc_datetime do
      description "Expiry of the proxy certificate served"
    end

    # Upstream server certificate (passthrough connections only)
    attribute :server_cert_fingerprint, :string do
      description "SHA-256 fingerprint of upstream server certificate (passthrough only)"
    end

    attribute :server_cert_subject, :string do
      description "Subject of upstream server certificate (passthrough only)"
    end

    attribute :server_cert_issuer, :string do
      description "Issuer of upstream server certificate (passthrough only)"
    end

    # Lifecycle
    attribute :connected_at, :utc_datetime_usec do
      allow_nil? false
      default &DateTime.utc_now/0
      description "When the client connected"
    end

    attribute :disconnected_at, :utc_datetime_usec do
      description "When the client disconnected"
    end

    # Free text, not an enum. ConnectionRecorder.record_inbound_close/3 writes
    # this column with schemaless Ecto, so nothing on the Ash side can reject
    # what it stores — and what it stores is `stringify_reason/1` of whatever
    # the codec closed with. That space is open-ended by design: besides the
    # plain atoms (`normal`, `idle_timeout`, `ssrf_blocked`, …) H2HolderCodec
    # closes with tagged tuples carrying the diagnostic detail the Monitor
    # shows — `{:inbound_parse_error, :frame_size_error}`,
    # `{:protocol_error, {:idle_stream, :headers}}`,
    # `{:settings_error, "SETTINGS_MAX_FRAME_SIZE 16383 out of range"}`.
    # Typing this `:atom` (with or without a `one_of` list) made Ecto's load
    # raise on every such row — `String.to_existing_atom/1` on an inspected
    # tuple — which took down the whole page, not just the offending row:
    # `GET /api/json/tenants/:id/inbound-connections` answered 500 for hours
    # after any h2spec run. Keep it a string; readers that want a vocabulary
    # match on the stored text.
    attribute :close_reason, :string do
      description "Why the connection closed"
    end

    attribute :handshake_duration_us, :integer do
      description "Client TLS handshake duration in microseconds"
    end

    attribute :auth_method, :string do
      description "Authentication method used (e.g. 'basic', 'bearer')"
    end

    attribute :total_request_count, :integer do
      description "Total number of requests served on this connection"
      default 0
    end

    # A passthrough tunnel row is the exception: `Connect.unified_tunnel_loop/5`
    # counts client-to-upstream bytes as sent and upstream-to-client as
    # received, the opposite of every other inbound row.
    attribute :bytes_sent, :integer do
      description "Total bytes sent to the client (passthrough tunnels: sent to the upstream)"
      default 0
    end

    attribute :bytes_received, :integer do
      description "Total bytes received from the client (passthrough tunnels: received from the upstream)"
      default 0
    end

    attribute :streams_refused_count, :integer do
      description "HTTP/2 streams refused with RST_STREAM(REFUSED_STREAM) on this connection"
      default 0
    end

    attribute :streams_refused_reasons, :map do
      description ~s(Refusal breakdown by reason, e.g. %{"budget" => 12, "no_capacity" => 3})
      default %{}
    end

    attribute :local_ip, :string do
      description "Proxy-side IP address the client connected to (listener bind address)"
    end

    attribute :local_port, :integer do
      description "Proxy-side TCP port the client connected to"
    end

    attribute :time_to_first_request_ms, :integer do
      description "Milliseconds from connect to the first request/stream; nil when the connection never carried a request (e.g. a browser speculative preconnect)"
    end

    attribute :idle_ms_at_close, :integer do
      description "Milliseconds since the last request/stream activity when the connection closed"
    end

    attribute :client_max_concurrent_streams, :integer do
      description "SETTINGS_MAX_CONCURRENT_STREAMS advertised by the client (HTTP/2 only)"
    end

    attribute :client_initial_window_size, :integer do
      description "SETTINGS_INITIAL_WINDOW_SIZE advertised by the client (HTTP/2 only)"
    end

    attribute :close_initiator, :string do
      description "Who initiated the close: client | proxy | upstream"
    end

    attribute :goaway_error_code, :string do
      description "HTTP/2 GOAWAY error code observed on this connection (e.g. NO_ERROR, ENHANCE_YOUR_CALM)"
    end

    attribute :tls_session_resumed, :boolean do
      description "Whether the client's TLS handshake resumed a previous session (TLS 1.2 session ID / TLS 1.3 PSK) instead of a full handshake; nil when unknown (plain HTTP, passthrough)"
    end

    attribute :client_cert_fingerprint, :string do
      public? true

      description "SHA-256 fingerprint of the client certificate presented at handshake; set only on cert-authenticated connections (feature 029)"
    end

    attribute :tls_to_proxy, :boolean do
      public? true
      default false
      allow_nil? true

      description "Proxy-leg TLS: the client negotiated TLS directly with the proxy's secure forward-proxy listener (feature 029), as opposed to CONNECT/HTTPS-MITM TLS. `connection_type` keeps the overall traffic semantics."
    end

    # Deliberately NOT a belongs_to/FK: connection rows are written by async
    # fire-and-forget inserts that must not start failing when a proxy user
    # is deleted, and the row is a historical record of who authenticated —
    # it should survive the user's deletion.
    attribute :proxy_user_id, :uuid do
      description "Proxy user this connection authenticated as (auth_method says HOW, this says WHO); nil when auth never resolved a user"
    end

    attribute :instance_id, :string do
      description "Stable identity of the proxy instance that owns this connection (InstanceIdentity.id/0). Scopes orphan-cleanup sweeps so one instance never closes another's live rows. Nil for rows written before multi-instance support (treated as legacy-orphan candidates by the cluster sweeper)."
      default &ReactiveProxy.InstanceIdentity.id/0
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      # Public so the nested JSON:API `get` route
      # `/tenants/:tenant_id/inbound-connections/:id` can scope the lookup on the
      # `:tenant_id` path param — AshJsonApi builds that filter from the public
      # field set, and a private `tenant_id` makes it raise
      # `Ash.Error.Query.NoSuchField`, which surfaces as a bare 400. Not in
      # `default_fields`, so it stays out of responses. Same reason as
      # `TenantCertificate.tenant_id`; index routes never needed it.
      public? true
    end

    has_many :http_exchanges, ReactiveProxy.Proxy.HttpExchange do
      destination_attribute :inbound_connection_id
    end

    has_many :websocket_sessions, ReactiveProxy.Proxy.WebSocketSession do
      destination_attribute :inbound_connection_id
    end

    has_many :certificate_errors, ReactiveProxy.Proxy.CertificateError do
      destination_attribute :inbound_connection_id
    end
  end
end
