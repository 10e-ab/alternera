defmodule AlterneraProxy.Repo.Migrations.AddSensitiveBodyPatternsToSettings do
  use Ecto.Migration

  def change do
    alter table(:settings) do
      add :sensitive_body_patterns, {:array, :text}, default: []
    end
  end
end
