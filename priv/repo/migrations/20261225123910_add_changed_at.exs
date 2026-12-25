defmodule Alternera.Repo.Migrations.AddChangedAt do
  @moduledoc """
  `changed_at` on the records whose parts count as their own
  (`Alternera.Changes.TouchParent`). A record that is there already starts
  from its `updated_at`: the default would say that all of them changed now.
  """

  use Ecto.Migration

  @tables ~w(api_definitions external_systems people specs intakes pipelines)

  def up do
    alter table(:api_definitions) do
      add :changed_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    alter table(:external_systems) do
      add :changed_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    alter table(:people) do
      add :changed_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    alter table(:specs) do
      add :changed_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    alter table(:intakes) do
      add :changed_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    alter table(:pipelines) do
      add :changed_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    flush()

    for table <- @tables, do: execute("UPDATE #{table} SET changed_at = updated_at")
  end

  def down do
    alter table(:pipelines) do
      remove :changed_at
    end

    alter table(:intakes) do
      remove :changed_at
    end

    alter table(:specs) do
      remove :changed_at
    end

    alter table(:people) do
      remove :changed_at
    end

    alter table(:external_systems) do
      remove :changed_at
    end

    alter table(:api_definitions) do
      remove :changed_at
    end
  end
end
