defmodule Alternera.H1RequestBodyTransformHelpers do
  @moduledoc """
  What the tests of request body transformations on the H1 codec share
  (`Proxy.Streaming.H1RequestBodyTransformTest` and its serial sibling
  `H1RequestBodyHeldTest`): tenant settings, pipelines and mocks, upstreams
  that report what they read, and requests through `H1PoolForwarder` served
  in a `Task.async` of the test, so it reads the test's own settings cache
  and reaches its sandbox.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `Alternera.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Pipelines
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.SettingsCache
  alias Alternera.Testing.{Test, TestMatcher}

  @body_inspection_events [
    [:alternera, :streaming, :body_inspection, :buffered],
    [:alternera, :streaming, :body_inspection, :skipped]
  ]

  @doc """
  Sends the calling test `{:buffered, metadata}` and `{:skipped, metadata}`
  for the body inspection events of `tenant_id` alone: the handler is
  global, and the tests beside it have tenants of their own.
  """
  def watch_body_inspection(tenant_id) do
    test_pid = self()
    handler_id = {__MODULE__, System.unique_integer()}

    :telemetry.attach_many(
      handler_id,
      @body_inspection_events,
      fn
        [_, _, _, kind], _measurements, %{tenant_id: ^tenant_id} = metadata, _config ->
          send(test_pid, {kind, metadata})

        _event, _measurements, _metadata, _config ->
          :ok
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  # A step that changes nothing and cannot stream (`Runner.plan_body/4`):
  # added to an append-only pipeline whose test is about the held path.
  def holds,
    do: %{
      "type" => "body",
      "action" => "regex_replace",
      "pattern" => "(?!)",
      "replacement" => ""
    }

  def update_settings(tenant, attrs) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  def path_condition(path),
    do: %{"type" => "path", "pattern" => path, "operator" => "equals"}

  def body_condition(needle),
    do: %{"type" => "request_body", "operator" => "contains", "value" => needle}

  def create_pipeline(tenant, conditions, transformations, extra \\ %{}) do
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

  def create_mock(tenant, conditions, response) do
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
  def start_upstream(wait) do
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
  def request(tenant, raw, opts \\ []) do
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
  def stream_body(client, <<piece::binary-size(65_536), rest::binary>>) do
    assert :ok = :gen_tcp.send(client, piece)
    stream_body(client, rest)
  end

  def stream_body(client, rest), do: assert(:ok = :gen_tcp.send(client, rest))

  def recv_all(sock, acc \\ <<>>, wait \\ 2_000) do
    case :gen_tcp.recv(sock, 0, wait) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes, wait)
      {:error, _} -> acc
    end
  end

  # A POST whose body steps are refused: the head and body of the answer.
  def refused_post(tenant, body) do
    request(
      tenant,
      "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <> body,
      full: true
    )
  end

  def post(tenant, path, body) do
    request(
      tenant,
      "POST #{path} HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <> body
    )
  end

  def upstream_request do
    assert_receive {:upstream_request, request}, 2_000
    request
  end

  # The last `request/3`'s upstream was sent nothing, proved without a quiet
  # window. `request/3` returns once the forwarder has ended, so a connection
  # it opened upstream is already in the listener's queue; the upstream
  # accepts one connection, in the order they arrived. A sentinel request of
  # the test's own is what it reads only if the forwarder never connected.
  def refute_upstream_request do
    port = last_upstream_port(nil)
    assert port, "no request/3 in this test"
    {:ok, sentinel} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(sentinel, "GET /sentinel HTTP/1.1\r\n\r\n")
    assert_receive {:upstream_request, request}, 2_000

    assert String.starts_with?(request, "GET /sentinel "),
           "the upstream was sent a request: #{inspect(request, limit: 200)}"

    :gen_tcp.close(sentinel)
  end

  def last_upstream_port(last) do
    receive do
      {:upstream_port, port} -> last_upstream_port(port)
    after
      0 -> last
    end
  end

  def allow_transformations(tenant, attrs \\ %{}),
    do: update_settings(tenant, Map.merge(%{body_transformations_enabled: true}, attrs))

  def body_op(action, attrs), do: Map.merge(%{"type" => "body", "action" => action}, attrs)

  # The instance's held-bytes budget set to `bytes` for this test. Every
  # test that holds a body claims from it: call it from an `async: false`
  # module only, so no other test holds a body meanwhile.
  def with_held_bytes_limit(bytes) do
    before = HeldBytesBudget.set_limit(bytes)
    on_exit(fn -> HeldBytesBudget.set_limit(before) end)
  end

  def split(upstream) do
    [head, body] = :binary.split(upstream, "\r\n\r\n")
    {head, body}
  end

  def declared_length(head) do
    [_, n] = Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head)
    String.to_integer(n)
  end

  def await_recorded_exchange(tenant_id, attempts \\ 150) do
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

  def dechunk(body), do: dechunk(body, [])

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

  # An upstream that tells the test each piece of the request it reads,
  # then answers once the chunked body is complete.
  def start_reporting_upstream do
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

  def open_client(tenant, upstream_port) do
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

  def await_upstream_part(pattern, acc \\ <<>>) do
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

  # An upstream that tells the test of each connection, reads until it has
  # seen `seen`, then resets the connection without answering. A connection
  # that opens with "sentinel" is the test's own (`connections_before_sentinel/1`).
  def start_resetting_upstream(seen) do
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
end
