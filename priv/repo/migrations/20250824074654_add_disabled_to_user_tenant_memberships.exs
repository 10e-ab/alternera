defmodule AlterneraProxy.Repo.Migrations.AddDisabledToUserTenantMemberships do
  use Ecto.Migration

  def change do
    alter table(:user_tenant_memberships) do
      add :disabled, :boolean, default: false, null: false
    end
  end
end
