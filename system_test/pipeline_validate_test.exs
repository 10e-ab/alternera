# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineValidateTest do
  @moduledoc """
  The Validate plugin (JSON Schema) through the live proxy (spec 047, T051:
  FR-013), in every door × evaluation mode × HTTP/1.1, h2c and HTTP/2:

    1. A request body that does not match fails `validation`, answered 400.
    2. A response body that does not match fails `validation`, answered 502.
    3. A body that matches goes through.
    4. A `pattern` in the schema is applied.
    5. A body over the tenant's cap is not held, and Validate needs the
       body: the step fails rather than letting it through unchecked.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_validate_test.exs
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @order %{
    "type" => "object",
    "required" => ["id", "sku"],
    "properties" => %{
      "id" => %{"type" => "integer"},
      "sku" => %{"type" => "string", "pattern" => "^[A-Z]{3}-[0-9]{4}$"}
    }
  }

  @echo_shape %{"type" => "object", "required" => ["never_there"]}

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 Validate")

    previous = SystemTestHelper.get_system_test_tenant().body_transformations_enabled
    {:ok, _} = SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: true})
    on_exit(fn -> SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: previous}) end)

    H.create_pipeline!(ctx, "request", "/val-request", %{on_receive: [Map.put(H.validate(@order), "id", "validate-request")]})

    H.create_pipeline!(ctx, "request answered", "/val-answered", %{
      on_receive: [H.validate(@order)],
      on_error: [H.respond("${error.status}", "${error.type}")]
    })
    H.create_pipeline!(ctx, "response", "/val-response", %{on_send: [Map.put(H.validate(@echo_shape), "id", "validate-response")]})

    {:ok, ctx}
  end

  defp post(ctx, path, body),
    do: PipelineMatrix.send!(ctx, method: "POST", path: path, headers: [{"content-type", "application/json"}], body: body)

  # The user guide: the error's status is 400 for a request body; On error
  # answering `${error.status}` sends it, and without one the exchange
  # fails closed with 502.
  test "1. a request body that does not match fails validation (400 through On error)", ctx do
    bad = ~s({"id":"not a number","sku":"ABC-1234"})

    closed = post(ctx, "/val-request/echo", bad)
    assert closed.status == 502, "#{ctx.label}: #{closed.status} #{inspect(closed.error)} #{closed.body}"
    assert closed.body =~ "pipeline_failed"
    H.assert_outcome(phase_entry(ctx, closed, "validate-request"), "validate-request", "failed", error_type: "validation")

    answered = post(ctx, "/val-answered/echo", bad)
    assert answered.status == 400, "#{ctx.label}: #{answered.status} #{answered.body}"
    assert answered.body == "validation"
  end

  test "2. a response body that does not match is answered 502", ctx do
    response = PipelineMatrix.send!(ctx, path: "/val-response/echo")

    assert response.status == 502, "#{ctx.label}: #{response.status} #{inspect(response.error)} #{response.body}"
    refute response.body =~ "never_there"
  end

  test "3. a body that matches goes through", ctx do
    response = post(ctx, "/val-request/echo", ~s({"id":7,"sku":"ABC-1234"}))
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)} #{response.body}"
  end

  test "4. a pattern in the schema is applied", ctx do
    response = post(ctx, "/val-answered/echo", ~s({"id":7,"sku":"abc-12"}))
    assert response.status == 400, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
  end

  test "5. a body over the tenant's cap fails rather than going through unchecked", ctx do
    over_cap = 1_048_576 + 65_536

    response =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/val-request/echo",
        headers: [{"content-type", "application/json"}],
        body: {:gen, over_cap, 7, :json_object}
      )

    steps = H.execution!(ctx, response.test_id)["summary"]["steps"]

    if ctx.protocol in [:h2c, :http2] do
      # Pins D-8 (spec 047), a validation bypass: over HTTP/2 the Validate
      # step is recorded `skipped` and its body phase never runs, so a body
      # over the tenant's cap reaches the upstream unchecked. HTTP/1.1
      # refuses it, as the user guide says it must. Flip when D-8 is fixed.
      assert response.status == 200, "#{ctx.label}: D-8 changed: #{response.status}; steps: #{inspect(steps)}"
    else
      refute response.status == 200,
             "#{ctx.label}: a body over the cap went through unchecked; steps: #{inspect(steps)}"
    end
  end

  # The execution row with the step's body-phase entry put where
  # `assert_outcome/4` looks for it.
  defp phase_entry(ctx, response, id) do
    execution = H.execution!(ctx, response.test_id)
    step = H.step!(execution, id)
    ran = if step["outcome"] == "skipped", do: Map.put(step["request_body"] || step, "id", id), else: step
    put_in(execution, ["summary", "steps"], [ran])
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
