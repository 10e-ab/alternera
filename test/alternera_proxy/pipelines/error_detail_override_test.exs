defmodule AlterneraProxy.Pipelines.ErrorDetailOverrideTest do
  @moduledoc """
  A Configuration step's `error_detail` replaces the tenant's
  `pipeline_error_detail` for the error answer of a step that fails after
  it ran (`Runner.fail_closed_answer/3`, `Runner.Error`'s `error_detail`):
  lower or higher than the tenant's, across the pipelines that nest, in a
  called pipeline, and in the `error.answer` a handler reads. Unset, the
  tenant's level applies as before.
  """
  # async: false — the level is a tenant setting in the global cache, and
  # the licence override is global.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Error

  setup do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    {:ok, tenant: create_tenant()}
  end

  @fail %{
    "id" => "check",
    "plugin" => "fail",
    "settings" => %{"type" => "bad_request", "message" => "q is required", "status" => 400}
  }

  defp configure(level),
    do: %{"id" => "detail", "plugin" => "configuration", "settings" => %{"error_detail" => level}}

  defp request(tenant),
    do: %{
      method: "GET",
      host: "h",
      url: "http://h/orders",
      path: "/orders",
      headers: %{},
      id: "exch-1",
      tenant_id: tenant.id
    }

  defp pipeline(tenant, id, sections) do
    %{id: id, name: id, tenant_id: tenant.id, priority: 100}
    |> Map.merge(
      Runner.prepare(Map.put_new(sections, :continue, false), %{
        tenant_id: tenant.id,
        pipeline_id: id,
        pipeline_name: id
      })
    )
  end

  # The cascade as the evaluator runs it.
  defp cascade(tenant, pipelines) do
    {request, applied} =
      Enum.reduce_while(pipelines, {request(tenant), []}, fn pipeline, {request, applied} ->
        {next, one, continue?} = Runner.cascade_step(pipeline, request)
        acc = {next, applied ++ [one]}
        if continue?, do: {:cont, acc}, else: {:halt, acc}
      end)

    {request, _applied} = Runner.finish_cascade(request, applied)
    request.pipeline_result
  end

  defp inner(%{fail_closed_answer: %{body: body}}),
    do: body |> Jason.decode!() |> get_in(["error", "innererror"])

  defp inner_of(body), do: body |> Jason.decode!() |> get_in(["error", "innererror"])

  @at_none %{"request_id" => "exch-1"}

  test "unset, the tenant's level applies", ctx do
    result = cascade(ctx.tenant, [pipeline(ctx.tenant, "p", %{on_receive: [@fail]})])

    assert %{status: :error, error: %Error{error_detail: nil}} = result
    assert inner(result) == @at_none
  end

  test "raises the level above the tenant's", ctx do
    result =
      cascade(ctx.tenant, [
        pipeline(ctx.tenant, "p", %{on_receive: [configure("pipeline"), @fail]})
      ])

    assert %{error: %Error{error_detail: :pipeline}} = result

    assert %{"pipeline" => "p", "step" => %{"id" => "check", "plugin" => "fail"}} =
             inner(result)
  end

  test "lowers the level below the tenant's", ctx do
    update_tenant_and_sync(ctx.tenant, %{pipeline_error_detail: :full})

    result =
      cascade(ctx.tenant, [pipeline(ctx.tenant, "p", %{on_receive: [configure("none"), @fail]})])

    assert inner(result) == @at_none
  end

  test "a step that fails before the Configuration step keeps the tenant's level", ctx do
    result =
      cascade(ctx.tenant, [
        pipeline(ctx.tenant, "p", %{on_receive: [@fail, configure("full")]})
      ])

    assert %{error: %Error{error_detail: nil}} = result
    assert inner(result) == @at_none
  end

  test "a value meaning the tenant's default sets nothing", ctx do
    result =
      cascade(ctx.tenant, [
        pipeline(ctx.tenant, "p", %{on_receive: [configure("tenant_default"), @fail]})
      ])

    assert inner(result) == @at_none
  end

  test "applies to the pipelines inside", ctx do
    outer = pipeline(ctx.tenant, "outer", %{on_receive: [configure("pipeline")], continue: true})
    inner_pipeline = pipeline(ctx.tenant, "inner", %{on_receive: [@fail]})

    result = cascade(ctx.tenant, [outer, inner_pipeline])

    assert %{"pipeline" => "inner", "step" => %{"id" => "check"}} = inner(result)
  end

  test "the inner pipeline's level wins over the outer one's", ctx do
    outer = pipeline(ctx.tenant, "outer", %{on_receive: [configure("pipeline")], continue: true})

    inner_pipeline =
      pipeline(ctx.tenant, "inner", %{on_receive: [configure("none"), @fail]})

    result = cascade(ctx.tenant, [outer, inner_pipeline])

    assert inner(result) == @at_none
  end

  test "the error.answer an On error reads is at the step's level", ctx do
    on_error = %{
      "plugin" => "respond",
      "settings" => %{
        "status" => 200,
        "content_type" => "application/json",
        "body" => "${error.answer.body}"
      }
    }

    result =
      cascade(ctx.tenant, [
        pipeline(ctx.tenant, "p", %{
          on_receive: [configure("pipeline"), @fail],
          on_error: [on_error]
        })
      ])

    assert %{status: :respond, answer: %{body: body}} = result
    assert %{"pipeline" => "p"} = inner_of(body)
  end

  test "a response-phase failure reads the level the request phase set", ctx do
    p =
      pipeline(ctx.tenant, "p", %{
        on_receive: [configure("pipeline")],
        on_send: [%{@fail | "id" => "late"}],
        continue: true
      })

    request_result = Runner.run_request(p, request(ctx.tenant))

    result =
      Runner.run_response(
        [p],
        %{status: 200, headers: %{}},
        Runner.exchange(request_result.message)
      )

    assert %{status: :error, error: %Error{error_detail: :pipeline} = error} = result
    answer = Runner.fail_closed_answer(error, request(ctx.tenant), "application/json")
    assert %{"step" => %{"id" => "late"}} = inner_of(answer.body)
  end

  test "is not recorded" do
    error = %{Error.new("failed", "x") | error_detail: :full}
    refute Map.has_key?(Error.summary(error), :error_detail)
  end

  describe "a called pipeline" do
    setup %{tenant: tenant} do
      on_exit(fn -> :ets.delete(:pipelines_cache, {tenant.id, :pipelines}) end)
      :ok
    end

    defp callee(tenant, steps) do
      %{
        id: "callee",
        name: "callee",
        tenant_id: tenant.id,
        before: [],
        implementation: steps,
        after: [],
        on_error: []
      }
    end

    @call %{
      "id" => "run-callee",
      "plugin" => "call",
      "settings" => %{"pipeline_id" => "callee", "inputs" => [], "targets" => []}
    }

    test "the caller's level reaches a step of the callee", ctx do
      :ets.insert(:pipelines_cache, {{ctx.tenant.id, :pipelines}, [callee(ctx.tenant, [@fail])]})

      result =
        cascade(ctx.tenant, [
          pipeline(ctx.tenant, "caller", %{on_receive: [configure("pipeline"), @call]})
        ])

      assert %{"pipeline" => "callee", "step" => %{"id" => "check"}} = inner(result)
    end

    test "the callee's own Configuration step sets it for its steps", ctx do
      :ets.insert(
        :pipelines_cache,
        {{ctx.tenant.id, :pipelines}, [callee(ctx.tenant, [configure("pipeline"), @fail])]}
      )

      result = cascade(ctx.tenant, [pipeline(ctx.tenant, "caller", %{on_receive: [@call]})])

      assert %{"pipeline" => "callee"} = inner(result)
    end
  end
end
