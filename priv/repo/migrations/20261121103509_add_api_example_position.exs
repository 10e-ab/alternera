defmodule AlterneraProxy.Repo.Migrations.AddApiExamplePosition do
  @moduledoc """
  Adds `position` to the API examples, the order of an operation's examples
  set by hand, and gives the stored ones the order they had (by key).

  Generated with `mix ash.codegen`; the backfill is written by hand.
  """

  use Ecto.Migration

  def up do
    alter table(:pipeline_api_examples) do
      add :position, :bigint, null: false, default: 0
    end

    # Each operation's examples keep the order they were listed in so far,
    # by key, as positions 0..n-1.
    execute("""
    UPDATE pipeline_api_examples AS examples
    SET position = ranked.position
    FROM (
      SELECT id,
             row_number() OVER (
               PARTITION BY tenant_id, api_definition_id, operation
               ORDER BY key
             ) - 1 AS position
      FROM pipeline_api_examples
    ) AS ranked
    WHERE examples.id = ranked.id
    """)
  end

  def down do
    alter table(:pipeline_api_examples) do
      remove :position
    end
  end
end
