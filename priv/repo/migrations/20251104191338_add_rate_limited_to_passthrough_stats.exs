defmodule AlterneraProxy.Repo.Migrations.AddRateLimitedToPassthroughStats do
  use Ecto.Migration

  def change do
    alter table(:passthrough_stats) do
      # Reason for passthrough: "ignored_host", "rate_limited_http", "rate_limited_websocket"
      add :reason, :string, null: true

      # Which rate limit window was exceeded (e.g., "100/second", "10000/day")
      add :rate_limit_window, :string, null: true
    end

    # Index for filtering by rate-limited traffic
    create index(:passthrough_stats, [:tenant_id, :reason],
             name: :idx_passthrough_stats_tenant_reason,
             comment: "Query by tenant and reason (rate-limited filtering)"
           )
  end
end
