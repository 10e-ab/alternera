defmodule AlterneraProxy.Repo.Migrations.CreateRateLimitEvents do
  use Ecto.Migration

  def change do
    create table(:rate_limit_events, primary_key: false) do
      add :id, :uuid, primary_key: true, null: false

      add :tenant_id, references(:tenants, type: :uuid, on_delete: :delete_all), null: false

      add :traffic_type, :string, null: false
      # event_type: "limit_exceeded", "auto_resumed", "manual_override"
      add :event_type, :string, null: false
      # window_type: "second", "minute", "hour", "day", "week", "month"
      add :window_type, :string, null: true
      add :counter_value, :integer, null: true
      add :threshold_value, :integer, null: true
      add :occurred_at, :utc_datetime_usec, null: false

      # Admin who took action (for manual overrides)
      add :admin_id, references(:users, type: :uuid, on_delete: :nilify_all), null: true

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    # Index for querying events by tenant and time
    create index(:rate_limit_events, [:tenant_id, :occurred_at])

    # Index for querying by event type
    create index(:rate_limit_events, [:event_type, :occurred_at])

    # Index for querying by traffic type
    create index(:rate_limit_events, [:tenant_id, :traffic_type, :occurred_at])
  end
end
