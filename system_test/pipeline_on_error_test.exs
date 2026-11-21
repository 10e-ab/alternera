# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineOnErrorTest do
  @moduledoc """
  Error policy, failing closed and On error through the live proxy, in every
  door × evaluation mode × HTTP/1.1, h2c and HTTP/2 (spec 047, T042;
  quickstart §3 of 043):

    1. A failing step under the default policy, no On error: the exchange
       fails closed with the pipeline error answer, 500, nothing forwarded.
    2. The same step with `on_error: continue`: the request is forwarded
       and the steps after it run.
    3. On error answers: its Respond, with `${error.type}` in the body and
       `${error.status}` as the status.
    4. On error of an earlier pipeline in a continue cascade handles a
       later pipeline's failure.
    5. On error reads the answer the client would get (`error.answer`,
       spec 065 S3) and sends it as it is.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_on_error_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 OnError")

    H.create_pipeline!(ctx, "closed", "/onerror-closed", %{
      on_receive: [Map.put(H.fail("not_allowed", "blocked ${path}"), "id", "blocker")]
    })

    H.create_pipeline!(ctx, "continue", "/onerror-continue", %{
      on_receive: [
        Map.merge(H.fail("soft", "ignored"), %{"on_error" => "continue", "id" => "soft"}),
        H.set_header("X-After", "ran")
      ]
    })

    H.create_pipeline!(ctx, "answers", "/onerror-answer", %{
      on_receive: [H.fail("not_found", "no route", %{"status" => 404})],
      on_error: [H.respond("${error.status}", "error: ${error.type}")]
    })

    H.create_pipeline!(ctx, "default answer", "/onerror-default", %{
      on_receive: [H.fail("bad_request", "q is required", %{"status" => 400})],
      on_error: [
        H.respond("${error.answer.status}", "${error.answer.body}", %{
          "content_type" => "application/json"
        })
      ]
    })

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

    {:ok, ctx}
  end

  test "1. an unhandled failure fails closed", ctx do
    response = PipelineMatrix.send!(ctx, path: "/onerror-closed/echo")

    assert response.status == 500, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert %{"error" => %{"code" => "not_allowed"}} = Jason.decode!(response.body)
    assert PipelineClient.header(response, "x-pipeline-upstream") == nil
    assert H.recorded!(ctx, response.test_id).status_code == 500

    execution = H.execution!(ctx, response.test_id)
    H.assert_outcome(execution, "blocker", "failed", error_type: "not_allowed")
  end

  test "2. on_error continue forwards and runs the steps after", ctx do
    response = PipelineMatrix.send!(ctx, path: "/onerror-continue/echo")

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert Jason.decode!(response.body)["headers"]["x-after"] == ["ran"]

    execution = H.execution!(ctx, response.test_id)
    H.assert_outcome(execution, "soft", "failed", error_type: "soft")
  end

  test "3. On error answers with the error", ctx do
    response = PipelineMatrix.send!(ctx, path: "/onerror-answer/echo")

    assert response.status == 404, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "error: not_found"
    assert H.recorded!(ctx, response.test_id).answered_by == "pipeline"
  end

  test "4. an earlier pipeline's On error handles a later failure", ctx do
    response = PipelineMatrix.send!(ctx, path: "/onerror-cascade/echo")

    assert response.status == 503, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "handled by first"
    assert PipelineClient.header(response, "x-pipeline-upstream") == nil
  end

  test "5. On error sends the default answer as it is", ctx do
    response = PipelineMatrix.send!(ctx, path: "/onerror-default/echo")

    assert response.status == 400, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    assert %{
             "error" => %{
               "code" => "bad_request",
               "message" => "q is required",
               "innererror" => %{"request_id" => request_id}
             }
           } = Jason.decode!(response.body)

    assert request_id == H.recorded!(ctx, response.test_id).id
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
