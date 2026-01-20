#!/usr/bin/env elixir

# Integration test for body redaction with 64KB streaming threshold
# Requires the proxy server to be running on port 8888
# Uses httpbin.dev for testing (HTTPS POST works reliably through proxy)
#
# To run this test when proxy is running with RPC enabled:
#   elixir --name test@127.0.0.1 --cookie reactive_proxy_secret integration_tests/test_body_redaction.exs
# Or just run directly (RPC will be skipped if not available):
#   elixir integration_tests/test_body_redaction.exs

Mix.install([{:postgrex, "~> 0.19"}])

defmodule RedactionTests do
  # ACME tenant
  @tenant_id_string "88db662f-f514-439a-b1cc-11c0c67085bb"

  # Convert UUID string to binary (16 bytes) for Postgrex
  defp tenant_id do
    @tenant_id_string
    |> String.replace("-", "")
    |> Base.decode16!(case: :lower)
  end

  # Refresh the proxy's settings cache via RPC (assumes proxy is running with node name)
  defp refresh_proxy_cache do
    try do
      # Try to refresh cache via RPC to running proxy instance
      result =
        :rpc.call(
          :"reactive_proxy@127.0.0.1",
          ReactiveProxy.SettingsCache,
          :refresh,
          []
        )

      case result do
        :ok ->
          :ok

        {:badrpc, _reason} ->
          # Proxy not running with RPC name, sleep instead
          Process.sleep(1000)

        _ ->
          Process.sleep(1000)
      end
    rescue
      _ ->
        # Fallback to sleep if RPC fails
        Process.sleep(1000)
    end
  end

  def run do
    IO.puts("\n🧪 Body Redaction Integration Tests (64KB Threshold)")
    IO.puts("=" <> String.duplicate("=", 60))

    # Connect to database
    {:ok, conn} =
      Postgrex.start_link(
        hostname: "localhost",
        username: "postgres",
        password: "postgres",
        database: "reactive_proxy_dev"
      )

    # Verify tenant has redaction configured
    case verify_tenant_config(conn) do
      :ok ->
        IO.puts("✅ Tenant configured for redaction testing")

      {:error, msg} ->
        IO.puts("❌ #{msg}")
        System.halt(1)
    end

    # Clean up old test exchanges
    cleanup_test_exchanges(conn)

    results = [
      run_test("Small body < 64KB (fully redacted)", fn -> test_small_body(conn) end),
      run_test("Large body >= 64KB saved to disk (first-64KB redacted)", fn ->
        test_large_body_to_disk(conn)
      end),
      run_test("Large body >= 64KB NOT saved to disk (truncated)", fn ->
        test_large_body_truncated(conn)
      end)
    ]

    GenServer.stop(conn)

    passed = Enum.count(results, &(&1 == :passed))
    failed = Enum.count(results, &(&1 == :failed))

    IO.puts("\n" <> String.duplicate("=", 60))
    IO.puts("📊 Test Results: #{passed} passed, #{failed} failed")

    if failed > 0 do
      IO.puts("❌ Some tests failed")
      System.halt(1)
    else
      IO.puts("✅ All tests passed!")
    end
  end

  defp verify_tenant_config(conn) do
    query = """
    SELECT redaction_enabled, redact_body_patterns, save_large_payload_to_file_domains
    FROM tenants WHERE id = $1
    """

    case Postgrex.query!(conn, query, [tenant_id()]) do
      %{rows: [[true, patterns, domains]]} when is_list(patterns) and patterns != [] ->
        if Enum.any?(patterns, &String.contains?(&1, "password")) do
          # Ensure httpbin.dev is in save_large_payload_to_file_domains for tests
          unless Enum.member?(domains || [], "httpbin.dev") do
            update_query = """
            UPDATE tenants
            SET save_large_payload_to_file_domains = ARRAY['httpbin.dev']::text[] || save_large_payload_to_file_domains
            WHERE id = $1
            """

            Postgrex.query!(conn, update_query, [tenant_id()])
            IO.puts("  (Added httpbin.dev to save_large_payload_to_file_domains)")
          end

          :ok
        else
          {:error, "Tenant missing password redaction pattern"}
        end

      %{rows: [[false, _, _]]} ->
        {:error, "Tenant redaction not enabled"}

      %{rows: []} ->
        {:error, "Tenant #{@tenant_id_string} not found"}
    end
  end

  defp cleanup_test_exchanges(conn) do
    # Delete rule executions first (foreign key constraint)
    Postgrex.query!(
      conn,
      """
        DELETE FROM rule_executions
        WHERE exchange_id IN (
          SELECT id FROM http_exchanges
          WHERE tenant_id = $1 AND url LIKE 'https://httpbin.dev%/post'
        )
      """,
      [tenant_id()]
    )

    # Then delete exchanges
    Postgrex.query!(
      conn,
      "DELETE FROM http_exchanges WHERE tenant_id = $1 AND url LIKE 'https://httpbin.dev%/post'",
      [tenant_id()]
    )
  end

  defp run_test(name, test_fn) do
    IO.write("  #{name}... ")

    try do
      test_fn.()
      IO.puts("✅")
      :passed
    rescue
      e ->
        IO.puts("❌")
        IO.puts("    Error: #{Exception.message(e)}")
        :failed
    end
  end

  defp test_small_body(conn) do
    # Create ~10KB payload with sensitive data
    payload = "[" <> create_payload_with_passwords(100, 50) <> "]"
    body_size = byte_size(payload)

    unless body_size < 64 * 1024 do
      raise "Test payload should be < 64KB, got #{body_size} bytes"
    end

    # Write payload to temp file
    temp_file = "/tmp/test_small_#{System.unique_integer([:positive])}.json"
    File.write!(temp_file, payload)

    # Send through proxy using curl to httpbin.dev (HTTPS)
    {output, exit_code} =
      System.cmd(
        "curl",
        [
          "-X",
          "POST",
          "https://httpbin.dev/post",
          "-H",
          "Content-Type: application/json",
          "-d",
          "@#{temp_file}",
          # Skip SSL verification (proxy uses self-signed cert)
          "-k",
          "-s",
          # 30 second timeout
          "-m",
          "30",
          "-w",
          "\n%{http_code}"
        ],
        env: [{"https_proxy", "http://localhost:8888"}]
      )

    File.rm(temp_file)

    unless exit_code == 0 && String.contains?(output, "200") do
      raise "Request failed: exit_code=#{exit_code}, output=#{String.slice(output, 0, 200)}"
    end

    # Wait for async recording
    Process.sleep(2000)

    # Query database
    query = """
    SELECT request_body_size, request_storage_type, request_text_body
    FROM http_exchanges
    WHERE tenant_id = $1 AND url = 'https://httpbin.dev:443/post' AND method = 'POST'
    ORDER BY requested_at DESC LIMIT 1
    """

    case Postgrex.query!(conn, query, [tenant_id()]) do
      %{rows: [[_size, storage, body]]} ->
        # Verify body was stored inline (small body)
        unless storage in ["inline_text", "inline_binary"] do
          raise "Expected inline storage, got #{storage}"
        end

        # CRITICAL: Verify NO sensitive data in stored body
        if body && String.contains?(body, "SECRET_PASSWORD_") do
          raise "Found unredacted password in small body!"
        end

        # Verify redaction markers present
        unless body && String.contains?(body, "[REDACTED]") do
          raise "No [REDACTED] markers found in body"
        end

      %{rows: []} ->
        raise "Exchange not recorded in database"
    end
  end

  defp test_large_body_to_disk(conn) do
    # Create ~100KB payload with sensitive data at different positions
    # First 30KB with passwords
    part1 = create_payload_with_passwords(300, 50, "SECRET_AT_START")
    # Middle 40KB filler
    part2 = create_payload_filler(400, 50)
    # Last 30KB with passwords (after 70KB mark)
    part3 = create_payload_with_passwords(300, 50, "SECRET_AT_END")

    payload = "[#{part1},#{part2},#{part3}]"
    body_size = byte_size(payload)

    unless body_size >= 64 * 1024 do
      raise "Test payload should be >= 64KB, got #{body_size} bytes"
    end

    IO.write("(#{div(body_size, 1024)}KB) ")

    # Write payload to temp file
    temp_file = "/tmp/test_large_#{System.unique_integer([:positive])}.json"
    File.write!(temp_file, payload)

    # Send through proxy using curl to httpbin.dev (HTTPS)
    {output, exit_code} =
      System.cmd(
        "curl",
        [
          "-X",
          "POST",
          "https://httpbin.dev/post",
          "-H",
          "Content-Type: application/json",
          "-d",
          "@#{temp_file}",
          # Skip SSL verification (proxy uses self-signed cert)
          "-k",
          "-s",
          # 30 second timeout
          "-m",
          "30",
          "-w",
          "\n%{http_code}"
        ],
        env: [{"https_proxy", "http://localhost:8888"}]
      )

    File.rm(temp_file)

    unless exit_code == 0 && String.contains?(output, "200") do
      raise "Request failed: exit_code=#{exit_code}"
    end

    # Wait for async recording
    Process.sleep(3000)

    # Query database
    query = """
    SELECT request_body_size, request_storage_type, request_body_file_path
    FROM http_exchanges
    WHERE tenant_id = $1 AND url = 'https://httpbin.dev:443/post' AND method = 'POST'
    ORDER BY requested_at DESC LIMIT 1
    """

    case Postgrex.query!(conn, query, [tenant_id()]) do
      %{rows: [[_size, "file", file_path]]} when not is_nil(file_path) ->
        # Read the stored file
        unless File.exists?(file_path) do
          raise "File #{file_path} does not exist"
        end

        stored_body = File.read!(file_path)

        # CRITICAL: First 64KB should be REDACTED
        first_64kb = binary_part(stored_body, 0, min(64 * 1024, byte_size(stored_body)))

        if String.contains?(first_64kb, "SECRET_AT_START_") do
          raise "Found unredacted password in first 64KB!"
        end

        unless String.contains?(first_64kb, "[REDACTED]") do
          raise "No [REDACTED] markers in first 64KB"
        end

        # Data after 80KB should NOT be redacted (performance trade-off)
        if byte_size(stored_body) > 80 * 1024 do
          last_part = binary_part(stored_body, 80 * 1024, byte_size(stored_body) - 80 * 1024)

          unless String.contains?(last_part, "SECRET_AT_END_") do
            raise "Expected unredacted data after 80KB (performance optimization)"
          end
        end

      %{rows: [[_, storage, _]]} ->
        raise "Expected file storage for large body, got #{storage}"

      %{rows: []} ->
        raise "Exchange not recorded in database"
    end
  end

  defp test_large_body_truncated(conn) do
    # Create ~100KB payload with sensitive data
    payload = "[" <> create_payload_with_passwords(1000, 50) <> "]"
    body_size = byte_size(payload)

    unless body_size >= 64 * 1024 do
      raise "Test payload should be >= 64KB, got #{body_size} bytes"
    end

    # Temporarily remove httpbin.dev from save_large_payload_to_file_domains
    # so this request will be truncated instead of saved to disk
    remove_query = """
    UPDATE tenants
    SET save_large_payload_to_file_domains = array_remove(save_large_payload_to_file_domains, 'httpbin.dev')
    WHERE id = $1
    """

    Postgrex.query!(conn, remove_query, [tenant_id()])

    # Refresh the proxy's settings cache via RPC
    refresh_proxy_cache()

    # Write payload to temp file
    temp_file = "/tmp/test_truncated_#{System.unique_integer([:positive])}.json"
    File.write!(temp_file, payload)

    # Send through proxy using curl to httpbin.dev (HTTPS)
    {output, exit_code} =
      System.cmd(
        "curl",
        [
          "-X",
          "POST",
          "https://httpbin.dev/post",
          "-H",
          "Content-Type: application/json",
          "-d",
          "@#{temp_file}",
          # Skip SSL verification (proxy uses self-signed cert)
          "-k",
          "-s",
          # 30 second timeout
          "-m",
          "30",
          "-w",
          "\n%{http_code}"
        ],
        env: [{"https_proxy", "http://localhost:8888"}]
      )

    File.rm(temp_file)

    unless exit_code == 0 && String.contains?(output, "200") do
      raise "Request failed: exit_code=#{exit_code}"
    end

    # Wait for async recording
    Process.sleep(3000)

    # Query database
    query = """
    SELECT request_body_size, request_storage_type, request_text_body, request_is_truncated
    FROM http_exchanges
    WHERE tenant_id = $1 AND url = 'https://httpbin.dev:443/post' AND method = 'POST'
    ORDER BY requested_at DESC LIMIT 1
    """

    result =
      case Postgrex.query!(conn, query, [tenant_id()]) do
        %{rows: [[_size, storage, body, truncated]]} ->
          # Should be stored inline and marked as truncated
          unless storage in ["inline_text", "inline_binary"] do
            raise "Expected inline storage for truncated body, got #{storage}"
          end

          unless truncated do
            raise "Body should be marked as truncated"
          end

          # Stored body should be ~64KB
          stored_size = if body, do: byte_size(body), else: 0

          unless stored_size <= 64 * 1024 do
            raise "Truncated body too large: #{stored_size} bytes"
          end

          # CRITICAL: The truncated portion should be FULLY REDACTED
          if body && String.contains?(body, "SECRET_PASSWORD_") do
            raise "Found unredacted password in truncated body!"
          end

          if body do
            unless String.contains?(body, "[REDACTED]") do
              raise "No [REDACTED] markers in truncated body"
            end
          end

        %{rows: []} ->
          raise "Exchange not recorded in database"
      end

    # Restore httpbin.dev to save_large_payload_to_file_domains for subsequent tests
    restore_query = """
    UPDATE tenants
    SET save_large_payload_to_file_domains = ARRAY['httpbin.dev']::text[] || save_large_payload_to_file_domains
    WHERE id = $1 AND NOT ('httpbin.dev' = ANY(save_large_payload_to_file_domains))
    """

    Postgrex.query!(conn, restore_query, [tenant_id()])

    # Refresh cache again to restore the setting
    refresh_proxy_cache()

    result
  end

  defp create_payload_with_passwords(count, filler_size, prefix \\ "SECRET_PASSWORD") do
    Enum.map_join(1..count, ",", fn i ->
      ~s({"id": #{i}, "password": "#{prefix}_#{i}", "data": "#{String.duplicate("x", filler_size)}"})
    end)
  end

  defp create_payload_filler(count, filler_size) do
    Enum.map_join(1..count, ",", fn i ->
      ~s({"id": #{i}, "normal": "data", "filler": "#{String.duplicate("y", filler_size)}"})
    end)
  end
end

# Check if proxy is running
IO.puts("\n🔍 Checking proxy server on port 8888...")

case :gen_tcp.connect(~c"127.0.0.1", 8888, [:binary, active: false], 1000) do
  {:ok, socket} ->
    :gen_tcp.close(socket)
    IO.puts("✅ Proxy server is running")

  {:error, _} ->
    IO.puts("❌ Cannot connect to proxy on port 8888")
    IO.puts("\nPlease start the proxy server with:")
    IO.puts("  mix phx.server")
    System.halt(1)
end

# Run the tests
RedactionTests.run()
