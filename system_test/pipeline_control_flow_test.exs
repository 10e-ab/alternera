# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineControlFlowTest do
  @moduledoc """
  Choice and try beyond the basics (spec 047, T056: FR-018), in every door
  × evaluation mode × HTTP/1.1, h2c and HTTP/2:

    1. A choice nested in a choice's branch.
    2. A choice inside On error, on the error's type.
    3. A negated condition.
    4. A branch's body step runs in the body phase on the branch the head
       phase chose (Transform `append`, body transformations on).
    5. A catch with `then: propagate` hands the error on to On error.
    6. Catches matched by `when`: the first whose condition holds runs.
    7. A catch that does not match the error lets it reach On error.
    8. A failure inside a catch goes to the enclosing try.
    9. A disabled step inside a branch and inside a catch is recorded
       `disabled` and does not run.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_control_flow_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 ControlFlow")

    previous = SystemTestHelper.get_system_test_tenant().body_transformations_enabled
    {:ok, _} = SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: true})
    on_exit(fn -> SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: previous}) end)

    H.create_pipeline!(ctx, "nested", "/cf-nested", %{
      on_receive: [
        H.choice(
          [
            {[header("x-a", "1")],
             [H.choice([{[header("x-b", "1")], [H.set_header("X-Route", "a1-b1")]}], [H.set_header("X-Route", "a1-other")])]}
          ],
          [H.set_header("X-Route", "other")]
        )
      ]
    })

    H.create_pipeline!(ctx, "error choice", "/cf-error-choice", %{
      on_receive: [H.fail("quota", "over quota")],
      on_error: [
        H.choice([{[error_type("quota")], [H.respond(429, "quota")]}], [H.respond(500, "other")])
      ]
    })

    H.create_pipeline!(ctx, "negate", "/cf-negate", %{
      on_receive: [
        H.choice([{[Map.put(header("x-tier", "gold"), "negate", true)], [H.set_header("X-Negated", "not-gold")]}], [
          H.set_header("X-Negated", "gold")
        ])
      ]
    })

    H.create_pipeline!(ctx, "body branch", "/cf-body", %{
      on_receive: [
        H.choice(
          [{[header("x-mark", "yes")], [H.set_header("X-Branch", "marked"), H.transform([%{"action" => "append", "value" => "+marked"}])]}],
          [H.transform([%{"action" => "append", "value" => "+plain"}])]
        )
      ]
    })

    H.create_pipeline!(ctx, "propagate", "/cf-propagate", %{
      on_receive: [
        H.try_catch([H.fail("boom", "failed")], [
          %{"errors" => ["boom"], "steps" => [H.set_header("X-Caught", "1")], "then" => "propagate"}
        ])
      ],
      on_error: [H.respond(503, "propagated ${error.type}")]
    })

    H.create_pipeline!(ctx, "when catches", "/cf-when", %{
      on_receive: [
        H.try_catch([H.fail("boom", "failed")], [
          %{"errors" => ["boom"], "when" => [header("x-c", "1")], "steps" => [H.set_header("X-Catch", "first")], "then" => "continue"},
          %{"errors" => ["*"], "steps" => [H.set_header("X-Catch", "second")], "then" => "continue"}
        ])
      ]
    })

    H.create_pipeline!(ctx, "unmatched", "/cf-unmatched", %{
      on_receive: [
        H.try_catch([H.fail("boom", "failed")], [
          %{"errors" => ["other"], "steps" => [H.set_header("X-Catch", "wrong")], "then" => "continue"}
        ])
      ],
      on_error: [H.respond(503, "reached on error ${error.type}")]
    })

    H.create_pipeline!(ctx, "nested try", "/cf-trynest", %{
      on_receive: [
        H.try_catch(
          [
            H.try_catch([H.fail("inner", "first")], [
              %{"errors" => ["inner"], "steps" => [H.fail("in_catch", "second")], "then" => "continue"}
            ])
          ],
          [%{"errors" => ["in_catch"], "steps" => [H.set_header("X-Outer", "${error.type}")], "then" => "continue"}]
        )
      ]
    })

    H.create_pipeline!(ctx, "disabled", "/cf-disabled", %{
      on_receive: [
        H.choice([{[header("x-d", "1")], [disabled(H.set_header("X-Disabled-Branch", "ran"), "off-branch"), H.set_header("X-Branch-On", "1")]}]),
        H.try_catch([H.fail("boom", "failed")], [
          %{"errors" => ["*"], "steps" => [disabled(H.set_header("X-Disabled-Catch", "ran"), "off-catch")], "then" => "continue"}
        ])
      ]
    })

    {:ok, ctx}
  end

  defp header(name, value), do: %{"type" => "header", "name" => name, "operator" => "equals", "value" => value}
  defp error_type(type), do: %{"type" => "error", "name" => "type", "operator" => "equals", "value" => type}
  defp disabled(step, id), do: Map.merge(step, %{"enabled" => false, "id" => id})

  defp headers_seen!(ctx, opts) do
    response = PipelineMatrix.send!(ctx, opts)
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)} #{response.body}"
    {Jason.decode!(response.body)["headers"], response}
  end

  test "1. a nested choice", ctx do
    {a1b1, _} = headers_seen!(ctx, path: "/cf-nested/echo", headers: [{"x-a", "1"}, {"x-b", "1"}])
    {a1, _} = headers_seen!(ctx, path: "/cf-nested/echo", headers: [{"x-a", "1"}])
    {none, _} = headers_seen!(ctx, path: "/cf-nested/echo")

    assert a1b1["x-route"] == ["a1-b1"]
    assert a1["x-route"] == ["a1-other"]
    assert none["x-route"] == ["other"]
  end

  test "2. a choice inside On error", ctx do
    response = PipelineMatrix.send!(ctx, path: "/cf-error-choice/echo")
    assert response.status == 429, "#{ctx.label}: #{response.status} #{response.body}"
    assert response.body == "quota"
  end

  test "3. a negated condition", ctx do
    {silver, _} = headers_seen!(ctx, path: "/cf-negate/echo", headers: [{"x-tier", "silver"}])
    {gold, _} = headers_seen!(ctx, path: "/cf-negate/echo", headers: [{"x-tier", "gold"}])

    assert silver["x-negated"] == ["not-gold"]
    assert gold["x-negated"] == ["gold"]
  end

  test "4. the body phase follows the head phase's branch", ctx do
    marked = PipelineMatrix.send!(ctx, method: "POST", path: "/cf-body/echo", headers: [{"x-mark", "yes"}], body: "body")
    plain = PipelineMatrix.send!(ctx, method: "POST", path: "/cf-body/echo", body: "body")

    assert marked.status == 200 and plain.status == 200, "#{ctx.label}: #{marked.status} #{plain.status}"
    marked_echo = Jason.decode!(marked.body)
    assert marked_echo["headers"]["x-branch"] == ["marked"]
    assert marked_echo["body"] == "body+marked"
    assert Jason.decode!(plain.body)["body"] == "body+plain"
  end

  test "5. then: propagate hands the error to On error", ctx do
    response = PipelineMatrix.send!(ctx, path: "/cf-propagate/echo")
    assert response.status == 503, "#{ctx.label}: #{response.status} #{response.body}"
    assert response.body == "propagated boom"
  end

  test "6. the first catch whose when holds runs", ctx do
    {first, _} = headers_seen!(ctx, path: "/cf-when/echo", headers: [{"x-c", "1"}])
    {second, _} = headers_seen!(ctx, path: "/cf-when/echo")

    assert first["x-catch"] == ["first"]
    assert second["x-catch"] == ["second"]
  end

  test "7. a catch that does not match lets the error reach On error", ctx do
    response = PipelineMatrix.send!(ctx, path: "/cf-unmatched/echo")
    assert response.status == 503, "#{ctx.label}: #{response.status} #{response.body}"
    assert response.body == "reached on error boom"
  end

  test "8. a failure inside a catch goes to the enclosing try", ctx do
    {headers, response} = headers_seen!(ctx, path: "/cf-trynest/echo")

    assert headers["x-outer"] == ["in_catch"],
           "steps: #{inspect(H.execution!(ctx, response.test_id)["summary"]["steps"], pretty: true)}"
  end

  test "9. disabled steps inside a branch and a catch do not run", ctx do
    {headers, response} = headers_seen!(ctx, path: "/cf-disabled/echo", headers: [{"x-d", "1"}])

    assert headers["x-branch-on"] == ["1"]
    refute Map.has_key?(headers, "x-disabled-branch")
    refute Map.has_key?(headers, "x-disabled-catch")

    execution = H.execution!(ctx, response.test_id)
    H.assert_outcome(execution, "off-branch", "disabled")
    H.assert_outcome(execution, "off-catch", "disabled")
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
