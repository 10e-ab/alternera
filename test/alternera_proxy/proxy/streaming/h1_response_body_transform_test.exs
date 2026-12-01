defmodule AlterneraProxy.Proxy.Streaming.H1ResponseBodyTransformTest do
  # Response body transformations of pipelines on the H1 codec: with the
  # tenant's `body_transformations_enabled` on, the upstream response a pipeline
  # with a response `body` transformation fired for is held, rewritten
  # (`BodyRewrite`) and sent with a Content-Length.
  #
  # async: false — the forwarder runs in a process of its own and reads the
  # tenant's settings from the global cache.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.BodySpoolHelpers

  import AlterneraProxy.PipelineExecutionHelpers,
    only: [await_body_outcome: 2, await_termination: 1]

  @moduletag :use_traffic_repo

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestMatcher

  @buffered_event [:alternera_proxy, :streaming, :body_inspection, :buffered]
  @skipped_event [:alternera_proxy, :streaming, :body_inspection, :skipped]

  setup do
    test_pid = self()
    handler_id = {:h1_response_body_transform, System.unique_integer()}

    :telemetry.attach_many(
      handler_id,
      [@buffered_event, @skipped_event],
      fn [_, _, _, kind], _measurements, metadata, _config ->
        send(test_pid, {kind, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    {:ok, tenant: create_tenant(%{body_transformations_enabled: false})}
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

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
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

  defp start_upstream(response) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          _ = :gen_tcp.recv(sock, 0, 2_000)
          :gen_tcp.send(sock, response)
          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    port
  end

  defp exchange(tenant, response) do
    upstream_port = start_upstream(response)

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok =
      :gen_tcp.send(
        client,
        "GET /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
      )

    response = recv_all(client)
    assert Task.await(task, 3_000) == :ok
    [head, body] = :binary.split(response, "\r\n\r\n")
    {head, body}
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp allow_transformations(tenant, attrs \\ %{}),
    do: update_settings(tenant, Map.merge(%{body_transformations_enabled: true}, attrs))

  defp body_op(action, attrs), do: Map.merge(%{"type" => "body", "action" => action}, attrs)

  # The instance's held-bytes budget set to `bytes` for this test. The
  # module is async: false, so no other test holds a body meanwhile.
  defp with_held_bytes_limit(bytes) do
    before = HeldBytesBudget.set_limit(bytes)
    on_exit(fn -> HeldBytesBudget.set_limit(before) end)
  end

  defp upstream_response(body, extra \\ "") do
    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" <>
      extra <> "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
  end

  defp declared_length(head) do
    [_, n] = Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head)
    String.to_integer(n)
  end

  defp await_recorded_exchange(tenant_id, attempts \\ 150) do
    result =
      AlterneraProxy.TrafficRepo.query(
        """
        SELECT request_text_body, response_text_body, rewritten_bodies
        FROM http_exchanges WHERE tenant_id = $1 ORDER BY requested_at DESC LIMIT 1
        """,
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[request_body, response_body, rewritten]]}} when not is_nil(rewritten) ->
        %{request: request_body, response: response_body, rewritten: rewritten}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_recorded_exchange(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange with rewritten bodies: #{inspect(other)}")
    end
  end

  # Pipeline executions are written from an unlinked Task through the
  # `:traffic_repo` app env, which the test config points at the sandboxed
  # `Repo` (`Pipelines.Engine.traffic_repo/0`).
  defp await_execution_steps(tenant_id, attempts \\ 150) do
    result =
      AlterneraProxy.Repo.query(
        "SELECT summary, success FROM pipeline_executions WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[%{"steps" => steps}, success]]}} ->
        {steps, success}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_execution_steps(tenant_id, attempts - 1)

      other ->
        flunk("no pipeline execution recorded: #{inspect(other)}")
    end
  end

  # The response head runs after the engine built the execution data, in
  # the forwarder's own process; its outcomes are folded into the execution
  # (`Pipelines.StepOutcomes`): an On send step the request phase never
  # visited is an entry of its own.
  test "a step's response-head outcome is recorded on the pipeline execution", %{tenant: tenant} do
    create_pipeline(tenant, [path_condition("/orders")], [
      %{"type" => "headers", "set" => %{"X-Rewritten" => "yes"}}
    ])

    {head, _body} = exchange(tenant, upstream_response(~s({"a":1})))
    assert head =~ ~r/\r\nx-rewritten: yes/i

    # The pivot the flow holds records an outcome of its own first in the
    # response head phase; the step below it is in the flow section.
    {[pivot, step], success} = await_execution_steps(tenant.id)
    assert %{"plugin" => "continue", "phase" => "response"} = pivot
    assert step["plugin"] == "rewrite"
    assert %{"outcome" => "applied", "phase" => "response", "section" => "flow"} = step
    assert success
  end

  defp create_request_pipeline(tenant, transformations) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "head #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      conditions: [path_condition("/orders")],
      request_transformations: transformations
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp await_exchange_head(tenant_id, attempts \\ 150) do
    result =
      AlterneraProxy.TrafficRepo.query(
        "SELECT request_headers, original_request FROM http_exchanges WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[headers, original]]}} ->
        {headers, original}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_exchange_head(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  # The exchange records its head as forwarded; a pipeline that changed it
  # leaves the head as the client sent it in `original_request`.
  test "a request a pipeline changed keeps its original head", %{tenant: tenant} do
    create_request_pipeline(tenant, [%{"type" => "headers", "set" => %{"X-Added" => "1"}}])

    exchange(tenant, upstream_response(~s({"a":1})))

    {headers, original} = await_exchange_head(tenant.id)

    assert Enum.any?(headers, fn {name, value} ->
             String.downcase(name) == "x-added" and value == "1"
           end)

    assert %{"method" => "GET", "url" => url, "headers" => original_headers} = original
    assert url =~ "/orders"
    refute Enum.any?(original_headers, fn {name, _} -> String.downcase(name) == "x-added" end)
  end

  defp await_response_heads(tenant_id, attempts \\ 150) do
    result =
      AlterneraProxy.TrafficRepo.query(
        "SELECT response_headers, original_response FROM http_exchanges WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[headers, original]]}} ->
        {headers, original}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_response_heads(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  # The exchange records the response headers as returned; a response step
  # that changed them leaves the upstream's in `original_response`.
  test "a response a step changed keeps the upstream's headers", %{tenant: tenant} do
    create_pipeline(tenant, [path_condition("/orders")], [
      %{"type" => "headers", "set" => %{"X-Env" => "staging"}, "remove" => ["X-Upstream"]}
    ])

    exchange(tenant, upstream_response(~s({"a":1}), "X-Upstream: yes\r\n"))

    {headers, original} = await_response_heads(tenant.id)
    names = headers |> Map.keys() |> Enum.map(&String.downcase/1)
    assert "x-env" in names
    refute "x-upstream" in names

    assert %{"headers" => original_headers} = original
    original_names = original_headers |> Map.keys() |> Enum.map(&String.downcase/1)
    assert "x-upstream" in original_names
    refute "x-env" in original_names
  end

  # `H1Connection` lowercases the parsed response header names; the
  # recording keeps the names as the upstream sent them.
  test "the recorded response headers keep the upstream's casing", %{tenant: tenant} do
    exchange(tenant, upstream_response(~s({"a":1}), "X-Custom-Header: yes\r\n"))

    {headers, nil} = await_response_heads(tenant.id)
    assert headers["X-Custom-Header"] == "yes"
    assert headers["Content-Type"] == "application/json"
    refute Map.has_key?(headers, "x-custom-header")
    refute Map.has_key?(headers, "content-type")
  end

  # The recorder folds a repeated name on the lower-case form the parse
  # gave it, under the first spelling the upstream used; Set-Cookie stays a
  # list (RFC 6265 §3).
  test "the recorded response folds a name the upstream repeated in two spellings", %{
    tenant: tenant
  } do
    extra = "X-Dup: a\r\nx-DUP: b\r\nSet-Cookie: c=1\r\nset-cookie: d=2\r\n"
    exchange(tenant, upstream_response(~s({"a":1}), extra))

    {headers, nil} = await_response_heads(tenant.id)
    assert headers["X-Dup"] == "a, b"
    assert headers["Set-Cookie"] == ["c=1", "d=2"]
    refute Map.has_key?(headers, "x-DUP")
    refute Map.has_key?(headers, "set-cookie")
  end

  test "a response a step changed records both heads in the upstream's casing", %{
    tenant: tenant
  } do
    create_pipeline(tenant, [path_condition("/orders")], [
      %{"type" => "headers", "set" => %{"X-Env" => "staging"}}
    ])

    {head, _body} =
      exchange(tenant, upstream_response(~s({"a":1}), "X-Custom-Header: yes\r\n"))

    {headers, %{"headers" => original}} = await_response_heads(tenant.id)

    for recorded <- [headers, original] do
      assert recorded["X-Custom-Header"] == "yes"
      assert recorded["Content-Type"] == "application/json"
      refute Map.has_key?(recorded, "x-custom-header")
    end

    # A header the step added goes out, and is recorded, as the step
    # spelled it.
    assert head =~ "\r\nX-Env: staging"
    assert headers["X-Env"] == "staging"
    refute Map.has_key?(headers, "x-env")
  end

  test "a response no step changed has no original headers", %{tenant: tenant} do
    exchange(tenant, upstream_response(~s({"a":1})))
    assert {_headers, nil} = await_response_heads(tenant.id)
  end

  test "a request no pipeline changed has no original head", %{tenant: tenant} do
    exchange(tenant, upstream_response(~s({"a":1})))
    assert {_headers, nil} = await_exchange_head(tenant.id)
  end

  test "body transformations off, with Bypass: the response streams untouched", %{
    tenant: tenant
  } do
    create_pipeline(
      tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{
        over_limit: "bypass"
      }
    )

    assert {_head, ~s({"a":1})} = exchange(tenant, upstream_response(~s({"a":1})))
  end

  test "body transformations off, with Refuse: the body step fails body_unavailable, 502", %{
    tenant: tenant
  } do
    create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])

    {head, body} = exchange(tenant, upstream_response(~s({"a":1})))
    assert head =~ ~r/^HTTP\/1.1 502/
    assert ~s({"error":{"code":") <> _ = body

    assert {%{"status" => "failed"}, summary, false} = await_body_outcome(tenant.id, :response)

    assert Enum.any?(
             summary["steps"],
             &match?(%{"phase" => "response_body", "error_type" => "body_unavailable"}, &1)
           )
  end

  test "a JSON transformation is sent with a new Content-Length", %{tenant: tenant} do
    create_pipeline(tenant, [path_condition("/orders")], [
      body_op("json_set", %{"field" => "b", "value" => "2"})
    ])

    tenant = allow_transformations(tenant)

    {head, body} = exchange(tenant, upstream_response(~s({"a":1})))
    assert body == ~s({"a":1,"b":2})
    assert declared_length(head) == byte_size(body)
    refute head =~ ~r/transfer-encoding/i

    recorded = await_recorded_exchange(tenant.id)
    assert recorded.response == ~s({"a":1})

    assert %{
             "response" => %{
               "text" => ~s({"a":1,"b":2}),
               "content_type" => "application/json"
             }
           } = recorded.rewritten
  end

  test "a chunked, gzip response is decoded, rewritten and compressed again", %{tenant: tenant} do
    create_pipeline(tenant, [path_condition("/orders")], [
      body_op("regex_replace", %{"pattern" => "secret", "replacement" => "*****"})
    ])

    tenant = allow_transformations(tenant)
    gzipped = :zlib.gzip("the secret is out")
    size = Integer.to_string(byte_size(gzipped), 16)

    {head, body} =
      exchange(
        tenant,
        "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n" <>
          "Connection: close\r\n\r\n#{size}\r\n" <> gzipped <> "\r\n0\r\n\r\n"
      )

    assert head =~ ~r/content-encoding: gzip/i
    assert declared_length(head) == byte_size(body)
    assert :zlib.gunzip(body) == "the ***** is out"
  end

  test "with Bypass, a body over the cap goes through untouched", %{tenant: tenant} do
    create_pipeline(
      tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"}), @holds],
      %{over_limit: "bypass"}
    )

    tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
    big = String.duplicate("x", 64)

    {_head, body} = exchange(tenant, upstream_response(big))
    # Re-framed as chunked once the cap is crossed; the bytes are the upstream's.
    assert body =~ big
    refute body =~ "!"
  end

  test "with Refuse, a body over the tenant's cap fails body_too_large, 502", %{tenant: tenant} do
    create_pipeline(tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"}),
      @holds
    ])

    tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})

    {head, body} = exchange(tenant, upstream_response(String.duplicate("x", 64)))
    assert head =~ ~r/^HTTP\/1.1 502/
    assert ~s({"error":{"code":") <> _ = body

    assert {%{"status" => "failed", "error" => message}, _summary, false} =
             await_body_outcome(tenant.id, :response)

    assert message == "the response body is over the tenant's body inspection cap of 8 bytes"
  end

  test "a body over the tenant's cap but under a pipeline's limit is rewritten", %{tenant: tenant} do
    create_pipeline(
      tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"}), @holds],
      %{
        body_max_bytes: 128,
        over_limit: "bypass"
      }
    )

    tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
    big = String.duplicate("x", 64)

    {_head, body} = exchange(tenant, upstream_response(big))
    assert body == big <> "!"
  end

  test "with bypass, a body over the pipeline's limit goes through, recorded as over the limit",
       %{tenant: tenant} do
    create_pipeline(
      tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"}), @holds],
      %{
        body_max_bytes: 16,
        over_limit: "bypass"
      }
    )

    tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
    big = String.duplicate("x", 64)

    {_head, body} = exchange(tenant, upstream_response(big))
    assert body =~ big
    refute body =~ "!"

    assert {%{"status" => "skipped", "reason" => "body over the limit"}, _summary, _} =
             await_body_outcome(tenant.id, :response)
  end

  test "a response over a refusing pipeline's limit is answered 502", %{tenant: tenant} do
    create_pipeline(
      tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{
        body_max_bytes: 16
      }
    )

    tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})

    {head, body} = exchange(tenant, upstream_response(String.duplicate("x", 64)))
    assert head =~ ~r/^HTTP\/1.1 502/
    assert ~s({"error":{"code":") <> _ = body

    assert {%{"status" => "failed"}, summary, false} = await_body_outcome(tenant.id, :response)

    assert [
             %{
               "phase" => "response_body",
               "outcome" => "failed",
               "error_type" => "body_too_large"
             }
           ] =
             summary["steps"]
  end

  test "a chunked response that crosses a refusing pipeline's limit is answered 502", %{
    tenant: tenant
  } do
    create_pipeline(
      tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{
        body_max_bytes: 16
      }
    )

    tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})

    chunked =
      "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n" <>
        "Connection: close\r\n\r\n" <>
        "10\r\n0123456789abcdef\r\n10\r\n0123456789abcdef\r\n0\r\n\r\n"

    {head, body} = exchange(tenant, chunked)
    assert head =~ ~r/^HTTP\/1.1 502/
    assert ~s({"error":{"code":") <> _ = body
  end

  test "On error answers a refused response", %{tenant: tenant} do
    on_error = [
      %{
        "plugin" => "respond",
        "settings" => %{"status" => 507, "body" => "too big: ${error.type} ${error.status}"}
      }
    ]

    create_pipeline(
      tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{
        body_max_bytes: 16,
        on_error: on_error
      }
    )

    tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})

    {head, body} = exchange(tenant, upstream_response(String.duplicate("x", 64)))
    assert head =~ ~r/^HTTP\/1.1 507/
    assert body == "too big: body_too_large 502"
  end

  test "with Bypass, a body the held-bytes budget cannot take goes through, recorded as such", %{
    tenant: tenant
  } do
    create_pipeline(
      tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"}), @holds],
      %{over_limit: "bypass"}
    )

    tenant = allow_transformations(tenant)
    with_held_bytes_limit(4)

    {_head, body} = exchange(tenant, upstream_response("hello world"))
    assert body =~ "hello world"
    refute body =~ "!"

    assert {%{"status" => "skipped", "reason" => "held-bytes budget"}, _summary, _} =
             await_body_outcome(tenant.id, :response)
  end

  # The response waits in the held-bytes budget's line (the test holds the
  # whole budget); the client hangs up meanwhile and the wait ends at its
  # next check, well before the 10 s it would otherwise last.
  @tag skip:
         if(match?({:unix, os} when os in [:linux, :darwin], :os.type()),
           do: false,
           else: "no TCP state on this system (Streaming.PeerClosed)"
         )
  test "a response waiting for memory leaves the line when the client hangs up", %{
    tenant: tenant
  } do
    create_pipeline(tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"}),
      @holds
    ])

    tenant = allow_transformations(tenant)
    with_held_bytes_limit(1_000)
    {:ok, whole} = HeldBytesBudget.claim(1_000)
    on_exit(fn -> HeldBytesBudget.release(whole) end)

    upstream_port = start_upstream(upstream_response("hello world"))
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, inbound} = :gen_tcp.accept(listener, 2_000)
    :gen_tcp.close(listener)

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok =
      :gen_tcp.send(
        client,
        "GET /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
      )

    assert Enum.any?(1..200, fn _ ->
             HeldBytesBudget.stats().waiting == 1 or (Process.sleep(10) && false)
           end)

    started = System.monotonic_time(:millisecond)
    :ok = :gen_tcp.close(client)

    assert Enum.any?(1..200, fn _ ->
             HeldBytesBudget.stats().waiting == 0 or (Process.sleep(10) && false)
           end)

    assert System.monotonic_time(:millisecond) - started < 2_000
    Task.await(task, 5_000)
  end

  test "with Bypass, an event stream is not held", %{tenant: tenant} do
    create_pipeline(
      tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"})],
      %{
        over_limit: "bypass"
      }
    )

    tenant = allow_transformations(tenant)

    {_head, body} =
      exchange(
        tenant,
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 9\r\n" <>
          "Connection: close\r\n\r\ndata: x\n\n"
      )

    assert body == "data: x\n\n"
  end

  test "with Refuse, an event stream fails the body step body_unavailable, 502", %{
    tenant: tenant
  } do
    create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
    tenant = allow_transformations(tenant)

    {head, _body} =
      exchange(
        tenant,
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 9\r\n" <>
          "Connection: close\r\n\r\ndata: x\n\n"
      )

    assert head =~ ~r/^HTTP\/1.1 502/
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

  defp spy_result(head) do
    case Regex.run(~r/\r\nalternera-proxy-test-result:\s*(\S+)/i, head) do
      [_, result] -> result
      nil -> flunk("no spy result header in #{inspect(head)}")
    end
  end

  describe "a spy behind a pipeline's response steps" do
    # The pipelines' response steps run before the spy: it evaluates the
    # response the client receives, the rewritten body with its new length
    # and the rewritten headers.
    test "evaluates the transformed body and headers", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        %{"type" => "headers", "set" => %{"X-Rewritten" => "yes"}},
        body_op("json_set", %{"field" => "b", "value" => "2"})
      ])

      tenant = allow_transformations(tenant)

      create_spy(tenant, [
        body_contains(~s("b":2)),
        header_equals("X-Rewritten", "yes"),
        header_equals("Content-Length", "13")
      ])

      {head, body} = exchange(tenant, upstream_response(~s({"a":1})))
      assert body == ~s({"a":1,"b":2})
      assert spy_result(head) == "success"
      assert declared_length(head) == byte_size(body)

      # The exchange keeps the upstream's body, the rewritten one beside it.
      recorded = await_recorded_exchange(tenant.id)
      assert recorded.response == ~s({"a":1})
      assert %{"response" => %{"text" => ~s({"a":1,"b":2})}} = recorded.rewritten
    end

    test "a header-only spy sees the rewritten Content-Length", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("json_set", %{"field" => "b", "value" => "2"})
      ])

      tenant = allow_transformations(tenant)
      create_spy(tenant, [header_equals("Content-Length", "13")])

      {head, _body} = exchange(tenant, upstream_response(~s({"a":1})))
      assert spy_result(head) == "success"
    end

    test "with the rewrite skipped, evaluates the body as forwarded", %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("json_set", %{"field" => "b", "value" => "2"})],
        %{over_limit: "bypass"}
      )

      # body_transformations_enabled stays off: the body is not rewritten.
      create_spy(tenant, [body_contains(~s({"a":1})), header_equals("Content-Length", "7")])

      {head, body} = exchange(tenant, upstream_response(~s({"a":1})))
      # Re-framed as chunked by the hold-back; the bytes are the upstream's.
      assert body =~ ~s({"a":1})
      refute body =~ ~s("b")
      assert spy_result(head) == "success"
    end
  end

  # The streaming path relays the upstream's raw head; a head the forwarder
  # rebuilds (a held body, a rewritten one, a step's header change) keeps
  # the names as the upstream wrote them too. `H1Connection` lowercases the
  # parsed list, so the casing comes back from the raw head.
  describe "header-name casing" do
    @cased_extra "X-Custom-Header: A\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\n"

    # `exchange/2` splits at the blank line, which takes the last line's CRLF.
    defp assert_upstream_casing(head) do
      head = head <> "\r\n"
      assert head =~ "\r\nContent-Type: application/json\r\n"
      assert head =~ "\r\nX-Custom-Header: A\r\n"
      assert head =~ "\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\n"
      refute head =~ "\r\ncontent-type:"
      refute head =~ "\r\nx-custom-header:"
      refute head =~ "\r\nset-cookie:"
    end

    test "the streaming path relays it", %{tenant: tenant} do
      {head, _body} = exchange(tenant, upstream_response(~s({"a":1}), @cased_extra))
      assert_upstream_casing(head)
    end

    test "a body rewrite keeps it", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("json_set", %{"field" => "b", "value" => "2"})
      ])

      tenant = allow_transformations(tenant)

      {head, body} = exchange(tenant, upstream_response(~s({"a":1}), @cased_extra))
      assert body == ~s({"a":1,"b":2})
      assert_upstream_casing(head)
    end

    test "a spy holding the body keeps it", %{tenant: tenant} do
      create_spy(tenant, [body_contains(~s({"a":1}))])

      {head, body} = exchange(tenant, upstream_response(~s({"a":1}), @cased_extra))
      assert body =~ ~s({"a":1})
      assert spy_result(head) == "success"
      assert head =~ ~r/\r\nTransfer-Encoding: chunked\r\n/
      assert_upstream_casing(head)
    end

    test "a response step's header change keeps it", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        %{"type" => "headers", "set" => %{"X-Custom-Header" => "B", "X-Added" => "1"}}
      ])

      {head, _body} = exchange(tenant, upstream_response(~s({"a":1}), @cased_extra))
      head = head <> "\r\n"
      assert head =~ "\r\nContent-Type: application/json\r\n"
      assert head =~ "\r\nX-Custom-Header: B\r\n"
      assert head =~ "\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\n"
      # A name the upstream did not send is the step's, added lowercased
      # (`ResponsePipelineTransforms`).
      assert head =~ ~r/\r\nx-added: 1\r\n/i
      refute head =~ "\r\nx-custom-header:"
    end
  end

  # Over the exchange's spool threshold a response body held for the steps
  # is written to the body storage directory while they run
  # (`Proxy.BodySpool`); the file is gone once the response is sent.
  describe "a response body over the spool threshold" do
    setup do
      spool_storage()
    end

    defp spooling_pipeline(tenant, transformations, over_limit \\ "refuse") do
      create_pipeline(tenant, [path_condition("/orders")], transformations ++ [@holds], %{
        body_max_bytes: 1_048_576,
        over_limit: over_limit
      })

      allow_transformations(tenant, %{spool_threshold_bytes: 65_536})
    end

    test "is spooled, rewritten, and the file is gone after", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      big = :binary.copy("x", 200_000)

      {head, body} = exchange(tenant, upstream_response(big))
      assert body == big <> "!"
      assert declared_length(head) == 200_001

      assert_received {:spilled, %{path: path, record_id: record_id}}
      assert record_id =~ "-held-response"
      assert BodyStorage.held_file?(path), path
      # The steps' body went on from the file the runner wrote it out to
      # (`Runner`'s `settle_body/3`), gone after as well.
      assert_received {:spilled, %{record_id: edited_id}}
      assert edited_id =~ "-held-response-edited-"
      refute File.exists?(path)
      assert_no_held_files(scratch)
    end

    test "a body the steps leave as it was goes out from the file byte for byte", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("json_remove", %{"field" => "missing"})])
      big = ~s({"data":") <> :binary.copy("y", 200_000) <> ~s("})

      {head, body} = exchange(tenant, upstream_response(big))
      # Sent as it came, re-framed as chunked like any buffered body.
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(body) == big
      assert_received {:spilled, _}
      assert_no_held_files(scratch)
    end

    test "a chunked, gzip response is decoded into a spool and compressed again", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      plain = :binary.copy("abcdefgh", 25_000)
      gzipped = :zlib.gzip(plain)
      size = Integer.to_string(byte_size(gzipped), 16)

      {head, body} =
        exchange(
          tenant,
          "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n" <>
            "Connection: close\r\n\r\n#{size}\r\n" <> gzipped <> "\r\n0\r\n\r\n"
        )

      assert declared_length(head) == byte_size(body)
      assert :zlib.gunzip(body) == plain <> "!"
      assert_received {:spilled, %{path: spool_path, record_id: record_id}}
      assert record_id =~ "-held-response-decoded"
      assert BodyStorage.held_file?(spool_path), spool_path
      assert_no_held_files(scratch)
    end

    # A body that does not shrink much compresses into a spool of its own
    # (`BodySpool.open_encoded/1`), sent from its file and gone after.
    test "a gzip response compressed again past the threshold goes out from a file", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      plain = Base.encode16(:crypto.strong_rand_bytes(150_000))
      gzipped = :zlib.gzip(plain)

      {head, body} =
        exchange(
          tenant,
          "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: " <>
            "#{byte_size(gzipped)}\r\nConnection: close\r\n\r\n" <> gzipped
        )

      body = if head =~ ~r/transfer-encoding: chunked/i, do: dechunk(body), else: body
      assert :zlib.gunzip(body) == plain <> "!"

      assert_encoded_spill(:response)
      assert_no_held_files(scratch)
    end

    test "with Bypass, a spool that cannot write bypasses the steps and sends the bytes untouched",
         %{tenant: tenant, scratch: scratch} do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})], "bypass")
      break_storage(scratch)
      big = :binary.copy("x", 200_000)

      {_head, body} = exchange(tenant, upstream_response(big))
      assert dechunk(body) == big

      assert {%{"status" => "skipped", "reason" => "spool failed"}, _summary, _} =
               await_body_outcome(tenant.id, :response)
    end

    test "a spy evaluates the start of a spooled body", %{tenant: tenant, scratch: scratch} do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      create_spy(tenant, [body_contains("START")])
      big = "START" <> :binary.copy("x", 200_000)

      {head, body} = exchange(tenant, upstream_response(big))
      assert body == big <> "!"
      assert spy_result(head) == "success"
      assert_no_held_files(scratch)
    end
  end

  # A response whose body steps all stream (append, prepend and replace on
  # the whole body, `Runner.plan_body/4`) is not held: its head goes out at
  # once, chunked, and the body passes through the steps as it arrives.
  describe "a response whose steps all stream" do
    # An upstream that sends its head and `first`, then waits for the test
    # to say `:go` before it sends `rest` and closes.
    defp start_gated_upstream(head, first, rest) do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      pid =
        spawn_link(fn ->
          {:ok, sock} = :gen_tcp.accept(listener, 5_000)
          _ = :gen_tcp.recv(sock, 0, 2_000)
          :ok = :gen_tcp.send(sock, head <> first)

          receive do
            :go -> :gen_tcp.send(sock, rest)
          after
            5_000 -> :ok
          end

          :gen_tcp.close(sock)
        end)

      {port, pid}
    end

    defp open_exchange(tenant, upstream_port, version \\ "1.1") do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      parent = self()
      ref = make_ref()

      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        :gen_tcp.close(listener)
        :ok = :gen_tcp.controlling_process(sock, parent)
        send(parent, {ref, sock})
      end)

      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      inbound = receive do: ({^ref, sock} -> sock), after: (2_000 -> raise("no inbound"))

      task =
        Task.async(fn ->
          H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
        end)

      :ok =
        :gen_tcp.send(
          client,
          "GET /orders HTTP/#{version}\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      {client, task}
    end

    # Reads from the client until `pattern` is in what arrived.
    defp recv_until(sock, pattern, acc \\ <<>>) do
      if String.contains?(acc, pattern) do
        acc
      else
        case :gen_tcp.recv(sock, 0, 2_000) do
          {:ok, bytes} ->
            recv_until(sock, pattern, acc <> bytes)

          {:error, reason} ->
            flunk("#{inspect(pattern)} never arrived (#{reason}): #{inspect(acc)}")
        end
      end
    end

    @head "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 10\r\nConnection: close\r\n\r\n"

    test "goes out chunked as it arrives, with the steps' values", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("prepend", %{"value" => "<"}),
        body_op("append", %{"value" => ">"})
      ])

      tenant = allow_transformations(tenant)
      {upstream_port, upstream} = start_gated_upstream(@head, "first", "-last")
      {client, task} = open_exchange(tenant, upstream_port)

      # The head and the first part reach the client while the upstream
      # still holds the rest back.
      early = recv_until(client, "first")
      [head, _] = :binary.split(early, "\r\n\r\n")
      assert head =~ ~r/transfer-encoding: chunked/i
      refute head =~ ~r/content-length/i

      send(upstream, :go)
      response = early <> recv_all(client)
      assert Task.await(task, 3_000) == :ok

      [_head, body] = :binary.split(response, "\r\n\r\n")
      assert dechunk(body) == "<first-last>"

      assert {%{"status" => "streamed"}, _summary, _} = await_body_outcome(tenant.id, :response)

      recorded = await_recorded_exchange(tenant.id)
      assert recorded.response == "first-last"
      assert %{"response" => %{"text" => "<first-last>"}} = recorded.rewritten
    end

    test "an HTTP/1.0 client gets it held, with a length", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant)
      {client, task} = open_exchange(tenant, start_upstream(upstream_response("abc")), "1.0")

      response = recv_all(client)
      assert Task.await(task, 3_000) == :ok
      [head, body] = :binary.split(response, "\r\n\r\n")
      refute head =~ ~r/transfer-encoding/i
      assert body == "abc!"
      assert declared_length(head) == 4
    end

    # Over the hold the steps are bypassed and the body goes as it came,
    # but never chunked to an HTTP/1.0 client (RFC 9112 §6.1, F38): its
    # length is not known when the head goes, so it is close-delimited.
    test "an HTTP/1.0 client over the hold gets it untouched, close-delimited, with Bypass", %{
      tenant: tenant
    } do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"})],
        %{
          over_limit: "bypass"
        }
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})

      upstream =
        start_upstream(
          "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n" <>
            "Connection: close\r\n\r\n" <>
            "10\r\n0123456789abcdef\r\n10\r\n0123456789abcdef\r\n0\r\n\r\n"
        )

      {client, task} = open_exchange(tenant, upstream, "1.0")

      response = recv_all(client)
      assert Task.await(task, 3_000) == :ok
      [head, body] = :binary.split(response, "\r\n\r\n")
      refute head =~ ~r/transfer-encoding/i
      refute head =~ ~r/content-length/i
      assert head =~ ~r/\r\nconnection: close\r\n/i
      assert body == "0123456789abcdef0123456789abcdef"
    end

    # Decided before streaming is considered (`response_skip_reason/5`): a
    # response without a body by the protocol never streams or gets one.
    # Nothing holds a body whose steps all stream, so the tenant's cap and a
    # refusing pipeline (Refuse is the default) do not apply to it.
    test "a body over the tenant's cap still streams through a refusing pipeline", %{
      tenant: tenant
    } do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      big = String.duplicate("x", 64)

      {head, body} = exchange(tenant, upstream_response(big))
      assert head =~ ~r/^HTTP\/1.1 200/
      assert dechunk(body) == big <> "!"
    end

    test "with body transformations off, a 204 is not refused", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])

      {head, body} = exchange(tenant, "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
      assert head =~ "HTTP/1.1 204"
      assert body == ""
    end

    test "a response without a body is not streamed", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant)

      for status <- ["204 No Content", "304 Not Modified"] do
        {head, body} = exchange(tenant, "HTTP/1.1 #{status}\r\nConnection: close\r\n\r\n")
        assert head =~ "HTTP/1.1 #{status}"
        refute head =~ ~r/transfer-encoding/i
        assert body == ""
      end
    end

    test "replace sends only the value", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("replace", %{"value" => "new"})
      ])

      tenant = allow_transformations(tenant)
      {head, body} = exchange(tenant, upstream_response(~s({"a":1})))
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(body) == "new"
    end

    # The plan is the walk the response takes: a Respond in On send before
    # the Transform answers, and the Transform never runs, so nothing streams.
    test "a Respond before the Transform answers", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [], %{
        on_send: [
          %{
            "plugin" => "respond",
            "settings" => %{"status" => 201, "body" => "local", "content_type" => "text/plain"}
          },
          %{
            "plugin" => "transform",
            "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
          }
        ]
      })

      tenant = allow_transformations(tenant)
      {head, body} = exchange(tenant, upstream_response(~s({"a":1})))
      assert head =~ ~r/^HTTP\/1.1 201/
      refute head =~ ~r/transfer-encoding: chunked/i
      assert body == "local"
    end

    test "is not held: over the tenant's cap it is still changed", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      big = String.duplicate("x", 64)

      {_head, body} = exchange(tenant, upstream_response(big))
      assert dechunk(body) == big <> "!"
    end

    # A refusing hold forces a hold only when its limit is finite: no body
    # is over an unlimited one, so there is nothing to refuse (D-10).
    test "a pipeline with no limit (0) that refuses still streams", %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"})],
        %{
          body_max_bytes: 0,
          over_limit: "refuse"
        }
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      big = String.duplicate("x", 64)

      {head, body} = exchange(tenant, upstream_response(big))
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(body) == big <> "!"
      assert {%{"status" => "streamed"}, _summary, _} = await_body_outcome(tenant.id, :response)
    end

    test "a step that does not stream holds the whole side", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("json_set", %{"field" => "b", "value" => "2"}),
        body_op("append", %{"value" => "!"})
      ])

      tenant = allow_transformations(tenant)
      {head, body} = exchange(tenant, upstream_response(~s({"a":1})))
      assert body == ~s({"a":1,"b":2}!)
      assert declared_length(head) == byte_size(body)
    end

    test "a coded body holds", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant)
      gzipped = :zlib.gzip("plain")

      {head, body} =
        exchange(tenant, upstream_response(gzipped, "Content-Encoding: gzip\r\n"))

      assert declared_length(head) == byte_size(body)
      assert :zlib.gunzip(body) == "plain!"
    end

    test "a spy that checks the body holds it", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant)
      create_spy(tenant, [body_contains("!")])

      {head, body} = exchange(tenant, upstream_response("abc"))
      assert body == "abc!"
      assert spy_result(head) == "success"
    end

    # The spool keeps the body as sent for the recording only: when it
    # cannot write, the client still gets every byte.
    test "a spool that cannot write loses only the recording's copy", %{tenant: tenant} do
      %{scratch: scratch} = spool_storage()
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant, %{spool_threshold_bytes: 65_536})
      break_storage(scratch)
      big = :binary.copy("s", 200_000)

      {head, body} = exchange(tenant, upstream_response(big))
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(body) == big <> "!"
      assert_no_held_files(scratch)
    end

    # A Map step over the root array streams too, an element at a time.
    defp map_pipeline(tenant) do
      create_pipeline(tenant, [path_condition("/orders")], [], %{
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

      allow_transformations(tenant)
    end

    test "a Map over the root array maps each element as it arrives", %{tenant: tenant} do
      tenant = map_pipeline(tenant)
      {first, rest} = {~s([{"Id":1,"x":0},), ~s({"Id":2}])}

      head =
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(first <> rest)}\r\nConnection: close\r\n\r\n"

      {upstream_port, upstream} = start_gated_upstream(head, first, rest)
      {client, task} = open_exchange(tenant, upstream_port)

      early = recv_until(client, ~s({"id":1}))
      send(upstream, :go)
      response = early <> recv_all(client)
      assert Task.await(task, 3_000) == :ok

      [head, body] = :binary.split(response, "\r\n\r\n")
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(body) == ~s([{"id":1},{"id":2}])
    end

    # Elements already went out: the body can only be cut off, never sent
    # as one that looks complete.
    test "an upstream array that breaks off partway is cut off", %{tenant: tenant} do
      tenant = map_pipeline(tenant)
      # The broken array arrives in one piece, and a piece the step cannot
      # go on with sends nothing: the client has the head and no end.
      {head, body} = exchange(tenant, upstream_response(~s([{"Id":1},{"Id" 2}])))
      assert head =~ ~r/transfer-encoding: chunked/i
      refute String.ends_with?(body, "0\r\n\r\n")
    end

    # A Script step with each(record) streams too, a record at a time.
    defp record_script(tenant, source) do
      create_pipeline(tenant, [path_condition("/orders")], [], %{
        steps: [
          %{
            "plugin" => "script",
            "settings" => %{"direction" => "response", "language" => "lua", "source" => source}
          }
        ]
      })

      allow_transformations(tenant)
    end

    test "a record script maps each record as it arrives", %{tenant: tenant} do
      tenant =
        record_script(tenant, """
        function each(r)
          if r.skip then return nil end
          return obj("id", r.Id)
        end
        """)

      {first, rest} = {~s([{"Id":1},{"skip":true},), ~s({"Id":2}])}

      head =
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(first <> rest)}\r\nConnection: close\r\n\r\n"

      {upstream_port, upstream} = start_gated_upstream(head, first, rest)
      {client, task} = open_exchange(tenant, upstream_port)

      early = recv_until(client, ~s({"id":1}))
      send(upstream, :go)
      response = early <> recv_all(client)
      assert Task.await(task, 3_000) == :ok

      [head, body] = :binary.split(response, "\r\n\r\n")
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(body) == ~s([{"id":1},{"id":2}])
    end

    test "a record script maps an XML root's children as they arrive", %{tenant: tenant} do
      tenant =
        record_script(tenant, """
        function each(order)
          return xml.element("o", obj("id", xml.attr(order, "id")), nil)
        end
        """)

      {first, rest} =
        {~s(<orders>\n  <order id="1"/>\n  <ord), ~s(er id="2">x</order>\n</orders>)}

      head =
        "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\n" <>
          "Content-Length: #{byte_size(first <> rest)}\r\nConnection: close\r\n\r\n"

      {upstream_port, upstream} = start_gated_upstream(head, first, rest)
      {client, task} = open_exchange(tenant, upstream_port)

      early = recv_until(client, ~s(<o id="1"/>))
      send(upstream, :go)
      response = early <> recv_all(client)
      assert Task.await(task, 3_000) == :ok

      [head, body] = :binary.split(response, "\r\n\r\n")
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(body) == ~s(<orders>\n  <o id="1"/>\n  <o id="2"/>\n</orders>)
    end

    test "a record script error mid-body cuts the response off", %{tenant: tenant} do
      tenant = record_script(tenant, "function each(r) return r.a.b end")
      {head, body} = exchange(tenant, upstream_response(~s([{"Id":1}])))
      assert head =~ ~r/transfer-encoding: chunked/i
      refute String.ends_with?(body, "0\r\n\r\n")
    end

    # The step failed after the head went out: the execution records it as
    # a held step's failure, and the exchange blames the pipeline, not the
    # upstream (D-12).
    test "a record script error mid-body records the step failed and blames the pipeline", %{
      tenant: tenant
    } do
      tenant =
        record_script(
          tenant,
          ~s|function each(r) if r.Id == 2 then error("record 2") end return r end|
        )

      {head, body} = exchange(tenant, upstream_response(~s([{"Id":1},{"Id":2},{"Id":3}])))
      assert head =~ ~r/transfer-encoding: chunked/i
      refute String.ends_with?(body, "0\r\n\r\n")

      {outcome, summary, success} = await_body_outcome(tenant.id, :response)
      refute success

      assert [step] = summary["steps"]

      assert %{
               "plugin" => "script",
               "outcome" => "failed",
               "error_type" => "script_error",
               "phase" => "response_body"
             } = step

      assert step["error"] =~ "record 2"
      assert %{"type" => "script_error", "message" => message} = summary["error"]
      assert message =~ "record 2"
      assert %{"status" => "failed"} = outcome

      assert %{
               termination: "proxy_error",
               termination_reason: "pipeline_failed",
               termination_phase: "response_body"
             } = await_termination(tenant.id)
    end

    # Bytes the step cannot read are the upstream's: the step fails with
    # `malformed_body`, and the exchange still blames the upstream.
    test "an array that breaks off records the step failed and blames the upstream", %{
      tenant: tenant
    } do
      tenant = map_pipeline(tenant)
      {_head, _body} = exchange(tenant, upstream_response(~s([{"Id":1},{"Id" 2}])))

      {outcome, summary, success} = await_body_outcome(tenant.id, :response)
      refute success
      assert [%{"outcome" => "failed", "error_type" => "malformed_body"}] = summary["steps"]
      assert %{"status" => "failed"} = outcome

      assert %{
               termination: "upstream_aborted",
               termination_reason: "upstream_protocol_error",
               termination_phase: "response_body"
             } = await_termination(tenant.id)
    end

    test "a content type a step sets goes on the head", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [], %{
        steps: [
          %{
            "plugin" => "transform",
            "settings" => %{
              "direction" => "response",
              "actions" => [%{"action" => "append", "value" => "!"}],
              "content_type" => "text/csv"
            }
          }
        ]
      })

      tenant = allow_transformations(tenant)
      {head, body} = exchange(tenant, upstream_response("abc"))
      assert head =~ ~r/content-type: text\/csv/i
      assert dechunk(body) == "abc!"
    end
  end

  defp dechunk(body), do: dechunk(body, [])

  defp dechunk(body, acc) do
    [size_line, rest] = :binary.split(body, "\r\n")

    case String.to_integer(size_line, 16) do
      0 ->
        IO.iodata_to_binary(Enum.reverse(acc))

      size ->
        <<chunk::binary-size(^size), "\r\n", rest::binary>> = rest
        dechunk(rest, [chunk | acc])
    end
  end
end
