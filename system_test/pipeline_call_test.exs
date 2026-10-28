# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineCallTest do
  @moduledoc """
  Calling a pipeline through the live proxy, in every door × evaluation
  mode × HTTP/1.1, h2c and HTTP/2 (spec 047, T045; quickstart §6 of 043):

    1. A Call pipeline step runs "tax"'s On receive: the upstream sees its
       header.
    2. A Script's `pipeline.call("tax")` reads what the call left into a
       variable, sent on as a header.
    3. A pipeline that calls itself fails with `depth_exceeded`, which its
       On error answers with the type.
    4. Deleting a called pipeline is refused while it is called.

  "tax" never matches traffic on its own: its path prefix is never sent.
  The sweep deletes callers first.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_call_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 Call")

    tax = H.create_pipeline!(ctx, "tax", "/never-sent", %{on_receive: [H.set_header("X-Tax", "1")]})

    H.create_pipeline!(ctx, "caller step", "/call-step", %{on_receive: [H.call(tax)]})

    H.create_pipeline!(ctx, "caller script", "/call-script", %{
      on_receive: [
        H.script(~s|pipeline.call("#{tax}") return "seen:" .. req.headers["x-tax"]|, %{
          "target" => %{"in" => "request_headers", "name" => "X-Script"}
        })
      ]
    })

    loop = H.create_pipeline!(ctx, "loop", "/call-loop", %{on_error: [H.respond(508, "${error.type}")]})
    update!(ctx, loop, %{before: [H.call(loop)]})

    {:ok, Map.put(ctx, :tax, tax)}
  end

  defp upstream_saw(ctx, response, header) do
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    Jason.decode!(response.body)["headers"][header]
  end

  test "1. a Call pipeline step", ctx do
    response = PipelineMatrix.send!(ctx, path: "/call-step/echo")
    assert upstream_saw(ctx, response, "x-tax") == ["1"]
  end

  test "2. pipeline.call from a script", ctx do
    response = PipelineMatrix.send!(ctx, path: "/call-script/echo")
    assert upstream_saw(ctx, response, "x-script") == ["seen:1"]
  end

  test "3. a self-call ends in depth_exceeded", ctx do
    response = PipelineMatrix.send!(ctx, path: "/call-loop/echo")

    assert response.status == 508, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "depth_exceeded"
  end

  test "4. a called pipeline is not deleted", ctx do
    url = "#{H.api_base()}/tenants/#{ctx.tenant.id}/pipelines/#{ctx.tax}"
    {:ok, %{status: status, body: body}} = Req.delete(url, headers: auth(ctx), retry: false)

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
    do: [{"authorization", "Bearer #{ctx.api_key}"}, {"content-type", "application/vnd.api+json"}]
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
