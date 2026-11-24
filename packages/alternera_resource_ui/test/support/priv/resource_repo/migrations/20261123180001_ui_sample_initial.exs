defmodule AlterneraProxy.Resource.Repo.Migrations.UISampleInitial do
  @moduledoc false
  # Hand-written from the SDK sample's generated migration: the UI kit's
  # tests need one table and its versions, not a contract-checked package.

  use Ecto.Migration

  def up do
    execute("CREATE SCHEMA IF NOT EXISTS resources_ui_sample")

    create table(:gadgets, primary_key: false, prefix: "resources_ui_sample") do
      add(:tenant_id, :uuid, null: false)
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:code, :text, null: false)
      add(:name, :text, null: false)
      add(:weight, :decimal)
      add(:active, :boolean, null: false, default: true)
    end

    create(
      unique_index(:gadgets, [:tenant_id, :id],
        name: "gadgets_alternera_tenant_key_index",
        prefix: "resources_ui_sample"
      )
    )

    create(
      unique_index(:gadgets, [:tenant_id, :code],
        name: "gadgets_code_index",
        prefix: "resources_ui_sample"
      )
    )

    create table(:gadgets_versions, primary_key: false, prefix: "resources_ui_sample") do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:version_action_type, :text, null: false)
      add(:version_action_name, :text, null: false)
      add(:tenant_id, :uuid, null: false)
      add(:version_source_id, :uuid, null: false)
      add(:changes, :map)

      add(:version_inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:version_updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:actor_id, :uuid)
    end

    create(index(:gadgets_versions, [:tenant_id], prefix: "resources_ui_sample"))
  end

  def down do
    drop(table(:gadgets_versions, prefix: "resources_ui_sample"))
    drop(table(:gadgets, prefix: "resources_ui_sample"))
  end
end
