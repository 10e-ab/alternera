defmodule AlterneraProxy.Repo.Migrations.AddSearchPerformanceIndexes do
  use Ecto.Migration

  def change do
    # Index for proxy_responses.request_id for JOIN operations
    create index(:proxy_responses, [:request_id])

    # Index for proxy_responses.status_code for filtering
    create index(:proxy_responses, [:status_code])

    # Composite index for request_id and status_code for the exists query
    create index(:proxy_responses, [:request_id, :status_code])

    # Index for proxy_requests.requested_at for sorting and date filtering
    create index(:proxy_requests, [:requested_at])

    # Index for proxy_requests.method for method filtering
    create index(:proxy_requests, [:method])

    # For URL filtering, we'll skip the index since URLs can be very long
    # and would exceed btree limits. URL filtering will rely on sequential scan.
    # Alternative solutions:
    # 1. Use pg_trgm extension for better text search
    # 2. Create a hash index on MD5 of URL
    # 3. Create a separate indexed column with domain/path components

    # Composite index for common query pattern: date range + sorting
    create index(:proxy_requests, [:requested_at, :id])
  end
end
