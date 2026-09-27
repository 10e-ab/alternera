defmodule ReactiveProxy.Proxy.WebSocketSession do
  @moduledoc """
  Ash resource for WebSocket session tracking.
  Records the lifecycle of WebSocket connections through the proxy.
  """

  use Ash.Resource,
    domain: ReactiveProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    primary_read_warning?: false,
    extensions: [AshJsonApi.Resource]

  alias ReactiveProxy.Partition.UUIDv7

  postgres do
    table "websocket_sessions"
    repo ReactiveProxy.Repo

    references do
      reference :tenant, on_delete: :delete, on_update: :update
    end

    custom_indexes do
      # WS sweeps target still-open sessions per instance (boot WS cleanup +
      # hourly WebSocketSessionCleanup). Partial index on the "still open" subset
      # of this large partitioned table.
      index [:instance_id, :disconnected_at],
        where: "disconnected_at IS NULL",
        name: "websocket_sessions_open_by_instance_idx"

      # The monitor's window matches sessions that were ALIVE during it rather
      # than sessions that connected in it (WebSocketTab.build_session_query/5) —
      # a WebSocket routinely outlives the selected range. This index serves the
      # still-open and closed-in-window branches; without it they seq scan every
      # retained weekly partition instead of pruning on the id floor.
      index [:disconnected_at], name: "websocket_sessions_disconnected_at_idx"
    end
  end

  json_api do
    derive_filter? false
    derive_sort? false
    type "websocket_session"

    routes do
      base "/tenants/:tenant_id/websocket-sessions"
      index :api_read
      get :api_get
    end

    default_fields [
      :id,
      :session_id,
      :client_ip,
      :upstream_url,
      :upstream_host,
      :protocol,
      :status,
      :connected_at,
      :disconnected_at,
      :messages_sent,
      :messages_received,
      :bytes_sent,
      :bytes_received,
      :close_code,
      :close_reason,
      :recording_stopped_reason,
      :messages_recording_skipped,
      :inserted_at
    ]
  end

  code_interface do
    domain ReactiveProxy.Proxy
    define :create
    define :read
    define :update
    define :destroy
    define :connect
    define :update_stats
    define :close_session
    define :get_by_session_id, action: :read, get_by: [:session_id]
    define :active_sessions
    define :by_tenant, args: [:tenant_id]
    define :by_upstream_host, args: [:upstream_host]
    define :recent_sessions, args: [{:optional, :hours_ago}]
  end

  actions do
    defaults [:destroy]

    read :read do
      primary? true

      pagination keyset?: true,
                 offset?: true,
                 required?: false,
                 default_limit: 100,
                 max_page_size: 250

      prepare ReactiveProxy.Proxy.Preparations.LimitDefaultDateRange
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
      prepare build(sort: [id: :desc])
      prepare ReactiveProxy.Proxy.Preparations.LimitDefaultDateRange

      # JSON:API only: masks the response for a caller who may not see the
      # tenant's recorded values unmasked. The internal :read action below
      # stays raw for the web UI, which masks for display itself.
      prepare ReactiveProxy.Proxy.Preparations.MaskApiResults
    end

    read :api_get do
      description "API get for a single WebSocket session, masked for a caller " <>
                    "who may not see the tenant's recorded values unmasked " <>
                    "(ReactiveProxy.MaskingAccess); the internal :read action stays raw"

      # See the equivalent action on HttpExchange for why this is here: the
      # real route always filters on `id` first, so this only guards a direct
      # call with no filter.
      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
      prepare ReactiveProxy.Proxy.Preparations.MaskApiResults
    end

    read :active_sessions do
      filter expr(status in ["connecting", "connected"])

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :by_upstream_host do
      argument :upstream_host, :string, allow_nil?: false
      filter expr(upstream_host == ^arg(:upstream_host))

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :recent_sessions do
      argument :hours_ago, :integer, default: 24

      prepare fn query, _context ->
        hours = Ash.Query.get_argument(query, :hours_ago)
        cutoff = DateTime.add(DateTime.utc_now(), -hours, :hour)
        cutoff_id = UUIDv7.from_datetime(cutoff)
        Ash.Query.do_filter(query, id: [greater_than_or_equal: cutoff_id])
      end

      prepare build(sort: [id: :desc])
    end

    create :create do
      primary? true

      accept [
        :session_id,
        :tenant_id,
        :client_ip,
        :client_port,
        :upstream_url,
        :query_params,
        :upstream_host,
        :upstream_port,
        :protocol,
        :headers,
        :metadata,
        :connected_at,
        :inbound_connection_id
      ]

      change set_attribute(:status, "connecting")

      # Set connected_at to now if not provided
      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :connected_at) do
          nil -> Ash.Changeset.change_attribute(changeset, :connected_at, DateTime.utc_now())
          _ -> changeset
        end
      end
    end

    update :update do
      primary? true

      accept [
        :upstream_url,
        :upstream_host,
        :upstream_port,
        :protocol,
        :headers,
        :metadata,
        :bytes_sent,
        :bytes_received,
        :messages_sent,
        :messages_received
      ]
    end

    update :connect do
      accept [:headers, :metadata]
      change set_attribute(:status, "connected")
      change set_attribute(:connected_at, &DateTime.utc_now/0)
    end

    update :update_stats do
      accept [:bytes_sent, :bytes_received, :messages_sent, :messages_received]
    end

    update :close_session do
      accept [
        :close_code,
        :close_reason,
        :bytes_sent,
        :bytes_received,
        :messages_sent,
        :messages_received
      ]

      change set_attribute(:status, "closed")
      change set_attribute(:disconnected_at, &DateTime.utc_now/0)
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # System actor bypass for internal operations (proxy server creating sessions)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do everything
    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Users with any role in the tenant can read WebSocket sessions
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id)))
    end

    # Create is handled by system bypass above - no other actors can create
    policy action_type(:create) do
      forbid_if always()
    end

    # Update is handled by system bypass above - no other actors can update
    policy action_type(:update) do
      forbid_if always()
    end

    # No membership role reaches `:admin`/`:owner` (see
    # ReactiveProxy.Proxy.HttpExchange for the same defect); only the
    # super-admin bypass above ever deleted a session. No user-facing destroy
    # today (checked: no LiveView, JSON:API route or MCP tool calls this
    # action). Spelled out as an explicit refusal — see HttpExchange.
    policy action_type(:destroy) do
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

    attribute :session_id, :string do
      allow_nil? false
      description "Unique session identifier for the WebSocket connection"
      public? true
    end

    attribute :client_ip, :string do
      allow_nil? false
      description "IP address of the WebSocket client"
      public? true
    end

    attribute :client_port, :integer do
      allow_nil? false
      description "Port number of the WebSocket client"
      public? true
      constraints min: 1, max: 65_535
    end

    attribute :upstream_url, :string do
      allow_nil? false
      description "Full WebSocket URL being proxied to"
      public? true
    end

    attribute :query_params, :map do
      description "Parsed query parameters from the WebSocket URL"
      public? true
    end

    attribute :upstream_host, :string do
      allow_nil? false
      description "Upstream WebSocket server hostname"
      public? true
    end

    attribute :upstream_port, :integer do
      allow_nil? false
      description "Upstream WebSocket server port"
      public? true
      constraints min: 1, max: 65_535
    end

    attribute :protocol, :string do
      allow_nil? false
      default "ws"
      description "WebSocket protocol (ws or wss)"
      public? true
    end

    attribute :status, :string do
      allow_nil? false
      description "Current status of the WebSocket connection"
      public? true
    end

    attribute :connected_at, :utc_datetime_usec do
      description "Timestamp when the WebSocket connection was established"
      public? true
    end

    attribute :disconnected_at, :utc_datetime_usec do
      description "Timestamp when the WebSocket connection was closed"
      public? true
    end

    attribute :bytes_sent, :integer do
      default 0
      description "Total bytes sent through the WebSocket"
      public? true
      constraints min: 0
    end

    attribute :bytes_received, :integer do
      default 0
      description "Total bytes received through the WebSocket"
      public? true
      constraints min: 0
    end

    attribute :messages_sent, :integer do
      default 0
      description "Total number of messages sent through the WebSocket"
      public? true
      constraints min: 0
    end

    attribute :messages_received, :integer do
      default 0
      description "Total number of messages received through the WebSocket"
      public? true
      constraints min: 0
    end

    attribute :messages_recording_skipped, :integer do
      default 0
      allow_nil? false

      description "Number of oversized messages skipped by the frame recorder, marking a recording gap for this session (see docs/WS_RECORDER_DROP_RETHINK.md L1.2)"

      public? true
      constraints min: 0
    end

    attribute :close_code, :integer do
      description "WebSocket close code (1000-4999)"
      public? true
      constraints min: 1000, max: 4999
    end

    attribute :close_reason, :string do
      description "Reason for WebSocket connection closure"
      public? true
    end

    attribute :recording_stopped_reason, :string do
      allow_nil? true

      description "Reason the frame recorder stopped for this session, marking a recording gap so it is never invisible (see docs/WS_RECORDER_DROP_RETHINK.md L1.2)"

      public? true
    end

    attribute :headers, :map do
      default %{}
      description "HTTP headers from the WebSocket upgrade request"
      public? true
    end

    attribute :metadata, :map do
      default %{}
      description "Additional metadata about the WebSocket session"
      public? true
    end

    attribute :instance_id, :string do
      description "Stable identity of the proxy instance that owns this session (InstanceIdentity.id/0). Scopes orphan-cleanup sweeps so one instance never closes another's live sessions. Nil for rows written before multi-instance support (treated as legacy-orphan candidates by the cluster sweeper)."
      default &ReactiveProxy.InstanceIdentity.id/0
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      attribute_type :uuid
      allow_nil? false
      description "The tenant this WebSocket session belongs to"
      public? true
    end

    belongs_to :inbound_connection, ReactiveProxy.Proxy.InboundConnection do
      attribute_type :uuid
      allow_nil? true
      attribute_writable? true
    end

    has_many :messages, ReactiveProxy.Proxy.WebSocketMessage do
      source_attribute :id
      destination_attribute :session_id
      description "Messages sent through this WebSocket session"
      public? true
    end
  end

  calculations do
    calculate :connection_duration,
              :integer,
              expr(
                if is_nil(disconnected_at) do
                  date_diff(connected_at, now(), :second)
                else
                  date_diff(connected_at, disconnected_at, :second)
                end
              ) do
      description "Duration of the WebSocket connection in seconds"
      public? true
    end

    calculate :is_active, :boolean, expr(status in ["connecting", "connected"]) do
      description "Whether the WebSocket connection is currently active"
      public? true
    end

    calculate :total_messages, :integer, expr(messages_sent + messages_received) do
      description "Total number of messages (sent + received)"
      public? true
    end

    calculate :total_bytes, :integer, expr(bytes_sent + bytes_received) do
      description "Total bytes transferred (sent + received)"
      public? true
    end
  end

  aggregates do
    count :message_count, :messages do
      description "Total number of messages in this session"
      public? true
    end

    count :text_message_count, :messages do
      filter expr(message_type == "text")
      description "Number of text messages in this session"
      public? true
    end

    count :binary_message_count, :messages do
      filter expr(message_type == "binary")
      description "Number of binary messages in this session"
      public? true
    end

    max :last_message_at, :messages, :timestamp do
      description "Timestamp of the most recent message"
      public? true
    end
  end

  identities do
    identity :unique_session_id, [:session_id]
  end
end
