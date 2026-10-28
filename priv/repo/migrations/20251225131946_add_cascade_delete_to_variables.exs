defmodule AlterneraProxy.Repo.Migrations.AddCascadeDeleteToVariables do
  use Ecto.Migration

  def up do
    # Drop the existing foreign key constraint
    drop constraint(:variables, "variables_environment_id_fkey")

    # Add the new foreign key with ON DELETE CASCADE
    alter table(:variables) do
      modify :environment_id,
             references(:environments,
               column: :id,
               name: "variables_environment_id_fkey",
               type: :uuid,
               prefix: "public",
               on_delete: :delete_all
             )
    end
  end

  def down do
    # Drop the cascade foreign key
    drop constraint(:variables, "variables_environment_id_fkey")

    # Restore the original foreign key without cascade
    alter table(:variables) do
      modify :environment_id,
             references(:environments,
               column: :id,
               name: "variables_environment_id_fkey",
               type: :uuid,
               prefix: "public"
             )
    end
  end
end
