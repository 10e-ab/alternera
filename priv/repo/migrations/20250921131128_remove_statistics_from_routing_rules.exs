defmodule AlterneraProxy.Repo.Migrations.RemoveStatisticsFromRoutingRules do
  use Ecto.Migration

  def change do
    alter table(:routing_rules) do
      remove :hit_count, :integer
      remove :last_used_at, :utc_datetime_usec
    end
  end
end
