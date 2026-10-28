defmodule AlterneraProxy.Repo.Migrations.DropProxyCredentialsAndSettings do
  @moduledoc """
  Drops `proxy_credentials` and `settings`, whose resources
  (`Accounts.ProxyCredential`, superseded by `ProxyUser`, and
  `Proxy.Settings`, superseded by the tenant's own settings) had no readers
  or writers left.

  `down` recreates both tables as they stood after the migrations that
  created and altered them (rows are not restored):

    * `proxy_credentials`: 20250819184602_add_proxy_authentication,
      20250820152943_add_auth_mode_to_proxy_credentials
    * `settings`: 20250809084101_create_settings_table and the later ones that
      renamed and added columns, up to 20250823092407_add_ignored_hosts_to_settings
  """

  use Ecto.Migration

  def up do
    drop table(:proxy_credentials)

    drop table(:settings)
  end

  def down do
    create table(:settings, primary_key: false) do
      add :id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true
      add :mask_headers, {:array, :text}, default: []
      add :mask_query_params, {:array, :text}, default: []

      add :created_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")

      add :updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")

      add :mask_body_patterns, {:array, :text}, default: []
      add :allow_filter_on_masked_data, :boolean, default: false
      add :auto_pause_on_expand, :boolean, default: false
      add :timezone, :text, default: "UTC"
      add :redaction_enabled, :boolean, null: false, default: false
      add :redact_headers, {:array, :string}, default: []
      add :redact_query_params, {:array, :string}, default: []
      add :redact_body_patterns, {:array, :string}, default: []
      add :ignored_hosts, {:array, :text}, default: []
    end

    create table(:proxy_credentials, primary_key: false) do
      add :id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true

      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), null: false

      add :username, :string, null: false
      add :password_hash, :string, null: false
      add :active, :boolean, null: false, default: true
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :auth_mode, :string, null: false, default: "ip"
    end

    create unique_index(:proxy_credentials, [:username])
    create index(:proxy_credentials, [:user_id])
    create index(:proxy_credentials, [:active])
    create index(:proxy_credentials, [:auth_mode])
  end
end
