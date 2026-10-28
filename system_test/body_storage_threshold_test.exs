# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Load HTTP/2 client and mock server for HTTP/2 tests
Code.require_file("system_test/support/http2_client.ex")
Code.require_file("system_test/support/http2_mock_server.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.BodyStorageThresholdTest do
  @moduledoc """
  System tests for body storage threshold behavior.

  Tests verify that the `save_large_payload_to_file_domains` setting correctly
  controls whether large payloads (>64KB) are stored to file or truncated.

  This test suite was created to validate the fix for a bug where:
  - Tenant has `save_large_payload_to_file_domains: []` (empty)
  - Large payloads (>64KB) were being stored to file instead of truncated
  - Root cause: `request_host` being `nil` allowed file storage regardless of settings

  Run with: ./system_test/run_system_test.sh system_test/body_storage_threshold_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false

  alias AlterneraProxy.SystemTest.SystemTestHelper

  require Logger

  # 64KB threshold (same as StreamingBodyCollector)
  @inline_threshold 64 * 1024
  # Generate payloads over threshold
  @large_payload_size @inline_threshold + 1024

  setup_all do
    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()

    # Save original settings to restore later
    original_file_domains = tenant.save_large_payload_to_file_domains || []

    on_exit(fn ->
      # Restore original settings
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_file_storage_domains(tenant, original_file_domains)
    end)

    %{
      tenant: tenant,
      proxy_user: proxy_user,
      original_file_domains: original_file_domains
    }
  end

  setup %{tenant: tenant, original_file_domains: original_file_domains} do
    # Reset to original file domains before each test
    SystemTestHelper.update_tenant_file_storage_domains(tenant, original_file_domains)
    :ok
  end

  # Helper to generate a large text payload
  defp generate_large_payload(size) do
    # Create a deterministic but varied payload
    base = "PAYLOAD_DATA_BLOCK_"
    iterations = div(size, byte_size(base)) + 1
    payload = String.duplicate(base, iterations)
    binary_part(payload, 0, size)
  end

  describe "Empty domains list - should truncate large payloads" do
    @describetag :body_storage_threshold

    setup do
      {:ok, _pid} = TestServer.start()
      :ok
    end

    test "large response body is truncated when save_large_payload_to_file_domains is empty", %{
      tenant: tenant
    } do
      # Configure tenant with empty domains list - should truncate large payloads
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, [])
      Process.sleep(200)

      large_response = generate_large_payload(@large_payload_size)

      TestServer.add("/large-response-truncate-test",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.send_resp(200, large_response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/large-response-truncate-test"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange should be recorded"

      # CRITICAL ASSERTION: Storage type should NOT be :file
      # With empty domains list, large payloads should be truncated to inline storage
      assert exchange.response_storage_type in [:inline_text, :inline_binary],
             """
             BUG DETECTED: Large payload stored to file when it should be truncated!
             Expected storage_type: :inline_text or :inline_binary
             Actual storage_type: #{inspect(exchange.response_storage_type)}

             This indicates the save_large_payload_to_file_domains setting is not being respected.
             Check StreamingBodyCollector.should_allow_file_storage?/1 for the bug where
             request_host being nil allows file storage regardless of tenant settings.
             """

      # Verify truncation flag is set
      assert exchange.response_is_truncated == true,
             "Expected response_is_truncated to be true for large payload with empty domains list"

      # Verify stored body is truncated to inline threshold
      stored_body = exchange.response_text_body || exchange.response_binary_body

      assert byte_size(stored_body) <= @inline_threshold,
             "Stored body should be truncated to #{@inline_threshold} bytes, got #{byte_size(stored_body)}"

      # Verify original size is still recorded correctly
      assert exchange.response_body_size == byte_size(large_response),
             "Original body size should be recorded as #{byte_size(large_response)}, got #{exchange.response_body_size}"

      Logger.info("""
      Test passed: Large response body correctly truncated
        - Storage type: #{inspect(exchange.response_storage_type)}
        - Is truncated: #{exchange.response_is_truncated}
        - Original size: #{exchange.response_body_size}
        - Stored size: #{byte_size(stored_body)}
      """)
    end

    @tag timeout: 180_000
    test "large request body is truncated when save_large_payload_to_file_domains is empty", %{
      tenant: tenant
    } do
      # Configure tenant with empty domains list
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, [])
      Process.sleep(200)

      large_body = generate_large_payload(@large_payload_size)

      TestServer.add("/large-request-truncate-test",
        via: :post,
        to: fn conn ->
          # Recursive body reading for large payloads
          read_all = fn read_all, conn, acc ->
            case Plug.Conn.read_body(conn, length: 1_000_000, read_timeout: 60_000) do
              {:ok, data, conn} -> {acc <> data, conn}
              {:more, data, conn} -> read_all.(read_all, conn, acc <> data)
            end
          end

          {_body, conn} = read_all.(read_all, conn, "")
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/large-request-truncate-test"),
          body: large_body,
          headers: [{"content-type", "text/plain"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      # CRITICAL: Request body should NOT be stored to file
      assert exchange.request_storage_type in [:inline_text, :inline_binary],
             """
             BUG DETECTED: Large request body stored to file when it should be truncated!
             Expected storage_type: :inline_text or :inline_binary
             Actual storage_type: #{inspect(exchange.request_storage_type)}
             """

      assert exchange.request_is_truncated == true
      stored_body = exchange.request_text_body || exchange.request_binary_body
      assert byte_size(stored_body) <= @inline_threshold
      assert exchange.request_body_size == byte_size(large_body)
    end
  end

  describe "Configured domains list - should store to file" do
    @describetag :body_storage_threshold

    setup do
      {:ok, _pid} = TestServer.start()
      :ok
    end

    test "large response body is stored to file when domain is in configured list", %{
      tenant: tenant
    } do
      # Configure tenant to allow file storage for localhost
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      large_response = generate_large_payload(@large_payload_size)

      TestServer.add("/large-response-file-test",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.send_resp(200, large_response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/large-response-file-test"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      # Verify storage type is file
      assert exchange.response_storage_type == :file,
             "Expected :file storage for domain in configured list, got #{inspect(exchange.response_storage_type)}"

      # Verify file path is set
      assert exchange.response_body_file_path != nil,
             "File path should be set for file storage"

      assert File.exists?(exchange.response_body_file_path),
             "File should exist at #{exchange.response_body_file_path}"

      # Verify truncation flag is NOT set
      assert exchange.response_is_truncated == false,
             "File storage should not be truncated"

      # Verify file content matches original
      {:ok, stored_content} = File.read(exchange.response_body_file_path)
      assert stored_content == large_response

      # Verify size is recorded correctly
      assert exchange.response_body_size == byte_size(large_response)

      Logger.info("""
      Test passed: Large response body correctly stored to file
        - Storage type: #{inspect(exchange.response_storage_type)}
        - File path: #{exchange.response_body_file_path}
        - Is truncated: #{exchange.response_is_truncated}
        - Body size: #{exchange.response_body_size}
      """)
    end

    test "large request body is stored to file when domain is in configured list", %{
      tenant: tenant
    } do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      large_body = generate_large_payload(@large_payload_size)

      TestServer.add("/large-request-file-test",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 30_000)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/large-request-file-test"),
          body: large_body,
          headers: [{"content-type", "text/plain"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      # Verify file storage
      assert exchange.request_storage_type == :file
      assert exchange.request_body_file_path != nil
      assert File.exists?(exchange.request_body_file_path)
      assert exchange.request_is_truncated == false

      {:ok, stored_content} = File.read(exchange.request_body_file_path)
      assert stored_content == large_body
      assert exchange.request_body_size == byte_size(large_body)
    end
  end

  describe "Small payloads - should always be inline" do
    @describetag :body_storage_threshold

    setup do
      {:ok, _pid} = TestServer.start()
      :ok
    end

    test "small response body is stored inline regardless of domain settings", %{tenant: tenant} do
      # Even with empty domains list, small payloads should be inline (not truncated)
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, [])
      Process.sleep(200)

      # Small payload under threshold
      small_response = generate_large_payload(@inline_threshold - 1024)

      TestServer.add("/small-response-test",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.send_resp(200, small_response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/small-response-test"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      # Verify inline storage
      assert exchange.response_storage_type in [:inline_text, :inline_binary],
             "Small payload should be stored inline, got #{inspect(exchange.response_storage_type)}"

      # Verify NOT truncated
      assert exchange.response_is_truncated == false,
             "Small payload should not be truncated"

      # Verify full content is stored
      stored_body = exchange.response_text_body || exchange.response_binary_body
      assert stored_body == small_response
      assert exchange.response_body_size == byte_size(small_response)
    end

    test "small request body is stored inline regardless of domain settings", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, [])
      Process.sleep(200)

      small_body = generate_large_payload(@inline_threshold - 1024)

      TestServer.add("/small-request-test",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 30_000)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/small-request-test"),
          body: small_body,
          headers: [{"content-type", "text/plain"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      assert exchange.request_storage_type in [:inline_text, :inline_binary]
      assert exchange.request_is_truncated == false
      stored_body = exchange.request_text_body || exchange.request_binary_body
      assert stored_body == small_body
    end

    test "payload exactly at 64KB threshold is stored inline without truncation", %{
      tenant: tenant
    } do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, [])
      Process.sleep(200)

      # Exactly 64KB - should fit inline
      exact_payload = generate_large_payload(@inline_threshold)

      TestServer.add("/exact-threshold-test",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 30_000)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/exact-threshold-test"),
          body: exact_payload,
          headers: [{"content-type", "text/plain"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      # Exactly at threshold should be stored inline without truncation
      assert exchange.request_storage_type in [:inline_text, :inline_binary]
      assert exchange.request_is_truncated == false
      assert exchange.request_body_size == @inline_threshold
    end
  end

  describe "HTTP/2 - Empty domains list should truncate (BUG: currently stores to file)" do
    # These tests exercise the HTTP/2 code path through H2StreamWriter.
    #
    # BUG: The H2StreamWriter doesn't pass `request_host` or `save_large_payload_domains`
    # to StreamingBodyCollector, causing `request_host` to be `nil`. The bug in
    # StreamingBodyCollector.should_allow_file_storage?/1 allows file storage when
    # request_host is nil, bypassing the tenant's configuration.
    #
    # Expected behavior: Large payloads should be truncated when domain list is empty.
    # Actual behavior: Large payloads are stored to file regardless of domain list.

    @describetag :body_storage_threshold
    @describetag :http2
    @describetag timeout: 120_000

    alias AlterneraProxy.SystemTest.Http2Client
    alias AlterneraProxy.SystemTest.Http2MockServer

    setup %{tenant: tenant} do
      # Enable HTTP/2 for both inbound (client->proxy) and outbound (proxy->upstream) connections
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      # Start Http2MockServer which uses Bandit directly
      {:ok, h2_port} = Http2MockServer.start()

      on_exit(fn ->
        Http2MockServer.stop()
        # Restore HTTP/1.1 mode
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      end)

      %{h2_port: h2_port}
    end

    test "HTTP/2 large response body should be truncated when domains list is empty", %{
      tenant: tenant,
      h2_port: h2_port
    } do
      # Configure tenant with EMPTY domains list - should truncate large payloads
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, [])
      Process.sleep(200)

      test_id = "h2-truncate-resp-#{System.unique_integer([:positive])}"

      # Http2MockServer provides /large/:size_kb endpoint that returns random bytes
      # Request 70KB to exceed the 64KB inline threshold
      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: h2_port,
          path: "/large/70",
          method: "GET",
          headers: [{"x-test-request-id", test_id}],
          timeout: 60_000
        )

      assert response.status == 200
      Logger.info("HTTP/2 truncation test - negotiated protocol: #{response.protocol}")

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 10_000)

      assert exchange != nil, "Exchange should be recorded"

      # CRITICAL ASSERTION: With empty domains list, large payloads should be TRUNCATED
      # BUG: Currently this fails because H2StreamWriter doesn't pass request_host to
      # StreamingBodyCollector, so request_host is nil, which allows file storage.
      assert exchange.response_storage_type in [:inline_text, :inline_binary],
             """
             BUG DETECTED: HTTP/2 large payload stored to file when it should be truncated!
             Expected storage_type: :inline_text or :inline_binary
             Actual storage_type: #{inspect(exchange.response_storage_type)}

             Root cause: H2StreamWriter doesn't pass request_host to StreamingBodyCollector.
             When request_host is nil, StreamingBodyCollector.should_allow_file_storage?/1
             returns true (line 469-471), bypassing tenant domain settings.

             Fix: Pass request_host and save_large_payload_domains from H2StreamWriter state
             to StreamingBodyCollector.start_collection/2 at lib/alternera_proxy/proxy/h2_stream_writer.ex:537
             """

      assert exchange.response_is_truncated == true,
             "Expected response_is_truncated to be true for large HTTP/2 payload with empty domains list"

      # Verify stored body is truncated to inline threshold
      stored_body = exchange.response_text_body || exchange.response_binary_body
      assert stored_body != nil, "Should have inline body content"

      assert byte_size(stored_body) <= @inline_threshold,
             "Stored body should be truncated to #{@inline_threshold} bytes, got #{byte_size(stored_body)}"
    end

    test "HTTP/2 large request body should be truncated when domains list is empty", %{
      tenant: tenant,
      h2_port: h2_port
    } do
      # FIXED: Changed socket from active: :once to active: true in Http2Handler
      # This ensures WINDOW_UPDATE frames are sent promptly even when GenServer is processing.
      # Configure tenant with EMPTY domains list - should truncate large payloads
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, [])
      Process.sleep(200)

      large_body = generate_large_payload(@large_payload_size)
      test_id = "h2-truncate-req-#{System.unique_integer([:positive])}"

      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: h2_port,
          path: "/h2-large-request",
          method: "POST",
          headers: [
            {"content-type", "text/plain"},
            {"x-test-request-id", test_id}
          ],
          body: large_body,
          timeout: 60_000
        )

      assert response.status == 200

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 10_000)

      assert exchange != nil

      # CRITICAL: Request body should NOT be stored to file with empty domains list
      assert exchange.request_storage_type in [:inline_text, :inline_binary],
             """
             BUG DETECTED: HTTP/2 large request body stored to file when it should be truncated!
             Expected storage_type: :inline_text or :inline_binary
             Actual storage_type: #{inspect(exchange.request_storage_type)}

             Root cause: H2StreamWriter doesn't pass request_host to StreamingBodyCollector.
             """

      assert exchange.request_is_truncated == true

      stored_body = exchange.request_text_body || exchange.request_binary_body
      assert stored_body != nil
      assert byte_size(stored_body) <= @inline_threshold
    end
  end

  describe "HTTP/2 - Configured domains list should store to file" do
    @describetag :body_storage_threshold
    @describetag :http2
    @describetag timeout: 120_000

    alias AlterneraProxy.SystemTest.Http2Client
    alias AlterneraProxy.SystemTest.Http2MockServer

    setup %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      {:ok, h2_port} = Http2MockServer.start()

      on_exit(fn ->
        Http2MockServer.stop()
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      end)

      %{h2_port: h2_port}
    end

    test "HTTP/2 large response body stored to file when domain is configured", %{
      tenant: tenant,
      h2_port: h2_port
    } do
      # Configure tenant to allow file storage for localhost
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      test_id = "h2-file-resp-#{System.unique_integer([:positive])}"

      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: h2_port,
          path: "/large/70",
          method: "GET",
          headers: [{"x-test-request-id", test_id}],
          timeout: 60_000
        )

      assert response.status == 200

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 10_000)

      assert exchange != nil

      # NOTE: This test will likely PASS even with the bug, because:
      # - With request_host being nil, file storage is allowed (the bug)
      # - The domain is also in the configured list
      # This test documents the expected behavior when the bug is fixed.

      assert exchange.response_storage_type == :file,
             "Expected :file storage for HTTP/2 with configured domain, got #{inspect(exchange.response_storage_type)}"

      assert exchange.response_body_file_path != nil
      assert File.exists?(exchange.response_body_file_path)
      assert exchange.response_is_truncated == false

      Logger.info("""
      HTTP/2 file storage test passed:
        - Storage type: #{inspect(exchange.response_storage_type)}
        - File path: #{exchange.response_body_file_path}
        - Body size: #{exchange.response_body_size}
      """)
    end
  end

  describe "Edge cases" do
    @describetag :body_storage_threshold

    setup do
      {:ok, _pid} = TestServer.start()
      :ok
    end

    @tag timeout: 180_000
    test "one byte over threshold triggers truncation with empty domains", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, [])
      Process.sleep(200)

      # One byte over threshold should trigger truncation
      over_threshold_payload = generate_large_payload(@inline_threshold + 1)

      TestServer.add("/one-over-threshold-test",
        via: :post,
        to: fn conn ->
          # Recursive body reading for large payloads
          read_all = fn read_all, conn, acc ->
            case Plug.Conn.read_body(conn, length: 1_000_000, read_timeout: 60_000) do
              {:ok, data, conn} -> {acc <> data, conn}
              {:more, data, conn} -> read_all.(read_all, conn, acc <> data)
            end
          end

          {_body, conn} = read_all.(read_all, conn, "")
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/one-over-threshold-test"),
          body: over_threshold_payload,
          headers: [{"content-type", "text/plain"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      # Should be truncated, not stored to file
      assert exchange.request_storage_type in [:inline_text, :inline_binary],
             "Expected inline storage (truncated), got #{inspect(exchange.request_storage_type)}"

      assert exchange.request_is_truncated == true

      stored_body = exchange.request_text_body || exchange.request_binary_body
      assert byte_size(stored_body) <= @inline_threshold

      # Original size should still be recorded
      assert exchange.request_body_size == byte_size(over_threshold_payload)
    end

    test "a *.suffix entry covers hosts below it, never the apex, and a glob is refused",
         %{tenant: tenant} do
      # The list takes an exact host or a *.suffix wildcard (HostPattern's
      # :exact and :suffix tiers); a glob such as local* is not a host.
      assert {:error, {:api_error, 422, _}} =
               SystemTestHelper.update_tenant_file_storage_domains(tenant, ["local*"])

      # *.localhost matches every host below localhost at any depth and not
      # localhost itself, so a request to localhost stays off the list.
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["*.localhost"])
      Process.sleep(200)

      large_response = generate_large_payload(@large_payload_size)

      TestServer.add("/wildcard-domain-test",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.send_resp(200, large_response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/wildcard-domain-test"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      assert exchange.response_storage_type in [:inline_text, :inline_binary],
             "Expected inline storage (truncated), got #{inspect(exchange.response_storage_type)}"

      assert exchange.response_is_truncated == true,
             "a *.localhost entry must not cover the apex host localhost"
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
