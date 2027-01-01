defmodule Alternera.Proxy.Streaming.H1MapScriptBodyTest do
  # The Map and Script plugins through the H1 codec, on both sides: with the
  # tenant's `body_transformations_enabled` on, a request body is mapped
  # before it is forwarded and a response body before it is returned, framed
  # with a new Content-Length (`BodyRewrite`), and the step's summary and
  # skip reasons are recorded on the pipeline execution.
  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.PipelineExecutionHelpers, only: [await_exchange_row: 1]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.ItemMappingFixture
  alias Alternera.Pipelines
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.SettingsCache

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

  # `sections`: `on_receive:` and/or `on_send:` node lists.
  defp create_pipeline(tenant, sections) do
    insert_pipeline(
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "map and script #{System.unique_integer([:positive])}",
          host_pattern: "127.0.0.1",
          enabled: true,
          priority: 10,
          continue: true,
          conditions: [%{"type" => "path", "pattern" => "/orders", "operator" => "equals"}]
        },
        Map.new(sections)
      )
    )

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp map_step(settings), do: %{"plugin" => "map", "settings" => settings}

  # The snippets read the body as `body` and its type as `content_type`,
  # locals the first line binds from the step's side (`req` in On receive,
  # `res` in On send), as the migration of stored scripts does.
  # `on_error: "continue"` records a failure and lets the message go on
  # (the default policy fails the exchange closed).
  defp script_step(side, source, policy \\ nil) do
    var = if side == :on_receive, do: "req", else: "res"

    step = %{
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "local body, content_type = #{var}.body, #{var}.content_type\n" <> source
      }
    }

    if policy, do: Map.put(step, "on_error", policy), else: step
  end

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

  defp read_head(sock, acc \\ <<>>) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        {head, rest}

      [_] ->
        {:ok, bytes} = :gen_tcp.recv(sock, 0, 3_000)
        read_head(sock, acc <> bytes)
    end
  end

  defp read_body(_sock, acc, length) when byte_size(acc) >= length, do: acc

  defp read_body(sock, acc, length) do
    {:ok, bytes} = :gen_tcp.recv(sock, 0, 3_000)
    read_body(sock, acc <> bytes, length)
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

  defp post(
         tenant,
         body,
         upstream_response \\ ok_response("upstream"),
         type \\ "application/json"
       ) do
    exchange(
      tenant,
      "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Type: #{type}\r\n" <>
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

  defp ok_response(body, extra \\ "", type \\ "application/json") do
    "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n" <>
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
  defp await_execution_steps(tenant_id) do
    await_exchange_row(tenant_id)
    poll_execution_steps(tenant_id, 150)
  end

  defp poll_execution_steps(tenant_id, attempts) do
    result =
      Alternera.Repo.query(
        "SELECT summary FROM pipeline_executions WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[%{"steps" => steps}]]}} ->
        steps

      _ when attempts > 0 ->
        Process.sleep(20)
        poll_execution_steps(tenant_id, attempts - 1)

      other ->
        flunk("no pipeline execution recorded: #{inspect(other)}")
    end
  end

  # The recorded exchange's heads, as the recorder wrote them.
  defp await_exchange(tenant_id, attempts \\ 150) do
    result =
      Alternera.TrafficRepo.query(
        """
        SELECT request_headers, original_request, response_headers, original_response,
               rewritten_bodies
        FROM http_exchanges WHERE tenant_id = $1 ORDER BY requested_at DESC LIMIT 1
        """,
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[request, original_request, response, original_response, rewritten]]}} ->
        %{
          request: request,
          original_request: original_request,
          response: response,
          original_response: original_response,
          rewritten: rewritten
        }

      _ when attempts > 0 ->
        Process.sleep(20)
        await_exchange(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  defp content_type_of(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == "content-type", do: {k, v}
    end)
  end

  describe "Map" do
    test "maps the request body before it is forwarded", %{tenant: tenant} do
      create_pipeline(tenant,
        on_receive: [
          map_step(%{
            "fields" => [
              %{"to" => "order.id", "from" => "OrderId"},
              %{"to" => "source", "value" => ~s("web")}
            ]
          })
        ]
      )

      {_head, body} = post(tenant, ~s({"OrderId": 17, "Noise": true}))
      assert body == "upstream"
      assert upstream_body() == ~s({"order":{"id":17},"source":"web"})

      [step] = await_execution_steps(tenant.id)
      assert step["plugin"] == "map"
      assert %{"outcome" => "applied", "summary" => %{}} = step["request_body"]
    end

    test "maps the response body before it is returned", %{tenant: tenant} do
      settings = Map.delete(ItemMappingFixture.map_settings(), "direction")
      create_pipeline(tenant, on_send: [map_step(settings)])

      {head, body} = get(tenant, ok_response(ItemMappingFixture.input(25)))

      assert Jason.decode!(body, objects: :ordered_objects) == ItemMappingFixture.expected(25)
      assert declared_length(head) == byte_size(body)

      # Format 2: no response head phase ran, so the body phase's outcome is
      # an entry of its own.
      [step] = await_execution_steps(tenant.id)

      assert %{"phase" => "response_body", "outcome" => "applied", "summary" => %{"items" => 25}} =
               step
    end

    test "a response that is not JSON goes back untouched, with the reason recorded",
         %{tenant: tenant} do
      create_pipeline(tenant, on_send: [map_step(%{"fields" => []})])

      {head, body} = get(tenant, ok_response("<xml/>"))
      assert body == "<xml/>"

      [step] = await_execution_steps(tenant.id)

      assert %{
               "phase" => "response_body",
               "outcome" => "skipped",
               "summary" => %{"reason" => "not_json"}
             } = step

      # A body held for the steps goes back chunked, whatever the upstream
      # declared; the row carries the framing the client got.
      assert head =~ ~r/\r\nTransfer-Encoding: chunked\r\n/
      recorded = await_exchange(tenant.id).response
      assert recorded["Transfer-Encoding"] == "chunked"
      refute Enum.any?(recorded, fn {k, _v} -> String.downcase(k) == "content-length" end)
      # The request said `Connection: close`; the proxy's own header says so too.
      assert recorded["Connection"] == "close"
    end
  end

  describe "Script" do
    test "rewrites the request body before it is forwarded", %{tenant: tenant} do
      create_pipeline(tenant,
        on_receive: [
          script_step(
            :on_receive,
            "local payload = json.decode(body)\n" <>
              "return json.encode(obj('items', map(payload, function(x) return x * 10 end)))"
          )
        ]
      )

      {_head, body} = post(tenant, "[1, 2, 3]")
      assert body == "upstream"
      assert upstream_body() == ~s({"items":[10,20,30]})

      [step] = await_execution_steps(tenant.id)
      assert %{"outcome" => "applied", "summary" => %{"time_us" => time}} = step["request_body"]
      assert is_integer(time)
    end

    test "rewrites a gzipped response body and compresses it again", %{tenant: tenant} do
      create_pipeline(tenant,
        on_send: [script_step(:on_send, ItemMappingFixture.lua_source())]
      )

      gzipped = :zlib.gzip(ItemMappingFixture.input(10))
      {head, body} = get(tenant, ok_response(gzipped, "Content-Encoding: gzip\r\n"))

      assert head =~ ~r/\r\ncontent-encoding: gzip/i

      assert body |> :zlib.gunzip() |> Jason.decode!(objects: :ordered_objects) ==
               ItemMappingFixture.expected(10)
    end

    test "rewrites a text response as text: new Content-Length, Content-Type kept",
         %{tenant: tenant} do
      create_pipeline(tenant,
        on_send: [
          script_step(:on_send, "return string.upper(body) .. '|' .. content_type")
        ]
      )

      type = "text/plain; charset=utf-8"
      {head, body} = get(tenant, ok_response("hello world", "", type))

      assert body == "HELLO WORLD|" <> type
      assert declared_length(head) == byte_size(body)
      assert head =~ ~r/\r\ncontent-type: text\/plain; charset=utf-8(\r\n|$)/i

      [step] = await_execution_steps(tenant.id)
      assert %{"phase" => "response_body", "outcome" => "applied"} = step

      # The row carries the length the rewritten body went out with, not
      # the one the upstream declared for its own.
      recorded = await_exchange(tenant.id).response
      assert recorded["Content-Length"] == Integer.to_string(byte_size(body))
    end

    test "rewrites a form request body as text, with its content type", %{tenant: tenant} do
      create_pipeline(tenant,
        on_receive: [
          script_step(
            :on_receive,
            "if payload ~= nil then return 'payload is defined' end\n" <>
              "return (string.gsub(body, 'qty=%d+', 'qty=5')) .. '&type=' .. content_type"
          )
        ]
      )

      type = "application/x-www-form-urlencoded"
      {_head, body} = post(tenant, "sku=a&qty=2", ok_response("upstream"), type)
      assert body == "upstream"
      assert upstream_body() == "sku=a&qty=5&type=" <> type
    end

    test "a second return value replaces the response's Content-Type",
         %{tenant: tenant} do
      create_pipeline(tenant,
        on_send: [
          script_step(:on_send, ~S"""
          local rows = {}
          string.gsub(body, "(%a+),(%d+)", function(name, n)
            rows[#rows + 1] = obj("name", name, "n", n)
          end)
          return json.encode(rows), "application/json"
          """)
        ]
      )

      csv = "a,1\nb,22\n"

      upstream =
        "HTTP/1.1 200 OK\r\nContent-TYPE: text/csv\r\nContent-Length: #{byte_size(csv)}\r\n" <>
          "Connection: close\r\n\r\n" <> csv

      {head, body} = get(tenant, upstream)

      assert body == ~s([{"name":"a","n":"1"},{"name":"b","n":"22"}])
      assert declared_length(head) == byte_size(body)
      # The header keeps the name as the upstream wrote it (the buffered
      # response path keeps upstream casing), and is not doubled.
      assert [_one] = Regex.scan(~r/\r\ncontent-type: /i, head)
      assert head =~ ~r/\r\nContent-TYPE: application\/json(\r\n|$)/
      refute head =~ "text/csv"

      recorded = await_exchange(tenant.id)
      assert {_, "application/json"} = content_type_of(recorded.response)
      assert %{"headers" => original} = recorded.original_response
      assert {_, "text/csv"} = content_type_of(original)
      assert %{"response" => %{"content_type" => "application/json"}} = recorded.rewritten
    end

    test "a second return value replaces the request's Content-Type before it is forwarded",
         %{tenant: tenant} do
      create_pipeline(tenant,
        on_receive: [
          script_step(:on_receive, ~s|return json.encode(obj("text", body)), "application/json"|)
        ]
      )

      {_head, "upstream"} = post(tenant, "hello", ok_response("upstream"), "text/plain")

      assert_receive {:upstream_request, request}, 3_000
      [head, forwarded] = :binary.split(request, "\r\n\r\n")
      assert forwarded == ~s({"text":"hello"})
      assert declared_length(head) == byte_size(forwarded)
      # The client's name, `Content-Type`, keeps its case.
      assert head =~ "\r\nContent-Type: application/json\r\n"
      refute head =~ "text/plain"

      recorded = await_exchange(tenant.id)
      assert {_, "application/json"} = content_type_of(recorded.request)
      assert %{"headers" => original} = recorded.original_request
      assert {_, "text/plain"} = content_type_of(original)
    end

    test "a rewritten body keeps the Content-Length the client sent", %{tenant: tenant} do
      create_pipeline(tenant,
        on_receive: [script_step(:on_receive, ~s|return body .. " and more"|)]
      )

      {_head, "upstream"} = post(tenant, "hello", ok_response("upstream"), "text/plain")

      recorded = await_exchange(tenant.id)
      assert %{"headers" => original} = recorded.original_request

      assert {_, "5"} =
               Enum.find(original, fn {name, _} -> String.downcase(name) == "content-length" end)
    end

    test "a request without a Content-Type gets one", %{tenant: tenant} do
      create_pipeline(tenant,
        on_receive: [script_step(:on_receive, ~s|return body, "text/plain"|)]
      )

      raw =
        "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: 2\r\n" <>
          "Connection: close\r\n\r\nhi"

      {_head, "upstream"} = exchange(tenant, raw, ok_response("upstream"))
      assert_receive {:upstream_request, request}, 3_000
      [head, "hi"] = :binary.split(request, "\r\n\r\n")
      assert head =~ ~r/\r\nContent-Type: text\/plain(\r\n|$)/
    end

    test "an invalid content type fails the step and changes nothing", %{tenant: tenant} do
      create_pipeline(tenant,
        on_send: [
          script_step(
            :on_send,
            ~s|return "changed", "text/plain\\r\\nX-Injected: 1"|,
            "continue"
          )
        ]
      )

      {head, body} = get(tenant, ok_response(~s({"a":1})))
      assert body == ~s({"a":1})
      refute head =~ "X-Injected"
      assert head =~ ~r/\r\ncontent-type: application\/json/i

      [step] = await_execution_steps(tenant.id)

      assert %{
               "phase" => "response_body",
               "outcome" => "failed",
               "error_type" => "invalid_result",
               "error" => "invalid content type: " <> _
             } = step
    end

    test "a table result fails the step; the response goes on unchanged", %{tenant: tenant} do
      create_pipeline(tenant,
        on_send: [script_step(:on_send, "return json.decode(body)", "continue")]
      )

      {_head, body} = get(tenant, ok_response(~s({"secret":"s3cr3t"})))
      assert body == ~s({"secret":"s3cr3t"})

      [step] = await_execution_steps(tenant.id)

      assert %{
               "phase" => "response_body",
               "outcome" => "failed",
               "error_type" => "invalid_result",
               "error" => "script must return a string" <> _
             } = step
    end

    # A request step that does not read `req.body` runs in the head phase
    # (`Script.Reads`), so the forwarder holds nothing: the head, with the
    # step's write, reaches the upstream before the client has sent the
    # body.
    test "a request script that does not read the body forwards the head before the body",
         %{tenant: tenant} do
      create_pipeline(tenant,
        on_receive: [
          %{
            "plugin" => "script",
            "settings" => %{
              "language" => "lua",
              "source" => ~s|return "web"|,
              "target" => %{"in" => "request_headers", "name" => "X-Source"}
            }
          }
        ]
      )

      {:ok, upstream_listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(upstream_listener)
      parent = self()

      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(upstream_listener, 5_000)
        {head, rest} = read_head(sock)
        send(parent, {:upstream_head, head})
        send(parent, {:upstream_body, read_body(sock, rest, 11)})
        :gen_tcp.send(sock, ok_response("upstream"))
        :gen_tcp.close(sock)
      end)

      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, inbound} = :gen_tcp.accept(listener, 2_000)
      :gen_tcp.close(listener)

      task =
        Task.async(fn ->
          H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
        end)

      :ok = :gen_tcp.controlling_process(inbound, task.pid)

      :ok =
        :gen_tcp.send(
          client,
          "POST /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Content-Type: text/plain\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello"
        )

      assert_receive {:upstream_head, head}, 3_000
      assert head =~ ~r/\r\nx-source: web(\r\n|$)/i
      refute_received {:upstream_body, _}

      :ok = :gen_tcp.send(client, " world")
      assert_receive {:upstream_body, "hello world"}, 3_000

      {response_head, "upstream"} =
        client |> recv_all() |> :binary.split("\r\n\r\n") |> List.to_tuple()

      assert response_head =~ "200 OK"
      assert Task.await(task, 5_000) == :ok

      [step] = await_execution_steps(tenant.id)

      assert %{"outcome" => "applied", "summary" => %{"target" => "request header X-Source"}} =
               step

      refute Map.has_key?(step, "request_body")
    end

    # A request step that reads `req.body` runs in the body phase, after
    # the head phase: the header it writes still reaches the upstream, on
    # the head forwarded with the held body (`request_head_changes/2`).
    test "a request script that reads the body writes a request header the upstream gets",
         %{tenant: tenant} do
      create_pipeline(tenant,
        on_receive: [
          %{
            "plugin" => "script",
            "settings" => %{
              "language" => "lua",
              "source" => "return tostring(#req.body)",
              "target" => %{"in" => "request_headers", "name" => "X-Review"}
            }
          }
        ]
      )

      body = ~s({"total": 12000})
      {head, "upstream"} = post(tenant, body)

      assert head =~ "200 OK"
      assert_receive {:upstream_request, request}, 3_000
      [upstream_head, ^body] = :binary.split(request, "\r\n\r\n")
      assert upstream_head =~ ~r/\r\nx-review: 16(\r\n|$)/i
      assert declared_length(upstream_head) == byte_size(body)
    end

    test "a script that fails under continue leaves the response as it was and records why",
         %{tenant: tenant} do
      create_pipeline(tenant,
        on_send: [script_step(:on_send, "local t = nil\nreturn t.x", "continue")]
      )

      {_head, body} = get(tenant, ok_response(~s({"a":1})))
      assert body == ~s({"a":1})

      [step] = await_execution_steps(tenant.id)

      assert %{
               "phase" => "response_body",
               "outcome" => "failed",
               "error_type" => "script_error",
               "error" => "line 3: " <> _
             } = step
    end

    test "a script that fails under the default policy fails the exchange closed",
         %{tenant: tenant} do
      create_pipeline(tenant,
        on_send: [script_step(:on_send, "local t = nil\nreturn t.x")]
      )

      {head, body} = get(tenant, ok_response(~s({"a":1})))
      assert head =~ ~r/^HTTP\/1\.1 500/
      assert ~s({"error":{"code":") <> _ = body

      [step] = await_execution_steps(tenant.id)
      assert %{"outcome" => "failed", "error_type" => "script_error"} = step
    end
  end
end
