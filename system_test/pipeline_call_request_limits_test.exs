# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineCallRequestLimitsTest do
  @moduledoc """
  The limits on Call and Request steps (spec 047, T055: FR-017), in every
  door × evaluation mode over HTTP/1.1:

    1. A chain of Call steps runs through.
    2. A client's own `x-alternera-proxy-depth` header: at 8 or more the
       client's pipelines fail `depth_exceeded` before any step; below it
       nothing changes; the header never reaches the upstream.
    3. A Request step follows a same-origin redirect, and stops past 5
       hops with `http_status`.
    4. `success_statuses` decides what counts as a success.
    5. A header value holding a line break, and a `..` path segment, fail
       `invalid_request`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_call_request_limits_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1])

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 Limits")

    {:ok, caller} =
      ProxyUser.create(
        %{
          tenant_id: ctx.tenant.id,
          display_name: "ST047 limits caller #{System.unique_integer([:positive])}",
          auth_methods: [:password],
          auth_match: :any,
          active: true,
          pipelines_may_act_as: true
        },
        authorize?: false,
        tenant: ctx.tenant.id
      )

    SystemTestHelper.ResourceTracker.track_proxy_user(caller.id)

    # c3 <- c2 <- c1 <- the matched pipeline: each sets its header.
    c3 = H.create_pipeline!(ctx, "chain c3", "/never-sent-c3", %{on_receive: [H.set_header("X-C3", "1")]})
    c2 = H.create_pipeline!(ctx, "chain c2", "/never-sent-c2", %{on_receive: [H.set_header("X-C2", "1"), H.call(c3)]})
    c1 = H.create_pipeline!(ctx, "chain c1", "/never-sent-c1", %{on_receive: [H.set_header("X-C1", "1"), H.call(c2)]})
    H.create_pipeline!(ctx, "chain", "/lim-chain", %{on_receive: [H.call(c1)]})

    H.create_pipeline!(ctx, "depth", "/lim-depth", %{
      on_receive: [H.set_header("X-Ran", "1")],
      on_error: [H.respond(508, "${error.type}")]
    })

    {:ok, Map.put(ctx, :caller, caller)}
  end

  defp request_step(ctx, settings),
    do: %{"plugin" => "request", "settings" => Map.merge(%{"proxy_user_id" => ctx.caller.id}, settings)}

  defp row_path(ctx, base), do: "/#{base}-#{ctx.door}-#{ctx.mode}"

  test "1. a chain of Call steps runs through", ctx do
    response = PipelineMatrix.send!(ctx, path: "/lim-chain/echo")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    headers = Jason.decode!(response.body)["headers"]
    assert headers["x-c1"] == ["1"] and headers["x-c2"] == ["1"] and headers["x-c3"] == ["1"]
  end

  test "2. a client's own depth header", ctx do
    deep = PipelineMatrix.send!(ctx, path: "/lim-depth/echo", headers: [{"x-alternera-proxy-depth", "8"}])
    assert deep.status == 508, "#{ctx.label}: #{deep.status} #{inspect(deep.error)}"
    assert deep.body == "depth_exceeded"

    shallow = PipelineMatrix.send!(ctx, path: "/lim-depth/echo", headers: [{"x-alternera-proxy-depth", "3"}])
    assert shallow.status == 200, "#{ctx.label}: #{shallow.status} #{inspect(shallow.error)}"

    headers = Jason.decode!(shallow.body)["headers"]
    assert headers["x-ran"] == ["1"]
    refute Map.has_key?(headers, "x-alternera-proxy-depth"), "the depth header reached the upstream"
  end

  test "3. redirects: followed on the same origin, refused past 5 hops", ctx do
    {:ok, _} = TestServer.start()
    # The URLs are taken here: a route runs in the TestServer's own process,
    # which has no current instance to ask.
    landed_url = TestServer.url("/landed")
    loop_url = TestServer.url("/loop")
    TestServer.add("/hop", to: &redirect(&1, landed_url))
    TestServer.add("/landed", to: &Plug.Conn.send_resp(&1, 200, "landed"))
    for _ <- 1..6, do: TestServer.add("/loop", to: &redirect(&1, loop_url))

    followed = row_path(ctx, "lim-redirect")

    H.create_pipeline!(ctx, followed, followed, %{
      on_receive: [
        request_step(ctx, %{"url" => TestServer.url("/hop"), "follow_redirects" => true, "target" => %{"in" => "vars", "name" => "v"}}),
        H.respond(200, "${var.v}")
      ]
    })

    looping = row_path(ctx, "lim-loop")

    H.create_pipeline!(ctx, looping, looping, %{
      on_receive: [
        request_step(ctx, %{"url" => TestServer.url("/loop"), "follow_redirects" => true, "target" => %{"in" => "vars", "name" => "v"}})
      ],
      on_error: [H.respond(502, "${error.type}")]
    })

    assert PipelineMatrix.send!(ctx, path: followed <> "/echo").body == "landed"

    stopped = PipelineMatrix.send!(ctx, path: looping <> "/echo")
    assert stopped.status == 502, "#{ctx.label}: #{stopped.status}"
    assert stopped.body == "http_status"
  end

  test "4. success_statuses decides what counts as success", ctx do
    {:ok, _} = TestServer.start()
    for _ <- 1..2, do: TestServer.add("/gone", to: &Plug.Conn.send_resp(&1, 404, "not here"))

    accepted = row_path(ctx, "lim-404-ok")

    H.create_pipeline!(ctx, accepted, accepted, %{
      on_receive: [
        request_step(ctx, %{"url" => TestServer.url("/gone"), "success_statuses" => ["2xx", "404"], "target" => %{"in" => "vars", "name" => "v"}}),
        H.respond(200, "accepted ${var.v}")
      ]
    })

    refused = row_path(ctx, "lim-404-bad")

    H.create_pipeline!(ctx, refused, refused, %{
      on_receive: [request_step(ctx, %{"url" => TestServer.url("/gone"), "target" => %{"in" => "vars", "name" => "v"}})],
      on_error: [H.respond(502, "${error.type} ${error.status}")]
    })

    assert PipelineMatrix.send!(ctx, path: accepted <> "/echo").body == "accepted not here"
    assert PipelineMatrix.send!(ctx, path: refused <> "/echo").body == "http_status 404"
  end

  test "5. a line break in a header and a .. segment fail invalid_request", ctx do
    {:ok, _} = TestServer.start()

    for {name, settings, script} <- [
          {"crlf", %{"url" => TestServer.url("/x"), "headers" => [%{"name" => "X-Bad", "value" => "${var.bad}"}]}, ~s{return "a\\r\\nInjected: yes"}},
          {"dots", %{"url" => TestServer.url("/a/${var.bad}/b")}, ~s{return ".."}}
        ] do
      path = row_path(ctx, "lim-#{name}")

      H.create_pipeline!(ctx, path, path, %{
        on_receive: [
          H.script(script, %{"target" => %{"in" => "vars", "name" => "bad"}}),
          request_step(ctx, Map.put(settings, "target", %{"in" => "vars", "name" => "v"}))
        ],
        on_error: [H.respond(502, "${error.type}")]
      })

      response = PipelineMatrix.send!(ctx, path: path <> "/echo")
      assert response.body == "invalid_request", "#{ctx.label} #{name}: #{response.status} #{response.body}"
    end
  end

  defp redirect(conn, to) do
    conn |> Plug.Conn.put_resp_header("location", to) |> Plug.Conn.send_resp(302, "")
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
