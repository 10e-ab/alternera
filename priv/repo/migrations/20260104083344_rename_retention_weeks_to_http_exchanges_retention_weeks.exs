defmodule AlterneraProxy.Repo.Migrations.RenameRetentionWeeksToHttpExchangesRetentionWeeks do
  use Ecto.Migration

  def change do
    rename table(:tenants), :retention_weeks, to: :http_exchanges_retention_weeks
  end
end
