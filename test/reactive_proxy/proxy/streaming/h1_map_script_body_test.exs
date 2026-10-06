defmodule ReactiveProxy.Proxy.Streaming.H1MapScriptBodyTest do
  # The Map and Script plugins through the H1 codec, on both sides: with the
  # tenant's `body_transformations_enabled` on, a request body is mapped
  # before it is forwarded and a response body before it is returned, framed
  # with a new Content-Length (`BodyRewrite`), and the step's summary and
  # skip reasons are recorded on the pipeline execution.
  #
  # async: false — the forwarder runs in a process of its own and reads the
  # tenant's settings from the global cache.
  use ReactiveProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.ItemMappingFixture
  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Proxy.Streaming.H1PoolForwarder
  alias ReactiveProxy.SettingsCache

  setup do
    tenant =
      create_tenant()
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  defp create_pipeline(tenant, steps) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "map and script #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [%{"type" => "path", "pattern" => "/orders", "operator" => "equals"}],
      steps: steps
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp map_step(direction, settings),
    do: %{"plugin" => "map", "settings" => Map.put(settings, "direction", direction)}

  defp script_step(direction, source),
    do: %{
      "plugin" => "script",
      "settings" => %{"direction" => direction, "language" => "lua", "source" => source}
    }

  # An upstream that records the request it got and answers `response`.
  defp start_upstream(response) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          send(parent, {:upstream_request, read_request(sock)})
          :gen_tcp.send(sock, response)
          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    port
  end

  defp read_request(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} ->
        acc = acc <> bytes
        if request_complete?(acc), do: acc, else: read_request(sock, acc)

      _ ->
        acc
    end
  end

  defp request_complete?(bytes) do
    case :binary.split(bytes, "\r\n\r\n") do
      [head, body] ->
        case Regex.run(~r/content-length:\s*(\d+)/i, head) do
          [_, length] -> byte_size(body) >= String.to_integer(length)
          nil -> true
        end

      _ ->
        false
    end
  end

  # Sends `raw` (with `{upstream}` for the upstream's authority) through the
  # H1 codec. Returns the response head and body the client got.
  defp exchange(tenant, raw, upstream_response) do
    upstream_port = start_upstream(upstream_response)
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

    :ok = :gen_tcp.send(client, String.replace(raw, "{upstream}", "127.0.0.1:#{upstream_port}"))
    response = recv_all(client)
    assert Task.await(task, 5_000) == :ok

    [head, body] = :binary.split(response, "\r\n\r\n")
    if head =~ ~r/\r\ntransfer-encoding: chunked/i, do: {head, dechunk(body)}, else: {head, body}
  end

  # A body the steps left as it was goes back to the client chunked.
  defp dechunk(chunked, acc \\ <<>>) do
    [size, rest] = :binary.split(chunked, "\r\n")

    case String.to_integer(size, 16) do
      0 ->
        acc

      n ->
        <<data::binary-size(^n), "\r\n", rest::binary>> = rest
        dechunk(rest, acc <> data)
    end
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 3_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp post(tenant, body, upstream_response \\ ok_response("upstream")) do
    exchange(
      tenant,
      "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Type: application/json\r\n" <>
        "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body,
      upstream_response
    )
  end

  defp get(tenant, upstream_response) do
    exchange(
      tenant,
      "GET /orders HTTP/1.1\r\nHost: {upstream}\r\nConnection: close\r\n\r\n",
      upstream_response
    )
  end

  defp ok_response(body, extra \\ "") do
    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" <>
      extra <> "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
  end

  defp upstream_body do
    assert_receive {:upstream_request, request}, 3_000
    [head, body] = :binary.split(request, "\r\n\r\n")
    assert declared_length(head) == byte_size(body)
    body
  end

  defp declared_length(head) do
    [_, n] = Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head)
    String.to_integer(n)
  end

  # Pipeline executions are written from an unlinked Task through the
  # `:traffic_repo` app env, which the test config points at the sandboxed
  # `Repo` (`Pipelines.Engine.traffic_repo/0`).
  defp await_execution_steps(tenant_id, attempts \\ 150) do
    result =
      ReactiveProxy.Repo.query(
        "SELECT summary FROM pipeline_executions WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[%{"steps" => steps}]]}} ->
        steps

      _ when attempts > 0 ->
        Process.sleep(20)
        await_execution_steps(tenant_id, attempts - 1)

      other ->
        flunk("no pipeline execution recorded: #{inspect(other)}")
    end
  end

  describe "Map" do
    test "maps the request body before it is forwarded", %{tenant: tenant} do
      create_pipeline(tenant, [
        map_step("request", %{
          "fields" => [
            %{"to" => "order.id", "from" => "OrderId"},
            %{"to" => "source", "value" => ~s("web")}
          ]
        })
      ])

      {_head, body} = post(tenant, ~s({"OrderId": 17, "Noise": true}))
      assert body == "upstream"
      assert upstream_body() == ~s({"order":{"id":17},"source":"web"})

      [step] = await_execution_steps(tenant.id)
      assert step["plugin"] == "map"
      assert %{"outcome" => "applied", "summary" => %{}} = step["request_body"]
    end

    test "maps the response body before it is returned", %{tenant: tenant} do
      create_pipeline(tenant, [map_step("response", ItemMappingFixture.map_settings())])

      {head, body} = get(tenant, ok_response(ItemMappingFixture.input(25)))

      assert Jason.decode!(body, objects: :ordered_objects) == ItemMappingFixture.expected(25)
      assert declared_length(head) == byte_size(body)

      [step] = await_execution_steps(tenant.id)
      assert %{"outcome" => "applied", "summary" => %{"items" => 25}} = step["response_body"]
    end

    test "a response that is not JSON goes back untouched, with the reason recorded",
         %{tenant: tenant} do
      create_pipeline(tenant, [map_step("response", %{"fields" => []})])

      {_head, body} = get(tenant, ok_response("<xml/>"))
      assert body == "<xml/>"

      [step] = await_execution_steps(tenant.id)

      assert %{"outcome" => "skipped", "summary" => %{"reason" => "not_json"}} =
               step["response_body"]
    end
  end

  describe "Script" do
    test "rewrites the request body before it is forwarded", %{tenant: tenant} do
      create_pipeline(tenant, [
        script_step("request", "return obj('items', map(payload, function(x) return x * 10 end))")
      ])

      {_head, body} = post(tenant, "[1, 2, 3]")
      assert body == "upstream"
      assert upstream_body() == ~s({"items":[10,20,30]})

      [step] = await_execution_steps(tenant.id)
      assert %{"outcome" => "applied", "summary" => %{"time_us" => time}} = step["request_body"]
      assert is_integer(time)
    end

    test "rewrites a gzipped response body and compresses it again", %{tenant: tenant} do
      create_pipeline(tenant, [script_step("response", ItemMappingFixture.lua_source())])

      gzipped = :zlib.gzip(ItemMappingFixture.input(10))
      {head, body} = get(tenant, ok_response(gzipped, "Content-Encoding: gzip\r\n"))

      assert head =~ ~r/\r\ncontent-encoding: gzip/i

      assert body |> :zlib.gunzip() |> Jason.decode!(objects: :ordered_objects) ==
               ItemMappingFixture.expected(10)
    end

    test "a script that fails leaves the response as it was and records why", %{tenant: tenant} do
      create_pipeline(tenant, [script_step("response", "local t = nil\nreturn t.x")])

      {_head, body} = get(tenant, ok_response(~s({"a":1})))
      assert body == ~s({"a":1})

      [step] = await_execution_steps(tenant.id)

      assert %{"outcome" => "skipped", "summary" => %{"reason" => "error: line 2: " <> _}} =
               step["response_body"]
    end
  end
end
