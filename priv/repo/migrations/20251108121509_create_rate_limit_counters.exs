defmodule AlterneraProxy.Repo.Migrations.CreateRateLimitCounters do
  use Ecto.Migration

  def change do
    create table(:rate_limit_counters, primary_key: false) do
      add :id, :uuid, primary_key: true, null: false

      add :tenant_id, references(:tenants, type: :uuid, on_delete: :delete_all), null: false

      # Traffic type: "http" or "websocket"
      add :traffic_type, :string, null: false
      # Window type: "second", "minute", "hour", "day", "week", "month"
      add :window_type, :string, null: false
      # Current counter value
      add :count, :integer, null: false, default: 0
      # Window boundaries
      add :window_start, :utc_datetime_usec, null: false
      add :window_end, :utc_datetime_usec, null: false
      # Rate limit threshold for this window
      add :threshold, :integer, null: true

      # Snapshot timestamp
      add :saved_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec)
    end

    # Unique index: Only one counter per tenant/traffic_type/window combination
    create unique_index(:rate_limit_counters, [:tenant_id, :traffic_type, :window_type],
             name: :idx_rate_limit_counters_unique
           )

    # Index for querying by tenant
    create index(:rate_limit_counters, [:tenant_id])

    # Index for cleanup queries (find expired counters)
    create index(:rate_limit_counters, [:window_end])
  end
end
