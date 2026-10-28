# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineForwardSpecificTest do
  @moduledoc """
  What pipelines do only at the forward door (spec 047, T059), in both
  evaluation modes:

    1. A Proxy User condition matches the proxy user the client
       authenticated as.
    2. Inside a CONNECT tunnel the proxy intercepts, pipelines run; for a
       host the tenant ignores (a blind passthrough tunnel) they do not,
       and nothing is recorded for them.

  The fully mocked CONNECT island (no pipelines run there) is covered by
  the interception unit tests.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_forward_specific_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(doors: [:forward], protocols: [:https1])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 ForwardOnly")
    user = SystemTestHelper.get_system_test_proxy_user()

    H.create_pipeline!(ctx, "proxy user", "/fw-proxy-user", %{
      conditions: [
        %{"type" => "path", "operator" => "starts_with", "pattern" => "/fw-proxy-user"},
        %{"type" => "proxy_user", "value" => user.id}
      ],
      on_receive: [H.set_header("X-Proxy-User", "matched")]
    })

    H.create_pipeline!(ctx, "tunnel", "/fw-tunnel", %{on_receive: [H.set_header("X-Intercepted", "yes")]})

    {:ok, ctx}
  end

  test "1. a Proxy User condition matches the authenticated user", ctx do
    response = PipelineMatrix.send!(ctx, path: "/fw-proxy-user/echo")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert Jason.decode!(response.body)["headers"]["x-proxy-user"] == ["matched"]
  end

  test "2. pipelines run in an intercepted tunnel, not in a passthrough one", ctx do
    intercepted = PipelineMatrix.send!(ctx, path: "/fw-tunnel/echo")
    assert intercepted.status == 200, "#{ctx.label}: #{intercepted.status} #{inspect(intercepted.error)}"
    assert Jason.decode!(intercepted.body)["headers"]["x-intercepted"] == ["yes"]

    tenant = SystemTestHelper.get_system_test_tenant()
    original = tenant.ignored_hosts || []
    {:ok, _} = SystemTestHelper.update_tenant_via_api(tenant.id, %{ignored_hosts: ["localhost" | original]})
    on_exit(fn -> SystemTestHelper.update_tenant_via_api(tenant.id, %{ignored_hosts: original}) end)
    Process.sleep(500)

    blind = PipelineMatrix.send!(ctx, path: "/fw-tunnel/echo")
    assert blind.status == 200, "#{ctx.label}: #{blind.status} #{inspect(blind.error)}"
    refute Map.has_key?(Jason.decode!(blind.body)["headers"], "x-intercepted")
    assert SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, blind.test_id, timeout: 2_000) == nil
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
