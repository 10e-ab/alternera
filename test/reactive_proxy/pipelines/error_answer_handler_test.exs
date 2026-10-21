defmodule ReactiveProxy.Pipelines.ErrorAnswerHandlerTest do
  @moduledoc """
  `error.answer` (spec 065 S3, D6): an On error or a catch reads the
  answer the proxy would give for the error it handles, already built at
  the tenant's `pipeline_error_detail`, so it can send it as it is or
  change it. nil for an upstream failure, and never recorded.
  """
  # async: false — the level is a tenant setting in the global cache.
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Pipelines.Runner.Error

  setup do
    tenant = create_tenant()
    {:ok, tenant: tenant}
  end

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

  defp pipeline(tenant, sections) do
    %{id: "p", name: "orders", tenant_id: tenant.id, priority: 100}
    |> Map.merge(
      Runner.prepare(Map.put(sections, :continue, false), %{
        tenant_id: tenant.id,
        pipeline_id: "p",
        pipeline_name: "orders"
      })
    )
  end

  defp cascade(tenant, pipeline) do
    {request, one, _continue?} = Runner.cascade_step(pipeline, request(tenant))
    {request, _applied} = Runner.finish_cascade(request, [one])
    request.pipeline_result
  end

  @fail %{
    "id" => "check",
    "plugin" => "fail",
    "settings" => %{"type" => "bad_request", "message" => "q is required", "status" => 400}
  }

  defp respond(settings),
    do: %{
      "plugin" => "respond",
      "settings" => Map.merge(%{"content_type" => "application/json"}, settings)
    }

  # A Respond that sends the default answer unchanged.
  defp send_default,
    do:
      respond(%{
        "status" => "${error.answer.status}",
        "content_type" => "application/json",
        "body" => "${error.answer.body}"
      })

  describe "On error" do
    test "a Respond of error.answer sends what the client would get without it", ctx do
      without = cascade(ctx.tenant, pipeline(ctx.tenant, %{on_receive: [@fail]}))
      assert %{status: :error, fail_closed_answer: expected} = without

      with_handler =
        cascade(
          ctx.tenant,
          pipeline(ctx.tenant, %{on_receive: [@fail], on_error: [send_default()]})
        )

      assert %{status: :respond, answer: answer} = with_handler
      assert answer.status == expected.status
      assert answer.body == expected.body
      assert expected.status == 400
    end

    test "status, content_type and body read at the tenant's level", ctx do
      body_of = fn ->
        result =
          cascade(
            ctx.tenant,
            pipeline(ctx.tenant, %{
              on_receive: [@fail],
              on_error: [
                respond(%{
                  "status" => 200,
                  "body" =>
                    "${error.answer.status}|${error.answer.content_type}|${error.answer.body}"
                })
              ]
            })
          )

        result.answer.body
      end

      assert [status, type, json] = String.split(body_of.(), "|", parts: 3)
      assert status == "400"
      assert type == "application/json"
      assert %{"error" => %{"code" => "bad_request"} = error} = Jason.decode!(json)
      assert error["innererror"] == %{"request_id" => "exch-1"}

      update_tenant_and_sync(ctx.tenant, %{pipeline_error_detail: :pipeline})

      [_status, _type, json] = String.split(body_of.(), "|", parts: 3)

      assert %{
               "error" => %{
                 "innererror" => %{
                   "pipeline" => "orders",
                   "step" => %{"id" => "check", "plugin" => "fail"}
                 }
               }
             } = Jason.decode!(json)
    end

    test "the error location reads the whole answer", ctx do
      result =
        cascade(
          ctx.tenant,
          pipeline(ctx.tenant, %{
            on_receive: [@fail],
            on_error: [
              respond(%{"status" => 200, "body_from" => %{"in" => "error", "name" => "answer"}})
            ]
          })
        )

      assert %{"status" => 400, "content_type" => "application/json", "body" => body} =
               Jason.decode!(result.answer.body)

      assert %{"error" => %{"code" => "bad_request"}} = Jason.decode!(body)
    end

    test "an upstream failure has no answer", ctx do
      handler =
        pipeline(ctx.tenant, %{
          on_error: [respond(%{"status" => 200, "body" => "[${error.answer.status}]"})]
        })

      assert {:respond, answer, _handled} =
               Runner.upstream_failure([handler], "connection", "refused", 502, %{
                 request: request(ctx.tenant)
               })

      assert answer.body == "[]"
    end

    test "the answer is not recorded", ctx do
      result =
        cascade(
          ctx.tenant,
          pipeline(ctx.tenant, %{on_receive: [@fail], on_error: [send_default()]})
        )

      assert %Error{answer: nil} = result.error
      refute Map.has_key?(Error.summary(%{result.error | answer: %{"status" => 400}}), :answer)
    end
  end

  describe "a catch" do
    test "reads the same answer", ctx do
      try_node = %{
        "id" => "guard",
        "type" => "try",
        "steps" => [@fail],
        "catches" => [%{"steps" => [send_default()]}]
      }

      result = cascade(ctx.tenant, pipeline(ctx.tenant, %{on_receive: [try_node]}))
      without = cascade(ctx.tenant, pipeline(ctx.tenant, %{on_receive: [@fail]}))

      assert %{status: :respond, answer: answer} = result
      assert answer.status == 400
      assert answer.body == without.fail_closed_answer.body
    end
  end
end
