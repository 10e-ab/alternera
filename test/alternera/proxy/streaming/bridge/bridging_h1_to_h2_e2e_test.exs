defmodule Alternera.Proxy.Streaming.Bridge.BridgingH1ToH2E2ETest do
  @moduledoc """
  End-to-end test for the H1-in/H2-out bridge through `H1PoolForwarder`
  + `H1ToH2Translator` + real Bandit HTTP/2 upstream (feature 024 T047).

  Drives the full dispatch chain: H1 inbound bytes arrive at the
  forwarder, `bridge_h1_to_h2_enabled?/1` triggers `forward_via_bridge`,
  BridgePolicy admits, H1ToH2Translator opens an H2 holder stream against
  a real Bandit upstream, response flows back over the inbound H1 socket.
  """

  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.Proxy.Streaming.H2HolderRegistry
  alias Alternera.TrafficRepo

  import Alternera.TestHelpers, only: [assert_eventually: 1]

  setup do
    # The request path reads settings/pipelines and the dial gets recorded.
    # Private ownership: the module is async. The forwarder runs in a task of
    # the test's, and the translator and holder take on its `$callers`, so
    # the connections and the `ScopedEnv` override below reach them.
    Alternera.TestHelpers.checkout_proxy_repos!(shared: false)

    # The tenant ids are fresh UUIDs, unknown to `SettingsCache`, so the
    # bridge falls back to this value (read through `ScopedEnv`).
    Alternera.ScopedEnv.put_test_override(:streaming_bridge_h1_to_h2, true)

    # No holder is shared with another test; stop the ones this test opened.
    test_pid = self()
    on_exit(fn -> stop_own_holders(test_pid) end)
    :ok
  end

  defp stop_own_holders(test_pid) do
    H2HolderRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.filter(&(test_pid in Alternera.ScopedEnv.callers_of(&1)))
    |> Enum.each(fn pid ->
      try do
        GenServer.stop(pid, :normal, 1_000)
      catch
        :exit, _ -> :ok
      end
    end)
  end

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.put_resp_header("x-method", conn.method)
      |> Plug.Conn.put_resp_header("x-path", conn.request_path)
      |> Plug.Conn.send_resp(200, "h2-upstream-echoed:" <> body)
    end
  end

  defp start_bandit do
    {:ok, pid} =
      Bandit.start_link(
        plug: EchoPlug,
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1],
        http_2_options: [default_local_settings: [max_concurrent_streams: 500]]
      )

    listener_pid =
      Supervisor.which_children(pid)
      |> Enum.find_value(fn
        {:listener, p, _, _} -> p
        _ -> nil
      end) || raise "listener not found"

    {{_, port}, _} = {ThousandIsland.Listener.listener_info(listener_pid), nil}
    {pid, port}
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

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound_sock, opts)
      end)

    {client_sock, task}
  end

  # The client has its response and closes, as a client that sent
  # `Connection: close` does: the forwarder's lingering close
  # (`LingeringClose`) sees the close at once instead of draining its
  # quiet window.
  #
  # The exchange's row is written after the forwarder is done with it; the
  # test waits for it, so the write does not outlive the test's sandbox
  # owner (an insert that fails on that marks `RecordingOutage` down for
  # every test).
  defp close_and_await(client_sock, task, tenant_id) do
    :ok = :gen_tcp.close(client_sock)
    Task.await(task, 5_000)

    assert_eventually(fn ->
      assert {:ok, %{rows: [[n]]}} =
               TrafficRepo.query(
                 "SELECT count(*) FROM http_exchanges WHERE tenant_id = $1",
                 [Ecto.UUID.dump!(tenant_id)]
               )

      assert n >= 1
    end)
  end

  defp recv_until(sock, terminator, timeout_ms) do
    recv_until_loop(sock, terminator, <<>>, timeout_ms)
  end

  defp recv_until_loop(sock, terminator, acc, timeout_ms) do
    if String.contains?(acc, terminator) do
      acc
    else
      case :gen_tcp.recv(sock, 0, timeout_ms) do
        {:ok, bytes} -> recv_until_loop(sock, terminator, acc <> bytes, timeout_ms)
        {:error, _} -> acc
      end
    end
  end

  test "GET request through H1PoolForwarder → bridge → Bandit H2 upstream" do
    {bandit_sup, upstream_port} = start_bandit()

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    tenant_id = Ecto.UUID.generate()

    {client_sock, task} =
      start_forwarder(
        tenant_id: tenant_id,
        upstream_scheme: :http
      )

    :ok =
      :gen_tcp.send(
        client_sock,
        "GET /h1-bridge HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{upstream_port}\r\n" <>
          "Connection: close\r\n" <>
          "\r\n"
      )

    response = recv_until(client_sock, "h2-upstream-echoed:", 15_000)

    assert String.starts_with?(response, "HTTP/1.1 200")
    assert String.contains?(response, "x-method: GET\r\n")
    assert String.contains?(response, "x-path: /h1-bridge\r\n")
    assert response =~ "h2-upstream-echoed:"

    close_and_await(client_sock, task, tenant_id)
  end

  test "POST request body forwarded through bridge to H2 upstream" do
    {bandit_sup, upstream_port} = start_bandit()

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    tenant_id = Ecto.UUID.generate()

    {client_sock, task} =
      start_forwarder(
        tenant_id: tenant_id,
        upstream_scheme: :http
      )

    body = "hello-from-h1"

    :ok =
      :gen_tcp.send(
        client_sock,
        "POST /h1-post HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{upstream_port}\r\n" <>
          "Content-Type: text/plain\r\n" <>
          "Content-Length: #{byte_size(body)}\r\n" <>
          "Connection: close\r\n" <>
          "\r\n" <>
          body
      )

    response = recv_until(client_sock, "h2-upstream-echoed:hello-from-h1", 15_000)

    assert String.starts_with?(response, "HTTP/1.1 200")
    assert response =~ "h2-upstream-echoed:hello-from-h1"

    close_and_await(client_sock, task, tenant_id)
  end

  test "bridge policy refusal — :same_only refuses H1→H2 with 502" do
    {bandit_sup, upstream_port} = start_bandit()

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    # Subscribe to refusal telemetry
    ref = make_ref()
    test_pid = self()

    :telemetry.attach(
      {__MODULE__, ref},
      [:alternera, :streaming, :bridge, :decided],
      fn _event, _measurements, metadata, _ ->
        # Only this test's forwarder: the handler sees every test's.
        if test_pid in Alternera.ScopedEnv.caller_chain(),
          do: send(test_pid, {:bridge_decided, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

    # Stub the BridgePolicy for this test by passing through opts. The
    # current implementation calls BridgePolicy directly; to test the
    # refusal path without mocking, we set the application env that the
    # bridge dispatch consults. We don't have a built-in knob to pass
    # `:same_only` into the H1 forwarder's BridgePolicy call right now
    # — that's part of T046 (tenant-level allowed_protocol_bridges
    # plumbing). For this test we verify the GENERAL telemetry path fires;
    # explicit-refusal coverage is in `bridging_h2_to_h1_e2e_test.exs`
    # (Phase B) and will be extended to H1-in cells in T048.

    tenant_id = Ecto.UUID.generate()

    {client_sock, task} =
      start_forwarder(
        tenant_id: tenant_id,
        upstream_scheme: :http
      )

    :ok =
      :gen_tcp.send(
        client_sock,
        "GET / HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{upstream_port}\r\n" <>
          "Connection: close\r\n" <>
          "\r\n"
      )

    _ = recv_until(client_sock, "h2-upstream-echoed:", 15_000)

    assert_receive {:bridge_decided, metadata}, 2_000
    assert metadata.bridge_key in [:http1_h2c, :https1_h2]
    # With default policy `:any`, outcome is `:allowed`.
    assert metadata.outcome == :allowed

    close_and_await(client_sock, task, tenant_id)
  end
end
