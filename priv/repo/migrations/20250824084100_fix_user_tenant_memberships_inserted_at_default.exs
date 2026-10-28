defmodule AlterneraProxy.Repo.Migrations.FixUserTenantMembershipsInsertedAtDefault do
  use Ecto.Migration

  def change do
    alter table(:user_tenant_memberships) do
      modify :inserted_at, :utc_datetime_usec, default: fragment("(now() AT TIME ZONE 'utc')")
    end
  end
end
