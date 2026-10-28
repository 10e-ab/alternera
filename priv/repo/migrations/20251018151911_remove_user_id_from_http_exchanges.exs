defmodule AlterneraProxy.Repo.Migrations.RemoveUserIdFromHttpExchanges do
  use Ecto.Migration

  def up do
    # Drop the foreign key constraint first
    drop constraint(:http_exchanges, :http_exchanges_user_id_fkey)

    # Drop the unused user_id column
    alter table(:http_exchanges) do
      remove :user_id
    end
  end

  def down do
    # Add the column back
    alter table(:http_exchanges) do
      add :user_id, :uuid
    end

    # Recreate the foreign key constraint
    alter table(:http_exchanges) do
      modify :user_id, references(:users, type: :uuid, on_delete: :nilify_all)
    end
  end
end
