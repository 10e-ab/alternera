defmodule AlterneraProxy.Repo.Migrations.AddIgnoredHostsToSettings do
  use Ecto.Migration

  def change do
    alter table(:settings) do
      add :ignored_hosts, {:array, :text}, default: []
    end
  end
end
