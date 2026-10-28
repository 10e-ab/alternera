defmodule AlterneraProxy.Repo.Migrations.AddAuthModeToProxyCredentials do
  use Ecto.Migration

  def change do
    alter table(:proxy_credentials) do
      add :auth_mode, :string, default: "ip", null: false
    end

    # Index for fast lookup by auth_mode
    create index(:proxy_credentials, [:auth_mode])
  end
end
