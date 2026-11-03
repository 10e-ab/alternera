defmodule AlterneraProxy.Integration.Pipelines.CallerGroupTest do
  @moduledoc """
  A pipeline with a `caller_group` condition applies to the requests of a
  proxy user in that group: `Pipelines.Engine.apply_pipelines/3` stamps the
  caller's groups before it matches (`Proxy.CallerGroups`).
  """
  # async: false — creates and drops the tenant's pipeline_executions partitions (DDL).
  use AlterneraProxy.DataCase, async: false
  import AlterneraProxy.PipelineFactory
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0, create_proxy_user: 2]

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Partition.{Manager, Naming}
  alias AlterneraProxy.Pipelines

  setup do
    tenant_id = create_tenant().id

    :ok = Manager.create_tenant_partition(:pipeline_executions, tenant_id)
    {year, week} = Naming.current_week()
    :ok = Manager.create_week_partition(:pipeline_executions, tenant_id, year, week)

    on_exit(fn ->
      partition_name = Naming.tenant_partition_name(:pipeline_executions, tenant_id)
      AlterneraProxy.Repo.query!("DROP TABLE IF EXISTS \"#{partition_name}\" CASCADE")
    end)

    insert_pipeline(%{
      tenant_id: tenant_id,
      name: "Partners only",
      host_pattern: "localhost",
      conditions: [%{"type" => "caller_group", "value" => "partners"}],
      enabled: true,
      priority: 10,
      request_transformations: [%{"type" => "rewrite_host", "target_host" => "localhost:8089"}]
    })

    tenant = %{id: tenant_id}

    {:ok,
     tenant_id: tenant_id,
     partner: create_proxy_user(tenant, %{groups: ["partners"]}),
     other: create_proxy_user(tenant, %{groups: ["ops"]})}
  end

  defp set_licence(enabled?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :client_auth, enabled?))
  end

  defp request(tenant_id, proxy_user_id) do
    %{
      method: "GET",
      url: "http://localhost:8082/orders",
      headers: %{"Host" => "localhost:8082", "X-Tenant-ID" => tenant_id},
      path: "/orders",
      auth_info: %{proxy_user_id: proxy_user_id, tenant_id: tenant_id}
    }
  end

  test "applies to a caller in the group only", ctx do
    set_licence(true)

    {:ok, partner, applied} =
      Pipelines.Engine.apply_pipelines(request(ctx.tenant_id, ctx.partner.id), ctx.tenant_id)

    assert partner.url == "http://localhost:8089/orders"
    assert applied != []

    {:ok, other, []} =
      Pipelines.Engine.apply_pipelines(request(ctx.tenant_id, ctx.other.id), ctx.tenant_id)

    assert other.url == "http://localhost:8082/orders"

    {:ok, anonymous, []} =
      Pipelines.Engine.apply_pipelines(request(ctx.tenant_id, nil), ctx.tenant_id)

    assert anonymous.url == "http://localhost:8082/orders"
  end

  test "without the licence no caller is in any group", ctx do
    set_licence(false)

    {:ok, partner, []} =
      Pipelines.Engine.apply_pipelines(request(ctx.tenant_id, ctx.partner.id), ctx.tenant_id)

    assert partner.url == "http://localhost:8082/orders"
  end
end
