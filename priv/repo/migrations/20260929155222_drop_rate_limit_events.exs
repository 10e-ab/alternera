defmodule AlterneraProxy.Repo.Migrations.DropRateLimitEvents do
  @moduledoc """
  Drops `rate_limit_events`, whose resource and only writer were removed.

  `down` recreates the table as it stood after
  20251104191337_create_rate_limit_events, 20251215194830_add_missing_foreign_key_indexes
  and 20260829160349_add_instance_id_to_error_events (rows are not restored).
  """

  use Ecto.Migration

  def up do
    drop table(:rate_limit_events)
  end

  def down do
    create table(:rate_limit_events, primary_key: false) do
      add :id, :uuid, primary_key: true, null: false

      add :tenant_id, references(:tenants, type: :uuid, on_delete: :delete_all), null: false

      add :traffic_type, :string, null: false
      add :event_type, :string, null: false
      add :window_type, :string, null: true
      add :counter_value, :integer, null: true
      add :threshold_value, :integer, null: true
      add :occurred_at, :utc_datetime_usec, null: false

      add :admin_id, references(:users, type: :uuid, on_delete: :nilify_all), null: true

      timestamps(type: :utc_datetime_usec, updated_at: false)

      add :instance_id, :text
    end

    create index(:rate_limit_events, [:tenant_id, :occurred_at])
    create index(:rate_limit_events, [:event_type, :occurred_at])
    create index(:rate_limit_events, [:tenant_id, :traffic_type, :occurred_at])
    create index(:rate_limit_events, [:admin_id])
  end
end
