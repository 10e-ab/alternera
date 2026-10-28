defmodule AlterneraProxy.Repo.Migrations.FixRateLimitEnabledForTenantsWithoutLimits do
  use Ecto.Migration

  def up do
    # Set rate_limit_enabled to false for tenants that have it enabled
    # but don't have any actual rate limits configured.
    # This prepares the data for the validation that requires at least one
    # rate limit when rate_limit_enabled is true.
    execute """
    UPDATE tenants
    SET rate_limit_enabled = false
    WHERE rate_limit_enabled = true
      AND rate_limit_http_per_second IS NULL
      AND rate_limit_http_per_minute IS NULL
      AND rate_limit_http_per_hour IS NULL
      AND rate_limit_http_per_day IS NULL
      AND rate_limit_http_per_week IS NULL
      AND rate_limit_http_per_month IS NULL
      AND rate_limit_websocket_per_second IS NULL
      AND rate_limit_websocket_per_minute IS NULL
      AND rate_limit_websocket_per_hour IS NULL
      AND rate_limit_websocket_per_day IS NULL
      AND rate_limit_websocket_per_week IS NULL
      AND rate_limit_websocket_per_month IS NULL
    """
  end

  def down do
    # No-op: we can't know which tenants had rate_limit_enabled before
    :ok
  end
end
