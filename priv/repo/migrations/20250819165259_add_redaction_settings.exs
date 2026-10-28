defmodule AlterneraProxy.Repo.Migrations.AddRedactionSettings do
  use Ecto.Migration

  def change do
    alter table(:settings) do
      add :redaction_enabled, :boolean, default: false, null: false
      add :redact_headers, {:array, :string}, default: []
      add :redact_query_params, {:array, :string}, default: []
      add :redact_body_patterns, {:array, :string}, default: []
    end
  end
end
