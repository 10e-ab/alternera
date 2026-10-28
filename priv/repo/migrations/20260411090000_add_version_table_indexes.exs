defmodule AlterneraProxy.Repo.Migrations.AddVersionTableIndexes do
  @moduledoc """
  Adds composite indexes on version tables for efficient lookups by source ID
  ordered by insertion time.
  """

  use Ecto.Migration

  def change do
    create index(:tests_versions, [:version_source_id, :version_inserted_at],
             name: :tests_versions_source_id_inserted_at_index,
             comment: "Efficient lookup of test versions by source"
           )

    create index(:tenants_versions, [:version_source_id, :version_inserted_at],
             name: :tenants_versions_source_id_inserted_at_index,
             comment: "Efficient lookup of tenant versions by source"
           )

    create index(:routing_rules_versions, [:version_source_id, :version_inserted_at],
             name: :routing_rules_versions_source_id_inserted_at_index,
             comment: "Efficient lookup of routing rule versions by source"
           )
  end
end
