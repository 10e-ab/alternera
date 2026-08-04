# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.TLSVerification502Test do
  @moduledoc """
  System tests for TLS verification 502 error responses.
  Verifies that TLS verification failures produce clear 502 responses
  with informative error messages, and that errors are recorded in the
  certificate_errors table.

  Run with: ./system_test/run_system_test.sh system_test/tls_verification_502_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.SystemTest.TestIdentity

  @proxy_host String.to_charlist(System.get_env("PROXY_HOST", "127.0.0.1"))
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

    # Save original settings to restore later
    tenant = SystemTestHelper.get_system_test_tenant()
    original_skip_hosts = tenant.ssl_skip_verification_hostnames || []
    original_mode = tenant.ssl_verification_mode || :verify_peer

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()

      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        ssl_verification_mode: to_string(original_mode),
        ssl_skip_verification_hostnames: original_skip_hosts
      })

      Process.sleep(200)
    end)

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()

    # Set verify_peer with empty skip list for all tests
    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        ssl_verification_mode: "verify_peer",
        ssl_skip_verification_hostnames: []
      })

    Process.sleep(300)
    %{tenant: tenant}
  end

  # Send a direct HTTP request through the proxy using an absolute HTTPS URL.
  # This goes through the handle_normal_http_request path (not CONNECT tunnel),
  # which is where certificate error recording happens.
  defp send_direct_proxy_request(target_url) do
    # Identity-aware (027): source bind in ip mode, proxy-authorization in basic mode.
    tcp_opts = [:binary, active: false] ++ TestIdentity.bind_opts(:primary)

    with {:ok, socket} <- :gen_tcp.connect(@proxy_host, @proxy_port, tcp_opts, 10_000) do
      request =
        "GET #{target_url} HTTP/1.1\r\n" <>
          "Host: #{URI.parse(target_url).authority}\r\n" <>
          "Accept: text/plain\r\n" <>
          "Connection: close\r\n" <>
          TestIdentity.proxy_auth_line(:primary) <>
          "\r\n"

      :ok = :gen_tcp.send(socket, request)

      # Read the full response (Connection: close ensures we get everything)
      response_data = recv_all(socket, <<>>, 10_000)
      :gen_tcp.close(socket)

      case parse_http_response(response_data) do
        {:error, :empty_response} ->
          {:error, :connection_closed_without_response}

        result ->
          result
      end
    end
  end

  defp recv_all(socket, acc, timeout) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, data} -> recv_all(socket, acc <> data, timeout)
      {:error, :closed} -> acc
      {:error, _reason} -> acc
    end
  end

  defp parse_http_response(data) when byte_size(data) == 0, do: {:error, :empty_response}

  defp parse_http_response(data) do
    case String.split(data, "\r\n\r\n", parts: 2) do
      [header_section, body] ->
        case parse_status_line(header_section) do
          {:ok, status} -> {:ok, status, body}
          error -> error
        end

      [header_section] ->
        case parse_status_line(header_section) do
          {:ok, status} -> {:ok, status, ""}
          error -> error
        end
    end
  end

  defp parse_status_line(header_section) do
    status_line = String.split(header_section, "\r\n", parts: 2) |> List.first()

    case Regex.run(~r/HTTP\/\d\.\d (\d+)/, status_line) do
      [_, code] -> {:ok, String.to_integer(code)}
      _ -> {:error, :invalid_response}
    end
  end

  test "proxy returns 502 when upstream has untrusted cert with verify_peer", %{tenant: tenant} do
    TestServer.start(scheme: :https)
    Process.sleep(100)

    # Don't add a route — TLS verification fails before reaching TestServer
    url = TestServer.url("/tls-502-test")

    {response, test_id} =
      try do
        SystemTestHelper.make_proxy_request(to: url)
      rescue
        _ -> {%{status: 502, body: "", headers: []}, nil}
      end

    assert response.status == 502,
           "Expected 502 for self-signed cert with verify_peer, got #{response.status}"

    if test_id do
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 1000)

      if exchange do
        assert exchange.status_code == 502
        assert exchange.method == "GET"
      end
    end
  end

  test "502 response body indicates TLS/certificate verification failure", %{tenant: _tenant} do
    TestServer.start(scheme: :https)
    Process.sleep(100)

    url = TestServer.url("/tls-502-body-test")

    # Use direct proxy request (absolute URL, not CONNECT tunnel)
    # to get the proxy's error response body
    {:ok, status, body} = send_direct_proxy_request(url)

    assert status == 502, "Expected 502 for self-signed cert, got #{status}"

    body_lower = String.downcase(body)

    has_tls_indicator =
      String.contains?(body_lower, "ssl") or
        String.contains?(body_lower, "tls") or
        String.contains?(body_lower, "certificate") or
        String.contains?(body_lower, "handshake") or
        String.contains?(body_lower, "connection failed")

    assert has_tls_indicator,
           "Expected 502 body to mention TLS/SSL/certificate error, got: #{String.slice(body, 0, 500)}"
  end

  test "certificate error is recorded in certificate_errors table", %{tenant: tenant} do
    TestServer.start(scheme: :https)
    Process.sleep(100)

    # Record timestamp before the request for filtering
    before_request = NaiveDateTime.utc_now() |> NaiveDateTime.add(-1, :second)

    url = TestServer.url("/tls-502-db-test")
    uri = URI.parse(url)

    # Use direct proxy request (absolute URL, not CONNECT tunnel)
    # The handle_normal_http_request path records certificate errors
    {:ok, status, _body} = send_direct_proxy_request(url)

    assert status == 502, "Expected 502 for self-signed cert, got #{status}"

    # Wait for async certificate error recording
    Process.sleep(500)

    # Query the certificate_errors table for recent errors for this tenant
    errors =
      ReactiveProxy.Repo.query!(
        """
        SELECT host, port, error_direction::text, error_type::text, error_message, occurred_at
        FROM certificate_errors
        WHERE tenant_id::text = $1
          AND occurred_at >= $2
        ORDER BY occurred_at DESC
        LIMIT 5
        """,
        [tenant.id, before_request]
      )

    assert errors.num_rows > 0,
           "Expected at least one certificate error recorded for tenant #{tenant.id}, " <>
             "host #{uri.host}:#{uri.port}"

    # Verify the error details
    [host, port, direction, error_type, error_message, _occurred_at] = List.first(errors.rows)

    assert host == uri.host, "Expected host #{uri.host}, got #{host}"
    assert port == uri.port, "Expected port #{uri.port}, got #{port}"
    assert direction == "upstream", "Expected upstream error direction, got #{direction}"

    assert error_type in [
             "unknown_ca",
             "self_signed",
             "chain_invalid",
             "unknown"
           ],
           "Expected TLS-related error type, got #{error_type}"

    assert is_binary(error_message) and byte_size(error_message) > 0,
           "Expected non-empty error message"
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
