defmodule AlterneraProxy.Repo.Migrations.AddCascadeDeleteToRuleExecutions do
  use Ecto.Migration

  def up do
    # Drop the existing foreign key constraint
    drop constraint(:rule_executions, "rule_executions_exchange_id_fkey")

    # Recreate with ON DELETE CASCADE
    alter table(:rule_executions) do
      modify :exchange_id,
             references(:http_exchanges,
               column: :id,
               name: "rule_executions_exchange_id_fkey",
               type: :uuid,
               prefix: "public",
               on_delete: :delete_all
             )
    end
  end

  def down do
    # Drop the cascade constraint
    drop constraint(:rule_executions, "rule_executions_exchange_id_fkey")

    # Recreate without cascade
    alter table(:rule_executions) do
      modify :exchange_id,
             references(:http_exchanges,
               column: :id,
               name: "rule_executions_exchange_id_fkey",
               type: :uuid,
               prefix: "public"
             )
    end
  end
end
