defmodule Alternera.Proxy.ConnectionTrackerTest do
  # async: false because the module uses a single named ETS table.
  use ExUnit.Case, async: false

  alias Alternera.Proxy.ConnectionTracker

  require Ecto.Query

  setup do
    # Re-create the table fresh for each test, since cleanup_by_pid only removes
    # rows whose pid is dead — we want a totally clean slate.
    if ConnectionTracker.table_exists?() do
      :ets.delete(:proxy_connections)
    end

    for table <- [
          :proxy_connection_tenants,
          :proxy_connection_sites,
          :proxy_connection_clients
        ] do
      if :ets.info(table, :name) != :undefined, do: :ets.delete(table)
    end

    ConnectionTracker.init_table()

    # Handlers here are registered up front (never late), so the 300ms
    # late-registration courtesy sweep in shutdown_all/1 always finds nothing.
    # Pin it small so each shutdown_all/1 call doesn't burn ~250ms for nothing.
    # This does NOT touch the soft-drain window, which the phase-1 timing
    # assertion depends on.
    prev_sweep = Application.get_env(:alternera, :shutdown_late_sweep_max_ms)
    Application.put_env(:alternera, :shutdown_late_sweep_max_ms, 20)

    on_exit(fn ->
      case prev_sweep do
        nil -> Application.delete_env(:alternera, :shutdown_late_sweep_max_ms)
        val -> Application.put_env(:alternera, :shutdown_late_sweep_max_ms, val)
      end
    end)

    :ok
  end

  describe "set_shutdown_target/2" do
    test "stores the shutdown target on an existing connection" do
      conn_id = unique_id()
      pid = spawn_idle()
      ConnectionTracker.register(conn_id, pid)

      ConnectionTracker.set_shutdown_target(conn_id, {:websocket, pid})

      assert {:ok, info} = ConnectionTracker.get_info(conn_id)
      assert info.shutdown_target == {:websocket, pid}
    end

    test "is a no-op if the connection has already been cleaned up" do
      assert ConnectionTracker.set_shutdown_target(:gone, {:websocket, self()}) == true
    end
  end

  describe "set_type_and_target/3" do
    test "stores both in one write, so no snapshot can see a typed row with no target" do
      conn_id = unique_id()
      pid = spawn_idle()
      ConnectionTracker.register(conn_id, pid)

      ConnectionTracker.set_type_and_target(conn_id, :https, {:sync_socket, pid, :ssl})

      assert {:ok, info} = ConnectionTracker.get_info(conn_id)
      assert info.conn_type == :https
      assert info.shutdown_target == {:sync_socket, pid, :ssl}
    end

    test "refreshes last activity, like set_type/2" do
      conn_id = unique_id()
      pid = spawn_idle()
      ConnectionTracker.register(conn_id, pid)
      :ets.insert(:proxy_connections, {conn_id, pid, 0, :pending, nil})

      ConnectionTracker.set_type_and_target(conn_id, :http, {:sync_socket, pid, :gen_tcp})

      assert [{^conn_id, ^pid, last_activity, :http, _}] =
               :ets.lookup(:proxy_connections, conn_id)

      assert last_activity > 0
    end

    test "is a no-op if the connection has already been cleaned up" do
      assert ConnectionTracker.set_type_and_target(:gone, :http, {:sync_socket, self(), :gen_tcp}) ==
               true
    end
  end

  describe "tenant tags" do
    test "set_tenant/2 tags a tracked connection; nil and unknown connections are no-ops" do
      conn_id = unique_id()
      ConnectionTracker.register(conn_id, spawn_idle())

      assert ConnectionTracker.set_tenant(conn_id, nil) == true
      assert ConnectionTracker.tenant_of(conn_id) == nil

      ConnectionTracker.set_tenant(conn_id, "tenant-a")
      assert ConnectionTracker.tenant_of(conn_id) == "tenant-a"

      ConnectionTracker.set_tenant(conn_id, "tenant-b")
      assert ConnectionTracker.tenant_of(conn_id) == "tenant-b"

      assert ConnectionTracker.set_tenant(:gone, "tenant-a") == true
      assert ConnectionTracker.tenant_of(:gone) == nil
    end

    test "the tag goes wherever the row goes" do
      [unregistered, by_pid, stale] = for _ <- 1..3, do: unique_id()
      dead = spawn(fn -> :ok end)

      for {id, pid} <- [{unregistered, spawn_idle()}, {by_pid, dead}, {stale, spawn_idle()}] do
        ConnectionTracker.register(id, pid)
        ConnectionTracker.set_tenant(id, "tenant-a")
      end

      ConnectionTracker.unregister(unregistered)
      ConnectionTracker.cleanup_by_pid(dead)
      [{^stale, stale_pid, _, type, target}] = :ets.lookup(:proxy_connections, stale)
      :ets.insert(:proxy_connections, {stale, stale_pid, 0, type, target})
      ConnectionTracker.cleanup_stale()

      assert :ets.tab2list(:proxy_connection_tenants) == []
    end
  end

  describe "close_client_connections/2" do
    # The handler's own connection, as a door stamps it.
    defp session_of(client_id, parent) do
      id = unique_id()

      pid =
        spawn(fn ->
          Logger.metadata(con_id: id)
          ConnectionTracker.register(id, self())
          ConnectionTracker.tag_current_client(client_id)
          send(parent, {:tagged, self()})
          Process.sleep(:infinity)
        end)

      assert_receive {:tagged, ^pid}
      pid
    end

    test "closes the sessions of the named client only" do
      mine = session_of("client-a", self())
      other = session_of("client-b", self())
      anonymous = session_of(nil, self())
      ref = Process.monitor(mine)

      assert ConnectionTracker.close_client_connections("client-a", 60_000) == 1

      assert_receive {:DOWN, ^ref, :process, ^mine, :killed}
      assert Process.alive?(other)
      assert Process.alive?(anonymous)
      assert ConnectionTracker.close_client_connections("client-a", 60_000) == 0
    end

    test "a connection that is gone leaves no tag" do
      pid = session_of("client-a", self())
      ConnectionTracker.cleanup_by_pid(pid)

      assert :ets.tab2list(:proxy_connection_clients) == []
    end
  end

  describe "close_gone_clients/0" do
    setup tags do
      Alternera.DataCase.setup_sandbox(tags)
    end

    defp write!(resource, id, set) do
      {1, _} =
        resource |> Ecto.Query.where(id: ^id) |> Alternera.Repo.update_all(set: set)
    end

    test "closes the sessions of clients that may no longer sign in" do
      tenant = Alternera.TestHelpers.create_tenant()
      off = Alternera.TestHelpers.create_tenant()
      [stays, inactive] = for _ <- 1..2, do: Alternera.TestHelpers.create_client(tenant)
      of_disabled = Alternera.TestHelpers.create_client(off)

      # Written past the hooks, as another node's change reaches this one.
      write!(Alternera.Accounts.Client, inactive.id, active: false)
      write!(Alternera.Accounts.Tenant, off.id, disabled: true)

      kept = [session_of(stays.id, self()), session_of("not-a-uuid", self())]

      closed =
        for id <- [inactive.id, of_disabled.id, Ecto.UUID.generate()], do: session_of(id, self())

      refs = Enum.map(closed, &Process.monitor/1)

      assert ConnectionTracker.close_gone_clients() == :ok

      for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _pid, :killed})
      assert Enum.all?(kept, &Process.alive?/1)
    end
  end

  describe "close_tenant/2" do
    test "signals only the named tenant's connections, by drain target" do
      h2 = spawn_mailbox_forwarder(self(), :h2)
      ws = spawn_mailbox_forwarder(self(), :ws)
      bare = spawn_idle()
      other = spawn_idle()

      for {pid, target, tenant} <- [
            {h2, {:http2, h2}, "tenant-a"},
            {ws, {:websocket, ws}, "tenant-a"},
            {bare, nil, "tenant-a"},
            {other, nil, "tenant-b"}
          ] do
        id = unique_id()
        ConnectionTracker.register(id, pid)
        ConnectionTracker.set_shutdown_target(id, target)
        ConnectionTracker.set_tenant(id, tenant)
      end

      bare_ref = Process.monitor(bare)

      assert ConnectionTracker.close_tenant("tenant-a", 60_000) == 3

      assert_receive {:h2, :graceful_shutdown}
      assert_receive {:ws, :graceful_shutdown}
      assert_receive {:DOWN, ^bare_ref, :process, ^bare, :killed}
      assert Process.alive?(other)
    end

    test "kills what is still alive once the grace has passed" do
      h2 = spawn_mailbox_forwarder(self(), :h2)
      id = unique_id()
      ConnectionTracker.register(id, h2)
      ConnectionTracker.set_shutdown_target(id, {:http2, h2})
      ConnectionTracker.set_tenant(id, "tenant-a")
      ref = Process.monitor(h2)

      ConnectionTracker.close_tenant("tenant-a", 50)

      assert_receive {:h2, :graceful_shutdown}
      assert_receive {:DOWN, ^ref, :process, ^h2, :killed}, 1_000
      # The grace task kills the connection, then removes its row: the DOWN
      # can come between the two (CI, 2026-10-15).
      await_forgotten(id)
      assert ConnectionTracker.tenant_of(id) == nil
    end

    test "a killed connection's row and tag go with it, so no later sweep finds them" do
      bare = spawn_idle()
      id = unique_id()
      ConnectionTracker.register(id, bare)
      ConnectionTracker.set_tenant(id, "tenant-a")

      assert ConnectionTracker.close_tenant("tenant-a", 60_000) == 1

      assert ConnectionTracker.get_info(id) == :not_found
      assert ConnectionTracker.tenant_of(id) == nil
      assert ConnectionTracker.close_tenant("tenant-a", 60_000) == 0
    end

    test "drops a tag whose connection row is gone" do
      :ets.insert(:proxy_connection_tenants, {:orphan, spawn_idle(), "tenant-a"})

      assert ConnectionTracker.close_tenant("tenant-a") == 0
      assert ConnectionTracker.tenant_of(:orphan) == nil
    end

    test "returns 0 and does nothing for a tenant with no connections" do
      assert ConnectionTracker.close_tenant("tenant-none") == 0
    end
  end

  # A reverse connection is pinned to one site for its life. The site tag is
  # what lets the connection be found when that site stops being served.
  describe "site tags" do
    test "set_site/2 tags a tracked connection; nil and unknown connections are no-ops" do
      conn_id = unique_id()
      ConnectionTracker.register(conn_id, spawn_idle())

      assert ConnectionTracker.set_site(conn_id, nil) == true
      assert ConnectionTracker.site_of(conn_id) == nil

      ConnectionTracker.set_site(conn_id, "site-a")
      assert ConnectionTracker.site_of(conn_id) == "site-a"

      assert ConnectionTracker.set_site(:gone, "site-a") == true
      assert ConnectionTracker.site_of(:gone) == nil
    end

    test "the tag goes wherever the row goes" do
      [unregistered, by_pid, stale] = for _ <- 1..3, do: unique_id()
      dead = spawn(fn -> :ok end)

      for {id, pid} <- [{unregistered, spawn_idle()}, {by_pid, dead}, {stale, spawn_idle()}] do
        ConnectionTracker.register(id, pid)
        ConnectionTracker.set_site(id, "site-a")
      end

      ConnectionTracker.unregister(unregistered)
      ConnectionTracker.cleanup_by_pid(dead)
      [{^stale, stale_pid, _, type, target}] = :ets.lookup(:proxy_connections, stale)
      :ets.insert(:proxy_connections, {stale, stale_pid, 0, type, target})
      ConnectionTracker.cleanup_stale()

      assert :ets.tab2list(:proxy_connection_sites) == []
    end
  end

  describe "close_sites_not_in/2" do
    test "closes the connections of sites that are not served, by drain target" do
      h2 = spawn_mailbox_forwarder(self(), :h2)
      ws = spawn_mailbox_forwarder(self(), :ws)
      bare = spawn_idle()
      served = spawn_idle()
      forward = spawn_idle()

      for {pid, target, site} <- [
            {h2, {:http2, h2}, "site-gone"},
            {ws, {:websocket, ws}, "site-gone"},
            {bare, nil, "site-also-gone"},
            {served, nil, "site-served"},
            # A forward-door connection has no site and is never touched.
            {forward, nil, nil}
          ] do
        id = unique_id()
        ConnectionTracker.register(id, pid)
        ConnectionTracker.set_shutdown_target(id, target)
        ConnectionTracker.set_site(id, site)
      end

      bare_ref = Process.monitor(bare)

      assert ConnectionTracker.close_sites_not_in(["site-served"], 60_000) == 3

      assert_receive {:h2, :graceful_shutdown}
      assert_receive {:ws, :graceful_shutdown}
      assert_receive {:DOWN, ^bare_ref, :process, ^bare, :killed}
      assert Process.alive?(served)
      assert Process.alive?(forward)
    end

    test "kills what is still alive once the grace has passed" do
      h2 = spawn_mailbox_forwarder(self(), :h2)
      id = unique_id()
      ConnectionTracker.register(id, h2)
      ConnectionTracker.set_shutdown_target(id, {:http2, h2})
      ConnectionTracker.set_site(id, "site-gone")
      ref = Process.monitor(h2)

      assert ConnectionTracker.close_sites_not_in([], 50) == 1

      assert_receive {:h2, :graceful_shutdown}
      assert_receive {:DOWN, ^ref, :process, ^h2, :killed}, 1_000
      # As for a tenant above: the DOWN can come before the row goes.
      await_forgotten(id)
      assert ConnectionTracker.site_of(id) == nil
    end

    test "closes a served site's connections admitted under another policy" do
      [old_policy, same_policy, any_policy] = for _ <- 1..3, do: spawn_idle()

      for {pid, site, policy} <- [
            {old_policy, "site-tightened", 1},
            {same_policy, "site-tightened", 2},
            {any_policy, "site-any", 1}
          ] do
        id = unique_id()
        ConnectionTracker.register(id, pid)
        ConnectionTracker.set_site(id, site, policy)
      end

      ref = Process.monitor(old_policy)

      assert ConnectionTracker.close_sites_not_in([{"site-tightened", 2}, "site-any"], 60_000) ==
               1

      assert_receive {:DOWN, ^ref, :process, ^old_policy, :killed}
      assert Process.alive?(same_policy)
      assert Process.alive?(any_policy)
    end

    test "does nothing while every tagged site is served" do
      id = unique_id()
      pid = spawn_idle()
      ConnectionTracker.register(id, pid)
      ConnectionTracker.set_site(id, "site-served")

      assert ConnectionTracker.close_sites_not_in(["site-served"]) == 0
      assert Process.alive?(pid)
    end
  end

  describe "counts_by_type/0" do
    test "returns a breakdown of tracked connections grouped by conn_type" do
      for {type, _} <- [{:http, 1}, {:http, 2}, {:http2, 3}, {:websocket, 4}, {:pending, 5}] do
        id = unique_id()
        ConnectionTracker.register(id, spawn_idle())
        ConnectionTracker.set_type(id, type)
      end

      counts = ConnectionTracker.counts_by_type()
      assert counts[:http] == 2
      assert counts[:http2] == 1
      assert counts[:websocket] == 1
      assert counts[:pending] == 1
    end
  end

  describe "shutdown_all/1" do
    test "force-kills :pending connections that have no protocol target" do
      conn_id = unique_id()
      pid = spawn_idle()
      ConnectionTracker.register(conn_id, pid)
      # Leave shutdown_target as nil (initial state for :pending)

      result = ConnectionTracker.shutdown_all(500)

      assert result.total == 1
      assert result.drained == 1
      assert result.killed == 0
      assert result.drained_by_type == %{pending: 1}
      refute Process.alive?(pid)
    end

    test "delivers :graceful_shutdown message to {:websocket, pid} targets" do
      test_pid = self()
      conn_id = unique_id()

      ws_pid =
        spawn(fn ->
          receive do
            :graceful_shutdown ->
              send(test_pid, :ws_received_shutdown)
              :ok
          after
            5_000 -> :timeout
          end
        end)

      ConnectionTracker.register(conn_id, ws_pid)
      ConnectionTracker.set_type(conn_id, :websocket)
      ConnectionTracker.set_shutdown_target(conn_id, {:websocket, ws_pid})

      result = ConnectionTracker.shutdown_all(1_000)

      assert_received :ws_received_shutdown
      assert result.total == 1
      assert result.drained == 1
      assert result.killed == 0
      assert result.drained_by_type == %{websocket: 1}
    end

    test "sends :graceful_shutdown to {:http2, pid} targets" do
      conn_id = unique_id()
      test_pid = self()

      {:ok, h2_pid} = __MODULE__.StubHttp2Handler.start_link(test_pid)
      # Unlink: the tracker shuts this stub handler down (GenServer {:stop, ...}),
      # and as a linked GenServer that EXIT would propagate to and crash the test
      # process before the assertions run.
      Process.unlink(h2_pid)

      ConnectionTracker.register(conn_id, h2_pid)
      ConnectionTracker.set_type(conn_id, :http2)
      ConnectionTracker.set_shutdown_target(conn_id, {:http2, h2_pid})

      result = ConnectionTracker.shutdown_all(1_000)

      # The handler receives the message and notifies us; the send →
      # notify hop is async relative to shutdown_all returning, so wait for
      # the message rather than requiring it already be in the mailbox.
      assert_receive :h2_graceful_shutdown, 1_000
      assert result.total == 1
      assert result.drained == 1
      assert result.killed == 0
      assert result.drained_by_type == %{http2: 1}
    end

    test "does NOT immediately shut down HTTP/1 sockets in phase 1 (mid-request safe)" do
      {client_socket, acceptor, listen} = connected_tcp_pair()
      test_pid = self()
      conn_id = unique_id()

      # Handler is parked in :gen_tcp.recv, simulating an idle keep-alive.
      # If phase 1 called :gen_tcp.shutdown immediately, this handler would
      # wake up almost instantly. Instead phase 1 should defer, so the handler
      # only wakes up in phase 3 after the soft drain window elapses.
      handler_pid =
        spawn(fn ->
          receive do
            :go -> :ok
          end

          result = :gen_tcp.recv(client_socket, 0)
          send(test_pid, {:recv_returned_at, System.monotonic_time(:millisecond), result})
        end)

      :ok = :gen_tcp.controlling_process(client_socket, handler_pid)
      send(handler_pid, :go)
      Process.sleep(50)

      ConnectionTracker.register(conn_id, handler_pid)
      ConnectionTracker.set_type(conn_id, :http)
      ConnectionTracker.set_shutdown_target(conn_id, {:sync_socket, client_socket, :gen_tcp})

      assert Process.alive?(handler_pid), "handler should be parked in recv before shutdown"

      # Drain budget 1000ms → soft window is ~500ms, so the socket nudge
      # happens around t=500ms. The handler should wake between 500–1000ms.
      # Do NOT shrink this budget to speed the test up: below ~1000ms the
      # phase timings collapse and the parked handler is never nudged at all
      # (tried 500ms — the recv assertion below times out).
      started_at = System.monotonic_time(:millisecond)
      result = ConnectionTracker.shutdown_all(1_000)
      total_duration = System.monotonic_time(:millisecond) - started_at

      # The whole drain should take at least the soft window (~500ms) because
      # the socket wasn't nudged in phase 1.
      assert total_duration >= 450,
             "expected soft drain window to elapse before socket nudge, got #{total_duration}ms"

      assert_receive {:recv_returned_at, _t, {:error, _}}, 2_000
      assert result.total == 1
      assert result.drained == 1
      assert result.killed == 0
      assert result.drained_by_type == %{http: 1}

      send(acceptor, :stop)
      :gen_tcp.close(listen)
    end

    test "force-kills handlers that ignore the shutdown signal past the drain timeout" do
      conn_id = unique_id()

      stuck_pid =
        spawn(fn ->
          # Refuses to die — never matches.
          receive do
            :never -> :ok
          end
        end)

      ConnectionTracker.register(conn_id, stuck_pid)
      ConnectionTracker.set_type(conn_id, :websocket)
      ConnectionTracker.set_shutdown_target(conn_id, {:websocket, stuck_pid})

      result = ConnectionTracker.shutdown_all(200)

      assert result.total == 1
      assert result.drained == 0
      assert result.killed == 1
      assert result.killed_by_type == %{websocket: 1}

      # The kill has already been issued by the time shutdown_all/1 returns;
      # poll for the exit instead of sleeping out a fixed grace period.
      Alternera.TestHelpers.assert_eventually(fn ->
        refute Process.alive?(stuck_pid)
      end)
    end

    test "is safe to call when there are no tracked connections" do
      result = ConnectionTracker.shutdown_all(100)
      assert result.drained == 0
      assert result.killed == 0
      assert result.total == 0
      assert result.drained_by_type == %{}
      assert result.killed_by_type == %{}
    end

    test "late-registration sweep catches connections registered after phase 1 snapshot" do
      # This test exercises the sweep window itself: the file-wide setup pins it
      # to 20ms for speed, but here a straggler is injected at +50ms and MUST be
      # caught, so restore the production default. on_exit (from setup) resets it.
      Application.put_env(:alternera, :shutdown_late_sweep_max_ms, 300)

      # Create one "early" connection that goes into the phase-1 snapshot, and
      # inject a second "late" one partway through the drain.
      test_pid = self()
      conn_id_early = unique_id()

      early_ws_pid =
        spawn(fn ->
          receive do
            :graceful_shutdown ->
              send(test_pid, :early_got_signal)
              :ok
          after
            5_000 -> :timeout
          end
        end)

      ConnectionTracker.register(conn_id_early, early_ws_pid)
      ConnectionTracker.set_type(conn_id_early, :websocket)
      ConnectionTracker.set_shutdown_target(conn_id_early, {:websocket, early_ws_pid})

      # Spawn a late-registration task that waits briefly, then inserts a new
      # tracked connection. The shutdown coordinator should catch it in the
      # post-drain sweep and deliver a shutdown signal.
      conn_id_late = unique_id()

      late_ws_pid =
        spawn(fn ->
          receive do
            :graceful_shutdown ->
              send(test_pid, :late_got_signal)
              :ok
          after
            5_000 -> :timeout
          end
        end)

      Task.start(fn ->
        Process.sleep(50)
        ConnectionTracker.register(conn_id_late, late_ws_pid)
        ConnectionTracker.set_type(conn_id_late, :websocket)
        ConnectionTracker.set_shutdown_target(conn_id_late, {:websocket, late_ws_pid})
      end)

      result = ConnectionTracker.shutdown_all(1_000)

      assert_received :early_got_signal
      assert_receive :late_got_signal, 2_000
      # Early is drained, late is drained via sweep. Both counted.
      assert result.drained >= 2
      assert result.killed == 0
    end
  end

  defp unique_id, do: :erlang.unique_integer([:positive])

  # Forwards every message it receives to `test_pid`, tagged, so a test can
  # see what the tracker sent a handler.
  defp spawn_mailbox_forwarder(test_pid, tag) do
    spawn(fn -> forward_loop(test_pid, tag) end)
  end

  defp forward_loop(test_pid, tag) do
    receive do
      msg ->
        send(test_pid, {tag, msg})
        forward_loop(test_pid, tag)
    end
  end

  defp spawn_idle do
    spawn(fn ->
      receive do
        :stop -> :ok
      end
    end)
  end

  defp connected_tcp_pair do
    test_pid = self()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    acceptor =
      spawn(fn ->
        {:ok, server_socket} = :gen_tcp.accept(listen)
        send(test_pid, {:accepted, server_socket})

        receive do
          :stop -> :gen_tcp.close(server_socket)
        end
      end)

    {:ok, client_socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    assert_receive {:accepted, _server_socket}, 1_000

    {client_socket, acceptor, listen}
  end

  defmodule StubHttp2Handler do
    @moduledoc false
    use GenServer

    def start_link(notify_pid) do
      GenServer.start_link(__MODULE__, notify_pid)
    end

    @impl true
    def init(notify_pid), do: {:ok, notify_pid}

    @impl true
    def handle_info(:graceful_shutdown, notify_pid) do
      send(notify_pid, :h2_graceful_shutdown)
      {:stop, :normal, notify_pid}
    end
  end

  defp await_forgotten(id, wait_ms \\ 1_000) do
    case ConnectionTracker.get_info(id) do
      :not_found ->
        :ok

      _row when wait_ms > 0 ->
        Process.sleep(10)
        await_forgotten(id, wait_ms - 10)

      row ->
        flunk("the killed connection's row was never removed: #{inspect(row)}")
    end
  end
end
