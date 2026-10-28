defmodule AlterneraProxy.Repo.Migrations.AddAllowFilterOnMaskedDataToSettings do
  use Ecto.Migration

  def change do
    alter table(:settings) do
      add :allow_filter_on_masked_data, :boolean, default: false
    end
  end
end
