# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineFailTest do
  @moduledoc """
  The Fail plugin through the live proxy (spec 047, T052: FR-014), in every
  door × evaluation mode × HTTP/1.1, h2c and HTTP/2:

    1. Its type, its message template and its status reach On error as
       `${error.type}`, `${error.message}` and `${error.status}`, and the
       execution row records the step failed with that type.
    2. Unhandled, the exchange fails closed with the pipeline error
       answer (spec 065): an OData error for a JSON client and its XML form
       for an XML one, with the Fail step's type as the code and its
       message, which the author wrote for the client, plus the request id;
       500, since the step sets no status: the pipeline failed on purpose.
    3. A Fail step's `error_target` is the answer's OData `target`, with
       its status (spec 065 S2).

  A Fail after a streamed response head (H1 close, H2 reset) needs a
  streaming response step and is covered with the streaming cases of G4.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_fail_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 Fail")

    H.create_pipeline!(ctx, "handled", "/fail-handled", %{
      on_receive: [Map.put(H.fail("not_found", "no route for ${method} ${path}", %{"status" => 404}), "id", "fail-step")],
      on_error: [H.respond("${error.status}", "${error.type}|${error.message}|${error.status}")]
    })

    H.create_pipeline!(ctx, "target", "/fail-target", %{
      on_receive: [
        H.fail("bad_request", "q is required", %{"status" => 400, "error_target" => "q"})
      ]
    })

    H.create_pipeline!(ctx, "closed", "/fail-closed", %{
      on_receive: [H.fail("internal_detail", "secret internal reason")]
    })

    {:ok, ctx}
  end

  test "1. type, message and status reach On error", ctx do
    response = PipelineMatrix.send!(ctx, path: "/fail-handled/echo")

    assert response.status == 404, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "not_found|no route for GET /fail-handled/echo|404"

    execution = H.execution!(ctx, response.test_id)
    H.assert_outcome(execution, "fail-step", "failed", error_type: "not_found")
  end

  test "2. unhandled, it fails closed as JSON or XML", ctx do
    json = PipelineMatrix.send!(ctx, path: "/fail-closed/echo", headers: [{"accept", "application/json"}])
    xml = PipelineMatrix.send!(ctx, path: "/fail-closed/echo", headers: [{"accept", "application/xml"}])

    assert json.status == 500, "#{ctx.label}: #{json.status} #{inspect(json.error)}"
    assert PipelineClient.header(json, "content-type") =~ "json"
    assert PipelineClient.header(json, "content-language") == "en"

    # A Fail step's message is the client's at every detail level (FR-003);
    # where it failed is not, at the default level.
    assert %{
             "error" => %{
               "code" => "internal_detail",
               "message" => "secret internal reason",
               "innererror" => %{"request_id" => request_id} = inner
             }
           } = Jason.decode!(json.body)

    assert inner == %{"request_id" => request_id}
    assert request_id == H.recorded!(ctx, json.test_id).id

    assert xml.status == 500
    assert xml.body =~ "<code>internal_detail</code><message>secret internal reason</message>"
    assert PipelineClient.header(xml, "content-type") =~ "xml"
  end

  test "3. a Fail step's error_target is the answer's target", ctx do
    response =
      PipelineMatrix.send!(ctx, path: "/fail-target/echo", headers: [{"accept", "application/json"}])

    assert response.status == 400, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    assert %{
             "error" => %{
               "code" => "bad_request",
               "message" => "q is required",
               "target" => "q",
               "innererror" => %{"request_id" => _}
             }
           } = Jason.decode!(response.body)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
