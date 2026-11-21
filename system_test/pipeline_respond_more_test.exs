# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineRespondMoreTest do
  @moduledoc """
  The rest of the Respond plugin (spec 047, T053: FR-015), in every door ×
  evaluation mode × HTTP/1.1, h2c and HTTP/2:

    1. `body_from` a Location: the answer's body is an exchange variable.
    2. A status template that resolves outside 100..599 fails the step
       `invalid_result`; the exchange fails closed.
    3. A Respond in a catch answers.
    4. A body over 1 MiB is refused at save.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_respond_more_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 RespondMore")

    H.create_pipeline!(ctx, "body from", "/rsp-body-from", %{
      on_receive: [
        H.script(~s{return "from a variable"}, %{"target" => %{"in" => "vars", "name" => "answer"}}),
        %{"plugin" => "respond", "settings" => %{"status" => 200, "body_from" => %{"in" => "vars", "name" => "answer"}}}
      ]
    })

    H.create_pipeline!(ctx, "bad status", "/rsp-bad-status", %{
      on_receive: [
        H.script(~s{return "700"}, %{"target" => %{"in" => "vars", "name" => "code"}}),
        Map.put(H.respond("${var.code}", "never"), "id", "bad-status")
      ]
    })

    H.create_pipeline!(ctx, "in catch", "/rsp-catch", %{
      on_receive: [
        H.try_catch([H.fail("boom", "failed")], [
          %{"errors" => ["*"], "steps" => [H.respond(418, "answered by the catch")], "then" => "continue"}
        ])
      ]
    })

    {:ok, ctx}
  end

  test "1. body_from a variable", ctx do
    response = PipelineMatrix.send!(ctx, path: "/rsp-body-from/echo")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "from a variable"
  end

  test "2. a status outside 100..599 fails invalid_result", ctx do
    response = PipelineMatrix.send!(ctx, path: "/rsp-bad-status/echo")

    assert response.status == 500, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body =~ ~s({"error":{"code":"invalid_result")

    execution = H.execution!(ctx, response.test_id)
    H.assert_outcome(execution, "bad-status", "failed", error_type: "invalid_result")
  end

  test "3. a Respond in a catch answers", ctx do
    response = PipelineMatrix.send!(ctx, path: "/rsp-catch/echo")
    assert response.status == 418, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "answered by the catch"
  end

  test "4. a body over 1 MiB is refused at save", ctx do
    big = String.duplicate("x", 1_048_577)

    attrs = %{
      name: "#{ctx.prefix} too big #{System.unique_integer([:positive])}",
      enabled: true,
      host_pattern: ctx.host_pattern,
      tenant_id: ctx.tenant.id,
      before: [H.respond(200, big)],
      implementation: [H.upstream_step()]
    }

    {:ok, %{status: status, body: body}} =
      Req.post("#{H.api_base()}/tenants/#{ctx.tenant.id}/pipelines",
        body: Jason.encode!(%{data: %{type: "pipeline", attributes: attrs}}),
        headers: [{"authorization", "Bearer #{ctx.api_key}"}, {"content-type", "application/vnd.api+json"}],
        retry: false
      )

    assert status in [400, 413, 422], "a 1 MiB + 1 body was accepted: #{status}"
    refute status == 201, inspect(body)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
