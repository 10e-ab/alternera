defmodule AliveProxy.Repo.Migrations.AddProxyAuthentication do
  use Ecto.Migration

  def change do
    # Create proxy_credentials table
    create table(:proxy_credentials, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("gen_random_uuid()")
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), null: false
      add :username, :string, null: false
      add :password_hash, :string, null: false
      add :active, :boolean, default: true, null: false
      
      timestamps(type: :utc_datetime_usec)
    end
    
    create unique_index(:proxy_credentials, [:username])
    create index(:proxy_credentials, [:user_id])
    create index(:proxy_credentials, [:active])
    
    # Add user_id to proxy_requests table
    alter table(:proxy_requests) do
      add :user_id, references(:users, type: :uuid, on_delete: :nilify_all)
    end
    
    create index(:proxy_requests, [:user_id])
    
    # Add user_id to proxy_responses table
    alter table(:proxy_responses) do
      add :user_id, references(:users, type: :uuid, on_delete: :nilify_all)
    end
    
    create index(:proxy_responses, [:user_id])
  end
end