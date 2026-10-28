defmodule AlterneraProxy.Repo.Migrations.AddDisabledFields do
  use Ecto.Migration

  def change do
    # Add disabled field to tenants table
    alter table(:tenants) do
      add :disabled, :boolean, default: false, null: false
    end

    # Add disabled field to api_keys table  
    alter table(:api_keys) do
      add :disabled, :boolean, default: false, null: false
    end
  end
end
