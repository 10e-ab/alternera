defmodule AlterneraProxy.Repo.Migrations.AddMissingUpdateAvailableColumn do
  use Ecto.Migration

  def change do
    execute """
            DO $$
            BEGIN
              IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name='tests' AND column_name='update_available') THEN
                ALTER TABLE tests ADD COLUMN update_available boolean DEFAULT false;
              END IF;
            END
            $$;
            """,
            """
            SELECT 1;
            """
  end
end
