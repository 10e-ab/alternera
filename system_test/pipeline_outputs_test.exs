# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/pipeline_scenario_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineOutputsTest do
  @moduledoc """
  Step outputs through the live proxy (051):

    1. Validate with On mismatch: Fail and an `errors` row: the step fails,
       the errors ride on the error, and On error (which runs in the body
       phase the error happened in) answers 422 with them; a valid body
       goes upstream.
    2. Validate with On mismatch: Continue: the errors are written to a
       variable and a Respond after the step (which waits for the body)
       answers with them.
    3. A Script sets named values in its `outputs` table; Output rows write
       them to variables a Respond step reads.
    4. Validate with On mismatch: Continue and a Choice after it: the choice
       waits for the body (052), so it sees `valid` and answers 422.
    2. A Script sets named values in its `outputs` table; Output rows write
       them to variables a Respond step reads.

  Pipelines are named `Test: Outputs …`, swept on entry and exit.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_outputs_test.exs
  """

  use ExUnit.Case, async: false

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all do
    {:ok, ctx: H.setup_context!("Test: Outputs")}
  end

  # Validate reads the body, which the tenant holds only with body
  # transformations on.
  defp with_body_transformations(ctx) do
    previous = ctx.tenant.body_transformations_enabled

    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: true})

    on_exit(fn ->
      SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{
        body_transformations_enabled: previous
      })
    end)
  end

  defp validate(on_invalid, rows),
    do: %{
      "plugin" => "validate",
      "settings" => %{
        "schema" => %{"type" => "object", "required" => ["sku"]},
        "on_invalid" => on_invalid,
        "targets" => rows
      }
    }

  defp errors_row,
    do: %{"output" => "errors", "to" => %{"in" => "vars", "name" => "order_errors"}}

  test "1. Validate fail: On error answers 422 with the errors", %{ctx: ctx} do
    with_body_transformations(ctx)
    {:ok, _} = TestServer.start()
    TestServer.add("/orders", via: :post, to: &Plug.Conn.send_resp(&1, 201, "created"))

    H.create_pipeline!(ctx, "validate fail", "/orders", %{
      on_receive: [validate("fail", [errors_row()])],
      on_error: [
        H.respond(422, ~s({"errors":${error.outputs.order_errors}}), %{
          "content_type" => "application/json"
        })
      ]
    })

    {bad, _} =
      SystemTestHelper.make_proxy_request(
        method: :post,
        to: TestServer.url("/orders"),
        body: ~s({"qty": 2})
      )

    assert bad.status == 422
    assert %{"errors" => [%{"path" => "$", "message" => message}]} = Jason.decode!(bad.body)
    assert message =~ "sku"

    {good, _} =
      SystemTestHelper.make_proxy_request(
        method: :post,
        to: TestServer.url("/orders"),
        body: ~s({"sku": "a-7"})
      )

    assert good.status == 201
    assert good.body == "created"
  end

  test "2. Validate continue: a Respond after the step answers with the errors", %{ctx: ctx} do
    with_body_transformations(ctx)
    {:ok, _} = TestServer.start()
    # The Respond answers before the upstream: no route is called.

    H.create_pipeline!(ctx, "validate continue", "/checked", %{
      on_receive: [
        validate("continue", [
          %{"output" => "valid", "to" => %{"in" => "vars", "name" => "order_valid"}},
          errors_row()
        ]),
        H.respond(200, ~s({"valid":${var.order_valid},"errors":${var.order_errors}}), %{
          "content_type" => "application/json"
        })
      ]
    })

    {response, _} =
      SystemTestHelper.make_proxy_request(
        method: :post,
        to: TestServer.url("/checked"),
        body: ~s({"qty": 2})
      )

    assert response.status == 200
    assert %{"valid" => false, "errors" => [%{"path" => "$"}]} = Jason.decode!(response.body)
  end

  test "4. Validate continue: a Choice after it waits for the body and answers 422", %{
    ctx: ctx
  } do
    with_body_transformations(ctx)
    {:ok, _} = TestServer.start()
    TestServer.add("/routed", via: :post, to: &Plug.Conn.send_resp(&1, 201, "created"))

    invalid = %{"type" => "var", "name" => "order_valid", "operator" => "equals", "value" => "false"}

    H.create_pipeline!(ctx, "validate choice", "/routed", %{
      on_receive: [
        validate("continue", [
          %{"output" => "valid", "to" => %{"in" => "vars", "name" => "order_valid"}},
          errors_row()
        ]),
        %{
          "type" => "choice",
          "id" => "on-validity",
          "branches" => [
            %{
              "when" => [invalid],
              "steps" => [
                H.respond(422, ~s({"errors":${var.order_errors}}), %{
                  "content_type" => "application/json"
                })
              ]
            }
          ]
        }
      ]
    })

    {bad, _} =
      SystemTestHelper.make_proxy_request(
        method: :post,
        to: TestServer.url("/routed"),
        body: ~s({"qty": 2})
      )

    assert bad.status == 422
    assert %{"errors" => [%{"path" => "$"}]} = Jason.decode!(bad.body)

    {good, _} =
      SystemTestHelper.make_proxy_request(
        method: :post,
        to: TestServer.url("/routed"),
        body: ~s({"sku": "a-7"})
      )

    assert good.status == 201
  end

  test "3. A Script's outputs go to variables a Respond reads", %{ctx: ctx} do
    {:ok, _} = TestServer.start()
    # The Respond answers before the upstream: no route is called.

    H.create_pipeline!(ctx, "script", "/scripted", %{
      on_receive: [
        %{
          "plugin" => "script",
          "settings" => %{
            "language" => "lua",
            "source" => """
            outputs.tier = "gold"
            outputs.items = {1, 2, 3}
            """,
            "targets" => [
              %{"output" => "outputs", "key" => "tier", "to" => %{"in" => "vars", "name" => "tier"}},
              %{"output" => "outputs", "key" => "items", "to" => %{"in" => "vars", "name" => "items"}}
            ]
          }
        },
        H.respond(200, "${var.tier} ${var.items}")
      ]
    })

    {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/scripted"))

    assert response.status == 200
    assert response.body == "gold [1,2,3]"
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
