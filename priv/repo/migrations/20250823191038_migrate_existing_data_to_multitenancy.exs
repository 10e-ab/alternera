defmodule AlterneraProxy.Repo.Migrations.MigrateExistingDataToMultitenancy do
  use Ecto.Migration
  import Ecto.Query

  def up do
    # This migration should run after the structure migration
    # It migrates existing data to the new multitenancy structure

    execute """
    DO $$
    DECLARE
      default_tenant_id uuid;
      setting_record record;
    BEGIN
      -- A fresh database has nothing to migrate. Until 2026-09-26 this block
      -- still inserted the default tenant on a fresh database, straight into
      -- the table: no :create action, so no configured masking defaults, no
      -- tenant CA, no partitions, and the legacy protocol mapping below left
      -- it accepting HTTP/1.1 only. The seeds then found that tenant and
      -- returned it untouched. Leave a fresh database to the seeds.
      IF NOT EXISTS (SELECT 1 FROM users)
         AND NOT EXISTS (SELECT 1 FROM settings)
         AND NOT EXISTS (SELECT 1 FROM proxy_credentials) THEN
        RAISE NOTICE 'Fresh database: no legacy data to migrate; the seeds create the default tenant';
        RETURN;
      END IF;

      -- Create default tenant from existing settings
      SELECT id INTO default_tenant_id FROM tenants WHERE name = 'Default Organization';
      
      IF default_tenant_id IS NULL THEN
        -- Get existing settings if they exist
        SELECT * INTO setting_record FROM settings LIMIT 1;
        
        IF setting_record IS NOT NULL THEN
          -- Create tenant with settings from existing settings table
          INSERT INTO tenants (
            id, name,
            mask_headers, mask_query_params, mask_body_patterns,
            allow_filter_on_masked_data, ignored_hosts,
            redaction_enabled, redact_headers, redact_query_params, redact_body_patterns,
            inserted_at, updated_at
          )
          VALUES (
            gen_random_uuid(), 'Default Organization',
            COALESCE(setting_record.mask_headers, '{}'),
            COALESCE(setting_record.mask_query_params, '{}'),
            COALESCE(setting_record.mask_body_patterns, '{}'),
            COALESCE(setting_record.allow_filter_on_masked_data, false),
            COALESCE(setting_record.ignored_hosts, '{}'),
            COALESCE(setting_record.redaction_enabled, false),
            COALESCE(setting_record.redact_headers, '{}'),
            COALESCE(setting_record.redact_query_params, '{}'),
            COALESCE(setting_record.redact_body_patterns, '{}'),
            NOW(), NOW()
          )
          RETURNING id INTO default_tenant_id;
        ELSE
          -- Create default tenant with empty settings
          INSERT INTO tenants (id, name, inserted_at, updated_at)
          VALUES (gen_random_uuid(), 'Default Organization', NOW(), NOW())
          RETURNING id INTO default_tenant_id;
        END IF;
      END IF;
      
      -- Assign all existing users to default tenant as tenant_admin
      INSERT INTO user_tenant_memberships (id, user_id, tenant_id, role, joined_at, inserted_at, updated_at)
      SELECT gen_random_uuid(), id, default_tenant_id, 'tenant_admin', NOW(), NOW(), NOW()
      FROM users
      WHERE NOT EXISTS (
        SELECT 1 FROM user_tenant_memberships 
        WHERE user_id = users.id AND tenant_id = default_tenant_id
      );
      
      -- Set current_tenant_id for all users to the default tenant
      UPDATE users SET current_tenant_id = default_tenant_id
      WHERE current_tenant_id IS NULL;
      
      -- Migrate proxy_credentials to proxy_users
      INSERT INTO proxy_users (
        id, tenant_id, username, display_name, 
        password_hash, active, auth_mode, inserted_at, updated_at
      )
      SELECT 
        pc.id, 
        default_tenant_id,
        pc.username,
        COALESCE(u.email, pc.username), -- Use email as display name or fallback to username
        pc.password_hash,
        pc.active,
        pc.auth_mode::text,
        pc.inserted_at,
        pc.updated_at
      FROM proxy_credentials pc
      LEFT JOIN users u ON pc.user_id = u.id
      WHERE NOT EXISTS (
        SELECT 1 FROM proxy_users WHERE username = pc.username
      );
      
      -- Update proxy_ip_addresses to link to proxy_users and tenant
      UPDATE proxy_ip_addresses pip
      SET 
        proxy_user_id = pu.id,
        tenant_id = default_tenant_id
      FROM proxy_credentials pc
      JOIN proxy_users pu ON pc.username = pu.username
      WHERE pip.user_id = pc.user_id
        AND pip.proxy_user_id IS NULL;
      
      -- Update http_exchanges with tenant_id and proxy_user_id
      UPDATE http_exchanges he
      SET 
        tenant_id = default_tenant_id,
        proxy_user_id = pu.id
      FROM proxy_credentials pc
      JOIN proxy_users pu ON pc.username = pu.username
      WHERE he.user_id = pc.user_id
        AND he.tenant_id IS NULL;
      
      -- Update http_exchanges without user_id to default tenant
      UPDATE http_exchanges
      SET tenant_id = default_tenant_id
      WHERE tenant_id IS NULL AND user_id IS NULL;
      
      -- Update mocks with tenant_id
      UPDATE mocks
      SET tenant_id = default_tenant_id
      WHERE tenant_id IS NULL;
      
      -- Update api_keys with tenant_id
      UPDATE api_keys ak
      SET tenant_id = default_tenant_id
      WHERE ak.tenant_id IS NULL;
      
      RAISE NOTICE 'Data migration completed. Default tenant ID: %', default_tenant_id;
    END $$;
    """
  end

  def down do
    # This is a data migration, we don't reverse it
    # The structural migration will handle dropping columns/tables
  end
end
