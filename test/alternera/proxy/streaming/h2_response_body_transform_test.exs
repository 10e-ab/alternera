defmodule Alternera.Proxy.Streaming.H2ResponseBodyTransformTest do
  @moduledoc """
  Response body transformations of pipelines on the H2 codec: with the
  tenant's `body_transformations_enabled` on, the upstream response a pipeline
  with a response `body` transformation fired for is held, rewritten
  (`BodyRewrite`) and sent with its new length.

  Async, with `@moduletag :use_traffic_repo`: `H2TestClient` starts the codec
  with the test's `$callers` and its settings-cache entries.
  """

  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.H2TestClient
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers, only: [create_tenant: 1]

  alias Alternera.Pipelines
  alias Alternera.Proxy.Streaming.H2HpackCodecPair
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestMatcher

  # Answers with the body, headers and status the test put in the request's
  # `x-answer` header (as a term), so each test chooses the upstream response.
  defmodule AnswerPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      [encoded] = Plug.Conn.get_req_header(conn, "x-answer")
      {status, headers, body} = encoded |> Base.decode64!() |> :erlang.binary_to_term()
      body = generated(body)

      {chunk_size, headers} =
        case List.keytake(headers, "x-stream-in-chunks", 0) do
          nil -> {nil, headers}
          {{_name, size}, rest} -> {String.to_integer(size), rest}
        end

      conn =
        Enum.reduce(headers, conn, fn {k, v}, conn -> Plug.Conn.put_resp_header(conn, k, v) end)

      if chunk_size do
        # No content-length: the body arrives in chunks of `chunk_size`.
        conn = Plug.Conn.send_chunked(conn, status)
        send_in_chunks(conn, body, chunk_size)
      else
        Plug.Conn.send_resp(conn, status, body)
      end
    end

    # A large body is asked for as `{:repeat, text, times}`: it is built
    # here rather than carried in the request header.
    defp generated({:repeat, text, times}), do: String.duplicate(text, times)

    defp generated({:array, element, times}),
      do: "[" <> Enum.map_join(1..times, ",", fn _ -> element end) <> "]"

    defp generated(body), do: body

    defp send_in_chunks(conn, <<>>, _size), do: conn

    defp send_in_chunks(conn, body, size) do
      take = min(size, byte_size(body))
      <<part::binary-size(^take), rest::binary>> = body
      {:ok, conn} = Plug.Conn.chunk(conn, part)
      send_in_chunks(conn, rest, size)
    end
  end

  @buffered_event [:alternera, :streaming, :body_inspection, :buffered]
  @skipped_event [:alternera, :streaming, :body_inspection, :skipped]

  setup do
    tenant = create_tenant(%{body_transformations_enabled: false})
    test_pid = self()
    tenant_id = tenant.id
    handler_id = {:h2_response_body_transform, System.unique_integer()}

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

    port = start_bandit({AnswerPlug, []})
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

  defp create_pipeline(tenant, conditions, transformations, extra \\ %{}) do
    %{
      tenant_id: tenant.id,
      name: "rewrite #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: conditions,
      response_transformations: transformations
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

  defp fetch(ctx, status, headers, body) do
    answer = {status, headers, body} |> :erlang.term_to_binary() |> Base.encode64()
    conn = connect(ctx.tenant.id)

    conn =
      send_request(conn, 1, get_headers(ctx.authority, "/orders") ++ [{"x-answer", answer}])

    {_conn, status, resp_body, resp_headers} = read_response(conn, 1)
    {status, resp_headers, resp_body}
  end

  # A large answer sent in chunks, the client's windows opened wide.
  defp big_fetch(ctx, body) do
    answer = {200, [{"x-stream-in-chunks", "65536"}], body}
    encoded = answer |> :erlang.term_to_binary() |> Base.encode64()
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/orders") ++ [{"x-answer", encoded}])
    conn = open_receive_windows(conn, 1, 16 * 1024 * 1024)
    {_conn, "200", resp_body, _headers} = read_response(conn, 1)
    resp_body
  end

  defp header(headers, name),
    do: Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)

  # A response whose body steps all stream (`Runner.plan_body/4`) is not
  # held: its HEADERS go out without a length and the body passes through
  # the steps as it arrives.
  describe "a response whose steps all stream" do
    test "goes out without a length, with the steps' values", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("prepend", %{"value" => "<"}),
        body_op("append", %{"value" => ">"})
      ])

      allow_transformations(ctx.tenant)

      {"200", headers, body} =
        fetch(ctx, 200, [{"x-stream-in-chunks", "3"}], "first-last")

      assert body == "<first-last>"
      assert header(headers, "content-length") == nil
    end

    test "is not held: over the tenant's cap it is still changed", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => "!"})
      ])

      allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})
      big = String.duplicate("x", 64)

      assert {"200", _headers, body} = fetch(ctx, 200, [], big)
      assert body == big <> "!"
    end

    test "a body larger than the stream window streams whole", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => "!"})
      ])

      allow_transformations(ctx.tenant)
      body = big_fetch(ctx, {:repeat, "y", 200_000})
      assert byte_size(body) == 200_001
      assert String.ends_with?(body, "y!")
    end

    # Every byte a replace drops is credited to the upstream at once: the
    # client never receives them, so they would never be.
    test "a replace over a body larger than the stream window does not stall", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("replace", %{"value" => "short"})
      ])

      allow_transformations(ctx.tenant)
      assert big_fetch(ctx, {:repeat, "z", 6 * 1024 * 1024}) == "short"
    end

    defp map_root(ctx) do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [], %{
        steps: [
          %{
            "plugin" => "map",
            "settings" => %{
              "direction" => "response",
              "each" => "",
              "fields" => [%{"to" => "id", "from" => "Id"}]
            }
          }
        ]
      })

      allow_transformations(ctx.tenant)
    end

    test "a Map over the root array maps each element", ctx do
      map_root(ctx)

      {"200", headers, body} =
        fetch(ctx, 200, [{"x-stream-in-chunks", "5"}], ~s([{"Id":1,"x":0},{"Id":2}]))

      assert body == ~s([{"id":1},{"id":2}])
      assert header(headers, "content-length") == nil
    end

    # Elements may already be out: the stream is reset, never ended as if
    # the body were complete.
    test "an upstream array that breaks off partway resets the stream", ctx do
      map_root(ctx)
      answer = {200, [{"x-stream-in-chunks", "4"}], ~s([{"Id":1},{"Id" 2}])}
      encoded = answer |> :erlang.term_to_binary() |> Base.encode64()
      conn = connect(ctx.tenant.id)

      conn =
        send_request(conn, 1, get_headers(ctx.authority, "/orders") ++ [{"x-answer", encoded}])

      assert until_end(conn, 1) == :reset
    end

    # What the execution and the exchange record for it:
    # `H2StreamedBodyFailureRecordingTest`.
    test "a record script error mid-body resets the stream", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [], %{
        steps: [
          %{
            "plugin" => "script",
            "settings" => %{
              "direction" => "response",
              "language" => "lua",
              "source" =>
                ~s|function each(r) if r.Id == 2 then error("record 2") end return r end|
            }
          }
        ]
      })

      allow_transformations(ctx.tenant)
      answer = {200, [{"x-stream-in-chunks", "4"}], ~s([{"Id":1},{"Id":2},{"Id":3}])}
      encoded = answer |> :erlang.term_to_binary() |> Base.encode64()
      conn = connect(ctx.tenant.id)

      conn =
        send_request(conn, 1, get_headers(ctx.authority, "/orders") ++ [{"x-answer", encoded}])

      assert until_end(conn, 1) == :reset
    end

    defp until_end(conn, sid) do
      case recv_content_frame(conn) do
        {{:rst_stream, ^sid, _code}, _conn} -> :reset
        {{:data, ^sid, true, _payload, _}, _conn} -> :ended
        {{:headers, ^sid, true, _, _}, _conn} -> :ended
        {_frame, conn} -> until_end(conn, sid)
      end
    end

    test "a record script maps each record", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [], %{
        steps: [
          %{
            "plugin" => "script",
            "settings" => %{
              "direction" => "response",
              "language" => "lua",
              "source" => "function each(r) return obj(\"id\", r.Id) end"
            }
          }
        ]
      })

      allow_transformations(ctx.tenant)

      {"200", headers, body} =
        fetch(ctx, 200, [{"x-stream-in-chunks", "4"}], ~s([{"Id":1,"x":0},{"Id":2}]))

      assert body == ~s([{"id":1},{"id":2}])
      assert header(headers, "content-length") == nil
    end

    # The upstream is credited for the input a record script took, not for
    # the bytes it wrote, and only that input counts against the client's
    # send queue: a body the script makes ten times larger arrives whole to a
    # client that opens its window a frame at a time, under a queue cap far
    # below the output's size.
    test "a record script that grows the body stays under the send queue's cap", ctx do
      tenant_id = ctx.tenant.id
      test_pid = self()
      handler = {:streamed_growth, System.unique_integer()}

      # Another test's event is ignored: a handler that raises is detached.
      :telemetry.attach(
        handler,
        [:alternera, :streaming, :send_queue, :overflow],
        fn _event, measurements, metadata, _ ->
          if metadata.tenant_id == tenant_id, do: send(test_pid, {:overflow, measurements})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      create_pipeline(ctx.tenant, [path_condition("/orders")], [], %{
        steps: [
          %{
            "plugin" => "script",
            "settings" => %{
              "direction" => "response",
              "language" => "lua",
              "source" => """
              local pad = string.rep("y", 60)
              function each(r) return obj("a", r.a, "pad", pad) end
              """
            }
          }
        ]
      })

      allow_transformations(ctx.tenant)
      records = 40_000
      answer = {200, [{"x-stream-in-chunks", "16384"}], {:array, ~s({"a":1}), records}}
      encoded = answer |> :erlang.term_to_binary() |> Base.encode64()

      conn = connect(ctx.tenant.id, max_pending_send_per_stream: 1_048_576)

      conn =
        send_request(conn, 1, get_headers(ctx.authority, "/orders") ++ [{"x-answer", encoded}])

      {"200", body} = read_crediting(conn, 1)
      element = ~s({"a":1,"pad":"#{String.duplicate("y", 60)}"})
      assert byte_size(body) > 3_000_000
      assert body == "[" <> Enum.map_join(1..records, ",", fn _ -> element end) <> "]"
      refute_received {:overflow, _}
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
      big = String.duplicate("x", 64)

      assert {"200", headers, body} = fetch(ctx, 200, [], big)
      assert body == big <> "!"
      assert header(headers, "content-length") == nil
    end

    test "a step that does not stream holds the whole side", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("json_remove", %{"field" => "secret"}),
        body_op("append", %{"value" => "!"})
      ])

      allow_transformations(ctx.tenant)

      {"200", headers, body} = fetch(ctx, 200, [], ~s({"keep":1,"secret":"s"}))
      assert body == ~s({"keep":1}!)
      assert header(headers, "content-length") == Integer.to_string(byte_size(body))
    end
  end

  test "body transformations off, with Bypass: the response goes through untouched", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{over_limit: "bypass"}
    )

    assert {"200", _headers, "hello"} = fetch(ctx, 200, [], "hello")
  end

  test "body transformations off, with Refuse: the response fails closed 502", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"})
    ])

    assert {"502", _headers, ~s({"error":{"code":") <> _} = fetch(ctx, 200, [], "hello")
  end

  test "a JSON transformation is sent with its new length", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("json_remove", %{"field" => "secret"})
    ])

    allow_transformations(ctx.tenant)

    {"200", headers, body} = fetch(ctx, 200, [], ~s({"keep":1,"secret":"s"}))
    assert body == ~s({"keep":1})

    # The upstream declared a length; the client is told the new one.
    assert header(headers, "content-length") == Integer.to_string(byte_size(body))
  end

  test "a compressed response is decoded, rewritten and compressed again", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"})
    ])

    allow_transformations(ctx.tenant)

    {"200", headers, body} =
      fetch(ctx, 200, [{"content-encoding", "gzip"}], :zlib.gzip("hello"))

    assert header(headers, "content-encoding") == "gzip"
    assert :zlib.gunzip(body) == "hello!"
  end

  test "with Bypass, a body over the cap goes through untouched", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"}), @holds],
      %{over_limit: "bypass"}
    )

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})
    big = String.duplicate("x", 64)

    assert {"200", _headers, ^big} = fetch(ctx, 200, [], big)
  end

  test "with Refuse, a body over the tenant's cap fails closed 502", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"}),
      @holds
    ])

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})

    assert {"502", _headers, ~s({"error":{"code":") <> _} =
             fetch(ctx, 200, [], String.duplicate("x", 64))
  end

  test "a body over the tenant's cap but under a pipeline's limit is rewritten", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{body_max_bytes: 128, over_limit: "bypass"}
    )

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})
    big = String.duplicate("x", 64)
    expected = big <> "!"

    assert {"200", _headers, ^expected} = fetch(ctx, 200, [], big)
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
    big = String.duplicate("x", 64)

    assert {"200", _headers, ^big} = fetch(ctx, 200, [], big)
  end

  test "a response over a refusing pipeline's limit is answered 502", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{body_max_bytes: 16}
    )

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})

    assert {"502", _headers, ~s({"error":{"code":") <> _} =
             fetch(ctx, 200, [], String.duplicate("x", 64))
  end

  test "a response without a length that crosses a refusing limit is answered 502", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{body_max_bytes: 16}
    )

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})

    assert {"502", _headers, ~s({"error":{"code":") <> _} =
             fetch(ctx, 200, [{"x-stream-in-chunks", "16"}], String.duplicate("x", 64))
  end

  # A buffered response larger than the upstream holder's 4 MiB stream
  # window: the codec acks what it buffers (`accumulate_spy_buffer/5`), so
  # the upstream keeps sending until the whole body is held.
  test "a response larger than the stream window is buffered and rewritten", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{body_max_bytes: 8 * 1024 * 1024}
    )

    allow_transformations(ctx.tenant)
    size = 6 * 1024 * 1024
    answer = {200, [{"x-stream-in-chunks", "65536"}], {:repeat, "x", size}}
    encoded = answer |> :erlang.term_to_binary() |> Base.encode64()

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/orders") ++ [{"x-answer", encoded}])
    conn = open_receive_windows(conn, 1, 16 * 1024 * 1024)

    {_conn, "200", body, _headers} = read_response(conn, 1)
    assert byte_size(body) == size + 1
    assert String.ends_with?(body, "x!")
  end

  test "On error answers a refused response", ctx do
    on_error = [
      %{"plugin" => "respond", "settings" => %{"status" => 507, "body" => "${error.type}"}}
    ]

    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{body_max_bytes: 16, on_error: on_error}
    )

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})

    assert {"507", _headers, "body_too_large"} = fetch(ctx, 200, [], String.duplicate("x", 64))
  end

  test "with Bypass, a 206 is not rewritten", ctx do
    create_pipeline(
      ctx.tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{over_limit: "bypass"}
    )

    allow_transformations(ctx.tenant)

    assert {"206", _headers, "part"} =
             fetch(ctx, 206, [{"content-range", "bytes 0-3/10"}], "part")
  end

  test "with Refuse, a 206 fails the body step body_unavailable, 502", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"})
    ])

    allow_transformations(ctx.tenant)

    assert {"502", _headers, ~s({"error":{"code":") <> _} =
             fetch(ctx, 206, [{"content-range", "bytes 0-3/10"}], "part")
  end

  # A spy on GET /orders with these response assertions.
  defp create_spy(tenant, assertions) do
    {:ok, spy} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "spy #{System.unique_integer([:positive])}",
        type: :spy,
        enabled: true,
        priority: 100,
        status_code: 200,
        conditions: %{
          "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
          "2" => Map.put(path_condition("/orders"), "enabled", true)
        },
        assertions: %{"combinator" => "and", "groups" => [], "assertions" => assertions}
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    spy
  end

  defp body_contains(value),
    do: %{
      "id" => "body-#{System.unique_integer([:positive])}",
      "type" => "response_body",
      "operator" => "contains",
      "value" => value,
      "enabled" => true
    }

  defp header_equals(name, value),
    do: %{
      "id" => "header-#{System.unique_integer([:positive])}",
      "type" => "response_header",
      "header_name" => name,
      "operator" => "equals",
      "value" => value,
      "enabled" => true
    }

  describe "a spy behind a pipeline's response steps" do
    # The pipelines' response steps run before the spy: it evaluates the
    # response the client receives, the rewritten body with its new length
    # and the rewritten headers.
    test "evaluates the transformed body and headers", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        %{"type" => "headers", "set" => %{"x-rewritten" => "yes"}},
        body_op("json_set", %{"field" => "b", "value" => "2"})
      ])

      allow_transformations(ctx.tenant)

      create_spy(ctx.tenant, [
        body_contains(~s("b":2)),
        header_equals("x-rewritten", "yes"),
        header_equals("content-length", "13")
      ])

      {"200", headers, body} = fetch(ctx, 200, [], ~s({"a":1}))
      assert body == ~s({"a":1,"b":2})
      assert header(headers, "content-length") == "13"
      assert header(headers, "alternera-test-result") == "success"
    end

    test "with the rewrite skipped, evaluates the body as forwarded", ctx do
      create_pipeline(
        ctx.tenant,
        [path_condition("/orders")],
        [body_op("json_set", %{"field" => "b", "value" => "2"})],
        %{over_limit: "bypass"}
      )

      # body_transformations_enabled stays off: the body is not rewritten.
      create_spy(ctx.tenant, [body_contains(~s({"a":1})), header_equals("content-length", "7")])

      {"200", headers, body} = fetch(ctx, 200, [], ~s({"a":1}))
      assert body == ~s({"a":1})
      assert header(headers, "alternera-test-result") == "success"
    end
  end

  # A head without END_STREAM, then an empty DATA frame that ends the stream.
  defp head_then_empty_data(headers),
    do: fn _request -> [{:headers, headers, false}, {:data, <<>>, true}] end

  defp raw_fetch(ctx, authority, method \\ "GET") do
    request = [
      {":method", method},
      {":scheme", "http"},
      {":authority", authority},
      {":path", "/orders"}
    ]

    conn = send_request(connect(ctx.tenant.id), 1, request)
    {_conn, status, body, headers} = read_response(conn, 1)
    {status, headers, body}
  end

  describe "an upstream body that is empty but not on the head" do
    # The upstream sends its head, then an empty DATA frame with
    # END_STREAM: the rewritten body is sent, with the length its head
    # already declares.
    test "a rewrite of the empty body reaches the client", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => "X"}),
        @holds
      ])

      allow_transformations(ctx.tenant)

      authority =
        start_raw_upstream(head_then_empty_data([{":status", "200"}, {"content-length", "0"}]))

      assert {"200", headers, "X"} = raw_fetch(ctx, authority)
      assert header(headers, "content-length") == "1"
    end

    test "a spy evaluates the rewritten body the client gets", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => "X"}),
        @holds
      ])

      allow_transformations(ctx.tenant)
      create_spy(ctx.tenant, [body_contains("X"), header_equals("content-length", "1")])

      authority =
        start_raw_upstream(head_then_empty_data([{":status", "200"}, {"content-length", "0"}]))

      assert {"200", headers, "X"} = raw_fetch(ctx, authority)
      assert header(headers, "alternera-test-result") == "success"
    end

    # Head, then the trailers with END_STREAM and no DATA at all: the
    # rewritten body goes out before the trailers.
    test "with trailers and no DATA, the rewritten body precedes the trailers", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => "X"}),
        @holds
      ])

      allow_transformations(ctx.tenant)

      authority =
        start_raw_upstream(fn _request ->
          [
            {:headers, [{":status", "200"}, {"content-length", "0"}], false},
            {:headers, [{"x-trailer", "t"}], true}
          ]
        end)

      request = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", authority},
        {":path", "/orders"}
      ]

      conn = send_request(connect(ctx.tenant.id), 1, request)

      {{:headers, 1, false, true, block}, conn} = recv_content_frame(conn)
      {:ok, head, hpack} = H2HpackCodecPair.decode(conn.hpack, block)
      conn = %{conn | hpack: hpack}
      assert header(head, "content-length") == "1"

      {{:data, 1, false, "X", _}, conn} = recv_content_frame(conn)

      {{:headers, 1, true, true, block}, conn} = recv_content_frame(conn)
      {:ok, trailers, _hpack} = H2HpackCodecPair.decode(conn.hpack, block)
      assert header(trailers, "x-trailer") == "t"
    end

    # A HEAD response carries no body, whatever the upstream's framing: the
    # rewrite is skipped and the head goes out as the upstream sent it.
    test "a HEAD response is not given a body", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => "X"})
      ])

      allow_transformations(ctx.tenant)

      authority =
        start_raw_upstream(head_then_empty_data([{":status", "200"}, {"content-length", "5"}]))

      assert {"200", headers, ""} = raw_fetch(ctx, authority, "HEAD")
      assert header(headers, "content-length") == "5"
    end

    test "a 204 is not given a body", ctx do
      create_pipeline(ctx.tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => "X"})
      ])

      allow_transformations(ctx.tenant)
      authority = start_raw_upstream(head_then_empty_data([{":status", "204"}]))

      assert {"204", headers, ""} = raw_fetch(ctx, authority)
      assert header(headers, "content-length") == nil
    end
  end

  # Reads the response on `sid`, crediting each DATA frame back as it
  # arrives (the client's window never grows past its 65,535 default).
  defp read_crediting(conn, sid) do
    {{:headers, ^sid, end_stream?, true, block}, conn} = recv_content_frame(conn)
    {:ok, decoded, hpack} = H2HpackCodecPair.decode(conn.hpack, block)
    status = Enum.find_value(decoded, fn {k, v} -> if k == ":status", do: v end)
    conn = %{conn | hpack: hpack}
    if end_stream?, do: {status, ""}, else: {status, credit_loop(conn, sid, [])}
  end

  defp credit_loop(conn, sid, acc) do
    case recv_content_frame(conn) do
      {{:data, ^sid, end_stream?, payload, _}, conn} ->
        conn =
          if byte_size(payload) > 0,
            do: open_receive_windows(conn, sid, byte_size(payload)),
            else: conn

        acc = [acc | payload]
        if end_stream?, do: IO.iodata_to_binary(acc), else: credit_loop(conn, sid, acc)

      {{:rst_stream, ^sid, code}, _conn} ->
        flunk("stream reset (#{code}) after #{IO.iodata_length(acc)} bytes")

      {_other, conn} ->
        credit_loop(conn, sid, acc)
    end
  end
end
