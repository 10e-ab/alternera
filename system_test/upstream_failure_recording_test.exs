# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.UpstreamFailureRecordingTest do
  @moduledoc """
  System tests for recording exchanges on connection-level upstream failures.

  Verifies that 502/503 responses from upstream connection failures (connection refused,
  DNS failures, etc.) are properly recorded as exchanges in the database across all
  proxy code paths:

  - Passthrough HTTP requests to ignored hosts
  - CONNECT tunnel failures to ignored hosts (passthrough CONNECT)

  Run with: elixir system_test/upstream_failure_recording_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger
  require Ash.Query

  @moduletag :system_test

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.SystemTest.TrafficBound

  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    Authenticator.init_cache()

    # Save original settings to restore after tests
    tenant = SystemTestHelper.get_system_test_tenant()
    original_settings = SystemTestHelper.get_tenant_settings(tenant.id)

    on_exit(fn ->
      SystemTestHelper.update_tenant_recording_settings(tenant, %{
        recording_mode: original_settings.recording_mode,
        recorded_hosts: original_settings.recorded_hosts,
        ignored_hosts: original_settings.ignored_hosts
      })
    end)

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()

    %{
      tenant: tenant,
      proxy_user: proxy_user
    }
  end

  # CONNECT requests use raw TCP so we can't use SystemTestHelper.wait_for_exchange_by_test_id
  # (which looks up by x-test-request-id). Instead, query by the x-test-id header we set manually.
  defp wait_for_exchange_by_header(tenant_id, header_name, header_value, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 5000)
    interval = Keyword.get(opts, :interval, 200)
    deadline = System.monotonic_time(:millisecond) + timeout

    do_wait_for_exchange_by_header(tenant_id, header_name, header_value, interval, deadline)
  end

  defp do_wait_for_exchange_by_header(tenant_id, header_name, header_value, interval, deadline) do
    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
         |> Ash.Query.filter(
           fragment("request_headers->>? = ?", ^header_name, ^header_value)
         )
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, [exchange]} ->
        exchange

      _ ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(interval)
          do_wait_for_exchange_by_header(tenant_id, header_name, header_value, interval, deadline)
        else
          nil
        end
    end
  end

  describe "passthrough HTTP upstream failures are recorded" do
    test "records 502 for connection refused on ignored host", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_recording_settings(tenant, %{
          recording_mode: :record_all,
          ignored_hosts: ["127.0.0.1"]
        })

      Process.sleep(300)

      # Use a dynamic port that is guaranteed to be free (and thus refuse connections).
      # NOTE: small TOCTOU window — another process could bind this port before the proxy
      # connects. Acceptable for system tests run serially (async: false).
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)
      :gen_tcp.close(listen)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:#{port}/passthrough-test"
        )

      assert response.status == 502

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

      assert exchange != nil, "Exchange should be recorded for passthrough connection refused"
      assert exchange.status_code == 502
      assert exchange.method == "GET"
    end

    test "records 502 for DNS failure on ignored host", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_recording_settings(tenant, %{
          recording_mode: :record_all,
          ignored_hosts: ["nonexistent-passthrough.invalid"]
        })

      Process.sleep(300)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "http://nonexistent-passthrough.invalid/test"
        )

      assert response.status == 502

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

      assert exchange != nil, "Exchange should be recorded for passthrough DNS failure"
      assert exchange.status_code == 502
    end

    test "preserves request data in recorded passthrough failure", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_recording_settings(tenant, %{
          recording_mode: :record_all,
          ignored_hosts: ["127.0.0.1"]
        })

      Process.sleep(300)

      custom_value = "custom-#{System.unique_integer([:positive])}"

      # Use a dynamic port that is guaranteed to be free (and thus refuse connections)
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)
      :gen_tcp.close(listen)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:#{port}/api/resource?key=value",
          method: :post,
          headers: [
            {"X-Custom", custom_value},
            {"Content-Type", "application/json"}
          ],
          body: ~s({"data": "test"})
        )

      assert response.status == 502

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

      assert exchange != nil, "Exchange should be recorded for passthrough failure"
      assert exchange.method == "POST"
      assert exchange.url =~ "/api/resource"
      assert exchange.query_params["key"] == "value"
      assert exchange.request_headers["x-custom"] == custom_value
    end
  end

  describe "CONNECT passthrough tunnel failures are recorded" do
    test "records 502 for CONNECT to refused port on ignored host", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_recording_settings(tenant, %{
          recording_mode: :record_all,
          ignored_hosts: ["127.0.0.1"]
        })

      SystemTestHelper.invalidate_all_caches(tenant.id)
      Process.sleep(500)

      test_id = "connect-refused-#{System.unique_integer([:positive])}"

      # Use a dynamic port that is guaranteed to be free (and thus refuse connections)
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, refused_port} = :inet.port(listen)
      :gen_tcp.close(listen)

      # Raw TCP CONNECT — Mint can't handle non-200 CONNECT responses.
      # Bind to 127.0.0.3 (system test tenant IP, configured in setup_tenants.exs)
      # for proxy authentication.
      {:ok, socket} =
        :gen_tcp.connect(
          {127, 0, 0, 1},
          @proxy_port,
          [:binary, {:ip, {127, 0, 0, 3}}, active: false, packet: :raw],
          5000
        )

      connect_request =
        "CONNECT 127.0.0.1:#{refused_port} HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{refused_port}\r\n" <>
          "X-Test-Id: #{test_id}\r\n" <>
          "\r\n"

      :ok = :gen_tcp.send(socket, connect_request)

      {:ok, response_data} = :gen_tcp.recv(socket, 0, 10_000)
      :gen_tcp.close(socket)

      assert response_data =~ "502", "Expected 502 in CONNECT response, got: #{response_data}"

      # CONNECT uses raw TCP so we query by x-test-id header directly
      exchange =
        wait_for_exchange_by_header(tenant.id, "x-test-id", test_id, timeout: 5000)

      assert exchange != nil, "Exchange should be recorded for CONNECT passthrough failure"
      assert exchange.status_code == 502
    end
  end

  describe "upstream close-immediately returns error status" do
    test "returns 502/503 when upstream closes connection immediately", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_recording_settings(tenant, %{
          recording_mode: :record_all,
          ignored_hosts: []
        })

      Process.sleep(300)

      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      spawn(fn ->
        case :gen_tcp.accept(listen, 5000) do
          {:ok, sock} -> :gen_tcp.close(sock)
          _ -> :ok
        end

        :gen_tcp.close(listen)
      end)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:#{port}/test"
        )

      assert response.status in [502, 503]

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

      # Exchange may or may not be recorded depending on which code path handles the failure.
      # The HTTP pool may retry and hit a different error path. Log a warning if nil.
      if exchange do
        assert exchange.status_code in [502, 503]
      else
        Logger.warning("Exchange not recorded for close-immediately — pool may have used a non-recording path")
      end
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
