defmodule ReactiveProxy.Observatory.TestWorkerHealthTest do
  @moduledoc """
  Tests for the 027 pre-run health triage: `TestWorker.probe_health/2` and
  `TestWorker.probe_test_mode/3` must distinguish unreachable / auth-failed /
  not-test-enabled targets (FR-014) instead of a generic timeout.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Observatory.TestWorker

  defmodule OkPlug do
    @behaviour Plug
    import Plug.Conn
    def init(opts), do: opts
    def call(conn, _opts), do: send_resp(conn, 200, "ok")
  end

  defmodule Auth401Plug do
    @behaviour Plug
    import Plug.Conn
    def init(opts), do: opts
    def call(conn, _opts), do: send_resp(conn, 401, "unauthorized")
  end

  defmodule TestModeDisabledPlug do
    @moduledoc """
    Healthy instance with test mode off: the real TestController returns 403
    for every /api/test/* request when test_mode_enabled is false.
    """
    @behaviour Plug
    import Plug.Conn
    def init(opts), do: opts

    def call(%{request_path: "/api/system/health"} = conn, _opts),
      do: send_resp(conn, 200, "ok")

    def call(conn, _opts), do: send_resp(conn, 403, "test mode disabled")
  end

  defmodule RedirectPlug do
    @moduledoc "Simulates a prod release's force_ssl redirect for non-localhost hosts."
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn
      |> put_resp_header("location", "https://example.invalid/")
      |> send_resp(301, "")
    end
  end

  defp start_stub(plug) do
    {:ok, pid} =
      Bandit.start_link(
        plug: plug,
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1]
      )

    listener_pid =
      Supervisor.which_children(pid)
      |> Enum.find_value(fn
        {:listener, p, _, _} -> p
        _ -> nil
      end) || raise "listener not found"

    {{_, port}, _} = {ThousandIsland.Listener.listener_info(listener_pid), nil}
    on_exit(fn -> Process.exit(pid, :normal) end)
    "http://127.0.0.1:#{port}"
  end

  defp closed_port_url do
    {:ok, socket} = :gen_tcp.listen(0, [:binary])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    "http://127.0.0.1:#{port}"
  end

  describe "probe_health/2" do
    test "healthy target" do
      base_url = start_stub(OkPlug)
      assert :ok = TestWorker.probe_health(base_url, "key")
    end

    test "bad credentials → :auth_failed" do
      base_url = start_stub(Auth401Plug)
      assert {:error, :auth_failed} = TestWorker.probe_health(base_url, "wrong")
    end

    test "connection refused → :unreachable" do
      assert {:error, :unreachable} = TestWorker.probe_health(closed_port_url(), "key")
    end

    test "force_ssl redirect → :https_redirect (NOT a misleading :unreachable)" do
      base_url = start_stub(RedirectPlug)
      assert {:error, :https_redirect} = TestWorker.probe_health(base_url, "key")
      assert {:error, :https_redirect} = TestWorker.probe_test_mode(base_url, "key", nil)
    end
  end

  describe "probe_test_mode/3" do
    test "test-mode routes present" do
      base_url = start_stub(OkPlug)
      assert :ok = TestWorker.probe_test_mode(base_url, "key", Ash.UUID.generate())
    end

    test "healthy but test mode disabled → :not_test_enabled" do
      base_url = start_stub(TestModeDisabledPlug)

      assert {:error, :not_test_enabled} =
               TestWorker.probe_test_mode(base_url, "key", Ash.UUID.generate())
    end

    test "bad credentials → :auth_failed" do
      base_url = start_stub(Auth401Plug)

      assert {:error, :auth_failed} =
               TestWorker.probe_test_mode(base_url, "key", Ash.UUID.generate())
    end

    test "connection refused → :unreachable" do
      assert {:error, :unreachable} =
               TestWorker.probe_test_mode(closed_port_url(), "key", Ash.UUID.generate())
    end
  end

  describe "failure messages" do
    test "each triage outcome produces a distinct human message" do
      messages =
        for reason <- [:unreachable, :auth_failed, :not_test_enabled, :https_redirect] do
          TestWorker.health_failure_message(reason)
        end

      assert length(Enum.uniq(messages)) == 4
      assert Enum.all?(messages, &is_binary/1)
    end
  end
end
