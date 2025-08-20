defmodule AliveProxy.Repo.Migrations.CreateProxyIpAddresses do
  use Ecto.Migration

  def change do
    create table(:proxy_ip_addresses, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("gen_random_uuid()")
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), null: false
      add :ip_address, :string, null: false
      add :description, :string
      add :active, :boolean, default: true, null: false
      
      timestamps(type: :utc_datetime_usec)
    end

    # Ensure IP addresses are globally unique
    create unique_index(:proxy_ip_addresses, [:ip_address])
    
    # Index for fast lookup by user
    create index(:proxy_ip_addresses, [:user_id])
    
    # Index for fast authentication lookup
    create index(:proxy_ip_addresses, [:ip_address, :active])
  end
end