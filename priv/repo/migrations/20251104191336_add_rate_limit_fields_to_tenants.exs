defmodule AlterneraProxy.Repo.Migrations.AddRateLimitFieldsToTenants do
  use Ecto.Migration

  def change do
    alter table(:tenants) do
      # Master enable flag
      add :rate_limit_enabled, :boolean, default: false, null: false

      # HTTP exchange limits (per time window)
      add :rate_limit_http_per_second, :integer, null: true
      add :rate_limit_http_per_minute, :integer, null: true
      add :rate_limit_http_per_hour, :integer, null: true
      add :rate_limit_http_per_day, :integer, null: true
      add :rate_limit_http_per_week, :integer, null: true
      add :rate_limit_http_per_month, :integer, null: true

      # WebSocket message limits (per time window)
      add :rate_limit_websocket_per_second, :integer, null: true
      add :rate_limit_websocket_per_minute, :integer, null: true
      add :rate_limit_websocket_per_hour, :integer, null: true
      add :rate_limit_websocket_per_day, :integer, null: true
      add :rate_limit_websocket_per_week, :integer, null: true
      add :rate_limit_websocket_per_month, :integer, null: true

      # Persistence configuration (which counters survive restarts)
      # Defaults: per-second and per-minute are volatile, longer windows persist
      add :rate_limit_persist_second, :boolean, default: false, null: false
      add :rate_limit_persist_minute, :boolean, default: false, null: false
      add :rate_limit_persist_hour, :boolean, default: true, null: false
      add :rate_limit_persist_day, :boolean, default: true, null: false
      add :rate_limit_persist_week, :boolean, default: true, null: false
      add :rate_limit_persist_month, :boolean, default: true, null: false
    end
  end
end
