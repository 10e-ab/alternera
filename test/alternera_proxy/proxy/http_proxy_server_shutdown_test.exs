defmodule AlterneraProxy.Proxy.HttpProxyServerShutdownTest do
  @moduledoc """
  End-to-end tests for `HttpProxyServer` graceful shutdown.

  These tests exercise the real coordination path:
    - `HttpProxyServer.terminate/2` running in a live GenServer
    - The listen socket being closed
    - The persistent_term `:shutting_down` flag being set
    - `ConnectionTracker.shutdown_all/1` dispatching to real tracked handlers
    - The child_spec `shutdown:` value being large enough for the drain to
      finish before the parent supervisor brutal-kills the GenServer

  They do NOT exercise full protocol handshakes (those have their own tests);
  the focus is on whether the coordinator reliably delivers the right
  shutdown outcome for real processes tracked in ETS.
  """

  # async: false — mutates the global ConnectionTracker and persistent_term.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.ConnectionTracker
  alias AlterneraProxy.Proxy.HttpProxyServer
  alias AlterneraProxy.Settings.Defaults

  @shutdown_flag_key {HttpProxyServer, :shutting_down}

  setup do
    # Start each test with a clean ConnectionTracker. The primary proxy server
    # (started by the app supervisor) also uses this table, but in the test
    # environment it has no active connections.
    if ConnectionTracker.table_exists?() do
      :ets.delete_all_objects(:proxy_connections)
    else
      ConnectionTracker.init_table()
    end

    # These tests build their handlers/state deterministically (no live accept
    # workers race in a connection after the phase-1 snapshot), so the 300ms
    # late-registration courtesy sweep in shutdown_all/1 has nothing to find.
    # Pin it small so each terminate/2 doesn't burn ~300ms of dead time.
    prev_sweep = Application.get_env(:alternera_proxy, :shutdown_late_sweep_max_ms)
    Application.put_env(:alternera_proxy, :shutdown_late_sweep_max_ms, 20)

    on_exit(fn ->
      # Reset the global shutdown flag so it doesn't leak into other tests.
      :persistent_term.put(@shutdown_flag_key, false)

      case prev_sweep do
        nil -> Application.delete_env(:alternera_proxy, :shutdown_late_sweep_max_ms)
        val -> Application.put_env(:alternera_proxy, :shutdown_late_sweep_max_ms, val)
      end
    end)

    :ok
  end

  describe "child_spec/1" do
    test "sets a shutdown timeout large enough to accommodate the drain window" do
      spec = HttpProxyServer.child_spec(port: 0)

      drain_ms = Defaults.shutdown_drain_seconds() * 1_000

      # Must exceed the drain budget, with a buffer for phase 3 nudges,
      # phase 5 force-kill, late-registration polling, logging, telemetry.
      assert spec.shutdown > drain_ms,
             "child_spec shutdown (#{spec.shutdown}ms) must exceed the drain window (#{drain_ms}ms)"

      assert spec.shutdown >= drain_ms + 1_000,
             "child_spec shutdown should have at least 1s buffer over the drain window"
    end

    test "lets the caller override the name for multi-instance tests" do
      spec = HttpProxyServer.child_spec(name: :my_test_server, port: 0)
      assert spec.id == :my_test_server
    end
  end

  describe "terminate/2 coordinated shutdown" do
    test "closes the listen socket so new connects are refused" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      :ok = HttpProxyServer.terminate(:shutdown, %{listen_socket: listen, port: port})

      # New connects to the port should be refused.
      result = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 500)
      assert match?({:error, _}, result), "expected connect to fail, got #{inspect(result)}"
    end

    test "sets the :shutting_down persistent_term flag" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      :persistent_term.put(@shutdown_flag_key, false)
      refute :persistent_term.get(@shutdown_flag_key)

      :ok = HttpProxyServer.terminate(:shutdown, %{listen_socket: listen, port: port})

      assert :persistent_term.get(@shutdown_flag_key) == true
    end

    test "drains tracked connections via ConnectionTracker.shutdown_all" do
      # Register three fake handlers of different protocol flavors and make
      # sure terminate/2 drains them all.
      test_pid = self()

      # 1. A WebSocket-style handler that cleanly exits when signalled.
      ws_conn_id = :erlang.unique_integer([:positive])

      ws_pid =
        spawn(fn ->
          receive do
            :graceful_shutdown ->
              send(test_pid, :ws_exited)
              :ok
          after
            5_000 -> :timeout
          end
        end)

      ConnectionTracker.register(ws_conn_id, ws_pid)
      ConnectionTracker.set_type(ws_conn_id, :websocket)
      ConnectionTracker.set_shutdown_target(ws_conn_id, {:websocket, ws_pid})

      # 2. A :pending handler (no protocol established).
      pending_conn_id = :erlang.unique_integer([:positive])

      pending_pid =
        spawn(fn ->
          receive do
            :never -> :ok
          end
        end)

      ConnectionTracker.register(pending_conn_id, pending_pid)

      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      :ok = HttpProxyServer.terminate(:shutdown, %{listen_socket: listen, port: port})

      assert_received :ws_exited
      refute Process.alive?(ws_pid), "websocket handler should have exited"
      refute Process.alive?(pending_pid), "pending handler should have been force-killed"

      # ConnectionTracker should have drained its entries — the handlers'
      # natural/force-killed exits triggered DOWN which the coordinator
      # monitored. (The rows themselves remain until normal cleanup paths
      # run, but the handlers are all dead.)
    end

    test "handles the degenerate no-listen-socket state without crashing" do
      # If init/1 failed partway, terminate/2 may receive a malformed state.
      :ok = HttpProxyServer.terminate(:shutdown, %{some_other_key: :value})
      assert :persistent_term.get(@shutdown_flag_key) == true
    end
  end

  describe "live HttpProxyServer instance" do
    # These tests start an ephemeral HttpProxyServer in the test process,
    # connect real TCP clients, and then stop the server to observe shutdown
    # behavior through the actual GenServer lifecycle (not just by calling
    # terminate/2 directly).

    test "start_link / GenServer.stop on a random port with custom name" do
      {pid, port} = start_test_proxy()
      assert is_integer(port) and port > 0
      assert Process.alive?(pid)

      drain_timeout_ms = Defaults.shutdown_drain_seconds() * 1_000
      stop_budget = drain_timeout_ms + 5_000

      :ok = GenServer.stop(pid, :shutdown, stop_budget)

      refute Process.alive?(pid),
             "HttpProxyServer should have terminated within #{stop_budget}ms"

      assert :persistent_term.get(@shutdown_flag_key) == true,
             "shutdown flag should have been set during terminate/2"
    end

    test "GenServer.stop drains an idle HTTP/1.1 connection parked in recv" do
      {proxy_pid, port} = start_test_proxy()
      assert port > 0

      # Open a TCP connection and let it go idle (no HTTP data sent). The
      # server-side handler ends up parked in :gen_tcp.recv waiting for the
      # first request line — exactly the "idle, blocked on recv" state that
      # phase 3 socket-nudge targets.
      {:ok, client} =
        :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw])

      # Give the accept worker time to hand off the connection.
      Process.sleep(150)

      drain_timeout_ms = Defaults.shutdown_drain_seconds() * 1_000
      stop_budget = drain_timeout_ms + 5_000

      # Run the stop in a task so we can watch the client socket simultaneously.
      stopper =
        Task.async(fn ->
          GenServer.stop(proxy_pid, :shutdown, stop_budget)
        end)

      # The server side should close our connection within the drain budget.
      recv_result = :gen_tcp.recv(client, 0, stop_budget + 1_000)

      assert match?({:error, _}, recv_result),
             "expected client recv to return an error after proxy shutdown, got #{inspect(recv_result)}"

      Task.await(stopper, stop_budget + 2_000)

      refute Process.alive?(proxy_pid)
      :gen_tcp.close(client)
    end

    test "new connects to the listen port are refused after shutdown" do
      {proxy_pid, port} = start_test_proxy()
      assert port > 0

      # Sanity: we can connect while the server is up.
      {:ok, first} =
        :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw], 500)

      :gen_tcp.close(first)

      drain_timeout_ms = Defaults.shutdown_drain_seconds() * 1_000
      :ok = GenServer.stop(proxy_pid, :shutdown, drain_timeout_ms + 5_000)

      # After shutdown, the port should refuse new connects.
      result =
        :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw], 500)

      assert match?({:error, _}, result),
             "expected connect to fail after shutdown, got #{inspect(result)}"
    end

    test "fresh HTTP/1.1 connection during shutdown gets 503 instead of full processing" do
      # Regression test for the "request #1 not flag-gated" gap in
      # handle_http1_connection. Procedure:
      # 1. Start the test proxy.
      # 2. Set the shutdown flag manually (simulates the TOCTOU race where a
      #    connection was accepted between listen-socket close and the flag
      #    being visible to the new handler). This is a reliable way to
      #    reproduce the race without depending on fortunate timing.
      # 3. Open a fresh TCP connection.
      # 4. Send an HTTP/1.1 request line.
      # 5. Assert we get a 503 back (not a timeout, not a silent close).
      {proxy_pid, port} = start_test_proxy()

      # Simulate the race: flag is set before our connection reaches the
      # handler body. In real shutdown this happens naturally in the
      # microseconds after :gen_tcp.close(listen_socket).
      :persistent_term.put(@shutdown_flag_key, true)

      {:ok, client} =
        :gen_tcp.connect(
          ~c"127.0.0.1",
          port,
          [:binary, active: false, packet: :raw],
          1_000
        )

      # Write a minimal HTTP/1.1 request. The handler should reject it at
      # handle_http1_connection entry with a 503 response.
      request = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
      :ok = :gen_tcp.send(client, request)

      # Read the response status line. `recv(socket, 0, ...)` returns whatever
      # is available, so we read with a timeout and look for "503" in the
      # bytes.
      response =
        case :gen_tcp.recv(client, 0, 2_000) do
          {:ok, data} -> data
          {:error, reason} -> raise "expected 503 response, got recv error #{inspect(reason)}"
        end

      assert String.contains?(response, "503"),
             "expected 503 status in response, got: #{inspect(response)}"

      assert String.contains?(response, "Proxy shutting down"),
             "expected shutdown reason in response body, got: #{inspect(response)}"

      :gen_tcp.close(client)

      # Clean up: stop the proxy so we don't leak it. Reset the flag in on_exit.
      drain_timeout_ms = Defaults.shutdown_drain_seconds() * 1_000
      :ok = GenServer.stop(proxy_pid, :shutdown, drain_timeout_ms + 5_000)
    end
  end

  # Starts an ephemeral HttpProxyServer on an OS-assigned port with a unique
  # GenServer name, unlinks it from the test process so a :shutdown exit
  # doesn't propagate, and waits briefly for accept workers to come up.
  defp start_test_proxy do
    name = :"test_http_proxy_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      HttpProxyServer.start_link(
        name: name,
        port: 0,
        accept_workers: 1,
        max_connections: 16
      )

    # The server is started as a linked process — unlink so a :shutdown exit
    # from GenServer.stop(:shutdown, ...) doesn't take the test down with it.
    Process.unlink(pid)

    # `:status` is answered only after handle_continue(:start_accepting) has
    # run — handle_continue always precedes the next message, and it starts the
    # accept workers synchronously via AcceptWorkerSupervisor.start_workers/3.
    # The listen socket is opened earlier in init/1, so the OS accept backlog
    # absorbs any connect that lands during a worker's sub-millisecond
    # accept-arming window. The call is thus the readiness barrier; no fixed
    # sleep (which would only be a slower, flakier version of the same wait).
    %{port: port} = GenServer.call(name, :status)
    {pid, port}
  end
end
