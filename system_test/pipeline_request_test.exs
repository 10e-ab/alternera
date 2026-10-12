# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/pipeline_scenario_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineRequestTest do
  @moduledoc """
  A pipeline's Request step through the live proxy (quickstart scenarios
  14 to 17):

    1. From the request body to a variable: the service gets the client's
       body, its answer reaches the client through On send, and the call
       is an exchange of its own, linked to the client's.
    2. A service that keeps failing: two attempts, then `http_status` with
       the service's status, answered by On error.
    3. An address the SSRF guard refuses: `blocked`.
    4. The service's credential is added by a forward-side pipeline matched
       on the proxy user the step calls as; the step holds none.
    5. The To list: the service's status and one of its headers go to
       variables, which a Respond step reads.
    6. Paths inside a variable: the service's JSON goes to one variable, a
       Choice branches on `status` inside it and the answer reads two
       fields with `${var.order.…}`.
    7. Writing into paths: the To rows put the service's status and body
       into `ctx` at `upstream.status` and `stock`, built from nothing.

  The proxy user the steps call as is created granted to pipelines.
  Pipelines are named `Test: Request …`, swept on entry and exit.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_request_test.exs
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.Accounts.ProxyUser
  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all do
    ctx = H.setup_context!("Test: Request")

    {:ok, user} =
      ProxyUser.create(
        %{
          tenant_id: ctx.tenant.id,
          display_name: "Request step caller #{System.unique_integer([:positive])}",
          auth_methods: [:password],
          auth_match: :any,
          active: true,
          pipelines_may_act_as: true
        },
        authorize?: false,
        tenant: ctx.tenant.id
      )

    SystemTestHelper.ResourceTracker.track_proxy_user(user.id)
    {:ok, ctx: Map.put(ctx, :caller, user)}
  end

  defp request_step(ctx, settings) do
    %{
      "plugin" => "request",
      "settings" => Map.merge(%{"proxy_user_id" => ctx.caller.id}, settings)
    }
  end

  defp children(ctx, parent_id) do
    url =
      "#{H.api_base()}/tenants/#{ctx.tenant.id}/http-exchanges?parent_exchange_id=#{parent_id}"

    Enum.reduce_while(1..25, [], fn _, _ ->
      case Req.get(url, headers: [{"authorization", "Bearer #{ctx.api_key}"}], retry: false) do
        {:ok, %{status: 200, body: %{"data" => [_ | _] = rows}}} ->
          {:halt, rows}

        _ ->
          Process.sleep(200)
          {:cont, []}
      end
    end)
  end

  test "1. the request body goes to the service, its answer to the client, linked", %{ctx: ctx} do
    # A step that reads the body runs in the body phase, which the tenant
    # holds only with body transformations on.
    previous = ctx.tenant.body_transformations_enabled
    {:ok, _} = SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: true})

    on_exit(fn ->
      SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: previous})
    end)

    {:ok, _} = TestServer.start()

    TestServer.add("/upper",
      via: :post,
      to: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        Plug.Conn.send_resp(conn, 200, String.upcase(body))
      end
    )

    TestServer.add("/reqsys-body", to: &Plug.Conn.send_resp(&1, 200, "from upstream"))

    H.create_pipeline!(ctx, "body", "/reqsys-body", %{
      on_receive: [
        request_step(ctx, %{
          "method" => "POST",
          "url" => TestServer.url("/upper"),
          "source" => %{"in" => "request_body"},
          "target" => %{"in" => "vars", "name" => "upper"}
        })
      ],
      on_send: [H.respond(200, "${var.upper}")]
    })

    {response, test_id} =
      SystemTestHelper.make_proxy_request(
        method: :post,
        to: TestServer.url("/reqsys-body"),
        body: "hello service"
      )

    assert response.status == 200
    assert response.body == "HELLO SERVICE"

    parent = H.recorded!(ctx, test_id)
    assert [child] = children(ctx, parent.id)
    assert child["attributes"]["parent_exchange_id"] == parent.id
    assert child["attributes"]["url"] =~ "/upper"
  end

  test "2. a failing service is retried, then fails http_status", %{ctx: ctx} do
    {:ok, _} = TestServer.start()

    for _ <- 1..2 do
      TestServer.add("/flaky", to: &Plug.Conn.send_resp(&1, 500, "down"))
    end

    H.create_pipeline!(ctx, "retry", "/reqsys-retry", %{
      on_receive: [
        request_step(ctx, %{
          "url" => TestServer.url("/flaky"),
          "target" => %{"in" => "vars", "name" => "x"},
          "retry" => %{"max_attempts" => 2, "delay_ms" => 50, "on" => ["5xx"]}
        })
      ],
      on_error: [H.respond(503, "${error.type} ${error.status}")]
    })

    {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/reqsys-retry"))

    assert response.status == 503
    assert response.body == "http_status 500"
  end

  test "3. an address the SSRF guard refuses fails blocked", %{ctx: ctx} do
    # No route: the pipeline answers, the upstream is never reached.
    {:ok, _} = TestServer.start()

    H.create_pipeline!(ctx, "ssrf", "/reqsys-ssrf", %{
      on_receive: [
        request_step(ctx, %{
          "url" => "http://169.254.169.254/latest/meta-data",
          "target" => %{"in" => "vars", "name" => "x"}
        })
      ],
      on_error: [H.respond(502, "${error.type}")]
    })

    {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/reqsys-ssrf"))

    assert response.status == 502
    assert response.body == "blocked"
  end

  test "4. a forward-side pipeline adds the service's credential", %{ctx: ctx} do
    {:ok, _} = TestServer.start()

    TestServer.add("/keyed",
      to: fn conn ->
        case Plug.Conn.get_req_header(conn, "x-api-key") do
          ["service-key"] -> Plug.Conn.send_resp(conn, 200, "keyed")
          _ -> Plug.Conn.send_resp(conn, 401, "no key")
        end
      end
    )

    # Matched on the proxy user the step calls as: the client's own request
    # (another proxy user) is not touched by it.
    H.create_pipeline!(ctx, "credentials", "/keyed", %{
      conditions: [
        %{"type" => "path", "operator" => "starts_with", "pattern" => "/keyed"},
        %{"type" => "proxy_user", "value" => ctx.caller.id}
      ],
      on_receive: [H.set_header("X-Api-Key", "service-key")]
    })

    H.create_pipeline!(ctx, "caller", "/reqsys-keyed", %{
      on_receive: [
        request_step(ctx, %{
          "url" => TestServer.url("/keyed"),
          "target" => %{"in" => "vars", "name" => "answer"}
        }),
        H.respond(200, "${var.answer}")
      ]
    })

    {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/reqsys-keyed"))

    assert response.status == 200
    assert response.body == "keyed"
  end

  test "5. the To list writes the service's status and a header to variables", %{ctx: ctx} do
    {:ok, _} = TestServer.start()

    TestServer.add("/tagged",
      to: fn conn ->
        conn
        |> Plug.Conn.put_resp_header("etag", "\"v7\"")
        |> Plug.Conn.send_resp(201, "created")
      end
    )

    H.create_pipeline!(ctx, "to list", "/reqsys-tagged", %{
      on_receive: [
        request_step(ctx, %{
          "url" => TestServer.url("/tagged"),
          "targets" => [
            %{"output" => "status", "to" => %{"in" => "vars", "name" => "service_status"}},
            %{"output" => "headers", "key" => "ETag", "to" => %{"in" => "vars", "name" => "service_etag"}}
          ]
        }),
        H.respond(200, "${var.service_status} ${var.service_etag}")
      ]
    })

    {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/reqsys-tagged"))

    assert response.status == 200
    assert response.body == "201 \"v7\""
  end

  test "6. a branch and an answer read paths inside the variable the service's JSON went to",
       %{ctx: ctx} do
    {:ok, _} = TestServer.start()

    TestServer.add("/order",
      to: fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"id":"o-1","status":"shipped","items":[{"sku":"a-7"}]}))
      end
    )

    shipped = %{
      "type" => "var",
      "name" => "order",
      "path" => "status",
      "operator" => "equals",
      "value" => "shipped"
    }

    H.create_pipeline!(ctx, "paths", "/reqsys-paths", %{
      on_receive: [
        request_step(ctx, %{
          "url" => TestServer.url("/order"),
          "target" => %{"in" => "vars", "name" => "order"}
        }),
        %{
          "type" => "choice",
          "id" => "by-status",
          "branches" => [
            %{
              "when" => [shipped],
              "steps" => [H.respond(200, "${var.order.id} ${var.order.items.0.sku}")]
            }
          ],
          "otherwise" => [H.respond(409, "not shipped")]
        }
      ]
    })

    {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/reqsys-paths"))

    assert response.status == 200
    assert response.body == "o-1 a-7"
  end

  test "7. To rows write into paths of one variable, built field by field", %{ctx: ctx} do
    {:ok, _} = TestServer.start()

    TestServer.add("/stock",
      to: fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(202, ~s({"sku":"a-7","left":3}))
      end
    )

    to_ctx = fn output, path ->
      %{"output" => output, "to" => %{"in" => "vars", "name" => "ctx", "path" => path}}
    end

    H.create_pipeline!(ctx, "path writes", "/reqsys-path-writes", %{
      on_receive: [
        request_step(ctx, %{
          "url" => TestServer.url("/stock"),
          "targets" => [to_ctx.("status", "upstream.status"), to_ctx.("body", "stock")]
        }),
        H.respond(200, "${var.ctx.upstream.status} ${var.ctx.stock.left} ${var.ctx}")
      ]
    })

    {response, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/reqsys-path-writes"))

    assert response.status == 200

    assert response.body ==
             ~s(202 3 {"upstream":{"status":202},"stock":{"sku":"a-7","left":3}})
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
