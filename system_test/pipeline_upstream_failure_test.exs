# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/pipeline_scenario_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineUpstreamFailureTest do
  @moduledoc """
  An upstream failure reaches On error through the live proxy
  (quickstart §4):

    1. HTTP/1.1 to a port nothing listens on: On error answers instead of
       the proxy's 502, with `${error.type}` (`connection`) and
       `${error.status}` (502).
    2. Without On error the proxy's own 502 is unchanged.
    3. HTTP/2 (CONNECT-MITM, ALPN h2) to a dead port: On error answers.

  Pipelines are named `Test: UpstreamFailure …`, swept on entry and exit.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_upstream_failure_test.exs
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.ProtocolRequestHelper
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all do
    {:ok, ctx: H.setup_context!("Test: UpstreamFailure")}
  end

  test "1. HTTP/1.1: On error answers a refused connection", %{ctx: ctx} do
    H.create_pipeline!(ctx, "h1", "/upfail-h1", %{
      on_error: [H.respond(503, "${error.type} ${error.status}")]
    })

    {response, test_id} =
      SystemTestHelper.make_proxy_request(to: "http://localhost:#{H.unused_port()}/upfail-h1")

    assert response.status == 503
    assert response.body == "connection 502"
    assert H.recorded!(ctx, test_id).answered_by == "pipeline"
  end

  test "2. without On error the proxy answers as before", %{ctx: ctx} do
    H.create_pipeline!(ctx, "plain", "/upfail-plain", %{on_request: [H.set_header("X-A", "1")]})

    {response, _} =
      SystemTestHelper.make_proxy_request(to: "http://localhost:#{H.unused_port()}/upfail-plain")

    assert response.status == 502
  end

  test "3. HTTP/2: On error answers a refused connection", %{ctx: ctx} do
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(ctx.tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(ctx.tenant, ["localhost"])
    Process.sleep(500)

    H.create_pipeline!(ctx, "h2", "/upfail-h2", %{
      on_error: [H.respond(503, "h2 ${error.type}")]
    })

    {:ok, response, _test_id} =
      ProtocolRequestHelper.make_request(
        protocol: :http2,
        url: "https://localhost:#{H.unused_port()}/upfail-h2"
      )

    assert response.status == 503
    assert response.body in ["h2 connection", "h2 tls"]
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
