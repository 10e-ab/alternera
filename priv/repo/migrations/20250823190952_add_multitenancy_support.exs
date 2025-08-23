defmodule AliveProxy.Repo.Migrations.AddMultitenancySupport do
  use Ecto.Migration

  def change do
    # Create tenants table
    create table(:tenants, primary_key: false) do
      add :id, :binary_id, primary_key: true, default: fragment("gen_random_uuid()")
      add :name, :string, null: false
      
      # Masking settings (UI display only)
      add :mask_headers, {:array, :string}, default: []
      add :mask_query_params, {:array, :string}, default: []
      add :mask_body_patterns, {:array, :string}, default: []
      add :allow_filter_on_masked_data, :boolean, default: false
      
      # Other settings
      add :ignored_hosts, {:array, :string}, default: []
      
      # Redaction settings (permanent data removal)
      add :redaction_enabled, :boolean, default: false
      add :redact_headers, {:array, :string}, default: []
      add :redact_query_params, {:array, :string}, default: []
      add :redact_body_patterns, {:array, :string}, default: []
      
      timestamps()
    end

    create unique_index(:tenants, [:name])

    # Create user_tenant_memberships table
    create table(:user_tenant_memberships, primary_key: false) do
      add :id, :binary_id, primary_key: true, default: fragment("gen_random_uuid()")
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :delete_all), null: false
      add :role, :string, null: false  # Will be validated at app level: tenant_admin, mock_admin, log_viewer, proxy_user
      add :joined_at, :utc_datetime_usec, default: fragment("now()")
      
      timestamps()
    end

    create index(:user_tenant_memberships, [:user_id])
    create index(:user_tenant_memberships, [:tenant_id])
    create unique_index(:user_tenant_memberships, [:user_id, :tenant_id])

    # Update users table
    alter table(:users) do
      add :is_super_admin, :boolean, default: false, null: false
      add :timezone, :string, default: "UTC"
      add :auto_pause_on_expand, :boolean, default: false
      add :current_tenant_id, references(:tenants, type: :binary_id, on_delete: :nilify_all)
    end

    create index(:users, [:current_tenant_id])

    # Create proxy_users table (replacing proxy_credentials)
    create table(:proxy_users, primary_key: false) do
      add :id, :binary_id, primary_key: true, default: fragment("gen_random_uuid()")
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :delete_all), null: false
      add :username, :string, null: false
      add :display_name, :string, null: false
      add :password_hash, :string, null: false
      add :active, :boolean, default: true, null: false
      add :auth_mode, :string, default: "ip", null: false  # basic, ip, or both
      
      timestamps()
    end

    create index(:proxy_users, [:tenant_id])
    create unique_index(:proxy_users, [:username])

    # Update proxy_ip_addresses table
    alter table(:proxy_ip_addresses) do
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :delete_all)
      add :proxy_user_id, references(:proxy_users, type: :binary_id, on_delete: :delete_all)
    end

    create index(:proxy_ip_addresses, [:tenant_id])
    create index(:proxy_ip_addresses, [:proxy_user_id])

    # Update http_exchanges table
    alter table(:http_exchanges) do
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :delete_all)
      add :proxy_user_id, references(:proxy_users, type: :binary_id, on_delete: :nilify_all)
    end

    create index(:http_exchanges, [:tenant_id])
    create index(:http_exchanges, [:proxy_user_id])

    # Update mocks table
    alter table(:mocks) do
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :delete_all)
    end

    create index(:mocks, [:tenant_id])

    # Update api_keys table
    alter table(:api_keys) do
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :delete_all)
    end

    create index(:api_keys, [:tenant_id])
  end

  def down do
    # Remove indexes and constraints
    drop index(:api_keys, [:tenant_id])
    drop index(:mocks, [:tenant_id])
    drop index(:http_exchanges, [:proxy_user_id])
    drop index(:http_exchanges, [:tenant_id])
    drop index(:proxy_ip_addresses, [:proxy_user_id])
    drop index(:proxy_ip_addresses, [:tenant_id])
    drop index(:users, [:current_tenant_id])

    # Remove columns from existing tables
    alter table(:api_keys) do
      remove :tenant_id
    end

    alter table(:mocks) do
      remove :tenant_id
    end

    alter table(:http_exchanges) do
      remove :tenant_id
      remove :proxy_user_id
    end

    alter table(:proxy_ip_addresses) do
      remove :tenant_id
      remove :proxy_user_id
    end

    alter table(:users) do
      remove :is_super_admin
      remove :timezone
      remove :auto_pause_on_expand
      remove :current_tenant_id
    end

    # Drop new tables
    drop table(:proxy_users)
    drop table(:user_tenant_memberships)
    drop table(:tenants)
  end
end