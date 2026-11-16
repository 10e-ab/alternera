defmodule AlterneraProxy.Repo.Migrations.YamlSource do
  @moduledoc """
  Schemas and API definitions keep their text as YAML (`source`). A row
  saved before has none: it gets its map written as YAML
  (`Pipelines.YamlSource.write/1`), and so does every version of it, so
  History compares text all the way back.
  """

  use Ecto.Migration

  alias AlterneraProxy.Pipelines.YamlSource

  @tables [{"pipeline_schemas", "body"}, {"api_definitions", "document"}]

  def up do
    alter table(:pipeline_schemas) do
      add :source, :text
    end

    alter table(:api_definitions) do
      add :source, :text
    end

    flush()

    for {table, column} <- @tables do
      backfill(table, column)
      backfill_versions(table <> "_versions", column)
      execute("ALTER TABLE #{table} ALTER COLUMN source SET NOT NULL")
    end
  end

  def down do
    for {table, _column} <- @tables do
      execute("UPDATE #{table}_versions SET changes = changes - 'source'")
    end

    alter table(:api_definitions) do
      remove :source
    end

    alter table(:pipeline_schemas) do
      remove :source
    end
  end

  defp backfill(table, column) do
    %{rows: rows} = repo().query!("SELECT id, #{column} FROM #{table}")

    for [id, value] <- rows do
      repo().query!("UPDATE #{table} SET source = $1 WHERE id = $2", [
        YamlSource.write(value),
        id
      ])
    end
  end

  defp backfill_versions(table, column) do
    %{rows: rows} =
      repo().query!(
        "SELECT id, changes -> '#{column}' FROM #{table} " <>
          "WHERE changes ? '#{column}' AND NOT changes ? 'source'"
      )

    for [id, %{} = value] <- rows do
      repo().query!(
        "UPDATE #{table} SET changes = changes || jsonb_build_object('source', $1::text) " <>
          "WHERE id = $2",
        [YamlSource.write(value), id]
      )
    end
  end
end
