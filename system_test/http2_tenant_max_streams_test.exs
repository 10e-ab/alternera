# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.Http2TenantMaxStreamsTest do
  @moduledoc """
  System test for per-tenant inbound_http2_max_concurrent_streams enforcement.

  Verifies that when a tenant's inbound_http2_max_concurrent_streams is set to a
  low value, HTTP/2 clients see that limit reflected in the server's SETTINGS frame.

  Run with: ./system_test/run_system_test.sh system_test/http2_tenant_max_streams_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  # h2c prior-knowledge inbound has no credential path (see identity-inventory.md);
  # this module's tests speak h2c to the proxy, so they are ip-auth-only.
  @moduletag :requires_ip_auth

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  @client_ip {127, 0, 0, 3}

  # The low value we'll set for testing. Must be > 0 and high enough to
  # still allow the test's own requests to complete.
  @test_max_streams 5

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port #{@proxy_port} for system tests"
    end

    Authenticator.init_cache()

    # Read current tenant setting so we can restore it on exit
    tenant = SystemTestHelper.get_system_test_tenant()
    original_value = tenant.inbound_http2_max_concurrent_streams

    # Enable inbound HTTP/2
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    # IMPORTANT: Restore defaults on exit, even if test crashes
    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()

      # Restore original max_concurrent_streams (nil means global default)
      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        inbound_http2_max_concurrent_streams: original_value
      })

      SystemTestHelper.refresh_remote_settings_cache()

      # Restore protocol defaults
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      Logger.info("Restored tenant settings to defaults")
    end)

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()

    # Start TestServer fresh for each test
    TestServer.start()

    %{tenant: tenant}
  end

  describe "per-tenant inbound_http2_max_concurrent_streams" do
    test "HTTP/2 client sees tenant's configured max_concurrent_streams in SETTINGS", %{
      tenant: tenant
    } do
      # Set the tenant's max_concurrent_streams to a low value
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          inbound_http2_max_concurrent_streams: @test_max_streams
        })

      wait_for_settings_propagation(
        tenant.id,
        :inbound_http2_max_concurrent_streams,
        @test_max_streams
      )

      # Connect with HTTP/2 prior knowledge (h2c)
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # The server may start with a conservative initial value and update later.
      # For h2c prior-knowledge, auth happens on the first request, which triggers
      # the smart initial SETTINGS update. So we need to send a request first.

      TestServer.add("/max-streams-check",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      base_url = TestServer.url()
      uri = URI.parse(base_url)
      # T074: relative `:path` + Host header.
      path = "/max-streams-check"
      headers = [{"host", "#{uri.host}:#{uri.port}"}]

      {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)

      # Collect response and any SETTINGS updates that arrive
      {conn, _response} = receive_response(conn, ref, 10_000)

      # After auth and SETTINGS update, check the server's advertised limit
      post_auth_max = Mint.HTTP2.get_server_setting(conn, :max_concurrent_streams)

      Logger.info(
        "Post-auth max_concurrent_streams: #{post_auth_max} (tenant limit: #{@test_max_streams})"
      )

      # The advertised value must be <= the tenant's configured limit.
      # It could be lower if stream budget or upstream mirroring further constrains it,
      # but it must never exceed the tenant setting.
      assert post_auth_max <= @test_max_streams,
             "Server advertised max_concurrent_streams #{post_auth_max} exceeds tenant limit #{@test_max_streams}"

      assert post_auth_max > 0, "max_concurrent_streams must be positive"

      Mint.HTTP2.close(conn)
    end

    test "restoring tenant setting to default allows higher concurrent streams", %{
      tenant: tenant
    } do
      # First, set a low limit
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          inbound_http2_max_concurrent_streams: @test_max_streams
        })

      wait_for_settings_propagation(
        tenant.id,
        :inbound_http2_max_concurrent_streams,
        @test_max_streams
      )

      # Connect and verify the low limit
      {:ok, conn_low} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      TestServer.add("/streams-low",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      base_url = TestServer.url()
      uri = URI.parse(base_url)
      path = "/streams-low"
      headers = [{"host", "#{uri.host}:#{uri.port}"}]

      {:ok, conn_low, ref} = Mint.HTTP2.request(conn_low, "GET", path, headers, nil)
      {conn_low, _response} = receive_response(conn_low, ref, 10_000)

      low_max = Mint.HTTP2.get_server_setting(conn_low, :max_concurrent_streams)
      Mint.HTTP2.close(conn_low)

      # Now restore to default (nil)
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          inbound_http2_max_concurrent_streams: nil
        })

      wait_for_settings_propagation(tenant.id, :inbound_http2_max_concurrent_streams, nil)

      # Connect again — should see a higher limit
      {:ok, conn_high} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      TestServer.add("/streams-high",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      path_high = "/streams-high"

      {:ok, conn_high, ref} = Mint.HTTP2.request(conn_high, "GET", path_high, headers, nil)
      {conn_high, _response} = receive_response(conn_high, ref, 10_000)

      high_max = Mint.HTTP2.get_server_setting(conn_high, :max_concurrent_streams)
      Mint.HTTP2.close(conn_high)

      Logger.info("Low limit: #{low_max}, Default limit: #{high_max}")

      assert low_max <= @test_max_streams,
             "Low limit #{low_max} should be <= #{@test_max_streams}"

      assert high_max > low_max,
             "Default limit #{high_max} should be higher than the restricted limit #{low_max}"
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────

  # Poll the settings cache on the running server until the expected value appears,
  # rather than using a fixed sleep which is fragile under load.
  defp wait_for_settings_propagation(tenant_id, key, expected_value, timeout_ms \\ 5_000) do
    SystemTestHelper.refresh_remote_settings_cache()
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Enum.reduce_while(1..50, :not_ready, fn _, _ ->
      settings = AlterneraProxy.SettingsCache.get_settings(tenant_id)
      actual = Map.get(settings, key)

      if actual == expected_value do
        {:halt, :ok}
      else
        if System.monotonic_time(:millisecond) > deadline do
          {:halt, {:timeout, actual}}
        else
          Process.sleep(100)
          {:cont, :not_ready}
        end
      end
    end)
    |> case do
      :ok ->
        :ok

      {:timeout, actual} ->
        raise "Settings propagation timed out: expected #{key}=#{inspect(expected_value)}, got #{inspect(actual)}"

      _ ->
        :ok
    end
  end

  defp receive_response(conn, ref, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_receive_response(conn, ref, deadline, %{status: nil, headers: [], body: []})
  end

  defp do_receive_response(conn, ref, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining <= 0 do
      raise "Timeout waiting for HTTP/2 response"
    end

    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, responses} ->
            {done, acc} = process_responses(responses, ref, acc)

            if done do
              {conn, finalize_response(acc)}
            else
              do_receive_response(conn, ref, deadline, acc)
            end

          {:error, _conn, reason, _responses} ->
            raise "HTTP/2 stream error: #{inspect(reason)}"

          :unknown ->
            do_receive_response(conn, ref, deadline, acc)
        end
    after
      remaining -> raise "Timeout waiting for HTTP/2 response"
    end
  end

  defp process_responses(responses, ref, acc) do
    Enum.reduce(responses, {false, acc}, fn response, {done, acc} ->
      case response do
        {:status, ^ref, status} -> {done, %{acc | status: status}}
        {:headers, ^ref, headers} -> {done, %{acc | headers: acc.headers ++ headers}}
        {:data, ^ref, data} -> {done, %{acc | body: [data | acc.body]}}
        {:done, ^ref} -> {true, acc}
        _ -> {done, acc}
      end
    end)
  end

  defp finalize_response(acc) do
    %{
      status: acc.status,
      headers: acc.headers,
      body: acc.body |> Enum.reverse() |> IO.iodata_to_binary()
    }
  end
end

# Run the tests
# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
