defmodule AlterneraProxy.Repo.Migrations.AddHttpExchangesTenantIdIdIndex do
  @moduledoc """
  Adds index on (tenant_id, id) to http_exchanges for fast ID-based lookups.

  The existing PK is (tenant_id, requested_at, id). Queries filtering only on
  (tenant_id, id) without requested_at cannot efficiently use this index and
  must scan all weekly partitions (~165ms). This index allows direct B-tree
  lookup within each partition.

  The index is created on the parent partitioned table, so PostgreSQL
  automatically creates matching indexes on all existing and future partitions.
  """

  use Ecto.Migration

  def up do
    execute """
    CREATE INDEX IF NOT EXISTS http_exchanges_tenant_id_id_index
    ON http_exchanges (tenant_id, id)
    """
  end

  def down do
    execute """
    DROP INDEX IF EXISTS http_exchanges_tenant_id_id_index
    """
  end
end
