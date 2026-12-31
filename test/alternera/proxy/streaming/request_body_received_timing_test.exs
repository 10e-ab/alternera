defmodule Alternera.Proxy.Streaming.RequestBodyReceivedTimingTest do
  @moduledoc """
  `request_body_received_us` — request head → last request-body byte.

  The stamp lands in `Recording.capture_request_data/3`, last write wins, so
  per-chunk streaming captures anchor it to the final chunk's socket read.
  One-shot capture sites that run AFTER non-upload work (a mock's response
  delay, an upstream dial on the prebuffered path) pass the moment the body
  read actually completed via the `at` argument — without it the value would
  inflate by that work.

  Nil for bodyless requests (no capture ever runs).
  """

  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers

  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.Proxy.Streaming.Recording
  alias Alternera.TrafficRepo

  # ── accumulator unit tests ────────────────────────────────────────────

  test "no request body captures ⇒ no stamp" do
    acc =
      Recording.start_stream()
      |> Recording.capture_response_headers([{":status", "200"}])

    assert acc.request_last_byte_mono == nil
  end

  test "per-chunk captures: last write wins" do
    acc =
      Recording.start_stream()
      |> Recording.capture_request_data("first-chunk")

    first_stamp = acc.request_last_byte_mono
    assert is_integer(first_stamp)

    acc = Recording.capture_request_data(acc, "second-chunk")

    assert acc.request_last_byte_mono >= first_stamp
  end

  test "an explicit at overrides call time (mock-delay / prebuffer shape)" do
    # Simulates the prebuffered one-shot sites: the body finished reading
    # 150ms ago, then a delay/dial happened, and only now does the capture
    # run. The stamp must be the handed-over moment, not now.
    body_done = System.monotonic_time(:microsecond) - 150_000

    acc =
      Recording.start_stream(started_mono: body_done - 5_000)
      |> Recording.capture_request_data("payload", body_done)

    assert acc.request_last_byte_mono == body_done
    assert acc.request_last_byte_mono - acc.started_mono == 5_000
  end

  test "empty capture is a no-op for the stamp" do
    acc = Recording.capture_request_data(Recording.start_stream(), <<>>)
    assert acc.request_last_byte_mono == nil
  end

  # ── recorded-row test (real POST through the forwarder) ───────────────

  defp start_upstream_server(response_bytes) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    pid =
      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        _request = drain_request(sock, <<>>)
        :ok = :gen_tcp.send(sock, response_bytes)
        :gen_tcp.close(sock)
      end)

    {port, pid}
  end

  defp drain_request(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} ->
        acc = acc <> bytes
        # Complete once head + declared body arrived.
        with [head, rest] <- :binary.split(acc, "\r\n\r\n"),
             [_, len] <- Regex.run(~r/content-length: (\d+)/i, head),
             true <- byte_size(rest) >= String.to_integer(len) do
          acc
        else
          _ -> drain_request(sock, acc)
        end

      {:error, _} ->
        acc
    end
  end

  defp start_forwarder(opts) do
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

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "inbound accept timeout"
      end

    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)
    {client_sock, task}
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 3_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp await_recorded_exchange(tenant_id, attempts \\ 100) do
    result =
      TrafficRepo.query(
        """
        SELECT response_time_us, first_byte_response_time_us, request_body_received_us
        FROM http_exchanges WHERE tenant_id = $1 ORDER BY requested_at DESC LIMIT 1
        """,
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[response_time_us, first_byte_us, body_received_us]]}} ->
        {:ok, response_time_us, first_byte_us, body_received_us}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_recorded_exchange(tenant_id, attempts - 1)

      other ->
        {:error, other}
    end
  end

  test "a forwarded POST records how long the upload took, within the total" do
    tenant = create_tenant()

    {upstream_port, _pid} =
      start_upstream_server("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK")

    {client_sock, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

    body = String.duplicate("x", 512)

    :ok =
      :gen_tcp.send(
        client_sock,
        "POST /submit HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
          "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
      )

    response = recv_all(client_sock)
    assert response =~ "HTTP/1.1 200"

    Task.await(task, 5_000)

    {:ok, response_time_us, first_byte_us, body_received_us} =
      await_recorded_exchange(tenant.id)

    assert is_integer(body_received_us),
           "exchange recorded no request_body_received_us for a POST with a body"

    assert body_received_us >= 0

    # The upload finished before the upstream's response head arrived and
    # before the exchange completed.
    assert body_received_us <= first_byte_us
    assert body_received_us <= response_time_us
  end

  test "a body that arrives in two pieces is recorded whole" do
    tenant = create_tenant()

    {upstream_port, _pid} =
      start_upstream_server("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK")

    {client_sock, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

    # The first piece goes upstream with the head, the second after it.
    :ok =
      :gen_tcp.send(
        client_sock,
        "POST /submit HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
          "Content-Length: 10\r\nConnection: close\r\n\r\nhello"
      )

    Process.sleep(50)
    :ok = :gen_tcp.send(client_sock, "world")

    assert recv_all(client_sock) =~ "HTTP/1.1 200"
    Task.await(task, 5_000)
    assert {:ok, _, _, _} = await_recorded_exchange(tenant.id)

    assert %{rows: [[10]]} =
             TrafficRepo.query!(
               "SELECT request_body_size FROM http_exchanges WHERE tenant_id = $1",
               [Ecto.UUID.dump!(tenant.id)]
             )
  end
end
