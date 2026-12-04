defmodule Alternera.Proxy.Streaming.H1RequestBodyTransformTest do
  # Request body transformations of pipelines on the H1 codec: with the
  # tenant's `body_transformations_enabled` on, the body of a request a pipeline
  # with a `body` transformation fired for is read, rewritten and forwarded
  # with a new Content-Length (`BodyRewrite`). Tests are matched on the body
  # the client sent.
  #
  # async: false — the forwarder runs in a process of its own and reads the
  # tenant's settings from the global cache.
  use Alternera.DataCase, async: false

  import Alternera.BodySpoolHelpers

  import Alternera.PipelineExecutionHelpers,
    only: [await_body_outcome: 2, await_termination: 1]

  @moduletag :use_traffic_repo

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.BodyStorage
  alias Alternera.Pipelines
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.HeldDiskBudget
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.SettingsCache
  alias Alternera.Testing.{Test, TestMatcher}

  @buffered_event [:alternera, :streaming, :body_inspection, :buffered]
  @skipped_event [:alternera, :streaming, :body_inspection, :skipped]

  setup do
    test_pid = self()
    handler_id = {:h1_request_body_transform, System.unique_integer()}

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

  defp create_mock(tenant, conditions, response) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "mock #{response}",
      type: :mock,
      enabled: true,
      priority: 100,
      conditions: conditions,
      status_code: 200,
      response_text_body: response
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
  end

  # `wait` is the most a read waits for the next bytes (`request/3`'s
  # `:timeout`).
  defp start_upstream(wait) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, max(5_000, wait)) do
        {:ok, sock} ->
          send(parent, {:upstream_request, read_request(sock, {:head, <<>>}, wait)})

          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\nupstream"
          )

          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    port
  end

  # The request as received. Until the head is in, the bytes are one binary;
  # after it, the body is kept as a list of reads with its size and its last
  # five bytes, so a 16 MiB body is not copied whole on every read (`<>` onto
  # a binary already split for its head copies it).
  defp read_request(sock, state, wait) do
    case :gen_tcp.recv(sock, 0, wait) do
      {:ok, bytes} ->
        state = take_bytes(state, bytes)
        if request_complete?(state), do: joined(state), else: read_request(sock, state, wait)

      _ ->
        joined(state)
    end
  end

  defp take_bytes({:head, acc}, bytes) do
    acc = acc <> bytes

    case :binary.split(acc, "\r\n\r\n") do
      [head, body] -> {:body, head, framing(head), [body], byte_size(body), tail(body)}
      _ -> {:head, acc}
    end
  end

  defp take_bytes({:body, head, framing, reads, size, last}, bytes),
    do: {:body, head, framing, [bytes | reads], size + byte_size(bytes), tail(last <> bytes)}

  defp tail(bytes) when byte_size(bytes) <= 5, do: bytes
  defp tail(bytes), do: binary_part(bytes, byte_size(bytes), -5)

  defp framing(head) do
    cond do
      head =~ ~r/transfer-encoding:\s*chunked/i ->
        :chunked

      match = Regex.run(~r/content-length:\s*(\d+)/i, head) ->
        String.to_integer(Enum.at(match, 1))

      true ->
        :none
    end
  end

  defp request_complete?({:head, _acc}), do: false
  defp request_complete?({:body, _head, :chunked, _reads, _size, last}), do: last == "0\r\n\r\n"
  defp request_complete?({:body, _head, :none, _reads, _size, _last}), do: true
  defp request_complete?({:body, _head, length, _reads, size, _last}), do: size >= length

  defp joined({:head, acc}), do: acc

  defp joined({:body, head, _framing, reads, _size, _last}),
    do: IO.iodata_to_binary([head, "\r\n\r\n" | Enum.reverse(reads)])

  # Options: `:stream_body`, `:failed`, `:full`, and `:timeout`, the most
  # a read waits for the next bytes (2 s; longer for a body large enough
  # that spooling it can stall a loaded machine for longer).
  defp request(tenant, raw, opts \\ []) do
    wait = Keyword.get(opts, :timeout, 2_000)
    upstream_port = start_upstream(wait)
    # For `refute_upstream_request/0`.
    send(self(), {:upstream_port, upstream_port})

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
    if body = opts[:stream_body], do: stream_body(client, body)
    response = recv_all(client, <<>>, wait)
    result = Task.await(task, wait + 1_000)
    # A request whose body failed ends the connection with the error.
    unless opts[:failed], do: assert(result == :ok)

    [head, body] = :binary.split(response, "\r\n\r\n")
    if opts[:full], do: {head, body}, else: body
  end

  # The body in 64 KiB writes, as a client streaming an upload sends it. One
  # large write is queued by the driver whole and reports nothing; a write
  # after the proxy reset the connection fails.
  defp stream_body(client, <<piece::binary-size(65_536), rest::binary>>) do
    assert :ok = :gen_tcp.send(client, piece)
    stream_body(client, rest)
  end

  defp stream_body(client, rest), do: assert(:ok = :gen_tcp.send(client, rest))

  defp recv_all(sock, acc \\ <<>>, wait \\ 2_000) do
    case :gen_tcp.recv(sock, 0, wait) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes, wait)
      {:error, _} -> acc
    end
  end

  # A POST whose body steps are refused: the head and body of the answer.
  defp refused_post(tenant, body) do
    request(
      tenant,
      "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <> body,
      full: true
    )
  end

  defp post(tenant, path, body) do
    request(
      tenant,
      "POST #{path} HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <> body
    )
  end

  defp upstream_request do
    assert_receive {:upstream_request, request}, 2_000
    request
  end

  # The last `request/3`'s upstream was sent nothing, proved without a quiet
  # window. `request/3` returns once the forwarder has ended, so a connection
  # it opened upstream is already in the listener's queue; the upstream
  # accepts one connection, in the order they arrived. A sentinel request of
  # the test's own is what it reads only if the forwarder never connected.
  defp refute_upstream_request do
    port = last_upstream_port(nil)
    assert port, "no request/3 in this test"
    {:ok, sentinel} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(sentinel, "GET /sentinel HTTP/1.1\r\n\r\n")
    assert_receive {:upstream_request, request}, 2_000

    assert String.starts_with?(request, "GET /sentinel "),
           "the upstream was sent a request: #{inspect(request, limit: 200)}"

    :gen_tcp.close(sentinel)
  end

  defp last_upstream_port(last) do
    receive do
      {:upstream_port, port} -> last_upstream_port(port)
    after
      0 -> last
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

  defp split(upstream) do
    [head, body] = :binary.split(upstream, "\r\n\r\n")
    {head, body}
  end

  defp declared_length(head) do
    [_, n] = Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head)
    String.to_integer(n)
  end

  defp await_recorded_exchange(tenant_id, attempts \\ 150) do
    result =
      Alternera.TrafficRepo.query(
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

  describe "body transformations off" do
    test "with Bypass the body goes through untouched; the pipeline's other transformations apply",
         %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [
          %{"type" => "headers", "add" => %{"x-pipelined" => "yes"}},
          body_op("append", %{"value" => "!"})
        ],
        %{over_limit: "bypass"}
      )

      assert post(tenant, "/orders", "hello") == "upstream"

      {head, body} = split(upstream_request())
      assert head =~ "x-pipelined: yes"
      assert body == "hello"
      refute_receive {:buffered, _}, 50
    end

    test "with Refuse (the default) the body step fails body_unavailable and the request fails closed",
         %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])

      {head, answer} = refused_post(tenant, "hello")

      assert head =~ ~r/^HTTP\/1.1 502/
      assert ~s({"error":{"code":") <> _ = answer
      refute_upstream_request()

      assert {%{"status" => "failed"}, summary, false} = await_body_outcome(tenant.id, :request)

      assert [%{"request_body" => %{"outcome" => "failed", "error_type" => "body_unavailable"}}] =
               summary["steps"]
    end

    test "a request without a body is not refused", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])

      assert request(
               tenant,
               "GET /orders HTTP/1.1\r\nHost: {upstream}\r\nConnection: close\r\n\r\n"
             ) == "upstream"

      _get = upstream_request()

      # Nor is an empty one (`Content-Length: 0`).
      assert post(tenant, "/orders", "") == "upstream"
      assert {_head, ""} = split(upstream_request())
    end
  end

  describe "body transformations on" do
    test "a text transformation is forwarded with a new Content-Length", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => " world"}),
        @holds
      ])

      tenant = allow_transformations(tenant)

      assert post(tenant, "/orders", "hello") == "upstream"

      {head, body} = split(upstream_request())
      assert body == "hello world"
      assert declared_length(head) == byte_size("hello world")
      # The client's header name keeps its case.
      assert head =~ "Content-Length: 11"

      # The recording keeps the body the client sent, and the rewritten one
      # next to it.
      recorded = await_recorded_exchange(tenant.id)
      assert recorded.request == "hello"

      assert %{
               "request" => %{
                 "storage_type" => "inline_text",
                 "text" => "hello world",
                 "size" => 11
               }
             } =
               recorded.rewritten
    end

    # The head is rebuilt twice, by the header step and then for the new
    # body, each time from the spelling map `put_request_head/3` keeps on
    # `parsed`: the upstream gets the client's names as the client wrote
    # them, and the step's as the step wrote it.
    test "a header step and a body rewrite keep every name's spelling", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        %{"type" => "headers", "set" => %{"X-Step-Added" => "yes"}},
        body_op("append", %{"value" => " world"}),
        @holds
      ])

      tenant = allow_transformations(tenant)

      raw =
        "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nX-Mixed-Case: 1\r\n" <>
          "Content-Length: 5\r\nConnection: close\r\n\r\nhello"

      assert request(tenant, raw) == "upstream"

      {head, body} = split(upstream_request())
      assert body == "hello world"
      assert head =~ "\r\nX-Mixed-Case: 1"
      assert head =~ "\r\nX-Step-Added: yes"
      assert head =~ "\r\nContent-Length: 11"
      refute head =~ "x-mixed-case"
    end

    # F46: the head phase records a body step as skipped; the body phase's
    # outcome replaces that placeholder, so the execution says it ran.
    test "a body step that ran is recorded with the body phase's outcome", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => " world"}),
        @holds
      ])

      tenant = allow_transformations(tenant)

      assert post(tenant, "/orders", "hello") == "upstream"

      assert {%{"status" => "applied"}, summary, true} = await_body_outcome(tenant.id, :request)

      assert [%{"outcome" => "applied", "request_body" => %{"outcome" => "applied"}} | _] =
               summary["steps"]
    end

    # The pipeline's body index setting, and whether the body phase built
    # one, go on the execution for both sides.
    test "the execution records how each body was indexed", %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => " "}), @holds],
        %{request_body_index: "always"}
      )

      tenant = allow_transformations(tenant)
      body = ~s({"order":{"id":7}})

      request(
        tenant,
        "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
      )

      assert {%{"status" => "applied"}, summary, true} = await_body_outcome(tenant.id, :request)

      assert summary["body_index"] == %{
               "request" => %{"setting" => "always", "built" => "json"},
               "response" => %{"setting" => "auto", "built" => "no_body_steps"}
             }

      # A request without a body: its steps did not run, and it says why.
      Alternera.Repo.query!("DELETE FROM pipeline_executions WHERE tenant_id = $1", [
        Ecto.UUID.dump!(tenant.id)
      ])

      request(
        tenant,
        "GET /orders HTTP/1.1\r\nHost: {upstream}\r\nConnection: close\r\n\r\n"
      )

      assert {%{"status" => "skipped"}, summary, true} = await_body_outcome(tenant.id, :request)
      assert summary["body_index"]["request"] == %{"setting" => "always", "built" => "no_body"}
    end

    # F29: `Content-Length: 0` declares a body, an empty one, so the steps
    # run on it; a request with no framing header has none and they are
    # skipped.
    test "an empty body (Content-Length: 0) is one the steps run on", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => "!"}),
        @holds
      ])

      tenant = allow_transformations(tenant)

      assert post(tenant, "/orders", "") == "upstream"
      {head, body} = split(upstream_request())
      assert body == "!"
      assert declared_length(head) == 1

      assert request(
               tenant,
               "GET /orders HTTP/1.1\r\nHost: {upstream}\r\nConnection: close\r\n\r\n"
             ) == "upstream"

      {head, body} = split(upstream_request())
      assert body == ""
      refute head =~ ~r/content-length/i
    end

    test "a chunked body is forwarded with a Content-Length instead", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("json_set", %{"field" => "kind", "value" => ~s("rewritten")})
      ])

      tenant = allow_transformations(tenant)

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
                 "Connection: close\r\n\r\n" <>
                 "8\r\n{\"kind\":\r\n6\r\n\"old\"}\r\n0\r\n\r\n"
             ) == "upstream"

      {head, body} = split(upstream_request())
      refute head =~ ~r/transfer-encoding/i
      assert body == ~s({"kind":"rewritten"})
      assert declared_length(head) == byte_size(body)
    end

    test "a compressed body is decoded, rewritten and compressed again", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("json_remove", %{"field" => "secret"})
      ])

      tenant = allow_transformations(tenant)
      gzipped = :zlib.gzip(~s({"keep":1,"secret":"s"}))

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Encoding: gzip\r\n" <>
                 "Content-Length: #{byte_size(gzipped)}\r\nConnection: close\r\n\r\n" <> gzipped
             ) == "upstream"

      {head, body} = split(upstream_request())
      assert head =~ ~r/content-encoding: gzip/i
      assert declared_length(head) == byte_size(body)
      assert :zlib.gunzip(body) == ~s({"keep":1})
    end

    test "with Bypass, a body over the cap goes through untouched", %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"}), @holds],
        %{over_limit: "bypass"}
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      body = String.duplicate("x", 32)

      assert post(tenant, "/orders", body) == "upstream"

      {head, forwarded} = split(upstream_request())
      assert forwarded == body
      assert declared_length(head) == 32
    end

    test "with Refuse, a body over the tenant's cap is answered 413 before it is read", %{
      tenant: tenant
    } do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("append", %{"value" => "!"}),
        @holds
      ])

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})

      {head, answer} = refused_post(tenant, String.duplicate("x", 32))

      assert head =~ ~r/^HTTP\/1.1 413/
      assert ~s({"error":{"code":") <> _ = answer
      refute_upstream_request()

      assert {%{"status" => "failed", "error" => message}, summary, false} =
               await_body_outcome(tenant.id, :request)

      assert message == "the request body is over the tenant's body inspection cap of 8 bytes"

      assert [%{"request_body" => %{"outcome" => "failed", "error_type" => "body_too_large"}} | _] =
               summary["steps"]
    end

    test "a body over the tenant's cap but under a pipeline's limit is rewritten", %{
      tenant: tenant
    } do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"}), @holds],
        %{
          body_max_bytes: 64,
          over_limit: "bypass"
        }
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      body = String.duplicate("x", 32)

      assert post(tenant, "/orders", body) == "upstream"

      {head, forwarded} = split(upstream_request())
      assert forwarded == body <> "!"
      assert declared_length(head) == 33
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
      body = String.duplicate("x", 32)

      assert post(tenant, "/orders", body) == "upstream"
      assert {_head, ^body} = split(upstream_request())

      assert {%{"status" => "skipped", "reason" => "body over the limit"}, _summary, _} =
               await_body_outcome(tenant.id, :request)
    end

    test "a body over a refusing pipeline's limit is answered 413 before it is read", %{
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
      body = String.duplicate("x", 32)

      {head, answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: 32\r\n" <>
            "Connection: close\r\n\r\n" <> body,
          full: true
        )

      assert head =~ ~r/^HTTP\/1.1 413/
      assert ~s({"error":{"code":") <> _ = answer
      refute_upstream_request()

      assert {%{"status" => "failed"}, summary, false} = await_body_outcome(tenant.id, :request)

      assert [%{"request_body" => %{"outcome" => "failed", "error_type" => "body_too_large"}}] =
               summary["steps"]
    end

    # D-9 (spec 047): the refusal leaves the upload unread. Closed plainly,
    # the connection was reset under the client still writing it, and the
    # client lost the 413; the lingering close drains it first.
    test "a client still writing a large body over the limit reads the 413", %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"})],
        %{body_max_bytes: 1024}
      )

      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      size = 6 * 1024 * 1024

      {head, _answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: #{size}\r\n\r\n",
          full: true,
          stream_body: :binary.copy("x", size)
        )

      assert head =~ ~r/^HTTP\/1.1 413/
      assert head =~ ~r/\r\nconnection: close/i
      refute_upstream_request()
    end

    test "a chunked body that crosses a refusing pipeline's limit is answered 413", %{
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

      {head, _answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
            "Connection: close\r\n\r\n" <>
            "10\r\n0123456789abcdef\r\n10\r\n0123456789abcdef\r\n0\r\n\r\n",
          full: true
        )

      assert head =~ ~r/^HTTP\/1.1 413/
      refute_upstream_request()
    end

    test "On error answers a refused body", %{tenant: tenant} do
      on_error = [
        %{
          "plugin" => "respond",
          "settings" => %{"status" => "${error.status}", "body" => "too big: ${error.type}"}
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

      {head, answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: 32\r\n" <>
            "Connection: close\r\n\r\n" <> String.duplicate("x", 32),
          full: true
        )

      assert head =~ ~r/^HTTP\/1.1 413/
      assert answer == "too big: body_too_large"
    end

    test "with Bypass, a body the held-bytes budget cannot take goes through, recorded as such",
         %{tenant: tenant} do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"}), @holds],
        %{over_limit: "bypass"}
      )

      tenant = allow_transformations(tenant)
      with_held_bytes_limit(4)

      assert post(tenant, "/orders", "hello world") == "upstream"
      assert {_head, "hello world"} = split(upstream_request())

      assert {%{"status" => "skipped", "reason" => "held-bytes budget"}, _summary, _} =
               await_body_outcome(tenant.id, :request)
    end

    test "a JSON transformation of a body that is not JSON leaves it as it is", %{
      tenant: tenant
    } do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("json_set", %{"field" => "a", "value" => "1"})
      ])

      tenant = allow_transformations(tenant)

      assert post(tenant, "/orders", "plain text") == "upstream"
      assert {_head, "plain text"} = split(upstream_request())
    end

    test "a request the pipeline does not match is not read", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant)

      assert post(tenant, "/invoices", "hello") == "upstream"
      assert {_head, "hello"} = split(upstream_request())
    end

    test "tests are matched on the body the client sent", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("replace", %{"value" => "other"})
      ])

      create_mock(
        tenant,
        %{"1" => path_condition("/orders"), "2" => body_condition("needle")},
        "mock"
      )

      tenant =
        allow_transformations(tenant, %{body_matching_enabled: true, body_match_max_bytes: 1_024})

      assert post(tenant, "/orders", "a needle") == "mock"
      assert post(tenant, "/orders", "hay") == "upstream"
      assert {_head, "other"} = split(upstream_request())
    end
  end

  # Over the exchange's spool threshold a held body is written to the body
  # storage directory while the steps run (`Proxy.BodySpool`), and the file
  # is gone once the exchange is done.
  describe "a body over the spool threshold" do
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

    test "is spooled while the steps run, rewritten, and the file is gone after", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      body = :binary.copy("x", 200_000)

      assert post(tenant, "/orders", body) == "upstream"

      {head, forwarded} = split(upstream_request())
      assert forwarded == body <> "!"
      assert declared_length(head) == 200_001

      assert_received {:spilled, %{path: path, record_id: record_id}}
      assert record_id =~ "-held-request"
      assert BodyStorage.held_file?(path), path
      # The steps' body went on from the file the runner wrote it out to
      # (`Runner`'s `settle_body/3`), gone after as well.
      assert_received {:spilled, %{record_id: edited_id}}
      assert edited_id =~ "-held-request-edited-"
      refute File.exists?(path)
      assert_no_held_files(scratch)
    end

    test "a body the steps leave as it was is forwarded from the file byte for byte", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("json_remove", %{"field" => "missing"})])
      body = ~s({"data":") <> :binary.copy("y", 200_000) <> ~s("})

      assert post(tenant, "/orders", body) == "upstream"

      {head, forwarded} = split(upstream_request())
      assert forwarded == body
      assert declared_length(head) == byte_size(body)
      assert_received {:spilled, _}
      assert_no_held_files(scratch)
    end

    test "a chunked body over the threshold is spooled and forwarded with a Content-Length", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      chunk = :binary.copy("z", 50_000)
      framed = String.duplicate("C350\r\n" <> chunk <> "\r\n", 4) <> "0\r\n\r\n"

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
                 "Connection: close\r\n\r\n" <> framed
             ) == "upstream"

      {head, forwarded} = split(upstream_request())
      refute head =~ ~r/transfer-encoding/i
      assert forwarded == String.duplicate(chunk, 4) <> "!"
      assert declared_length(head) == 200_001
      assert_received {:spilled, _}
      assert_no_held_files(scratch)
    end

    test "with Bypass, a chunked body over the limit goes on from its spool's file", %{
      tenant: tenant,
      scratch: scratch
    } do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"}), @holds],
        %{body_max_bytes: 100_000, over_limit: "bypass"}
      )

      tenant =
        allow_transformations(tenant, %{
          spool_threshold_bytes: 65_536,
          body_inspect_max_bytes: 1024
        })

      chunks = for c <- ~w(a b c d), do: :binary.copy(c, 40_000)
      framed = Enum.map_join(chunks, &("9C40\r\n" <> &1 <> "\r\n")) <> "0\r\n\r\n"

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
                 "Connection: close\r\n\r\n" <> framed
             ) == "upstream"

      # The held start (spilled to a file) went first, then the rest from
      # the socket, in order and unchanged.
      {_head, forwarded} = split(upstream_request())
      assert dechunk(forwarded) == Enum.join(chunks)
      assert_received {:spilled, _}
      assert_no_held_files(scratch)
    end

    # A limit above the 16 MiB a bypass once had to stay under: the held
    # start, past 16 MiB, goes on from the spool's file, never read whole.
    test "with Bypass and a limit above 16 MiB, a body over it goes on from its spool's file",
         %{tenant: tenant, scratch: scratch} do
      limit = 16_777_216 + 1

      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"}), @holds],
        %{body_max_bytes: limit, over_limit: "bypass"}
      )

      tenant =
        allow_transformations(tenant, %{
          spool_threshold_bytes: 65_536,
          body_inspect_max_bytes: 1024
        })

      chunks = for i <- 0..259, do: :binary.copy(<<?a + rem(i, 26)>>, 65_536)
      framed = Enum.map_join(chunks, &("10000\r\n" <> &1 <> "\r\n")) <> "0\r\n\r\n"

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
                 "Connection: close\r\n\r\n" <> framed,
               timeout: 15_000
             ) == "upstream"

      {_head, forwarded} = split(upstream_request())
      assert dechunk(forwarded) == Enum.join(chunks)

      # The body was held, spilled to this tenant's request spool, and
      # crossed the limit: the steps were skipped for it.
      tenant_id = tenant.id
      assert_received {:spilled, %{tenant_id: ^tenant_id, record_id: record_id}}
      assert record_id =~ "-held-request"

      assert {%{"status" => "skipped", "reason" => "body over the limit"}, _summary, _} =
               await_body_outcome(tenant.id, :request)

      assert_no_held_files(scratch)
    end

    test "a gzip body is decoded into a spool of its own", %{tenant: tenant, scratch: scratch} do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      plain = :binary.copy("abcdefgh", 25_000)
      gzipped = :zlib.gzip(plain)

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Encoding: gzip\r\n" <>
                 "Content-Length: #{byte_size(gzipped)}\r\nConnection: close\r\n\r\n" <>
                 gzipped
             ) == "upstream"

      {_head, forwarded} = split(upstream_request())
      assert :zlib.gunzip(forwarded) == plain <> "!"
      assert_received {:spilled, %{path: spool_path, record_id: record_id}}
      assert record_id =~ "-held-request-decoded"
      assert BodyStorage.held_file?(spool_path), spool_path
      assert_no_held_files(scratch)
    end

    # A body that does not shrink much compresses into a spool of its own
    # (`BodySpool.open_encoded/1`), sent from its file and gone after.
    test "a gzip body compressed again past the threshold is sent from a file", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      plain = Base.encode16(:crypto.strong_rand_bytes(150_000))
      gzipped = :zlib.gzip(plain)

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Encoding: gzip\r\n" <>
                 "Content-Length: #{byte_size(gzipped)}\r\nConnection: close\r\n\r\n" <>
                 gzipped
             ) == "upstream"

      {_head, forwarded} = split(upstream_request())
      assert :zlib.gunzip(forwarded) == plain <> "!"
      assert_encoded_spill(:request)
      assert_no_held_files(scratch)
    end

    # The JSON action cannot stream, so the body is held (an append alone
    # would stream: no body is over an unlimited limit, D-10).
    test "a pipeline without a limit (0) holds a body past the tenant's cap", %{
      tenant: tenant,
      scratch: scratch
    } do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("json_remove", %{"field" => "missing"}), body_op("append", %{"value" => "!"})],
        %{
          body_max_bytes: 0
        }
      )

      tenant =
        allow_transformations(tenant, %{
          spool_threshold_bytes: 65_536,
          body_inspect_max_bytes: 1024
        })

      body = :binary.copy("u", 300_000)
      assert post(tenant, "/orders", body) == "upstream"

      {head, forwarded} = split(upstream_request())
      assert forwarded == body <> "!"
      assert declared_length(head) == 300_001
      assert_received {:spilled, _}
      assert_no_held_files(scratch)
    end

    test "a spooled body whose content type alone changed is recorded by its file", %{
      tenant: tenant,
      scratch: scratch
    } do
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "retype #{System.unique_integer([:positive])}",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        continue: true,
        conditions: [path_condition("/orders")],
        body_max_bytes: 1_048_576,
        on_receive: [
          %{"plugin" => "script", "settings" => %{"source" => ~s|return req.body, "text/csv"|}}
        ]
      })

      Pipelines.Engine.clear_cache(tenant.id)
      Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
      Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

      # A large body is kept as a file only for a host on the file-storage
      # list, the rewritten copy as the original.
      tenant =
        allow_transformations(tenant, %{
          spool_threshold_bytes: 65_536,
          save_large_payload_to_file_domains: ["127.0.0.1"]
        })

      body = :binary.copy("x", 200_000)

      assert post(tenant, "/orders", body) == "upstream"
      {head, forwarded} = split(upstream_request())
      assert forwarded == body
      assert head =~ ~r/content-type: text\/csv/i

      recorded = await_recorded_exchange(tenant.id)

      assert %{"request" => %{"storage_type" => "file", "file_path" => path, "size" => 200_000}} =
               recorded.rewritten

      assert File.read!(path) == body
      assert_no_held_files(scratch)
    end

    test "with Bypass, a spool that cannot write bypasses the steps and sends the bytes untouched",
         %{tenant: tenant, scratch: scratch} do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})], "bypass")
      break_storage(scratch)
      body = :binary.copy("x", 200_000)

      assert post(tenant, "/orders", body) == "upstream"
      assert {_head, ^body} = split(upstream_request())

      assert {%{"status" => "skipped", "reason" => "spool failed"}, _summary, _} =
               await_body_outcome(tenant.id, :request)
    end
  end

  # No hold is larger than the instance's ceiling on one held body
  # (`HeldDiskBudget.body_max_bytes/0`): a pipeline's limit of 0 holds up
  # to it, and a body past it is refused whatever On error answers.
  describe "the instance's ceiling on a held body" do
    setup do
      before = Application.get_env(:alternera, :proxy, [])

      Application.put_env(
        :alternera,
        :proxy,
        Keyword.put(before, :held_body_max_bytes, 100_000)
      )

      on_exit(fn -> Application.put_env(:alternera, :proxy, before) end)
      spool_storage()
    end

    defp ceiling_pipeline(tenant, extra) do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("json_remove", %{"field" => "missing"})],
        Map.merge(%{body_max_bytes: 0}, extra)
      )

      allow_transformations(tenant, %{spool_threshold_bytes: 65_536, body_inspect_max_bytes: 1024})
    end

    test "a declared body past it is answered 413, even when On error answers 200", %{
      tenant: tenant
    } do
      tenant =
        ceiling_pipeline(tenant, %{
          on_error: [%{"plugin" => "respond", "settings" => %{"status" => "200", "body" => "ok"}}]
        })

      {head, _answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: 150000\r\n" <>
            "Connection: close\r\n\r\n" <> :binary.copy("x", 150_000),
          full: true
        )

      assert head =~ ~r/^HTTP\/1.1 413/
      refute_upstream_request()
    end

    test "a chunked body that crosses it is answered 413 and its spool removed", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = ceiling_pipeline(tenant, %{})
      chunk = :binary.copy("x", 40_000)
      chunked = "9C40\r\n" <> chunk <> "\r\n"

      {head, _answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
            "Connection: close\r\n\r\n" <> chunked <> chunked <> chunked <> "0\r\n\r\n",
          full: true
        )

      assert head =~ ~r/^HTTP\/1.1 413/
      assert head =~ ~r/\r\nconnection: close/i
      refute_upstream_request()
      assert_no_held_files(scratch)
    end

    test "a body under it is held as before", %{tenant: tenant, scratch: scratch} do
      tenant = ceiling_pipeline(tenant, %{})
      body = ~s({"a":") <> :binary.copy("u", 80_000) <> ~s("})

      assert post(tenant, "/orders", body) == "upstream"
      assert {_head, ^body} = split(upstream_request())
      assert_no_held_files(scratch)
    end
  end

  # Spool files claim the instance's disk budget (`HeldDiskBudget`) as they
  # grow; a full budget is the instance's load, so a request refused for it
  # is answered 503 with a Retry-After.
  describe "the disk budget for held bodies" do
    setup do
      before = HeldDiskBudget.set_limit(1)
      on_exit(fn -> HeldDiskBudget.set_limit(before) end)
      spool_storage()
    end

    test "with Refuse, a body the budget cannot take is answered 503 with Retry-After", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])

      {head, _answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: 200000\r\n" <>
            "Connection: close\r\n\r\n" <> :binary.copy("x", 200_000),
          full: true
        )

      assert head =~ ~r/^HTTP\/1.1 503/
      assert head =~ ~r/\r\nretry-after: 2\r\n/i
      refute_upstream_request()
      assert_no_held_files(scratch)
    end

    test "with Bypass, the body goes through untouched, recorded as such", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})], "bypass")
      body = :binary.copy("x", 200_000)

      assert post(tenant, "/orders", body) == "upstream"
      assert {_head, ^body} = split(upstream_request())

      assert {%{"status" => "skipped", "reason" => "held-disk budget"}, _summary, _} =
               await_body_outcome(tenant.id, :request)

      assert_no_held_files(scratch)
    end
  end

  # A request whose body steps all stream (`Runner.plan_body/4`) is not
  # held: its head goes upstream at once, chunked, and the body passes
  # through the steps as the client sends it.
  describe "a request whose steps all stream" do
    # An upstream that tells the test each piece of the request it reads,
    # then answers once the chunked body is complete.
    defp start_reporting_upstream do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      parent = self()

      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        request = report_until_complete(sock, parent, {:head, <<>>})
        send(parent, {:upstream_request, request})

        :gen_tcp.send(
          sock,
          "HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\nupstream"
        )

        :gen_tcp.close(sock)
      end)

      port
    end

    defp report_until_complete(sock, parent, state) do
      if request_complete?(state) do
        joined(state)
      else
        case :gen_tcp.recv(sock, 0, 3_000) do
          {:ok, bytes} ->
            send(parent, {:upstream_part, bytes})
            report_until_complete(sock, parent, take_bytes(state, bytes))

          _ ->
            joined(state)
        end
      end
    end

    defp open_client(tenant, upstream_port) do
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

      {client, task, "127.0.0.1:#{upstream_port}"}
    end

    defp await_upstream_part(pattern, acc \\ <<>>) do
      if String.contains?(acc, pattern) do
        acc
      else
        receive do
          {:upstream_part, bytes} -> await_upstream_part(pattern, acc <> bytes)
        after
          2_000 -> flunk("the upstream never got #{inspect(pattern)}: #{inspect(acc)}")
        end
      end
    end

    test "goes upstream chunked as the client sends it", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [
        body_op("prepend", %{"value" => "<"}),
        body_op("append", %{"value" => ">"})
      ])

      tenant = allow_transformations(tenant)
      {client, task, host} = open_client(tenant, start_reporting_upstream())

      :ok =
        :gen_tcp.send(
          client,
          "POST /orders HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 10\r\n" <>
            "Connection: close\r\n\r\nfirst"
        )

      # The head and the first part reach the upstream before the client
      # sent the rest.
      early = await_upstream_part("first")
      [head, _] = :binary.split(early, "\r\n\r\n")
      assert head =~ ~r/transfer-encoding: chunked/i
      refute head =~ ~r/content-length/i

      :ok = :gen_tcp.send(client, "-last")
      assert recv_all(client) =~ "upstream"
      assert Task.await(task, 3_000) == :ok

      {_head, body} = split(upstream_request())
      assert dechunk(body) == "<first-last>"

      recorded = await_recorded_exchange(tenant.id)
      assert recorded.request == "first-last"
      assert %{"request" => %{"text" => "<first-last>"}} = recorded.rewritten
    end

    # The spool keeping the body as sent has spilled to a file by then: a
    # client that leaves mid-body must not leave it behind.
    test "a client that leaves mid-body leaves no file", %{tenant: tenant} do
      %{scratch: scratch} = spool_storage()
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant, %{spool_threshold_bytes: 65_536})
      {client, task, host} = open_client(tenant, start_reporting_upstream())

      :ok =
        :gen_tcp.send(
          client,
          "POST /orders HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 300000\r\n" <>
            "Connection: close\r\n\r\n" <> :binary.copy("p", 200_000)
        )

      await_upstream_part(String.duplicate("p", 100))
      assert_receive {:spilled, %{path: spool_path, record_id: record_id}}, 2_000
      assert record_id =~ "-held-streamed-request"
      assert BodyStorage.held_file?(spool_path), spool_path
      :ok = :gen_tcp.close(client)

      Task.await(task, 3_000)
      assert_no_held_files(scratch)
    end

    # The same spool, kept for the recording of a request that completes, is
    # released once the exchange is recorded, whether the response goes
    # through as it came or a response step streams it too.
    for {label, response_ops} <- [
          {"as it came", []},
          {"through a response step", [%{"type" => "body", "action" => "append", "value" => "?"}]}
        ] do
      test "an answered request leaves no file, its response #{label}", %{tenant: tenant} do
        %{scratch: scratch} = spool_storage()

        create_pipeline(
          tenant,
          [path_condition("/orders")],
          [body_op("append", %{"value" => "!"})],
          %{response_transformations: unquote(Macro.escape(response_ops))}
        )

        tenant = allow_transformations(tenant, %{spool_threshold_bytes: 65_536})
        {client, task, host} = open_client(tenant, start_reporting_upstream())

        :ok =
          :gen_tcp.send(
            client,
            "POST /orders HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 300000\r\n" <>
              "Connection: close\r\n\r\n" <> :binary.copy("p", 300_000)
          )

        assert_receive {:spilled, %{record_id: record_id}}, 2_000
        assert record_id =~ "-held-streamed-request"
        assert recv_all(client) =~ "upstream"

        Task.await(task, 3_000)
        assert_no_held_files(scratch)
      end
    end

    # The whole body has gone upstream, then the upstream fails: the spool
    # goes with the 502's recording, as it does with an answer's.
    test "a request whose upstream fails after the body leaves no file", %{tenant: tenant} do
      %{scratch: scratch} = spool_storage()
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant, %{spool_threshold_bytes: 65_536})
      {client, task, host} = open_client(tenant, start_resetting_upstream("0\r\n\r\n"))

      :ok =
        :gen_tcp.send(
          client,
          "POST /orders HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 300000\r\n" <>
            "Connection: close\r\n\r\n" <> :binary.copy("p", 300_000)
        )

      assert_receive {:spilled, %{record_id: record_id}}, 2_000
      assert record_id =~ "-held-streamed-request"
      assert recv_all(client) =~ "HTTP/1.1 502"

      Task.await(task, 3_000)
      assert_no_held_files(scratch)
    end

    # A client body that breaks off partway cannot be taken back from the
    # upstream; the client is told its body was bad.
    test "a client array that breaks off partway gets a 400", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [], %{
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

      tenant = allow_transformations(tenant)
      body = ~s([{"Id":1},{"Id" 2}])

      {head, response} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: #{byte_size(body)}\r\n" <>
            "Connection: close\r\n\r\n" <> body,
          full: true,
          failed: true
        )

      assert head =~ "HTTP/1.1 400"
      assert response =~ "a pipeline step could not read the request body"

      {outcome, summary, success} = await_body_outcome(tenant.id, :request)
      refute success
      # The step's entry from the request head gains its body phase's outcome.
      assert [%{"request_body" => %{"outcome" => "failed", "error_type" => "malformed_body"}}] =
               summary["steps"]

      assert %{"status" => "failed"} = outcome

      assert %{
               termination: "proxy_refused",
               termination_reason: "request_framing",
               termination_phase: "request_body"
             } = await_termination(tenant.id)
    end

    # The step failed on its own account: the exchange fails closed, as a
    # held body's failure does, and blames the pipeline (D-12).
    test "a record script error mid-body fails closed and records the step failed", %{
      tenant: tenant
    } do
      create_pipeline(tenant, [path_condition("/orders")], [], %{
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

      tenant = allow_transformations(tenant)
      body = ~s([{"Id":1},{"Id":2},{"Id":3}])

      {head, response} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: #{byte_size(body)}\r\n" <>
            "Connection: close\r\n\r\n" <> body,
          full: true,
          failed: true
        )

      # The pipeline error answer, as a held body's failure gets it (R7).
      assert head =~ "HTTP/1.1 500"
      assert head =~ "Content-Type: application/json"
      assert head =~ "Content-Language: en"
      assert response =~ ~s({"error":{"code":"script_error","message":"A pipeline script failed.")
      refute response =~ "record 2"

      {outcome, summary, success} = await_body_outcome(tenant.id, :request)
      refute success

      assert [
               %{
                 "request_body" =>
                   %{"outcome" => "failed", "error_type" => "script_error"} = entry
               }
             ] =
               summary["steps"]

      assert entry["error"] =~ "record 2"
      assert %{"status" => "failed"} = outcome

      assert %{"type" => "script_error"} = summary["error"]

      assert %{
               termination: "proxy_error",
               termination_reason: "pipeline_failed",
               termination_phase: "request_body"
             } = await_termination(tenant.id)
    end

    test "a chunked body is re-chunked through the steps", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant)

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
                 "Connection: close\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n"
             ) == "upstream"

      {head, body} = split(upstream_request())
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(body) == "abcde!"
    end

    test "is not held: over the tenant's cap it is still changed", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant, %{body_inspect_max_bytes: 8})
      body = String.duplicate("x", 32)

      assert post(tenant, "/orders", body) == "upstream"
      {_head, forwarded} = split(upstream_request())
      assert dechunk(forwarded) == body <> "!"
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
      body = String.duplicate("x", 32)

      assert post(tenant, "/orders", body) == "upstream"
      {head, forwarded} = split(upstream_request())
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(forwarded) == body <> "!"
    end

    test "an HTTP/1.0 request is held and sent with a length", %{tenant: tenant} do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant)

      assert request(
               tenant,
               "POST /orders HTTP/1.0\r\nHost: {upstream}\r\nContent-Length: 5\r\n\r\nhello"
             ) == "upstream"

      {head, body} = split(upstream_request())
      refute head =~ ~r/transfer-encoding/i
      assert body == "hello!"
      assert declared_length(head) == 6
    end

    test "a body read to match on is held", %{tenant: tenant} do
      create_pipeline(tenant, [body_condition("hello")], [body_op("append", %{"value" => "!"})])

      tenant =
        allow_transformations(tenant, %{body_matching_enabled: true, body_match_max_bytes: 1_024})

      assert post(tenant, "/orders", "hello") == "upstream"
      {head, body} = split(upstream_request())
      assert body == "hello!"
      assert declared_length(head) == 6
    end

    # An upstream that tells the test of each connection, reads until it has
    # seen `seen`, then resets the connection without answering. A connection
    # that opens with "sentinel" is the test's own (`connections_before_sentinel/1`).
    defp start_resetting_upstream(seen) do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      parent = self()
      spawn_link(fn -> reset_each(listener, parent, seen) end)
      port
    end

    defp reset_each(listener, parent, seen) do
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          send(parent, :upstream_connection)
          read = read_until(sock, seen, <<>>)
          if String.starts_with?(read, "sentinel"), do: send(parent, :upstream_sentinel)
          :ok = :inet.setopts(sock, linger: {true, 0})
          :gen_tcp.close(sock)
          reset_each(listener, parent, seen)

        {:error, _} ->
          :ok
      end
    end

    defp read_until(sock, seen, acc) do
      if String.contains?(acc, seen) do
        acc
      else
        case :gen_tcp.recv(sock, 0, 2_000) do
          {:ok, bytes} -> read_until(sock, seen, acc <> bytes)
          {:error, _} -> acc
        end
      end
    end

    # The connections the upstream accepted that the test has not counted yet,
    # without a quiet window: the test dials a sentinel connection of its own,
    # and the listener accepts in the order the connections arrived, so every
    # earlier connection's `:upstream_connection` comes before the sentinel's
    # (one process's messages keep their order). The sentinel's own is not
    # counted.
    defp connections_before_sentinel(port, seen) do
      {:ok, sentinel} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      :ok = :gen_tcp.send(sentinel, "sentinel " <> seen)
      assert_receive :upstream_sentinel, 2_000
      :gen_tcp.close(sentinel)
      count_received(:upstream_connection, 0) - 1
    end

    defp count_received(message, n) do
      receive do
        ^message -> count_received(message, n + 1)
      after
        0 -> n
      end
    end

    # S9: a streamed body is not kept, so it cannot be sent again. Under a
    # policy that retries every method, an upstream that resets once the body
    # began sees one connection, and the client gets no answer from a second
    # attempt. (A held body is not re-sent here either: the retry sites act
    # before the body goes out. This pins that a streamed body stays so.)
    test "a request whose upstream resets after the body began is not retried", %{
      tenant: tenant
    } do
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant, %{retry_policy: :all_methods})
      upstream_port = start_resetting_upstream("first")
      {client, task, host} = open_client(tenant, upstream_port)

      :ok =
        :gen_tcp.send(
          client,
          "POST /orders HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 10\r\n" <>
            "Connection: close\r\n\r\nfirst"
        )

      assert_receive :upstream_connection, 2_000
      Process.sleep(100)
      _ = :gen_tcp.send(client, "-last")

      response = recv_all(client)
      refute response =~ "HTTP/1.1 200"
      Task.await(task, 3_000)
      # The forwarder has ended, so any second attempt has dialed by now.
      assert connections_before_sentinel(upstream_port, "first") == 0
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
