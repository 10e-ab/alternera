# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/pipeline_scenario_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineOnErrorTest do
  @moduledoc """
  Error policy, failing closed and On error through the live proxy
  (quickstart §3):

    1. A failing step under the default policy, no On error: the exchange
       fails closed, 502 `{"error":"pipeline_failed"}`, nothing forwarded.
    2. The same step with `on_error: continue`: the request is forwarded
       and the steps after it run.
    3. On error answers: its Respond, with `${error.type}` in the body and
       `${error.status}` as the status.
    4. On error of an earlier pipeline in a continue cascade handles a
       later pipeline's failure.

  Pipelines are named `Test: OnError …`, swept on entry and exit.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_on_error_test.exs
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all do
    {:ok, ctx: H.setup_context!("Test: OnError")}
  end

  test "1. an unhandled failure fails closed", %{ctx: ctx} do
    {:ok, _} = TestServer.start(scheme: :http)
    parent = self()

    TestServer.add("/onerror-closed",
      via: :get,
      to: fn conn ->
        send(parent, :forwarded)
        Plug.Conn.send_resp(conn, 200, "upstream")
      end
    )

    H.create_pipeline!(ctx, "closed", "/onerror-closed", %{
      on_receive: [H.fail("not_allowed", "blocked ${path}")]
    })

    {response, test_id} =
      SystemTestHelper.make_proxy_request(to: TestServer.url("/onerror-closed"))

    assert response.status == 502
    assert response.body == ~s({"error":"pipeline_failed"})
    refute_received :forwarded
    assert H.recorded!(ctx, test_id).status_code == 502
  end

  test "2. on_error continue forwards and runs the steps after", %{ctx: ctx} do
    {:ok, _} = TestServer.start(scheme: :http)
    parent = self()

    TestServer.add("/onerror-continue",
      via: :get,
      to: fn conn ->
        send(parent, {:after, Plug.Conn.get_req_header(conn, "x-after")})
        Plug.Conn.send_resp(conn, 200, "upstream")
      end
    )

    H.create_pipeline!(ctx, "continue", "/onerror-continue", %{
      on_receive: [
        Map.put(H.fail("soft", "ignored"), "on_error", "continue"),
        H.set_header("X-After", "ran")
      ]
    })

    {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/onerror-continue"))

    assert response.status == 200
    assert_receive {:after, ["ran"]}, 5_000
  end

  test "3. On error answers with the error", %{ctx: ctx} do
    H.create_pipeline!(ctx, "answers", "/onerror-answer", %{
      on_receive: [H.fail("not_found", "no route", %{"status" => 404})],
      on_error: [H.respond("${error.status}", "error: ${error.type}")]
    })

    {response, test_id} =
      SystemTestHelper.make_proxy_request(
        to: "http://localhost:#{H.unused_port()}/onerror-answer"
      )

    assert response.status == 404
    assert response.body == "error: not_found"
    assert H.recorded!(ctx, test_id).answered_by == "pipeline"
  end

  test "4. an earlier pipeline's On error handles a later failure", %{ctx: ctx} do
    H.create_pipeline!(ctx, "a first", "/onerror-cascade", %{
      continue: true,
      priority: 1,
      on_receive: [H.set_header("X-First", "1")],
      on_error: [H.respond(503, "handled by first")]
    })

    H.create_pipeline!(ctx, "b second", "/onerror-cascade", %{
      priority: 2,
      on_receive: [H.fail("broken", "second failed")]
    })

    {response, _} =
      SystemTestHelper.make_proxy_request(
        to: "http://localhost:#{H.unused_port()}/onerror-cascade"
      )

    assert response.status == 503
    assert response.body == "handled by first"
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
