defmodule AlterneraProxy.Integration.PipelineFlowH1Test do
  @moduledoc """
  The flow at the HTTP/1.1 reverse door (spec 056 S1, `contracts/the-flow.md`
  cases 1, 2, 3, 4, 8, 13, 14 and 15).

  Pipelines A (priority 10), B (40) and C (100) match the same host. Their
  request sides append their letter to the request header `x-order`, which
  the spy upstream receives; their response sides append theirs to the
  response header `x-back`, which the client receives.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo.
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import ExUnit.CaptureLog
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.ReverseProxyTestHelpers
  import AlterneraProxy.TestHelpers, only: [assert_eventually: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.TrafficRepo

  defp append_request(letter),
    do: %{
      "id" => "order-#{String.downcase(letter)}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return (req.headers["x-order"] or "") .. "#{letter}"|,
        "targets" => [
          %{"output" => "body", "to" => %{"in" => "request_headers", "name" => "x-order"}}
        ]
      }
    }

  defp append_response(letter),
    do: %{
      "id" => "back-#{String.downcase(letter)}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return (res.headers["x-back"] or "") .. "#{letter}"|,
        "targets" => [
          %{"output" => "body", "to" => %{"in" => "response_headers", "name" => "x-back"}}
        ]
      }
    }

  defp continue, do: %{"id" => "next", "plugin" => "continue"}
  defp upstream, do: %{"id" => "upstream", "plugin" => "upstream"}

  defp onion(letter),
    do: [append_request(letter), continue(), append_response(String.downcase(letter))]

  defp path_is(prefix),
    do: [%{"type" => "path", "operator" => "starts_with", "pattern" => prefix}]

  defp add(ctx, name, priority, prefix, flow, extra \\ %{}) do
    insert_pipeline(
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: name,
          host_pattern: ctx.host,
          enabled: true,
          priority: priority,
          conditions: path_is(prefix),
          flow: flow
        },
        extra
      )
    )

    Pipelines.Engine.clear_cache(ctx.tenant.id)
  end

  defp received_header(upstream, name) do
    [raw | _] = upstream_requests(upstream) |> Enum.reverse()

    raw
    |> String.split("\r\n")
    |> Enum.find_value(fn line ->
      case String.split(line, ":", parts: 2) do
        [header, value] -> if String.downcase(header) == name, do: String.trim(value)
        _ -> nil
      end
    end)
  end

  setup do
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("flow")
    upstream = start_upstream!(body: "upstream-ok")
    create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)

    %{http_port: listeners.http_port, tenant: tenant, host: host, upstream: upstream}
  end

  test "case 1: request sides A,B,C, the upstream, response sides C,B,A", ctx do
    add(ctx, "A", 10, "/one", onion("A"))
    add(ctx, "B", 40, "/one", onion("B"))
    add(ctx, "C", 100, "/one", onion("C"))

    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/one", [{"Host", ctx.host}])

    assert response.status == 200
    assert response.body == "upstream-ok"
    assert received_header(ctx.upstream, "x-order") == "ABC"
    assert header_value(response.headers, "x-back") == "cba"
  end

  test "case 2: a pivotless C answers; the upstream is not dialed; B,A run on the answer", ctx do
    add(ctx, "A", 10, "/two", onion("A"))
    add(ctx, "B", 40, "/two", onion("B"))

    add(ctx, "C", 100, "/two", [
      %{
        "id" => "make",
        "plugin" => "script",
        "settings" => %{"language" => "lua", "source" => ~s|return "from C"|}
      }
    ])

    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/two", [{"Host", ctx.host}])

    assert response.status == 200
    assert response.body == "from C"
    assert header_value(response.headers, "x-back") == "ba"
    assert upstream_connection_count(ctx.upstream) == 0

    assert_eventually(fn ->
      assert [["not_called"]] = exchange_rows(ctx.tenant.id, "/two", "upstream")
    end)
  end

  test "case 3: a Respond above C's pivot; C below does not run, B,A below do", ctx do
    add(ctx, "A", 10, "/three", onion("A"))
    add(ctx, "B", 40, "/three", onion("B"))

    add(ctx, "C", 100, "/three", [
      %{
        "id" => "stop",
        "plugin" => "respond",
        "settings" => %{"status" => 418, "body" => "short", "content_type" => "text/plain"}
      },
      continue(),
      append_response("c")
    ])

    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/three", [{"Host", ctx.host}])

    assert response.status == 418
    assert header_value(response.headers, "x-back") == "ba"
    assert upstream_connection_count(ctx.upstream) == 0
  end

  test "case 4: a Try around A's Continue catches B's response-side failure", ctx do
    add(ctx, "A", 10, "/four", [
      %{
        "type" => "try",
        "id" => "wrap",
        "steps" => [continue()],
        "catches" => [
          %{
            "errors" => ["*"],
            "then" => "continue",
            "steps" => [
              %{
                "id" => "shape",
                "plugin" => "respond",
                "settings" => %{"status" => 503, "body" => "caught ${error.type}"}
              }
            ]
          }
        ]
      },
      append_response("a")
    ])

    add(ctx, "B", 40, "/four", [
      continue(),
      %{
        "id" => "bad",
        "plugin" => "fail",
        "settings" => %{"type" => "teapot", "message" => "boom", "status" => 418}
      }
    ])

    capture_log(fn ->
      send(self(), {:r, h1_request(ctx.http_port, "GET", "/four", [{"Host", ctx.host}])})
    end)

    assert_received {:r, {:ok, response}}
    assert response.status == 503
    assert response.body == "caught teapot"
    assert header_value(response.headers, "x-back") == "a"
  end

  test "case 8: Upstream in C; D is not applied", ctx do
    add(ctx, "A", 10, "/eight", onion("A"))
    add(ctx, "C", 100, "/eight", [append_request("C"), upstream(), append_response("c")])
    add(ctx, "D", 200, "/eight", onion("D"))

    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/eight", [{"Host", ctx.host}])

    assert response.status == 200
    assert received_header(ctx.upstream, "x-order") == "AC"
    assert header_value(response.headers, "x-back") == "ca"
  end

  test "case 13: a POST read by a pivotless flow: held, and its status written", ctx do
    # A step reads the request body only with the tenant's body
    # transformations on; off, it is skipped and the answer has no body.
    tenant =
      ctx.tenant
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    add(ctx, "C", 100, "/thirteen", [
      %{
        "id" => "echo",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => ~s|return "got " .. req.body|,
          "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
        }
      },
      %{
        "id" => "status",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "return 201",
          "targets" => [%{"output" => "body", "to" => %{"in" => "response_status"}}]
        }
      }
    ])

    assert {:ok, response} =
             h1_request(ctx.http_port, "POST", "/thirteen", [{"Host", ctx.host}], body: "hello")

    assert response.status == 201
    assert response.body == "got hello"
    assert upstream_connection_count(ctx.upstream) == 0
  end

  test "case 14: keep-alive across an answer and a forward", ctx do
    add(ctx, "C", 100, "/answered", [
      %{
        "id" => "make",
        "plugin" => "script",
        "settings" => %{"language" => "lua", "source" => ~s|return "made"|}
      }
    ])

    add(ctx, "U", 100, "/forwarded", [upstream()])

    {:ok, client} = open_http_client(ctx.http_port)

    try do
      :ok = send_raw(client, "GET /answered HTTP/1.1\r\nHost: #{ctx.host}\r\n\r\n")
      assert {:ok, %{status: 200, body: "made"} = first} = recv_http_response(client)
      assert header_value(first.headers, "connection") != "close"

      :ok =
        send_raw(
          client,
          "GET /forwarded HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
        )

      assert {:ok, %{status: 200, body: "upstream-ok"}} = recv_http_response(client)
    after
      close_client(client)
    end
  end

  test "case 15: an Upstream step on a site that lost its upstream fails no_upstream", ctx do
    answer_only_host = unique_hostname("lost")
    site = create_reverse_site!(ctx.tenant, hostname: answer_only_host, upstream_port: 1)

    # Saved while the site had an upstream; the site loses it afterwards.
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "lost upstream",
      host_pattern: answer_only_host,
      enabled: true,
      priority: 10,
      flow: [upstream()],
      on_error: [
        %{
          "id" => "handles",
          "plugin" => "respond",
          "settings" => %{"status" => 502, "body" => "${error.type}"}
        }
      ]
    })

    site
    |> Ash.Changeset.for_update(:update, %{
      upstream_scheme: nil,
      upstream_host: nil,
      upstream_port: nil
    })
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    Pipelines.Engine.clear_cache(ctx.tenant.id)

    # The test env logs nothing (`level: :none`); the runner logs the
    # failure, so raise only its level while the request runs.
    Logger.put_module_level(AlterneraProxy.Pipelines.Runner, :error)
    on_exit(fn -> Logger.delete_module_level(AlterneraProxy.Pipelines.Runner) end)

    log =
      capture_log(fn ->
        send(
          self(),
          {:r, h1_request(ctx.http_port, "GET", "/x", [{"Host", answer_only_host}])}
        )
      end)

    assert_received {:r, {:ok, response}}
    assert response.status == 502
    assert response.body == "no_upstream"
    assert log =~ "no_upstream"
  end

  defp exchange_rows(tenant_id, url_fragment, cols) do
    sql = "SELECT " <> cols <> " FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2"

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id), "%" <> url_fragment]) do
      {:ok, %{rows: rows}} -> rows
      {:error, _} -> []
    end
  end
end
