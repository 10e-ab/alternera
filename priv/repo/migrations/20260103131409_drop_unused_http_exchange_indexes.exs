defmodule AlterneraProxy.Repo.Migrations.DropUnusedHttpExchangeIndexes do
  @moduledoc """
  Drop unused indexes on http_exchanges table to improve insert performance.

  Analysis (2026-01-03):
  - protocol_version_index: 0 scans, redundant (covered by composite protocol_version_requested_at_index with 27K scans)
  - applied_rule_ids_index: 0 scans, GIN index never queried (only used for display)
  - http2_multiplexed_index: 0 scans, not filterable in query builder

  Keeping rules_applied_index for potential future filtering use.

  Expected improvement: ~15-20% faster inserts, 5.8 MB less index maintenance.
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    # Drop redundant protocol_version index (composite index covers this)
    drop_if_exists index(:http_exchanges, [:protocol_version],
                     name: "http_exchanges_protocol_version_index",
                     concurrently: true
                   )

    # Drop unused GIN index on applied_rule_ids
    drop_if_exists index(:http_exchanges, [:applied_rule_ids],
                     name: "http_exchanges_applied_rule_ids_index",
                     concurrently: true
                   )

    # Drop unused partial index on http2_multiplexed
    drop_if_exists index(:http_exchanges, [:http2_multiplexed],
                     name: "http_exchanges_http2_multiplexed_index",
                     concurrently: true
                   )
  end

  def down do
    # Recreate protocol_version index
    create_if_not_exists index(:http_exchanges, [:protocol_version],
                           name: "http_exchanges_protocol_version_index",
                           concurrently: true
                         )

    # Recreate GIN index on applied_rule_ids
    create_if_not_exists index(:http_exchanges, [:applied_rule_ids],
                           name: "http_exchanges_applied_rule_ids_index",
                           concurrently: true,
                           using: :gin
                         )

    # Recreate partial index on http2_multiplexed
    create_if_not_exists index(:http_exchanges, [:http2_multiplexed],
                           name: "http_exchanges_http2_multiplexed_index",
                           concurrently: true,
                           where: "http2_multiplexed = true"
                         )
  end
end
