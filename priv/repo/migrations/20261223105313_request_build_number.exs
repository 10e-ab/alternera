defmodule Alternera.Repo.Migrations.RequestBuildNumber do
  @moduledoc """
  A request's changes are written at once and grouped in its history, and
  a version number is stamped only when it is built: `build_number` is
  added, every request already built becomes version 1, and the draft
  change (`intake_draft_changes`) goes. A draft change still open is lost
  with it: nothing reads it any more.
  """

  use Ecto.Migration

  def up do
    alter table(:intakes) do
      add :build_number, :bigint, null: false, default: 0
    end

    execute """
    UPDATE intakes SET build_number = 1
    WHERE built_version IS NOT NULL OR status = 'built'
    """

    drop_if_exists unique_index(:intake_draft_changes, [:tenant_id, :intake_id],
                     name: "intake_draft_changes_unique_intake_index"
                   )

    drop_if_exists table(:intake_draft_changes)
  end

  def down do
    create table(:intake_draft_changes, primary_key: false) do
      add :id, :uuid, null: false, default: fragment("uuidv7()"), primary_key: true
      add :values, :map, null: false, default: %{}
      add :marks, :map, null: false, default: %{}

      add :inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")

      add :updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")

      add :tenant_id,
          references(:tenants,
            column: :id,
            name: "intake_draft_changes_tenant_id_fkey",
            type: :uuid,
            prefix: "public",
            on_delete: :delete_all
          ),
          null: false

      add :intake_id,
          references(:intakes,
            column: :id,
            name: "intake_draft_changes_intake_id_fkey",
            type: :uuid,
            prefix: "public",
            on_delete: :delete_all
          ),
          null: false

      add :started_by_id,
          references(:users,
            column: :id,
            name: "intake_draft_changes_started_by_id_fkey",
            type: :uuid,
            prefix: "public",
            on_delete: :nilify_all
          )
    end

    create unique_index(:intake_draft_changes, [:tenant_id, :intake_id],
             name: "intake_draft_changes_unique_intake_index"
           )

    alter table(:intakes) do
      remove :build_number
    end
  end
end
