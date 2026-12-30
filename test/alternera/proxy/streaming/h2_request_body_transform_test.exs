defmodule Alternera.Proxy.Streaming.H2RequestBodyTransformTest do
  @moduledoc """
  Request body transformations of pipelines on the H2 codec: with the
  tenant's `body_transformations_enabled` on, a stream a pipeline with a `body`
  transformation fired for is held until END_STREAM, and the rewritten body
  is sent upstream (`BodyRewrite`).

  Async, with `@moduletag :use_traffic_repo`: `H2TestClient` starts the codec
  with the test's `$callers` and its settings-cache entries.
  """

  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.H2TestClient
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers, only: [create_tenant: 1]

  alias Alternera.Pipelines

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 20_000_000)

      send(
        Keyword.fetch!(opts, :parent),
        {:upstream_hit, %{path: conn.request_path, headers: conn.req_headers, body: body}}
      )

      Plug.Conn.send_resp(conn, 200, "upstream")
    end
  end

  @buffered_event [:alternera, :streaming, :body_inspection, :buffered]
  @skipped_event [:alternera, :streaming, :body_inspection, :skipped]

  setup do
    tenant = create_tenant(%{body_transformations_enabled: false})
    test_pid = self()
    tenant_id = tenant.id
    handler_id = {:h2_request_body_transform, System.unique_integer()}

    # Telemetry is global and this module is async: only this test's tenant.
    :telemetry.attach_many(
      handler_id,
      [@buffered_event, @skipped_event],
      fn [_, _, _, kind], _measurements, metadata, _config ->
        if metadata.tenant_id == tenant_id, do: send(test_pid, {kind, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    port = start_bandit({EchoPlug, parent: self()})
    {:ok, tenant: tenant, authority: "127.0.0.1:#{port}"}
  end

  # A step that changes nothing and cannot stream (`Runner.plan_body/4`):
  # added to an append-only pipeline whose test is about the held path.
  @holds %{
    "type" => "body",
    "action" => "regex_replace",
    "pattern" => "(?!)",
    "replacement" => ""
  }

  defp update_settings(tenant, attrs) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp path_condition(path),
    do: %{"type" => "path", "pattern" => path, "operator" => "equals"}

  defp body_condition(needle),
    do: %{"type" => "request_body", "operator" => "contains", "value" => needle}

  defp create_pipeline(tenant, conditions, transformations, extra \\ %{}) do
    %{
      tenant_id: tenant.id,
      name: "rewrite #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: conditions,
      request_transformations: transformations
    }
    |> Map.merge(extra)
    |> insert_pipeline()

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp allow_transformations(tenant, attrs \\ %{}),
    do: update_settings(tenant, Map.merge(%{body_transformations_enabled: true}, attrs))

  defp body_op(action, attrs), do: Map.merge(%{"type" => "body", "action" => action}, attrs)

  defp post(tenant, authority, path, body, extra_headers \\ []) do
    conn = connect(tenant.id)
    conn = send_request(conn, 1, post_headers(authority, path) ++ extra_headers, body)
    {_conn, status, resp_body, _} = read_response(conn, 1)
    {status, resp_body}
  end

  defp upstream_hit do
    assert_receive {:upstream_hit, hit}, 2_000
    hit
  end

  defp header(hit, name), do: Enum.find_value(hit.headers, fn {k, v} -> if k == name, do: v end)

  # A request whose body steps all stream (`Runner.plan_body/4`) is not
  # held: the upstream stream opens at once without a length and the body
  # passes through the steps as the client sends it.
  # 6 MiB through the codec takes well under a second here, but more than
  # the client's default 5 s frame wait on a loaded CI runner.
  @large_body_recv_timeout_ms 30_000

  describe "a request whose steps all stream" do
    test "reaches the upstream without a length, with the steps' values", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("prepend", %{"value" => "<"}),
        body_op("append", %{"value" => ">"})
      ])

      allow_transformations(ctx.tenant)

      assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", "hello")

      hit = upstream_hit()
      assert hit.body == "<hello>"
      assert header(hit, "content-length") == nil
    end

    # A refusing hold forces a hold only when its limit is finite: no body
    # is over an unlimited one, so there is nothing to refuse (D-10).
    test "a pipeline with no limit (0) that refuses still streams", ctx do
      create_pipeline(
        ctx.tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"})],
        %{body_max_bytes: 0, over_limit: "refuse"}
      )

      allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})
      body = String.duplicate("x", 32)

      assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", body)

      hit = upstream_hit()
      assert hit.body == body <> "!"
      assert header(hit, "content-length") == nil
    end

    # The upstream already has part of it, but no response head went out:
    # the upstream side is cancelled and the client answered 400, as the H1
    # door answers it.
    test "a client array that breaks off partway is answered 400", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [], %{
        steps: [
          %{
            "plugin" => "map",
            "settings" => %{
              "direction" => "request",
              "each" => "",
              "fields" => [%{"to" => "id", "from" => "Id"}]
            }
          }
        ]
      })

      allow_transformations(ctx.tenant)
      conn = connect(ctx.tenant.id)

      conn =
        send_request(conn, 1, post_headers(ctx.authority, "/orders"), ~s([{"Id":1},{"Id" 2}]))

      {_conn, status, body, _headers} = read_response(conn, 1)
      assert status == "400"
      assert body =~ "a pipeline step could not read the request body"
    end

    # What the execution and the exchange record for it:
    # `H2StreamedBodyFailureRecordingTest`.
    test "a record script error mid-body resets the stream", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [], %{
        steps: [
          %{
            "plugin" => "script",
            "settings" => %{
              "direction" => "request",
              "language" => "lua",
              "source" =>
                ~s|function each(r) if r.Id == 2 then error("record 2") end return r end|
            }
          }
        ]
      })

      allow_transformations(ctx.tenant)
      conn = connect(ctx.tenant.id)

      conn =
        send_request(
          conn,
          1,
          post_headers(ctx.authority, "/orders"),
          ~s([{"Id":1},{"Id":2},{"Id":3}])
        )

      assert reset?(conn, 1)
    end

    defp reset?(conn, sid) do
      case recv_content_frame(conn) do
        {{:rst_stream, ^sid, _code}, _conn} -> true
        {{:headers, ^sid, _, _, _} = head, conn} -> flunk_answered(conn, sid, head)
        {_frame, conn} -> reset?(conn, sid)
      end
    end

    # Says which answer came in place of the reset.
    defp flunk_answered(conn, sid, head) do
      {_conn, status, body, _headers} =
        read_response(%{conn | pending: [head | conn.pending]}, sid)

      flunk("expected stream #{sid} to be reset, it was answered #{status}: #{inspect(body)}")
    end

    test "a body larger than the stream window streams whole", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => "!"})
      ])

      allow_transformations(ctx.tenant)
      body = String.duplicate("x", 6 * 1024 * 1024)

      conn = connect(ctx.tenant.id, recv_timeout_ms: @large_body_recv_timeout_ms)
      conn = send_request_streamed(conn, 1, post_headers(ctx.authority, "/orders"), body)
      assert {_conn, "200", "upstream", _} = read_response(conn, 1)

      hit = upstream_hit()
      assert byte_size(hit.body) == byte_size(body) + 1
      assert String.ends_with?(hit.body, "x!")
    end

    # What a replace drops never reaches the upstream: its stream credit is
    # returned to the client at once, or the upload would stall.
    test "a replace over a body larger than the stream window does not stall", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("replace", %{"value" => "short"})
      ])

      allow_transformations(ctx.tenant)
      body = String.duplicate("z", 6 * 1024 * 1024)

      conn = connect(ctx.tenant.id, recv_timeout_ms: @large_body_recv_timeout_ms)
      conn = send_request_streamed(conn, 1, post_headers(ctx.authority, "/orders"), body)
      assert {_conn, "200", "upstream", _} = read_response(conn, 1)
      assert upstream_hit().body == "short"
    end
  end

  test "body transformations off, with Bypass: the body goes through untouched", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{over_limit: "bypass"}
    )

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", "hello")
    assert upstream_hit().body == "hello"
  end

  test "body transformations off, with Refuse: the request fails closed 502", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"})
    ])

    assert {"502", ~s({"error":{"code":") <> _} =
             post(ctx.tenant, ctx.authority, "/orders", "hello")

    refute_receive {:upstream_hit, _}, 100
  end

  # The step fails (`body_unavailable`) but under `continue` sets no stop:
  # the stream opens and the body goes as it came, as over HTTP/1.1.
  test "body transformations off, with Refuse under continue: the body goes through untouched",
       ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [], %{
      before: [
        %{
          "plugin" => "transform",
          "on_error" => "continue",
          "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
        }
      ]
    })

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", "hello")
    assert upstream_hit().body == "hello"
  end

  test "a text transformation reaches the upstream with its new length", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => " world"}),
      @holds
    ])

    allow_transformations(ctx.tenant)

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", "hello")

    hit = upstream_hit()
    assert hit.body == "hello world"
    assert header(hit, "content-length") == "11"
  end

  test "a compressed body is decoded, rewritten and compressed again", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("json_set", %{"field" => "kind", "value" => ~s("new")})
    ])

    allow_transformations(ctx.tenant)
    gzipped = :zlib.gzip(~s({"kind":"old"}))

    assert {"200", "upstream"} =
             post(ctx.tenant, ctx.authority, "/orders", gzipped, [{"content-encoding", "gzip"}])

    hit = upstream_hit()
    assert header(hit, "content-encoding") == "gzip"
    assert :zlib.gunzip(hit.body) == ~s({"kind":"new"})
  end

  test "with Bypass, a body over the cap goes through untouched", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"}), @holds],
      %{over_limit: "bypass"}
    )

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})
    body = String.duplicate("x", 32)

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", body)
    assert upstream_hit().body == body
  end

  test "with Refuse, a body over the tenant's cap is answered 413", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"}),
      @holds
    ])

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})

    assert {"413", ~s({"error":{"code":") <> _} =
             post(ctx.tenant, ctx.authority, "/orders", String.duplicate("x", 32))
  end

  test "a body over the tenant's cap but under a pipeline's limit is rewritten", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{body_max_bytes: 64, over_limit: "bypass"}
    )

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})
    body = String.duplicate("x", 32)

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", body)
    assert upstream_hit().body == body <> "!"
  end

  # The reason recorded is checked in `H2BodyTransformRecordingTest`, which
  # reaches the recorder's sandbox.
  test "with bypass, a body over the pipeline's limit goes through", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"}), @holds],
      %{body_max_bytes: 16, over_limit: "bypass"}
    )

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})
    body = String.duplicate("x", 32)

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", body)
    assert upstream_hit().body == body
  end

  test "a body over a refusing pipeline's limit is answered 413 before it is held", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{body_max_bytes: 16}
    )

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})
    body = String.duplicate("x", 32)

    assert {"413", ~s({"error":{"code":") <> _} =
             post(ctx.tenant, ctx.authority, "/orders", body)

    refute_receive {:upstream_hit, _}, 100
  end

  test "a body without a length that crosses a refusing limit is answered 413", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{body_max_bytes: 16}
    )

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})

    conn = connect(ctx.tenant.id)

    conn =
      send_request_streamed(
        conn,
        1,
        post_headers(ctx.authority, "/orders"),
        String.duplicate("x", 32),
        content_length: false,
        frame_size: 8
      )

    assert {_conn, "413", ~s({"error":{"code":") <> _, _} = read_response(conn, 1)
    refute_receive {:upstream_hit, _}, 100
  end

  # A held body larger than the codec's 4 MiB stream window: the codec
  # credits what it holds on receipt, so the upload never waits on a window
  # it cannot get back (`send_request_streamed/5` blocks when it would).
  test "a body larger than the stream window is held and rewritten", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{body_max_bytes: 8 * 1024 * 1024}
    )

    allow_transformations(ctx.tenant)
    body = String.duplicate("x", 6 * 1024 * 1024)

    conn = connect(ctx.tenant.id)
    conn = send_request_streamed(conn, 1, post_headers(ctx.authority, "/orders"), body)

    assert {_conn, "200", "upstream", _} = read_response(conn, 1)

    hit = upstream_hit()
    assert byte_size(hit.body) == byte_size(body) + 1
    assert String.ends_with?(hit.body, "x!")
  end

  test "On error answers a refused body", ctx do
    on_error = [
      %{
        "plugin" => "respond",
        "settings" => %{"status" => "${error.status}", "body" => "${error.type}"}
      }
    ]

    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{body_max_bytes: 16, on_error: on_error}
    )

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})

    assert {"413", "body_too_large"} =
             post(ctx.tenant, ctx.authority, "/orders", String.duplicate("x", 32))
  end

  test "a request without a body is sent as it is", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("replace", %{"value" => "x"})
    ])

    allow_transformations(ctx.tenant)

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/orders"))
    assert {_conn, "200", "upstream", _} = read_response(conn, 1)
    assert upstream_hit().body == ""
  end

  # F29: a stream that ends on its HEADERS with `content-length: 0` has a
  # body, an empty one, so the steps run on it, as on an empty DATA frame.
  test "an empty body declared on the HEADERS is one the steps run on", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"}),
      @holds
    ])

    allow_transformations(ctx.tenant)

    conn = connect(ctx.tenant.id)
    headers = post_headers(ctx.authority, "/orders") ++ [{"content-length", "0"}]
    conn = send_request(conn, 1, headers)
    assert {_conn, "200", "upstream", _} = read_response(conn, 1)

    hit = upstream_hit()
    assert hit.body == "!"
    assert header(hit, "content-length") == "1"
  end

  test "a malformed content-length on the HEADERS resets the stream", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"}),
      @holds
    ])

    allow_transformations(ctx.tenant)

    conn = connect(ctx.tenant.id)
    headers = post_headers(ctx.authority, "/orders") ++ [{"content-length", "zero"}]
    conn = send_request(conn, 1, headers)

    # A malformed request (RFC 9113 §8.1.1): reset with PROTOCOL_ERROR,
    # never held and never sent on.
    assert reset?(conn, 1)
    refute_receive {:upstream_hit, _}, 200
  end

  test "a body read to match a pipeline's body condition is rewritten too", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders"), body_condition("needle")], [
      body_op("replace", %{"value" => "replaced"})
    ])

    allow_transformations(ctx.tenant, %{body_matching_enabled: true, body_match_max_bytes: 1_024})

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", "a needle")
    assert upstream_hit().body == "replaced"

    assert {"200", "upstream"} = post(ctx.tenant, ctx.authority, "/orders", "hay")
    assert upstream_hit().body == "hay"
  end
end
