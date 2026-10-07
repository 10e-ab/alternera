# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/pipeline_scenario_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineCallTest do
  @moduledoc """
  Calling a pipeline through the live proxy (quickstart §6):

    1. A Call pipeline step runs "tax"'s On request: the upstream sees its
       header.
    2. A Script's `pipeline.call("tax")` reads what the call left into a
       variable, sent on as a header.
    3. A pipeline that calls itself fails with `depth_exceeded`, which its
       On error answers with the type.
    4. Deleting a called pipeline is refused while it is called.

  Pipelines are named `Test: Call …`, swept on entry and exit (callers
  first: a called pipeline cannot be deleted before them).

  Run with: ./system_test/run_system_test.sh system_test/pipeline_call_test.exs
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all do
    {:ok, ctx: H.setup_context!("Test: Call")}
  end

  # "tax" never matches traffic on its own: its path prefix is never sent.
  defp tax!(ctx) do
    H.create_pipeline!(ctx, "tax #{System.unique_integer([:positive])}", "/never-sent", %{
      on_request: [H.set_header("X-Tax", "1")]
    })
  end

  defp call(id), do: %{"plugin" => "call", "settings" => %{"pipeline_id" => id}}

  defp echo(path, header) do
    {:ok, _} = TestServer.start(scheme: :http)
    parent = self()

    TestServer.add(path,
      via: :get,
      to: fn conn ->
        send(parent, {:seen, Plug.Conn.get_req_header(conn, header)})
        Plug.Conn.send_resp(conn, 200, "ok")
      end
    )
  end

  test "1. a Call pipeline step", %{ctx: ctx} do
    tax = tax!(ctx)
    H.create_pipeline!(ctx, "caller step", "/call-step", %{on_request: [call(tax)]})
    echo("/call-step", "x-tax")

    {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/call-step"))
    assert response.status == 200
    assert_receive {:seen, ["1"]}, 5_000
  end

  test "2. pipeline.call from a script", %{ctx: ctx} do
    tax = tax!(ctx)

    script = %{
      "plugin" => "script",
      "settings" => %{
        "source" => ~s|pipeline.call("#{tax}") return "seen:" .. req.headers["x-tax"]|,
        "target" => %{"in" => "request_headers", "name" => "X-Script"}
      }
    }

    H.create_pipeline!(ctx, "caller script", "/call-script", %{on_request: [script]})
    echo("/call-script", "x-script")

    {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/call-script"))
    assert response.status == 200
    assert_receive {:seen, ["seen:1"]}, 5_000
  end

  test "3. a self-call ends in depth_exceeded", %{ctx: ctx} do
    id =
      H.create_pipeline!(ctx, "loop", "/call-loop", %{
        on_error: [H.respond(508, "${error.type}")]
      })

    update!(ctx, id, %{on_request: [call(id)]})

    {response, _} =
      SystemTestHelper.make_proxy_request(to: "http://localhost:#{H.unused_port()}/call-loop")

    assert response.status == 508
    assert response.body == "depth_exceeded"
  end

  test "4. a called pipeline is not deleted", %{ctx: ctx} do
    tax = tax!(ctx)
    H.create_pipeline!(ctx, "guard caller", "/call-guard", %{on_request: [call(tax)]})

    url = "#{H.api_base()}/tenants/#{ctx.tenant.id}/pipelines/#{tax}"

    {:ok, %{status: status, body: body}} =
      Req.delete(url, headers: auth(ctx), retry: false)

    assert status in 400..499
    assert inspect(body) =~ "is called by"
  end

  defp update!(ctx, id, attrs) do
    url = "#{H.api_base()}/tenants/#{ctx.tenant.id}/pipelines/#{id}"
    body = Jason.encode!(%{data: %{type: "pipeline", id: id, attributes: attrs}})

    case Req.patch(url, body: body, headers: auth(ctx), retry: false) do
      {:ok, %{status: 200}} -> H.propagate(ctx)
      other -> flunk("failed to update pipeline #{id}: #{inspect(other)}")
    end
  end

  defp auth(ctx),
    do: [
      {"authorization", "Bearer #{ctx.api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
