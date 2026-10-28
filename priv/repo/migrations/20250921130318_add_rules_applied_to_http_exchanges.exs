defmodule AlterneraProxy.Repo.Migrations.AddRulesAppliedToHttpExchanges do
  use Ecto.Migration

  def change do
    alter table(:http_exchanges) do
      add :rules_applied, :boolean, default: false, null: false
      add :applied_rule_ids, {:array, :uuid}, default: []
    end

    create index(:http_exchanges, [:rules_applied])
    create index(:http_exchanges, [:applied_rule_ids], using: :gin)
  end
end
