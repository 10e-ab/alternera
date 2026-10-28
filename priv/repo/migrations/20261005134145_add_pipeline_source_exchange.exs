defmodule AlterneraProxy.Repo.Migrations.AddPipelineSourceExchange do
  @moduledoc """
  Adds `pipelines.source_exchange_id`, the recorded exchange a pipeline was
  made from (the editor's preview runs against it). No foreign key:
  exchanges live in the partitioned traffic store and retention deletes
  them.

  Generated with `mix ash.codegen add_pipeline_source_exchange`; only this
  moduledoc was added by hand.
  """

  use Ecto.Migration

  def up do
    alter table(:pipelines) do
      add :source_exchange_id, :uuid
    end
  end

  def down do
    alter table(:pipelines) do
      remove :source_exchange_id
    end
  end
end
