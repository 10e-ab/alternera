defmodule AlterneraProxy.Pipelines.PipelineExecutionMaskingTest do
  @moduledoc """
  A pipeline execution records the request URL before and after the
  pipelines. The exchange it belongs to is masked for a reader who may not
  see the tenant's values, but the execution was read raw by every page that
  shows it (the monitor's and the search page's execution dialog, the
  pipelines page's executions tab), so a masked query parameter was in plain
  sight one click away. Reads by a user are now masked the same way the
  exchange is.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Pipelines.PipelineExecution

  @secret "s3cret-token-value"

  setup do
    tenant = create_tenant(%{mask_query_params: ["token"]})
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    url = "https://api.example.com/v1?token=#{@secret}&page=2"

    execution =
      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        pipeline_id: Ecto.UUID.generate(),
        exchange_id: Ecto.UUID.generate(),
        method: "GET",
        original_url: url,
        transformed_url: url,
        conditions_matched: true,
        success: true
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    %{tenant: tenant, execution: execution}
  end

  defp read_as(actor, tenant) do
    PipelineExecution
    |> Ash.Query.filter(inserted_at > ago(1, :hour))
    |> Ash.read!(actor: actor, tenant: tenant.id)
  end

  test "a log viewer reads the URLs masked", ctx do
    viewer = create_user(%{})
    create_membership(viewer, ctx.tenant, "log_viewer")

    [execution] = read_as(viewer, ctx.tenant)

    refute execution.original_url =~ @secret
    refute execution.transformed_url =~ @secret
    assert execution.original_url =~ "page=2"
  end

  test "a tenant admin reads them as recorded", ctx do
    admin = create_user(%{})
    create_membership(admin, ctx.tenant, "tenant_admin")

    [execution] = read_as(admin, ctx.tenant)

    assert execution.original_url =~ @secret
  end
end
