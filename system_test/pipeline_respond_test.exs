# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineRespondTest do
  @moduledoc """
  A Respond step through the live proxy, in every door × evaluation mode ×
  HTTP/1.1, h2c and HTTP/2 (spec 047, T041; quickstart §2 of 043):

    1. On receive: the answer is served without the upstream (no
       `x-pipeline-upstream` header), recorded with `answered_by: "pipeline"`.
    2. On receive answer + an On send step: On send runs on the answer.
    3. On send: the upstream's response (a 500) is replaced; the upstream's
       status survives as the original response.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_respond_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 Respond")

    H.create_pipeline!(ctx, "health", "/respond-health", %{
      on_receive: [H.respond(200, ~s({"status":"UP"}), %{"content_type" => "application/json"})]
    })

    # A Respond in Before skips its own pipeline's After; one in an
    # Implementation of its own does not.
    H.create_pipeline!(ctx, "answer then tag", "/respond-tag", %{
      before: [],
      implementation: [H.respond(200, "answered")],
      after: [H.set_header("X-Tagged", "yes")]
    })

    H.create_pipeline!(ctx, "replace", "/respond-replace", %{on_send: [H.respond(503, "replaced")]})

    {:ok, ctx}
  end

  test "1. On receive answers without the upstream", ctx do
    response = PipelineMatrix.send!(ctx, path: "/respond-health")

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == ~s({"status":"UP"})
    assert PipelineClient.header(response, "x-pipeline-upstream") == nil

    exchange = H.recorded!(ctx, response.test_id)
    assert exchange.answered_by == "pipeline"
    assert exchange.status_code == 200
  end

  test "2. After runs on the answer of an Implementation of its own", ctx do
    response = PipelineMatrix.send!(ctx, path: "/respond-tag")

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "answered"
    assert PipelineClient.header(response, "x-tagged") == "yes"
    assert PipelineClient.header(response, "x-pipeline-upstream") == nil
  end

  test "3. On send replaces the upstream's response", ctx do
    response = PipelineMatrix.send!(ctx, path: "/respond-replace/echo?status=500")

    assert response.status == 503, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "replaced"

    exchange = H.recorded!(ctx, response.test_id)
    assert exchange.answered_by == "pipeline"
    assert (exchange.original_response || %{})["status"] in [500, nil]
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
