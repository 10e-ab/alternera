# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineRequestTraceTest do
  @moduledoc """
  The trace of a pipeline's Request step call through the live proxy, in
  every door × evaluation mode × HTTP/1.1 and HTTP/2 (spec 054).

    1. A step with `trace_context: send`: the service gets a W3C
       `traceparent` naming the client exchange's trace (its own id, as 32
       hex), and the JSON:API finds the client exchange and the call by
       that trace id.
    2. A client that sends a valid `traceparent`: the call carries the
       client's trace-id and flags; the client's exchange is in that trace
       and records the field as the client sent it.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_request_trace_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :http2])

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @client_traceparent "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-00"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST054 Trace")

    {:ok, user} =
      ProxyUser.create(
        %{
          tenant_id: ctx.tenant.id,
          display_name: "ST054 trace caller #{System.unique_integer([:positive])}",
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

  defp path(ctx, base), do: "/#{base}-#{ctx.door}-#{ctx.mode}-#{ctx.protocol}"

  # A service that answers with the traceparent it received.
  defp start_echo_service do
    {:ok, _} = TestServer.start()

    TestServer.add("/trace-echo",
      to: fn conn ->
        seen = conn |> Plug.Conn.get_req_header("traceparent") |> Enum.join("|")
        Plug.Conn.send_resp(conn, 200, seen)
      end
    )
  end

  defp pipeline!(ctx, path) do
    H.create_pipeline!(ctx, path, path, %{
      on_receive: [
        %{
          "plugin" => "request",
          "settings" => %{
            "proxy_user_id" => ctx.caller.id,
            "method" => "GET",
            "url" => TestServer.url("/trace-echo"),
            "target" => %{"in" => "vars", "name" => "seen"},
            "trace_context" => "send"
          }
        }
      ],
      on_send: [H.respond(200, "${var.seen}")]
    })
  end

  defp members(ctx, trace_hex) do
    url = "#{H.api_base()}/tenants/#{ctx.tenant.id}/http-exchanges?trace_id=#{trace_hex}"

    Enum.reduce_while(1..25, [], fn _, _ ->
      case Req.get(url, headers: [{"authorization", "Bearer #{ctx.api_key}"}], retry: false) do
        {:ok, %{status: 200, body: %{"data" => [_, _ | _] = rows}}} ->
          {:halt, rows}

        _ ->
          Process.sleep(200)
          {:cont, []}
      end
    end)
  end

  test "1. the call carries the client exchange's trace, and the API finds both", ctx do
    start_echo_service()
    path = path(ctx, "trace-send")
    pipeline!(ctx, path)

    response = PipelineMatrix.send!(ctx, method: "GET", path: path <> "/go")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    parent = H.recorded!(ctx, response.test_id)
    hex = String.replace(parent.id, "-", "")

    assert ["00", ^hex, parent_id, "01"] = String.split(response.body, "-"),
           "#{ctx.label}: the service saw #{inspect(response.body)}"

    rows = members(ctx, hex)
    ids = Enum.map(rows, & &1["id"])
    assert parent.id in ids
    assert length(rows) == 2

    [call] = Enum.reject(rows, &(&1["id"] == parent.id))
    assert call["attributes"]["parent_exchange_id"] == parent.id
    assert call["attributes"]["effective_trace_id"] == hex
    # The parent-id the service saw names the call's own row.
    assert call["id"] |> String.replace("-", "") |> binary_part(16, 16) == parent_id
  end

  test "2. a client's traceparent is the call's trace, and is recorded as the client sent it",
       ctx do
    start_echo_service()
    path = path(ctx, "trace-adopt")
    pipeline!(ctx, path)

    response =
      PipelineMatrix.send!(ctx,
        method: "GET",
        path: path <> "/go",
        headers: [{"traceparent", @client_traceparent}]
      )

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    assert ["00", "4bf92f3577b34da6a3ce929d0e0e4736", _parent_id, "00"] =
             String.split(response.body, "-"),
           "#{ctx.label}: the service saw #{inspect(response.body)}"

    parent = H.recorded!(ctx, response.test_id)
    assert parent.trace_id == "4bf92f35-77b3-4da6-a3ce-929d0e0e4736"

    assert {_, @client_traceparent} =
             Enum.find(parent.request_headers || %{}, fn {k, _} ->
               String.downcase(k) == "traceparent"
             end)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
