defmodule AlterneraProxy.Repo.Migrations.CreatePassthroughStats do
  use Ecto.Migration

  def change do
    create table(:passthrough_stats, primary_key: false) do
      add :id, :binary_id, primary_key: true

      # Tenant isolation - REQUIRED field
      add :tenant_id, :binary_id, null: false

      # Time window
      add :period_start, :utc_datetime_usec, null: false
      add :period_end, :utc_datetime_usec, null: false

      # Statistics type
      add :stats_type, :string, null: false

      # Connection metrics
      add :connection_count, :integer, default: 0
      add :request_count, :integer, default: 0

      # Bandwidth metrics
      add :bytes_sent, :bigint, default: 0
      add :bytes_received, :bigint, default: 0

      # Performance metrics (HTTP only)
      add :total_response_time_ms, :bigint
      add :min_response_time_ms, :integer
      add :max_response_time_ms, :integer
      add :avg_response_time_ms, :integer

      # Status distribution (HTTP only)
      add :status_codes, :map, default: %{}

      # Fallback tracking (fallback type only)
      add :fallback_reasons, :map, default: %{}

      # Top hosts by request count
      add :top_hosts, :map, default: %{}

      # Metadata
      add :last_request_at, :utc_datetime_usec
      add :last_request_host, :string

      timestamps(type: :utc_datetime_usec)
    end

    # CRITICAL: Indexes for tenant isolation and performance
    create index(:passthrough_stats, [:tenant_id, :period_start],
             name: :idx_passthrough_stats_tenant_period,
             comment: "Primary query pattern: by tenant and time"
           )

    create index(:passthrough_stats, [:tenant_id, :stats_type, :period_start],
             name: :idx_passthrough_stats_tenant_type_period,
             comment: "Query by tenant, type, and time"
           )

    create index(:passthrough_stats, [:period_end],
             name: :idx_passthrough_stats_cleanup,
             comment: "For retention/cleanup queries"
           )

    # Ensure unique stats per tenant/period/type
    create unique_index(:passthrough_stats, [:tenant_id, :period_start, :stats_type],
             name: :idx_passthrough_stats_unique_period,
             comment: "Prevent duplicate entries per tenant/period/type"
           )

    # Add check constraint for stats_type
    create constraint(:passthrough_stats, :valid_stats_type,
             check: "stats_type IN ('intentional', 'fallback', 'http', 'aggregate')",
             comment: "Ensure valid statistics type"
           )

    # Add check constraint for time window
    create constraint(:passthrough_stats, :valid_time_window,
             check: "period_end > period_start",
             comment: "Ensure valid time window"
           )
  end
end
