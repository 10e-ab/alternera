# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineRequestTest do
  @moduledoc """
  A pipeline's Request step through the live proxy, in every door ×
  evaluation mode × HTTP/1.1 and HTTP/2 (spec 047, T046; quickstart
  scenarios 14 to 17 of 043). The step's call always goes out through the
  forward side, whichever door the client came in by.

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

  Run with: ./system_test/run_system_test.sh system_test/pipeline_request_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :http2])

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 Request")

    {:ok, user} =
      ProxyUser.create(
        %{
          tenant_id: ctx.tenant.id,
          display_name: "ST047 request caller #{System.unique_integer([:positive])}",
          auth_methods: [:password],
          auth_match: :any,
          active: true,
          pipelines_may_act_as: true
        },
        authorize?: false,
        tenant: ctx.tenant.id
      )

    SystemTestHelper.ResourceTracker.track_proxy_user(user.id)
    {:ok, Map.put(ctx, :caller, user)}
  end

  defp request_step(ctx, settings) do
    %{"plugin" => "request", "settings" => Map.merge(%{"proxy_user_id" => ctx.caller.id}, settings)}
  end

  # A path unique to the row, so each row's pipelines match only its own requests.
  defp path(ctx, base), do: "/#{base}-#{ctx.door}-#{ctx.mode}-#{ctx.protocol}"

  defp children(ctx, parent_id) do
    url = "#{H.api_base()}/tenants/#{ctx.tenant.id}/http-exchanges?parent_exchange_id=#{parent_id}"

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

  test "1. the request body goes to the service, its answer to the client, linked", ctx do
    # A step that reads the body runs in the body phase, which the tenant
    # holds only with body transformations on.
    previous = SystemTestHelper.get_system_test_tenant().body_transformations_enabled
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

    path = path(ctx, "reqsys-body")

    H.create_pipeline!(ctx, path, path, %{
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

    response = PipelineMatrix.send!(ctx, method: "POST", path: path <> "/echo", body: "hello service")

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "HELLO SERVICE"

    parent = H.recorded!(ctx, response.test_id)
    assert [child] = children(ctx, parent.id)
    assert child["attributes"]["parent_exchange_id"] == parent.id
    assert child["attributes"]["url"] =~ "/upper"
  end

  test "2. a failing service is retried, then fails http_status", ctx do
    {:ok, _} = TestServer.start()
    for _ <- 1..2, do: TestServer.add("/flaky", to: &Plug.Conn.send_resp(&1, 500, "down"))

    path = path(ctx, "reqsys-retry")

    H.create_pipeline!(ctx, path, path, %{
      on_receive: [
        request_step(ctx, %{
          "url" => TestServer.url("/flaky"),
          "target" => %{"in" => "vars", "name" => "x"},
          "retry" => %{"max_attempts" => 2, "delay_ms" => 50, "on" => ["5xx"]}
        })
      ],
      on_error: [H.respond(503, "${error.type} ${error.status}")]
    })

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")

    assert response.status == 503, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "http_status 500"
  end

  test "3. an address the SSRF guard refuses fails blocked", ctx do
    path = path(ctx, "reqsys-ssrf")

    H.create_pipeline!(ctx, path, path, %{
      on_receive: [
        request_step(ctx, %{
          "url" => "http://169.254.169.254/latest/meta-data",
          "target" => %{"in" => "vars", "name" => "x"}
        })
      ],
      on_error: [H.respond(502, "${error.type}")]
    })

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")

    assert response.status == 502, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "blocked"
  end

  test "4. a forward-side pipeline adds the service's credential", ctx do
    {:ok, _} = TestServer.start()

    TestServer.add("/keyed",
      to: fn conn ->
        case Plug.Conn.get_req_header(conn, "x-api-key") do
          ["service-key"] -> Plug.Conn.send_resp(conn, 200, "keyed")
          _ -> Plug.Conn.send_resp(conn, 401, "no key")
        end
      end
    )

    # The step's call goes out on the forward side to localhost, whatever
    # door the client used: the credential pipeline matches there, on the
    # proxy user the step calls as.
    H.create_pipeline!(%{ctx | host_pattern: "localhost"}, "credentials #{path(ctx, "k")}", "/keyed", %{
      conditions: [
        %{"type" => "path", "operator" => "starts_with", "pattern" => "/keyed"},
        %{"type" => "proxy_user", "value" => ctx.caller.id}
      ],
      on_receive: [H.set_header("X-Api-Key", "service-key")]
    })

    path = path(ctx, "reqsys-keyed")

    H.create_pipeline!(ctx, path, path, %{
      on_receive: [
        request_step(ctx, %{"url" => TestServer.url("/keyed"), "target" => %{"in" => "vars", "name" => "answer"}}),
        H.respond(200, "${var.answer}")
      ]
    })

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "keyed"
  end

  test "5. the To list writes the service's status and a header to variables", ctx do
    {:ok, _} = TestServer.start()

    TestServer.add("/tagged",
      to: fn conn ->
        conn
        |> Plug.Conn.put_resp_header("etag", "\"v7\"")
        |> Plug.Conn.send_resp(201, "created")
      end
    )

    path = path(ctx, "reqsys-tagged")

    H.create_pipeline!(ctx, path, path, %{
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

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "201 \"v7\""
  end

  test "6. a branch and an answer read paths inside the variable the service's JSON went to",
       ctx do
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

    path = path(ctx, "reqsys-paths")

    H.create_pipeline!(ctx, path, path, %{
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

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "o-1 a-7"
  end

  test "7. To rows write into paths of one variable, built field by field", ctx do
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

    path = path(ctx, "reqsys-path-writes")

    H.create_pipeline!(ctx, path, path, %{
      on_receive: [
        request_step(ctx, %{
          "url" => TestServer.url("/stock"),
          "targets" => [to_ctx.("status", "upstream.status"), to_ctx.("body", "stock")]
        }),
        H.respond(200, "${var.ctx.upstream.status} ${var.ctx.stock.left} ${var.ctx}")
      ]
    })

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    # `${var.ctx}` renders the variable as JSON; an object's members carry
    # no order, so the JSON is compared decoded.
    assert "202 3 " <> json = response.body

    assert Jason.decode!(json) == %{
             "upstream" => %{"status" => 202},
             "stock" => %{"sku" => "a-7", "left" => 3}
           }
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
