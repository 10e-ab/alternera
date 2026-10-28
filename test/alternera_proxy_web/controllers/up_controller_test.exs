defmodule AlterneraProxyWeb.UpControllerTest do
  @moduledoc """
  Readiness probe (`GET /up`) — round-one item 1 of the LB rollout in
  `docs/MULTI_INSTANCE_DEPLOYMENT_PLAN.md`.

  `async: false`: the drain assertions flip the process-wide `:shutting_down`
  and `:draining` persistent_terms that the real listener reads.
  """
  use AlterneraProxyWeb.ConnCase, async: false

  alias AlterneraProxy.Proxy.AcceptWorkerSupervisor
  alias AlterneraProxy.Proxy.HttpProxyServer
  alias AlterneraProxy.Proxy.ProxyHelpers
  alias AlterneraProxy.Telemetry.PerformanceMetrics

  @shutting_down_key {HttpProxyServer, :shutting_down}
  @draining_key {HttpProxyServer, :draining}

  # The suite runs with DISABLE_PROXY_SERVER=true (no listener), so the
  # listener-dependent branches are exercised by clearing it for one test and
  # putting it back afterwards.
  defp with_proxy_enabled(fun) do
    original = System.get_env("DISABLE_PROXY_SERVER")
    System.delete_env("DISABLE_PROXY_SERVER")

    try do
      fun.()
    after
      if original, do: System.put_env("DISABLE_PROXY_SERVER", original)
    end
  end

  # The controller only asks `Process.whereis/1`, so a plain registered process
  # stands in for the listener that the test env does not start. If a real one
  # IS registered (suite run against a booted proxy), use it rather than
  # raising `ArgumentError` from a name clash.
  defp with_listener(fun) do
    if Process.whereis(HttpProxyServer) do
      fun.()
    else
      {:ok, pid} = Agent.start_link(fn -> :listening end)
      Process.register(pid, HttpProxyServer)

      try do
        fun.()
      after
        Process.unregister(HttpProxyServer)
        Agent.stop(pid)
      end
    end
  end

  # The shutdown flag — set by `HttpProxyServer.terminate/2`.
  defp shutting_down(value) do
    original = :persistent_term.get(@shutting_down_key, false)
    :persistent_term.put(@shutting_down_key, value)
    on_exit(fn -> :persistent_term.put(@shutting_down_key, original) end)
  end

  # The preemptive drain flag — set by an operator (or by `prep_stop/1`) while
  # the node is still running and serving.
  defp draining(value) do
    original = :persistent_term.get(@draining_key, false)
    if value, do: ProxyHelpers.start_draining(), else: ProxyHelpers.stop_draining()
    on_exit(fn -> :persistent_term.put(@draining_key, original) end)
  end

  describe "authentication" do
    test "requires no token, unlike the deep /health endpoint", %{conn: conn} do
      # The whole point: an LB cannot carry a bearer token.
      assert %{status: 200} = get(conn, ~p"/up")
      assert %{status: 401} = get(conn, ~p"/health")
    end
  end

  describe "response shape" do
    test "reports UP and forbids caching", %{conn: conn} do
      conn = get(conn, ~p"/up")

      assert %{"status" => "UP", "draining" => false} = json_response(conn, 200)
      assert get_resp_header(conn, "cache-control") == ["no-store"]
    end

    test "carries no node identity — the endpoint is unauthenticated", %{conn: conn} do
      # `node()` discloses the internal hostname/IP under RELEASE_DISTRIBUTION=name,
      # and an LB needs only the status code. /health is where identity lives.
      body = json_response(get(conn, ~p"/up"), 200)

      refute Map.has_key?(body, "instanceId")
      refute body |> Jason.encode!() |> String.contains?(Atom.to_string(node()))
    end

    test "with the proxy disabled it says so instead of inventing listener data", %{conn: conn} do
      body = json_response(get(conn, ~p"/up"), 200)

      assert body["note"] == "proxy server disabled"
      refute Map.has_key?(body, "proxy")
    end

    test "with a listener running it reports port, workers and connections", %{conn: conn} do
      with_proxy_enabled(fn ->
        # No accept workers are running in the test env, so this is the
        # 0-workers verdict: 503, but still a fully populated proxy section.
        body = json_response(with_listener(fn -> get(conn, ~p"/up") end), 503)

        assert %{"port" => port, "acceptWorkers" => 0, "activeConnections" => active} =
                 body["proxy"]

        assert is_integer(port)
        assert is_integer(active)
        assert body["reason"] == "no running accept workers"
      end)
    end
  end

  describe "force_ssl exclusion (config/prod.exs)" do
    # The prod endpoint redirects plain HTTP to https. An LB probe carries no
    # X-Forwarded-Proto, so without an exclusion /up would answer 301 before
    # reaching the controller — and a check accepting 3xx would call a
    # draining node healthy forever. Read the real prod value so the two
    # cannot drift.
    @prod_force_ssl Config.Reader.read!("config/prod.exs")
                    |> get_in([:alternera_proxy, AlterneraProxyWeb.Endpoint, :force_ssl])

    defp redirected?(path) do
      init = Plug.SSL.init(@prod_force_ssl ++ [host: nil])

      %Plug.Conn{} = base = Plug.Test.conn(:get, "http://proxy.example.com" <> path)

      Plug.SSL.call(%{base | scheme: :http}, init).status == 301
    end

    test "/up is not redirected" do
      refute redirected?("/up")
    end

    test "other paths are still redirected" do
      assert redirected?("/health")
      assert redirected?("/")
    end
  end

  describe "readiness verdict" do
    test "a preemptively drained node reports 503 so the LB stops sending new work", %{conn: conn} do
      with_proxy_enabled(fn ->
        draining(true)

        body = json_response(with_listener(fn -> get(conn, ~p"/up") end), 503)

        assert body["status"] == "DOWN"
        assert body["draining"] == true
        assert body["reason"] == "draining"
      end)
    end

    test "a shutting-down node is distinguishable from a preemptive drain", %{conn: conn} do
      # Same status code, different reason. An operator reading the body needs
      # to tell "someone drained this on purpose" from "this node is going
      # away right now".
      with_proxy_enabled(fn ->
        shutting_down(true)

        body = json_response(with_listener(fn -> get(conn, ~p"/up") end), 503)

        assert body["status"] == "DOWN"
        assert body["draining"] == true
        assert body["reason"] == "shutting down"
      end)
    end

    test "stop_draining/0 puts the node back in the rotation", %{conn: conn} do
      draining(true)
      assert %{status: 503} = get(conn, ~p"/up")

      ProxyHelpers.stop_draining()
      assert %{"status" => "UP", "draining" => false} = json_response(get(conn, ~p"/up"), 200)
    end

    test "a drained proxy-disabled node also leaves the rotation", %{conn: conn} do
      # A web-only node has no listener, but it is still behind the LB, and
      # `Application.prep_stop/1` drains every node on SIGTERM. Answering 200
      # here would keep sending it web traffic while it shuts down.
      draining(true)

      body = json_response(get(conn, ~p"/up"), 503)

      assert body["status"] == "DOWN"
      assert body["draining"] == true
      # No listener to describe — and inventing one would be worse than nil.
      assert body["proxy"] == nil
    end

    test "a probe that exits reports 503 and logs why", %{conn: conn} do
      # Stand in for the accept-worker supervisor with a process that does not
      # answer `count_children/1`: it dies on the call and exits the probe —
      # the case the `catch` clause exists for. Operators need a log line for
      # it, so this asserts the log, not just the status.
      # The stand-in is meant to die on the probe's call and nobody else's, but
      # the metrics queue sampler calls the accept-worker supervisor every
      # 500ms while it is enabled — and earlier test files enable it and leave
      # it that way. That tick kills the stand-in and releases the name, so the
      # probe finds nothing registered and answers "no running accept workers"
      # instead of reaching the exit this test is about. Disabled is the
      # suite's default state; every test that wants the sampler enables it.
      PerformanceMetrics.disable()

      original = Process.whereis(AcceptWorkerSupervisor)
      if original, do: Process.unregister(AcceptWorkerSupervisor)
      # Unlinked: the stand-in is meant to die, and must not take the test with it.
      {:ok, stub} = Agent.start(fn -> :not_a_supervisor end)
      Process.register(stub, AcceptWorkerSupervisor)

      on_exit(fn ->
        if Process.whereis(AcceptWorkerSupervisor) == stub do
          Process.unregister(AcceptWorkerSupervisor)
        end

        if original && Process.alive?(original) && Process.whereis(AcceptWorkerSupervisor) == nil do
          Process.register(original, AcceptWorkerSupervisor)
        end
      end)

      # The test env pins `config :logger, level: :none`, which filters at the
      # source — a capture handler alone would see nothing. Raised for this
      # module only: the primary level is global.
      Logger.put_module_level(AlterneraProxyWeb.UpController, :error)
      on_exit(fn -> Logger.delete_module_level(AlterneraProxyWeb.UpController) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_proxy_enabled(fn ->
            with_listener(fn ->
              body = json_response(get(conn, ~p"/up"), 503)
              assert body["status"] == "DOWN"
              assert body["reason"] =~ "probe failed"
            end)
          end)
        end)

      assert log =~ "[Up] Readiness probe exited"
    end

    test "a dead listener process reports 503", %{conn: conn} do
      with_proxy_enabled(fn ->
        # Nothing is registered under HttpProxyServer in the test env, which is
        # exactly the "listener process is gone" case.
        refute Process.whereis(HttpProxyServer)

        body = json_response(get(conn, ~p"/up"), 503)

        assert body["status"] == "DOWN"
        assert body["reason"] == "listener not running"
        assert body["draining"] == false
      end)
    end
  end
end
