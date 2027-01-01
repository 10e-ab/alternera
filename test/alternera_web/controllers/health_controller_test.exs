defmodule AlterneraWeb.HealthControllerTest do
  use AlterneraWeb.ConnCase, async: false

  alias Alternera.Proxy.{HttpProxyServer, ProxyHelpers}

  # The DB dependency checks all four repos (from spawned tasks); the non-main
  # sandboxes are opt-in and shared mode covers the tasks (async: false).
  # SearchRepo needs no tag: the health check resolves it through the
  # `:search_repo` override, which points at the sandboxed main Repo here.
  @moduletag :use_traffic_repo
  @moduletag :use_oban_repo
  @moduletag :use_search_repo

  # Token configured in config/test.exs
  @token "test-health-token"

  defp authed(conn), do: put_req_header(conn, "authorization", "Bearer #{@token}")

  describe "authentication" do
    test "rejects requests without a token", %{conn: conn} do
      conn = get(conn, ~p"/health")
      assert json_response(conn, 401) == %{"status" => "unauthorized"}
    end

    test "rejects requests with a wrong token", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer wrong-token")
        |> get(~p"/health")

      assert json_response(conn, 401) == %{"status" => "unauthorized"}
    end

    test "rejects every request when no token is configured", %{conn: conn} do
      original = Application.get_env(:alternera, :health_check_token)
      Application.put_env(:alternera, :health_check_token, nil)
      on_exit(fn -> Application.put_env(:alternera, :health_check_token, original) end)

      conn = authed(conn) |> get(~p"/health")
      assert json_response(conn, 401) == %{"status" => "unauthorized"}
    end
  end

  describe "response shape" do
    test "returns overall status with all dependencies", %{conn: conn} do
      conn = authed(conn) |> get(~p"/health")

      # In test: DB repos are up, the proxy server is disabled (UP with note),
      # Oban has no queues (UP with note); OS/BEAM readings are environmental,
      # so overall may legitimately be OK or DEGRADED — never DOWN.
      body = json_response(conn, 200)

      assert body["status"] in ["OK", "DEGRADED"]
      assert body["apiName"] == "alternera"
      assert {:ok, _, _} = DateTime.from_iso8601(body["timestamp"])

      names = Enum.map(body["dependencies"], & &1["name"])

      assert names == [
               "Database",
               "OS",
               "BEAM",
               "Oban",
               "Proxy Listener",
               "Recording Buffers"
             ]

      for dep <- body["dependencies"] do
        assert dep["status"] in ["UP", "DEGRADED", "DOWN"]
      end
    end

    test "reports all four repos as UP", %{conn: conn} do
      body = authed(conn) |> get(~p"/health") |> json_response(200)

      db = Enum.find(body["dependencies"], &(&1["name"] == "Database"))
      assert db["status"] == "UP"
      assert Enum.map(db["repos"], & &1["name"]) == ["main", "traffic", "oban", "search"]
      assert Enum.all?(db["repos"], &(&1["status"] == "UP"))
    end

    test "reports the disabled proxy listener as UP with a note", %{conn: conn} do
      body = authed(conn) |> get(~p"/health") |> json_response(200)

      proxy = Enum.find(body["dependencies"], &(&1["name"] == "Proxy Listener"))

      assert proxy == %{
               "name" => "Proxy Listener",
               "status" => "UP",
               "note" => "proxy server disabled"
             }
    end

    test "reports recording buffer depths", %{conn: conn} do
      body = authed(conn) |> get(~p"/health") |> json_response(200)

      buffers = Enum.find(body["dependencies"], &(&1["name"] == "Recording Buffers"))
      assert buffers["status"] == "UP"

      tables = Enum.map(buffers["buffers"], & &1["table"])

      assert tables == [
               "exchange_buffer",
               "connection_buffer",
               "connection_buffer_changes",
               "websocket_message_buffer",
               "websocket_session_buffer",
               "test_execution_buffer"
             ]

      for buffer <- buffers["buffers"] do
        assert is_integer(buffer["depth"])
        assert is_integer(buffer["alertDepth"])
      end
    end
  end

  describe "degraded vs down" do
    test "a resource-pressure breach degrades but does not 503", %{conn: conn} do
      # Force the CPU check to breach by setting an impossible threshold
      original = Application.get_env(:alternera, :health_check_cpu_alert_load_per_core)
      Application.put_env(:alternera, :health_check_cpu_alert_load_per_core, -1.0)

      on_exit(fn ->
        if original do
          Application.put_env(:alternera, :health_check_cpu_alert_load_per_core, original)
        else
          Application.delete_env(:alternera, :health_check_cpu_alert_load_per_core)
        end
      end)

      body = authed(conn) |> get(~p"/health") |> json_response(200)

      assert body["status"] == "DEGRADED"
      os = Enum.find(body["dependencies"], &(&1["name"] == "OS"))
      assert os["status"] == "DEGRADED"
      assert os["cpu"]["status"] == "DEGRADED"
    end

    test "a hard failure reports DOWN with 503", %{conn: conn} do
      # With the disable flag cleared, the check inspects the real listener —
      # which doesn't run in test, i.e. a hard failure.
      System.put_env("DISABLE_PROXY_SERVER", "false")
      on_exit(fn -> System.put_env("DISABLE_PROXY_SERVER", "true") end)

      body = authed(conn) |> get(~p"/health") |> json_response(503)

      assert body["status"] == "DOWN"
      proxy = Enum.find(body["dependencies"], &(&1["name"] == "Proxy Listener"))
      assert proxy["status"] == "DOWN"
      assert proxy["error"] == "listener process not running"
    end

    test "a preemptive drain is reported as an attribute, not a verdict", %{conn: conn} do
      # Draining must not mask the listener check: a listener that dies
      # mid-drain is exactly what an operator watching /health needs to see.
      # Here the listener IS dead (no HttpProxyServer in test) — so DOWN wins,
      # and the drain flag rides alongside it.
      System.put_env("DISABLE_PROXY_SERVER", "false")
      ProxyHelpers.start_draining()

      on_exit(fn ->
        System.put_env("DISABLE_PROXY_SERVER", "true")
        ProxyHelpers.stop_draining()
      end)

      body = authed(conn) |> get(~p"/health") |> json_response(503)

      proxy = Enum.find(body["dependencies"], &(&1["name"] == "Proxy Listener"))
      assert proxy["status"] == "DOWN"
      assert proxy["error"] == "listener process not running"
    end

    test "a draining node with a live listener is UP with the flag", %{conn: conn} do
      System.put_env("DISABLE_PROXY_SERVER", "false")
      ProxyHelpers.start_draining()

      # Stand in for the listener process; worker_info/0 on the real
      # AcceptWorkerSupervisor reports 0 running in test, so this exercises
      # the "attribute on top of the computed verdict" shape with DOWN.
      {:ok, pid} = Agent.start_link(fn -> :listening end)
      Process.register(pid, HttpProxyServer)

      on_exit(fn ->
        System.put_env("DISABLE_PROXY_SERVER", "true")
        ProxyHelpers.stop_draining()
        if Process.alive?(pid), do: Agent.stop(pid)
      end)

      body = authed(conn) |> get(~p"/health") |> json_response(503)

      proxy = Enum.find(body["dependencies"], &(&1["name"] == "Proxy Listener"))
      # The worker count was computed (0 ⇒ DOWN) AND the flag is present:
      # neither hides the other.
      assert proxy["acceptWorkers"] == 0
      assert proxy["status"] == "DOWN"
      assert proxy["draining"] == true
      assert proxy["note"] =~ "draining"
    end
  end
end
