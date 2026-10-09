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
    4. HTTP/2 upstream that sends no head within the read timeout: On error
       answers with `timeout` 504.
    5. HTTP/2 upstream that resets the stream before a head: On error
       answers with `connection` 502.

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
    H.create_pipeline!(ctx, "plain", "/upfail-plain", %{on_receive: [H.set_header("X-A", "1")]})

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

  # 4 and 5: an HTTPS upstream that speaks HTTP/2 only, so the stream is
  # promoted to an H2 holder before it fails (FR-097 after promotion).
  defp start_h2_upstream do
    {:ok, instance} =
      TestServer.start(
        scheme: :https,
        http_server:
          {TestServer.HTTPServer.Bandit,
           [http_1_options: [enabled: false], http_2_options: [enabled: true]]}
      )

    {instance, URI.parse(TestServer.url("/")).port}
  end

  defp h2_ready(ctx) do
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(ctx.tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(ctx.tenant, ["localhost"])
    Process.sleep(500)
  end

  test "4. HTTP/2 upstream sends no head in time: On error answers timeout 504", %{ctx: ctx} do
    h2_ready(ctx)
    {instance, port} = start_h2_upstream()

    TestServer.add("/upfail-slow-h2",
      to: fn conn ->
        Process.sleep(2_000)
        Plug.Conn.send_resp(conn, 200, "too late")
      end
    )

    # The tenant's read timeout bounds the wait for the head.
    {:ok, _} = SystemTestHelper.update_tenant_response_timeout(ctx.tenant, 1_000)
    on_exit(fn -> SystemTestHelper.reset_tenant_response_timeout(ctx.tenant) end)
    Process.sleep(500)

    H.create_pipeline!(ctx, "h2-slow", "/upfail-slow-h2", %{
      on_error: [H.respond(503, "slow ${error.type} ${error.status}")]
    })

    started = System.monotonic_time(:millisecond)

    {:ok, response, test_id} =
      ProtocolRequestHelper.make_request(
        protocol: :http2,
        url: "https://localhost:#{port}/upfail-slow-h2"
      )

    assert response.status == 503
    assert response.body == "slow timeout 504"
    assert System.monotonic_time(:millisecond) - started < 3_500
    assert H.recorded!(ctx, test_id).answered_by == "pipeline"

    # The route runs inside the TestServer process and is still sleeping:
    # kill the server now, or its exit check waits on it and times out.
    Process.exit(instance, :kill)
  end

  test "5. HTTP/2 upstream resets the stream before a head: On error answers", %{ctx: ctx} do
    h2_ready(ctx)
    {_instance, port} = start_h2_upstream()

    # Killing the stream's process makes the server reset the stream.
    TestServer.add("/upfail-reset-h2", to: fn _conn -> Process.exit(self(), :kill) end)

    H.create_pipeline!(ctx, "h2-reset", "/upfail-reset-h2", %{
      on_error: [H.respond(503, "reset ${error.type} ${error.status}")]
    })

    {:ok, response, test_id} =
      ProtocolRequestHelper.make_request(
        protocol: :http2,
        url: "https://localhost:#{port}/upfail-reset-h2"
      )

    assert response.status == 503
    assert response.body == "reset connection 502"
    assert H.recorded!(ctx, test_id).answered_by == "pipeline"
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
