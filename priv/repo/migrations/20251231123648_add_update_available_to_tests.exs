defmodule AlterneraProxy.Repo.Migrations.AddUpdateAvailableToTests do
  use Ecto.Migration

  def change do
    # Add missing columns to tests table
    execute """
            DO $$
            BEGIN
              IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name='tests' AND column_name='last_staleness_check_at') THEN
                ALTER TABLE tests ADD COLUMN last_staleness_check_at timestamp;
              END IF;
              IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name='tests' AND column_name='last_updated_from_exchange_id') THEN
                ALTER TABLE tests ADD COLUMN last_updated_from_exchange_id uuid;
              END IF;
              IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name='tests' AND column_name='similarity_config') THEN
                ALTER TABLE tests ADD COLUMN similarity_config jsonb DEFAULT '{}'::jsonb;
              END IF;
              IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name='tests' AND column_name='url_pattern_config') THEN
                ALTER TABLE tests ADD COLUMN url_pattern_config jsonb DEFAULT '{}'::jsonb;
              END IF;
            END
            $$;
            """,
            """
            SELECT 1;
            """
  end
end
