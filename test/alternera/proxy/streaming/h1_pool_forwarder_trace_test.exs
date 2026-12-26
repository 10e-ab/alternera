defmodule Alternera.Proxy.Streaming.H1PoolForwarderTraceTest do
  @moduledoc """
  The HTTP/1.1 forward door adopts a valid `traceparent`'s trace-id as the
  exchange's trace (`Proxy.TraceContext`) and forward the client's head as
  it came: the field, its name's case and its value are the client's.
  An invalid or absent `traceparent` leaves the row's `trace_id` nil, so the
  exchange's own id is its trace. The reverse door, which routes by a site in
  `SiteCache`, is covered by `test/integration/reverse_proxy_trace_test.exs`.
  """
  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers

  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.ReverseProxyTestHelpers, as: RP
  alias Alternera.TrafficRepo

  @ok "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
  @traceparent "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
  @trace_uuid "4bf92f35-77b3-4da6-a3ce-929d0e0e4736"

  # An upstream that hands the request head it received to the test.
  defp start_capturing_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link_in_tree(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 10_000)
      :gen_tcp.close(listener)
      send(parent, {:upstream_head, read_head(sock, <<>>)})
      :gen_tcp.send(sock, @ok)
      :gen_tcp.close(sock)
    end)

    port
  end

  defp read_head(sock, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, _rest] ->
        head

      [_] ->
        case :gen_tcp.recv(sock, 0, 2_000) do
          {:ok, bytes} -> read_head(sock, acc <> bytes)
          {:error, _reason} -> acc
        end
    end
  end

  defp start_forwarder(opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link_in_tree(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound_sock =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)

    {client_sock, task}
  end

  # Sends one GET carrying `extra_header_lines` through the forward door and
  # returns
  # the head the upstream received and the row's trace_id.
  defp exchange(extra_header_lines, tenant \\ create_tenant()) do
    upstream_port = start_capturing_upstream()
    host = "127.0.0.1:#{upstream_port}"

    opts = [tenant_id: tenant.id, upstream_scheme: :http]

    {client_sock, task} = start_forwarder(opts)

    request =
      "GET /traced HTTP/1.1\r\nHost: #{host}\r\n" <>
        Enum.map_join(extra_header_lines, &(&1 <> "\r\n")) <> "Connection: close\r\n\r\n"

    :ok = :gen_tcp.send(client_sock, request)

    head =
      receive do
        {:upstream_head, head} -> head
      after
        5_000 ->
          flunk(
            "the upstream was not reached; the door answered #{inspect(:gen_tcp.recv(client_sock, 0, 1_000))}"
          )
      end

    _ = :gen_tcp.recv(client_sock, 0, 2_000)
    Task.await(task, 5_000)
    _ = :gen_tcp.close(client_sock)

    {head, wait_for_trace(tenant.id)}
  end

  defp wait_for_trace(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT trace_id FROM http_exchanges WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[trace_id]]}} ->
        trace_id && Ecto.UUID.load!(trace_id)

      {:ok, %{rows: []}} when attempts > 0 ->
        Process.sleep(20)
        wait_for_trace(tenant_id, attempts - 1)

      other ->
        flunk("expected one row for tenant #{tenant_id}: #{inspect(other)}")
    end
  end

  describe "forward door" do
    test "a valid traceparent's trace-id is the row's trace, and the field is forwarded as sent" do
      line = "TraceParent: #{@traceparent}"
      {head, trace_id} = exchange([line, "TraceState: vendor=abc"])

      assert trace_id == @trace_uuid
      assert line in String.split(head, "\r\n")
      assert "TraceState: vendor=abc" in String.split(head, "\r\n")
    end

    test "the tenant's correlation header is recorded and forwarded as sent" do
      tenant = RP.set_correlation_header!(create_tenant(), "X-Correlation-ID")
      {head, _trace_id} = exchange(["X-Correlation-Id: order-4711"], tenant)

      assert "X-Correlation-Id: order-4711" in String.split(head, "\r\n")
      assert RP.await_recorded_exchange(tenant.id, "/traced").correlation_id == "order-4711"
    end

    test "an invalid traceparent is not adopted and is forwarded as sent" do
      line = "traceparent: 00-00000000000000000000000000000000-00f067aa0ba902b7-01"
      {head, trace_id} = exchange([line])

      assert trace_id == nil
      assert line in String.split(head, "\r\n")
    end

    test "two traceparent fields are not adopted" do
      {_head, trace_id} =
        exchange(["traceparent: #{@traceparent}", "traceparent: #{@traceparent}"])

      assert trace_id == nil
    end

    test "no traceparent leaves the trace nil" do
      {_head, trace_id} = exchange([])
      assert trace_id == nil
    end
  end
end
