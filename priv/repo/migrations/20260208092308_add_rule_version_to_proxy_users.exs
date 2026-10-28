defmodule AlterneraProxy.Repo.Migrations.AddRuleVersionToProxyUsers do
  use Ecto.Migration

  def up do
    alter table(:proxy_users) do
      add :rule_version, :bigint
    end
  end

  def down do
    alter table(:proxy_users) do
      remove :rule_version
    end
  end
end
