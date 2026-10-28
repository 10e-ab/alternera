defmodule AlterneraProxy.Repo.Migrations.TenantPipelineCallsSendTraceparent do
  @moduledoc """
  Adds the tenant setting `pipeline_calls_send_traceparent` (default false).
  """

  use Ecto.Migration

  def up do
    alter table(:tenants) do
      add :pipeline_calls_send_traceparent, :boolean, null: false, default: false
    end
  end

  def down do
    alter table(:tenants) do
      remove :pipeline_calls_send_traceparent
    end
  end
end
