defmodule Alternera.Proxy.OutboundConnection do
  @moduledoc """
  Represents an upstream connection from the proxy's connection pool (outbound).

  Created when a pool establishes a new connection to an upstream server,
  updated when the connection is closed or evicted. One outbound connection
  may serve many HTTP exchanges via pool reuse and HTTP/2 multiplexing.
  """

  use Ash.Resource,
    domain: Alternera.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    primary_read_warning?: false,
    extensions: [AshJsonApi.Resource]

  postgres do
    table "outbound_connections"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end

    custom_indexes do
      # See InboundConnection: sweeps filter `instance_id = me AND
      # disconnected_at IS NULL` on this large partitioned table. Partial index
      # keeps them to the "still open" subset.
      index [:instance_id, :disconnected_at],
        where: "disconnected_at IS NULL",
        name: "outbound_connections_open_by_instance_idx"

      # See InboundConnection: the monitor's window matches connections alive
      # during it, and this index keeps the still-open / closed-in-window
      # branches off a full partition scan.
      index [:disconnected_at], name: "outbound_connections_disconnected_at_idx"
    end
  end

  json_api do
    derive_filter? false
    derive_sort? false
    type "outbound_connection"

    routes do
      base "/tenants/:tenant_id/outbound-connections"
      # `derive_sort? false` above does not reach the route: ash_json_api reads
      # the resource option under the key `:derive_sort`, so it is set here too.
      index :api_read, derive_sort?: false
      get :read
    end

    default_fields [
      :id,
      :pool_type,
      :host,
      :port,
      :connection_type,
      :tls_version,
      :alpn_protocol,
      :connected_at,
      :disconnected_at,
      :close_reason,
      :handshake_duration_us,
      :max_concurrent_streams,
      :total_request_count,
      :bytes_sent,
      :bytes_received,
      :inserted_at
    ]
  end

  actions do
    read :read do
      primary? true

      pagination offset?: true,
                 keyset?: true,
                 required?: false,
                 default_limit: 100,
                 max_page_size: 250

      prepare Alternera.Proxy.Preparations.LimitDefaultDateRange
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
      prepare Alternera.Proxy.Preparations.LimitDefaultDateRange
    end

    create :create do
      primary? true

      accept [
        :pool_type,
        :host,
        :port,
        :connection_type,
        :tls_version,
        :cipher_suite,
        :alpn_protocol,
        :server_cert_fingerprint,
        :server_cert_subject,
        :server_cert_issuer,
        :server_cert_valid_from,
        :server_cert_valid_until,
        :server_cert_key_type,
        :server_cert_key_size,
        :connected_at,
        :handshake_duration_us,
        :max_concurrent_streams,
        :tenant_id,
        :initial_window_size,
        :server_cert_san
      ]
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type([:create, :update]) do
      forbid_if always()
    end
  end

  preparations do
    # Partitioned traffic table: every read must be able to prune partitions.
    # See Alternera.Proxy.Errors.TimeRangeRequired.
    prepare Alternera.Proxy.Preparations.RequireTimeRange
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :pool_type, :atom do
      description "Which pool manages this connection: legacy http1/http2 Mint pools, the streaming H1 NimblePool (FR-017a), or the streaming H2 holder (FR-017b)"

      constraints one_of: [
                    :http1,
                    :http2,
                    :streaming_h1_pool,
                    :streaming_h2_holder
                  ]

      allow_nil? false
    end

    attribute :host, :string do
      description "Upstream hostname"
      allow_nil? false
    end

    attribute :port, :integer do
      description "Upstream port"
      allow_nil? false
    end

    attribute :connection_type, :atom do
      description "Connection type"
      constraints one_of: [:http, :https]
      allow_nil? false
    end

    # Upstream TLS info
    attribute :tls_version, :string do
      description "TLS version negotiated with upstream (e.g. 'TLS 1.3')"
    end

    attribute :cipher_suite, :string do
      description "Cipher suite negotiated with upstream"
    end

    attribute :alpn_protocol, :string do
      description "ALPN negotiated protocol with upstream"
    end

    # Upstream server certificate
    attribute :server_cert_fingerprint, :string do
      description "SHA-256 fingerprint of upstream server cert"
    end

    attribute :server_cert_subject, :string do
      description "Subject of the upstream server certificate (e.g. CN=example.com)"
    end

    attribute :server_cert_issuer, :string do
      description "Issuer of the upstream server certificate"
    end

    attribute :server_cert_valid_from, :utc_datetime do
      description "Start of upstream certificate validity period"
    end

    attribute :server_cert_valid_until, :utc_datetime do
      description "End of upstream certificate validity period"
    end

    attribute :server_cert_key_type, :string do
      description "Key type: rsa, ec, etc."
    end

    attribute :server_cert_key_size, :integer do
      description "Key size in bits"
    end

    # Lifecycle
    attribute :connected_at, :utc_datetime_usec do
      allow_nil? false
      default &DateTime.utc_now/0
      description "When the upstream connection was established"
    end

    attribute :disconnected_at, :utc_datetime_usec do
      description "When the upstream connection was closed"
    end

    # Free text, not an enum — see InboundConnection.close_reason for the full
    # reasoning. ConnectionRecorder.record_outbound_close/3 writes this column
    # with schemaless Ecto and stores `stringify_reason/1` of whatever it was
    # handed, so an `:atom` type made Ecto's load raise on any value that is
    # not already an existing atom, taking down the whole page rather than the
    # one row. Every caller today happens to funnel through
    # H2ConnectionHolder.close_reason_atom/1 and yields a bare atom; the first
    # one that does not would otherwise break
    # `GET /api/json/tenants/:id/outbound-connections`.
    attribute :close_reason, :string do
      description "Why the connection closed"
    end

    attribute :handshake_duration_us, :integer do
      description "Upstream TLS handshake duration in microseconds"
    end

    # HTTP/2 specific
    attribute :max_concurrent_streams, :integer do
      description "Negotiated max concurrent streams (HTTP/2 only)"
    end

    attribute :initial_window_size, :integer do
      description "HTTP/2 initial window size from server settings"
    end

    attribute :server_cert_san, :string do
      description "Subject Alternative Names from upstream server certificate"
    end

    attribute :connection_reuse_count, :integer do
      description "Number of times this connection was reused (HTTP/1 keep-alive)"
      default 0
    end

    attribute :total_request_count, :integer do
      description "Total number of requests served on this connection"
      default 0
    end

    attribute :bytes_sent, :integer do
      description "Total bytes sent to the upstream server"
      default 0
    end

    attribute :bytes_received, :integer do
      description "Total bytes received from the upstream server"
      default 0
    end

    attribute :tcp_connect_duration_us, :integer do
      description "TCP connect time in microseconds; handshake_duration_us covers the full establishment (TCP + TLS + protocol handshake), so TLS time is the difference"
    end

    attribute :goaway_error_code, :string do
      description "GOAWAY error code received from the upstream (HTTP/2 only)"
    end

    attribute :tls_session_resumed, :boolean do
      description "Whether the upstream TLS handshake resumed a previous session (TLS 1.2 session ID / TLS 1.3 PSK) instead of a full handshake; nil when unknown (plain HTTP)"
    end

    attribute :key_exchange, :string do
      description "IANA name of the key-exchange group the TLS handshake used (X25519MLKEM768, x25519, secp256r1); a name with MLKEM is post-quantum. Nil when unknown (plain HTTP, a TLS 1.2 passthrough)"
    end

    attribute :key_exchange_offered, {:array, :string} do
      description "IANA names of the key-exchange groups the proxy offered the upstream in its hello, best first, as the dialed socket reports them (KeyExchange.offered_names/1): the tenant's key exchange policy narrows them, a plugin's own TLS options may set them. Nil for plain HTTP, a TLS 1.2-only dial and rows recorded before it was"
    end

    attribute :key_exchange_would_refuse, :boolean do
      description "True when the tenant's key exchange policy is Require in report-only mode for this host and the connection was not post-quantum: enforced, it would have been refused. Nil otherwise"
    end

    attribute :instance_id, :string do
      description "Stable identity of the proxy instance that owns this connection (InstanceIdentity.id/0). Scopes orphan-cleanup sweeps so one instance never closes another's live rows. Nil for rows written before multi-instance support (treated as legacy-orphan candidates by the cluster sweeper)."
      default &Alternera.InstanceIdentity.id/0
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      # Public so the nested JSON:API `get` route
      # `/tenants/:tenant_id/outbound-connections/:id` can scope the lookup on the
      # `:tenant_id` path param — AshJsonApi builds that filter from the public
      # field set, and a private `tenant_id` makes it raise
      # `Ash.Error.Query.NoSuchField`, which surfaces as a bare 400. Not in
      # `default_fields`, so it stays out of responses. Same reason as
      # `TenantCertificate.tenant_id`; index routes never needed it.
      public? true
    end

    has_many :http_exchanges, Alternera.Proxy.HttpExchange do
      destination_attribute :outbound_connection_id
    end
  end
end
