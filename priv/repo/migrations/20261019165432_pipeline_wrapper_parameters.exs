defmodule AlterneraProxy.Repo.Migrations.PipelineWrapperParameters do
  @moduledoc """
  Spec 059 Q10: a wrapper's expected values are its parameters of kind
  `wrapper`, so the `expects` column goes. Stored values are not
  converted: the few pipelines that used `expects` and the `provided`
  location are converted by hand.
  """

  use Ecto.Migration

  def up do
    alter table(:pipelines) do
      remove :expects
    end
  end

  def down do
    alter table(:pipelines) do
      add :expects, {:array, :map}, null: false, default: []
    end
  end
end
