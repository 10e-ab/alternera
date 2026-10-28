defmodule AlterneraProxy.Repo.Migrations.AddAuthMethodToProxyRequests do
  use Ecto.Migration

  def change do
    alter table(:proxy_requests) do
      # "ip", "basic", or "both"
      add :auth_method, :string
      # The IP used for authentication if applicable
      add :auth_ip, :string
    end

    # Add index for faster lookups
    create index(:proxy_requests, [:auth_ip])
    create index(:proxy_requests, [:auth_method])
  end
end
