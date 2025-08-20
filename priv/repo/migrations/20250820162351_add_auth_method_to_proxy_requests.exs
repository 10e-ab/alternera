defmodule AliveProxy.Repo.Migrations.AddAuthMethodToProxyRequests do
  use Ecto.Migration

  def change do
    alter table(:proxy_requests) do
      add :auth_method, :string  # "ip", "basic", or "both"
      add :auth_ip, :string      # The IP used for authentication if applicable
    end
    
    # Add index for faster lookups
    create index(:proxy_requests, [:auth_ip])
    create index(:proxy_requests, [:auth_method])
  end
end
