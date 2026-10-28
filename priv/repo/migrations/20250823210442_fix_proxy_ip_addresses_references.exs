defmodule AlterneraProxy.Repo.Migrations.FixProxyIpAddressesReferences do
  use Ecto.Migration

  def up do
    # First, delete any existing rows since we're changing constraints
    execute "DELETE FROM proxy_ip_addresses"

    # Drop existing indexes that we need to recreate
    drop_if_exists index(:proxy_ip_addresses, [:user_id])
    drop_if_exists index(:proxy_ip_addresses, [:ip_address, :active])

    # Remove user_id column 
    alter table(:proxy_ip_addresses) do
      remove_if_exists :user_id, :uuid
    end

    # Update constraints on existing columns to NOT NULL
    execute """
      ALTER TABLE proxy_ip_addresses 
      ALTER COLUMN proxy_user_id SET NOT NULL
    """

    execute """
      ALTER TABLE proxy_ip_addresses 
      ALTER COLUMN tenant_id SET NOT NULL
    """

    # Add missing foreign key constraints if they don't exist
    execute """
      DO $$
      BEGIN
        IF NOT EXISTS (
          SELECT 1 FROM information_schema.table_constraints 
          WHERE constraint_type = 'FOREIGN KEY' 
          AND table_name = 'proxy_ip_addresses'
          AND constraint_name LIKE '%proxy_user_id%'
        ) THEN
          ALTER TABLE proxy_ip_addresses 
          ADD CONSTRAINT proxy_ip_addresses_proxy_user_id_fkey 
          FOREIGN KEY (proxy_user_id) REFERENCES proxy_users(id) ON DELETE CASCADE;
        END IF;
        
        IF NOT EXISTS (
          SELECT 1 FROM information_schema.table_constraints 
          WHERE constraint_type = 'FOREIGN KEY' 
          AND table_name = 'proxy_ip_addresses'
          AND constraint_name LIKE '%tenant_id%'
        ) THEN
          ALTER TABLE proxy_ip_addresses 
          ADD CONSTRAINT proxy_ip_addresses_tenant_id_fkey 
          FOREIGN KEY (tenant_id) REFERENCES tenants(id) ON DELETE CASCADE;
        END IF;
      END $$;
    """

    # Create indexes
    create_if_not_exists index(:proxy_ip_addresses, [:proxy_user_id])
    create_if_not_exists index(:proxy_ip_addresses, [:tenant_id])
    create_if_not_exists index(:proxy_ip_addresses, [:ip_address, :active])
  end

  def down do
    # This is a one-way migration since we're fixing a schema issue
    raise "This migration cannot be rolled back"
  end
end
