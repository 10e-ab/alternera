# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.TrailingHeadersRedactionTest do
  @moduledoc """
  System tests for trailing header redaction.

  Tests verify that HTTP trailers (headers sent after the body in chunked responses)
  are recorded in the database as `response_trailing_headers` and that sensitive
  values are redacted according to tenant redaction settings.

  A raw TCP upstream is used because Plug/Bandit do not expose a trailer API.
  The upstream listens on a random port and speaks raw HTTP/1.1 chunked with trailers.

  Run with: ./system_test/run_system_test.sh system_test/trailing_headers_redaction_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  @moduletag :byte_faithful_incompatible
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @original_settings_key :original_trailer_redaction_settings

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for system tests"
    end

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    original_settings = SystemTestHelper.get_tenant_settings(tenant.id)
    Process.put(@original_settings_key, original_settings)

    on_exit(fn ->
      original = Process.get(@original_settings_key)

      if original do
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: original.redaction_enabled || false,
          redact_headers: original.redact_headers || [],
          redact_query_params: original.redact_query_params || [],
          redact_body_patterns: original.redact_body_patterns || []
        })
      end
    end)

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()

    # Reset redaction settings before each test
    {:ok, _} =
      SystemTestHelper.update_tenant_redaction_settings(tenant, %{
        redaction_enabled: false,
        redact_headers: [],
        redact_query_params: [],
        redact_body_patterns: []
      })

    Process.sleep(200)

    %{tenant: tenant}
  end

  describe "Response trailing header redaction" do
    test "sensitive trailing headers are redacted when stored", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_headers: ["x-secret-token"]
        })

      Process.sleep(300)

      {server_port, server_pid} = start_chunked_trailer_server()

      on_exit(fn -> Process.exit(server_pid, :kill) end)

      upstream_url = "http://127.0.0.1:#{server_port}/trailers"

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: upstream_url,
          method: :get
        )

      assert response.status == 200
      assert response.body =~ "hello"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil, "Exchange not recorded"

      trailing = exchange.response_trailing_headers
      assert trailing != nil, "response_trailing_headers should be present"
      assert trailing != %{}, "response_trailing_headers should not be empty"

      # Sensitive trailer must be redacted
      assert trailing["x-secret-token"] == "[REDACTED]",
             "Expected x-secret-token to be redacted, got: #{inspect(trailing["x-secret-token"])}"

      # Non-sensitive trailer must NOT be redacted
      assert trailing["x-checksum"] == "abc123",
             "Expected x-checksum to be visible, got: #{inspect(trailing["x-checksum"])}"

      Logger.info("✓ Sensitive trailing headers are redacted in stored exchange")
    end

    test "non-sensitive trailing headers are stored as-is", %{tenant: tenant} do
      # Redaction enabled, but the trailer keys don't match any redact_headers pattern
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_headers: ["authorization"]
        })

      Process.sleep(300)

      {server_port, server_pid} = start_chunked_trailer_server()
      on_exit(fn -> Process.exit(server_pid, :kill) end)

      upstream_url = "http://127.0.0.1:#{server_port}/trailers"

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: upstream_url, method: :get)

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      trailing = exchange.response_trailing_headers

      # Neither trailer matches the redact pattern - both should be visible
      assert trailing["x-secret-token"] == "super-secret-value",
             "x-secret-token should not be redacted when not in redact_headers list"

      assert trailing["x-checksum"] == "abc123"

      Logger.info("✓ Non-sensitive trailing headers stored as-is")
    end

    test "trailing headers not recorded when redaction is disabled", %{tenant: tenant} do
      # Redaction disabled — trailers still stored, not redacted
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: false,
          redact_headers: ["x-secret-token"]
        })

      Process.sleep(300)

      {server_port, server_pid} = start_chunked_trailer_server()
      on_exit(fn -> Process.exit(server_pid, :kill) end)

      upstream_url = "http://127.0.0.1:#{server_port}/trailers"

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: upstream_url, method: :get)

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      trailing = exchange.response_trailing_headers

      # Not redacted when redaction is disabled
      assert trailing["x-secret-token"] == "super-secret-value",
             "Expected plain value when redaction is disabled, got: #{inspect(trailing["x-secret-token"])}"

      Logger.info("✓ Trailing headers stored without redaction when redaction is disabled")
    end
  end

  # ---------------------------------------------------------------------------
  # Raw TCP upstream server that sends a chunked HTTP/1.1 response with trailers
  # ---------------------------------------------------------------------------

  # Starts a minimal raw TCP server on a random port that accepts one connection,
  # reads the HTTP request, and responds with a chunked body followed by trailers.
  # Returns {port, server_pid}.
  defp start_chunked_trailer_server do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, listen_socket} =
          :gen_tcp.listen(0, [
            :binary,
            active: false,
            reuseaddr: true,
            packet: :raw
          ])

        {:ok, {_addr, port}} = :inet.sockname(listen_socket)
        send(parent, {:server_port, port})

        # Accept multiple connections so the test can retry if needed
        accept_loop(listen_socket)
      end)

    port =
      receive do
        {:server_port, p} -> p
      after
        2000 -> raise "Timed out waiting for trailer server to start"
      end

    {port, pid}
  end

  defp accept_loop(listen_socket) do
    case :gen_tcp.accept(listen_socket, 5000) do
      {:ok, client} ->
        spawn(fn -> handle_connection(client) end)
        accept_loop(listen_socket)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        accept_loop(listen_socket)
    end
  end

  defp handle_connection(socket) do
    # Drain the incoming request (we don't need to parse it)
    drain_request(socket)

    # Send chunked HTTP/1.1 response with trailing headers
    response = [
      "HTTP/1.1 200 OK\r\n",
      "Transfer-Encoding: chunked\r\n",
      "Trailer: x-secret-token\r\n",
      "Trailer: x-checksum\r\n",
      "\r\n",
      # Chunk: "hello"
      "5\r\n",
      "hello\r\n",
      # Terminal chunk
      "0\r\n",
      # Trailers
      "x-secret-token: super-secret-value\r\n",
      "x-checksum: abc123\r\n",
      "\r\n"
    ]

    :gen_tcp.send(socket, response)
    :gen_tcp.close(socket)
  end

  # Read from socket until we see the end of the HTTP request headers (\r\n\r\n).
  # For this test the proxy sends no body (GET request), so headers = full request.
  defp drain_request(socket, buffer \\ "") do
    case :gen_tcp.recv(socket, 0, 2000) do
      {:ok, data} ->
        buffer = buffer <> data

        if String.contains?(buffer, "\r\n\r\n") do
          :ok
        else
          drain_request(socket, buffer)
        end

      {:error, _} ->
        :ok
    end
  end
end

ExUnit.run()
