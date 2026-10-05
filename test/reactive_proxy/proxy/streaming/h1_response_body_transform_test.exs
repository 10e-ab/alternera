defmodule ReactiveProxy.Proxy.Streaming.H1ResponseBodyTransformTest do
  # Response body transformations of pipelines on the H1 codec: with the
  # tenant's `body_transformations_enabled` on, the upstream response a pipeline
  # with a response `body` transformation fired for is held, rewritten
  # (`BodyRewrite`) and sent with a Content-Length.
  #
  # async: false — the forwarder runs in a process of its own and reads the
  # tenant's settings from the global cache.
  use ReactiveProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Proxy.Streaming.H1PoolForwarder
  alias ReactiveProxy.SettingsCache

  @buffered_event [:reactive_proxy, :streaming, :body_inspection, :buffered]
  @skipped_event [:reactive_proxy, :streaming, :body_inspection, :skipped]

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
    {:ok, tenant: create_tenant()}
  end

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

  defp create_pipeline(tenant, conditions, transformations) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "rewrite #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: conditions,
      response_transformations: transformations
    })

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
      ReactiveProxy.TrafficRepo.query(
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
      ReactiveProxy.Repo.query(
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
  # the forwarder's own process; its outcomes are folded into the step they
  # belong to (`Pipelines.StepOutcomes`).
  test "a step's response-head outcome is recorded on the pipeline execution", %{tenant: tenant} do
    create_pipeline(tenant, [path_condition("/orders")], [
      %{"type" => "headers", "set" => %{"X-Rewritten" => "yes"}}
    ])

    {head, _body} = exchange(tenant, upstream_response(~s({"a":1})))
    assert head =~ ~r/\r\nx-rewritten: yes/i

    {[step], success} = await_execution_steps(tenant.id)
    assert step["plugin"] == "response_transform"
    assert %{"outcome" => "applied"} = step["response"]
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
      ReactiveProxy.TrafficRepo.query(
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
      ReactiveProxy.TrafficRepo.query(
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

  test "a response no step changed has no original headers", %{tenant: tenant} do
    exchange(tenant, upstream_response(~s({"a":1})))
    assert {_headers, nil} = await_response_heads(tenant.id)
  end

  test "a request no pipeline changed has no original head", %{tenant: tenant} do
    exchange(tenant, upstream_response(~s({"a":1})))
    assert {_headers, nil} = await_exchange_head(tenant.id)
  end

  test "body transformations off: the response streams untouched", %{tenant: tenant} do
    create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])

    assert {_head, ~s({"a":1})} = exchange(tenant, upstream_response(~s({"a":1})))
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

  test "a body over the cap goes through untouched", %{tenant: tenant} do
    create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
    tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
    big = String.duplicate("x", 64)

    {_head, body} = exchange(tenant, upstream_response(big))
    # Re-framed as chunked once the cap is crossed; the bytes are the upstream's.
    assert body =~ big
    refute body =~ "!"
  end

  test "an event stream is not held", %{tenant: tenant} do
    create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
    tenant = allow_transformations(tenant)

    {_head, body} =
      exchange(
        tenant,
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 9\r\n" <>
          "Connection: close\r\n\r\ndata: x\n\n"
      )

    assert body == "data: x\n\n"
  end
end
