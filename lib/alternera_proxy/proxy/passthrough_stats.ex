defmodule AlterneraProxy.Proxy.PassthroughStats do
  @moduledoc """
  Represents statistical data collected for passthrough connections.

  This resource tracks various metrics about proxy traffic over time periods,
  including connection counts, bandwidth usage, response times, and status codes.
  Statistics are collected per tenant and time window, with strict tenant isolation.

  Statistics are categorized by type:
  - `:intentional` - Direct proxy usage statistics
  - `:fallback` - Fallback connection statistics
  - `:http` - HTTP-specific metrics (response times, status codes)
  - `:aggregate` - Combined aggregate statistics
  """

  use Ash.Resource,
    domain: AlterneraProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    primary_read_warning?: false,
    extensions: [AshJsonApi.Resource]

  postgres do
    table "passthrough_stats"
    repo AlterneraProxy.Repo
  end

  json_api do
    derive_filter? false
    derive_sort? false
    type "passthrough_stats"

    routes do
      base "/tenants/:tenant_id/passthrough-stats"
      # `derive_sort? false` above does not reach the route: ash_json_api reads
      # the resource option under the key `:derive_sort`, so it is set here too.
      index :api_read, derive_sort?: false
      get :read
    end

    default_fields [
      :id,
      :host,
      :stats_type,
      :aggregation_level,
      :period_start,
      :period_end,
      :connection_count,
      :request_count,
      :bytes_sent,
      :bytes_received,
      :avg_response_time_us,
      :status_codes,
      :last_request_at,
      :inserted_at
    ]
  end

  code_interface do
    domain AlterneraProxy.Proxy
    define :create
    define :update
  end

  actions do
    defaults [:destroy]

    read :read do
      primary? true

      pagination offset?: true,
                 keyset?: false,
                 required?: false,
                 default_limit: 100,
                 max_page_size: 250

      prepare AlterneraProxy.Proxy.Preparations.LimitDefaultDateRange
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
      prepare AlterneraProxy.Proxy.Preparations.LimitDefaultDateRange
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :period_start,
        :period_end,
        :stats_type,
        :aggregation_level,
        :host,
        :connection_count,
        :request_count,
        :bytes_sent,
        :bytes_received,
        :total_response_time_us,
        :min_response_time_us,
        :max_response_time_us,
        :avg_response_time_us,
        :status_codes,
        :fallback_reasons,
        :last_request_at,
        :last_request_host
      ]
    end

    update :update do
      primary? true
      # Every accepted field is a plain value, so Ash would run this as an
      # atomic query update — and that query carries RequireTimeRange's
      # before_action hook, which rules atomic out ("no matching bulk
      # strategy"). Updating the record itself needs no read at all.
      require_atomic? false

      accept [
        :connection_count,
        :request_count,
        :bytes_sent,
        :bytes_received,
        :total_response_time_us,
        :min_response_time_us,
        :max_response_time_us,
        :avg_response_time_us,
        :status_codes,
        :fallback_reasons,
        :last_request_at,
        :last_request_host
      ]
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # System actor bypass for internal operations (stats collection/aggregation)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do everything — licensed check, not the bare
    # `is_super_admin` flag (see AlterneraProxy.Proxy.HttpExchange for why).
    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Users with any role in the tenant can read stats
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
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
    # AlterneraProxy.Proxy.HttpExchange for the same defect); only the
    # super-admin bypass above ever deleted stats. No user-facing destroy
    # today (checked: no LiveView, JSON:API route or MCP tool calls this
    # action). Spelled out as an explicit refusal — see HttpExchange.
    policy action_type(:destroy) do
      forbid_if always()
    end
  end

  preparations do
    # Partitioned traffic table: every read must be able to prune partitions.
    # See AlterneraProxy.Proxy.Errors.TimeRangeRequired.
    prepare AlterneraProxy.Proxy.Preparations.RequireTimeRange
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    # This table is range-partitioned by `id`, which must be a time-ordered
    # UUIDv7 so rows route into their period's weekly partition (and retention,
    # an id/UUIDv7 time-range sweep, can prune them). A random v4 decodes to a
    # garbage timestamp, misses every weekly bound, and falls into the catch-all
    # `*_default` partition where it lingers forever. Generated app-side by
    # `Ash.UUIDv7.generate/0`; the DB column defaults to native `uuidv7()`
    # (20260321170634) for any insert that bypasses Ash.
    uuid_v7_primary_key :id

    # REQUIRED tenant isolation field
    attribute :tenant_id, :uuid do
      allow_nil? false
      description "The tenant this statistics record belongs to"

      # Public so the nested JSON:API `get` route
      # `/tenants/:tenant_id/passthrough-stats/:id` can scope the lookup on the
      # `:tenant_id` path param — AshJsonApi builds that filter from the public
      # field set, and a private `tenant_id` makes it raise
      # `Ash.Error.Query.NoSuchField`, which surfaces as a bare 400. Not in
      # `default_fields`, so it stays out of responses. Same reason as
      # `TenantCertificate.tenant_id`; index routes never needed it.
      public? true
    end

    # Time window attributes
    attribute :period_start, :utc_datetime_usec do
      allow_nil? false
      description "Start of the time period for these statistics"
    end

    attribute :period_end, :utc_datetime_usec do
      allow_nil? false
      description "End of the time period for these statistics"
    end

    # Statistics type
    attribute :stats_type, :atom do
      allow_nil? false
      constraints one_of: [:https_passthrough, :https_fallback, :http_passthrough, :aggregate]

      description "Type of statistics: https_passthrough, https_fallback, http_passthrough, or aggregate"
    end

    attribute :aggregation_level, :atom do
      allow_nil? false
      default :minute
      constraints one_of: [:minute, :hour, :day]
      description "Granularity of the data: minute (raw), hour (aggregated), or day (aggregated)"
    end

    # Connection metrics
    attribute :connection_count, :integer do
      default 0
      description "Total number of connections in this period"
    end

    attribute :request_count, :integer do
      default 0
      description "Total number of requests in this period"
    end

    # Bandwidth metrics
    attribute :bytes_sent, :integer do
      default 0
      description "Total bytes sent to upstream servers"
    end

    attribute :bytes_received, :integer do
      default 0
      description "Total bytes received from upstream servers"
    end

    # Performance metrics (HTTP only)
    attribute :total_response_time_us, :integer do
      description "Total response time in microseconds (for calculating averages)"
    end

    attribute :min_response_time_us, :integer do
      description "Minimum response time in microseconds"
    end

    attribute :max_response_time_us, :integer do
      description "Maximum response time in microseconds"
    end

    attribute :avg_response_time_us, :integer do
      description "Average response time in microseconds"
    end

    # Status distribution (HTTP only)
    attribute :status_codes, :map do
      default %{}

      description ~s[Distribution of HTTP status codes as a map (e.g., %{"200" => 50, "404" => 5})]
    end

    # Fallback tracking (fallback type only)
    attribute :fallback_reasons, :map do
      default %{}
      description "Distribution of fallback reasons as a map"
    end

    # Host this record is for
    attribute :host, :string do
      allow_nil? false
      description "The host this statistics record is for"
    end

    # Metadata
    attribute :last_request_at, :utc_datetime_usec do
      description "Timestamp of the last request in this period"
    end

    attribute :last_request_host, :string do
      description "Host of the last request in this period"
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      description "The tenant this statistics record belongs to"
    end
  end

  calculations do
    calculate :total_bytes_transferred, :integer, expr(bytes_sent + bytes_received) do
      description "Total bytes sent and received for this period"
    end
  end

  aggregates do
    # Note: These aggregates would work if we had self-referential relationships
    # For now, they're commented out since aggregates need relationships
    # We'll handle aggregation in the action preparation instead
  end

  identities do
    identity :unique_period_stats, [
      :tenant_id,
      :period_start,
      :stats_type,
      :host,
      :aggregation_level
    ] do
      description "Ensure unique stats per tenant, period, type, host, and aggregation level"
    end
  end
end
