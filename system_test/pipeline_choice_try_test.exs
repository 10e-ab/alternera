# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineChoiceTryTest do
  @moduledoc """
  Choice and try through the live proxy, in every door × evaluation mode ×
  HTTP/1.1, h2c and HTTP/2 (spec 047, T044; quickstart §5 of 043):

    1. A choice on a header: each request gets its branch's rewrite, or
       `otherwise`.
    2. A choice on a variable an earlier Transform set.
    3. On send, a choice on `response_status` class 5xx tags only error
       responses.
    4. A try whose step fails: the catch runs and `then: continue` lets the
       request through.

  The deeper control-flow cases (nesting, propagate, catch `when`, a catch
  that does not match) are `pipeline_control_flow_test.exs`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_choice_try_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 ChoiceTry")

    H.create_pipeline!(ctx, "header", "/choice-header", %{
      on_receive: [
        H.choice([{[header_is("X-Tier", "gold")], [H.set_header("X-Branch", "gold")]}], [
          H.set_header("X-Branch", "other")
        ])
      ]
    })

    copy =
      H.transform([], %{
        "source" => %{"in" => "request_headers", "name" => "X-Kind"},
        "target" => %{"in" => "vars", "name" => "kind"}
      })

    var_is = %{"type" => "var", "name" => "kind", "operator" => "equals", "value" => "gold"}

    H.create_pipeline!(ctx, "var", "/choice-var", %{
      on_receive: [copy, H.choice([{[var_is], [H.set_header("X-Branch", "var-gold")]}])]
    })

    five = %{"type" => "response_status", "operator" => "class", "value" => "5xx"}

    H.create_pipeline!(ctx, "status", "/choice-status", %{
      on_send: [H.choice([{[five], [H.set_header("X-Error", "yes")]}])]
    })

    H.create_pipeline!(ctx, "try", "/try-continue", %{
      on_receive: [
        H.try_catch([H.fail("flaky", "boom")], [
          %{"errors" => ["flaky"], "then" => "continue", "steps" => [H.set_header("X-Caught", "${error.type}")]}
        ])
      ]
    })

    {:ok, ctx}
  end

  defp header_is(name, value),
    do: %{"type" => "header", "name" => name, "operator" => "equals", "value" => value}

  defp upstream_saw(ctx, response, header) do
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    Jason.decode!(response.body)["headers"][header]
  end

  test "1. a choice on a header", ctx do
    for {tier, expected} <- [{"gold", "gold"}, {"lead", "other"}] do
      response = PipelineMatrix.send!(ctx, path: "/choice-header/echo", headers: [{"x-tier", tier}])
      assert upstream_saw(ctx, response, "x-branch") == [expected]
    end
  end

  test "2. a choice on a variable an earlier step set", ctx do
    response = PipelineMatrix.send!(ctx, path: "/choice-var/echo", headers: [{"x-kind", "gold"}])
    assert upstream_saw(ctx, response, "x-branch") == ["var-gold"]
  end

  test "3. response_status class 5xx tags only error responses", ctx do
    ok = PipelineMatrix.send!(ctx, path: "/choice-status/echo")
    bad = PipelineMatrix.send!(ctx, path: "/choice-status/echo?status=503")

    assert ok.status == 200 and bad.status == 503, "#{ctx.label}: #{ok.status} #{bad.status}"
    assert PipelineClient.header(ok, "x-error") == nil
    assert PipelineClient.header(bad, "x-error") == "yes"
  end

  test "4. a try catches a failure and continues", ctx do
    response = PipelineMatrix.send!(ctx, path: "/try-continue/echo")
    assert upstream_saw(ctx, response, "x-caught") == ["flaky"]
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
