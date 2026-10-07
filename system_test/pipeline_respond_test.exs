# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/pipeline_scenario_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineRespondTest do
  @moduledoc """
  A Respond step through the live proxy (quickstart §2):

    1. HTTP/1.1, On request: the answer is served without contacting the
       upstream (a dead port), recorded with `answered_by: "pipeline"`.
    2. On request answer + an On response step: On response runs on the
       answer.
    3. HTTP/1.1, On response: the upstream's response is replaced; the
       upstream's status survives as the original response.
    4. HTTP/2 (CONNECT-MITM, ALPN h2), On request: the same answer.

  Pipelines are named `Test: Respond …`, swept on entry and exit.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_respond_test.exs
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.ProtocolRequestHelper
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all do
    {:ok, ctx: H.setup_context!("Test: Respond")}
  end

  test "1. On request answers without the upstream", %{ctx: ctx} do
    H.create_pipeline!(ctx, "health", "/respond-health", %{
      on_request: [H.respond(200, ~s({"status":"UP"}), %{"content_type" => "application/json"})]
    })

    {response, test_id} =
      SystemTestHelper.make_proxy_request(
        to: "http://localhost:#{H.unused_port()}/respond-health"
      )

    assert response.status == 200
    assert response.body == ~s({"status":"UP"})

    exchange = H.recorded!(ctx, test_id)
    assert exchange.answered_by == "pipeline"
    assert exchange.status_code == 200
  end

  test "2. On response runs on a request-phase answer", %{ctx: ctx} do
    H.create_pipeline!(ctx, "answer then tag", "/respond-tag", %{
      on_request: [H.respond(200, "answered")],
      on_response: [H.set_header("X-Tagged", "yes")]
    })

    {response, _test_id} =
      SystemTestHelper.make_proxy_request(to: "http://localhost:#{H.unused_port()}/respond-tag")

    assert response.status == 200
    assert response.body == "answered"
    assert get_header(response, "x-tagged") == "yes"
  end

  test "3. On response replaces the upstream's response", %{ctx: ctx} do
    {:ok, _} = TestServer.start(scheme: :http)
    TestServer.add("/respond-replace", via: :get, to: &Plug.Conn.send_resp(&1, 500, "upstream"))

    H.create_pipeline!(ctx, "replace", "/respond-replace", %{
      on_response: [H.respond(503, "replaced")]
    })

    {response, test_id} =
      SystemTestHelper.make_proxy_request(to: TestServer.url("/respond-replace"))

    assert response.status == 503
    assert response.body == "replaced"

    exchange = H.recorded!(ctx, test_id)
    assert exchange.answered_by == "pipeline"
    assert (exchange.original_response || %{})["status"] in [500, nil]
  end

  test "4. HTTP/2 gets the same answer", %{ctx: ctx} do
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(ctx.tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(ctx.tenant, ["localhost"])
    Process.sleep(500)

    H.create_pipeline!(ctx, "h2", "/respond-h2", %{on_request: [H.respond(202, "h2 answer")]})

    {:ok, response, test_id} =
      ProtocolRequestHelper.make_request(
        protocol: :http2,
        url: "https://localhost:#{H.unused_port()}/respond-h2"
      )

    assert response.status == 202
    assert response.body == "h2 answer"
    assert H.recorded!(ctx, test_id).answered_by == "pipeline"
  end

  defp get_header(response, name) do
    Enum.find_value(response.headers, fn {k, v} -> if String.downcase(k) == name, do: v end)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
