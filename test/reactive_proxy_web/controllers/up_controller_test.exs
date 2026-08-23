defmodule ReactiveProxyWeb.UpControllerTest do
  @moduledoc """
  Readiness probe (`GET /up`) — round-one item 1 of the LB rollout in
  `docs/MULTI_INSTANCE_DEPLOYMENT_PLAN.md`.

  `async: false`: the drain assertions flip the process-wide
  `:shutting_down` persistent_term that the real listener reads.
  """
  use ReactiveProxyWeb.ConnCase, async: false

  alias ReactiveProxy.Proxy.HttpProxyServer

  @shutting_down_key {HttpProxyServer, :shutting_down}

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

  defp drain(value) do
    original = :persistent_term.get(@shutting_down_key, false)
    :persistent_term.put(@shutting_down_key, value)
    on_exit(fn -> :persistent_term.put(@shutting_down_key, original) end)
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
                    |> get_in([:reactive_proxy, ReactiveProxyWeb.Endpoint, :force_ssl])

    defp redirected?(path) do
      init = Plug.SSL.init(@prod_force_ssl ++ [host: nil])

      conn =
        %Plug.Conn{Plug.Test.conn(:get, "http://proxy.example.com" <> path) | scheme: :http}

      Plug.SSL.call(conn, init).status == 301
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
    test "a draining node reports 503 so the LB stops sending new work", %{conn: conn} do
      with_proxy_enabled(fn ->
        drain(true)

        body = json_response(with_listener(fn -> get(conn, ~p"/up") end), 503)

        assert body["status"] == "DOWN"
        assert body["draining"] == true
        assert body["reason"] == "draining"
      end)
    end

    test "draining still reports 200 on a proxy-disabled node", %{conn: conn} do
      # A web-only node has no listener to drain; the flag must not take the
      # web tier out of rotation.
      drain(true)

      assert %{"status" => "UP"} = json_response(get(conn, ~p"/up"), 200)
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
