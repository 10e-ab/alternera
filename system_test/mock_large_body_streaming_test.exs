# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.MockLargeBodyStreamingTest do
  @moduledoc """
  System tests for large mock response body streaming.

  Tests verify that mock responses with large bodies (stored on disk) are
  correctly streamed to clients without loading the entire body into memory.

  This feature enables mocks to return multi-megabyte responses efficiently.

  Run with: ./system_test/run_system_test.sh system_test/mock_large_body_streaming_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  @moduletag :byte_faithful_incompatible
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:4000/api"

  # Body sizes for testing
  # 64KB is the inline threshold - bodies larger than this are stored on disk
  @inline_threshold 64 * 1024
  @small_body_size 1024
  @large_body_size @inline_threshold + 10 * 1024
  @very_large_body_size 1024 * 1024

  setup_all do
    # Start the resource tracker
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for system tests"
    end

    Authenticator.init_cache()

    # Clean up ALL tests at start to ensure clean state
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests_aggressive(tenant.id, api_key)

    :ok
  end

  setup do
    # Start TestServer for mock URL matching
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    # Clean up any existing test mocks before each test
    cleanup_all_tests(tenant.id, api_key)

    on_exit(fn ->
      cleanup_all_tests(tenant.id, api_key)
    end)

    %{
      tenant: tenant,
      api_key: api_key
    }
  end

  # Helper to get auth headers for API calls
  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  # Generate a deterministic payload of specified size
  defp generate_payload(size) do
    base = "STREAMING_TEST_DATA_BLOCK_"
    iterations = div(size, byte_size(base)) + 1
    payload = String.duplicate(base, iterations)
    binary_part(payload, 0, size)
  end

  # Helper to create a mock via Phoenix JSON API
  defp create_mock(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_defaults =
      Map.merge(
        %{
          tenant_id: tenant_id,
          type: "mock",
          enabled: true,
          priority: 1,
          status_code: 200
        },
        attrs
      )

    body =
      Jason.encode!(%{
        data: %{
          type: "test",
          attributes: attrs_with_defaults
        }
      })

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        test_id = get_in(response_body, ["data", "id"])
        wait_for_test_propagation()
        {:ok, %{id: test_id}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create mock: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create mock: #{inspect(error)}")
        {:error, error}
    end
  end

  # Helper to delete a test via Phoenix JSON API
  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] -> :ok
      {:ok, %{status: 404}} -> :ok
      _ -> :ok
    end
  end

  # Helper to list tests via Phoenix JSON API
  defp list_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        tests = get_in(body, ["data"]) || []
        {:ok, tests}

      _ ->
        {:ok, []}
    end
  end

  # Cleanup all tests for tenant
  defp cleanup_all_tests(tenant_id, api_key) do
    case list_tests(tenant_id, api_key) do
      {:ok, tests} ->
        Enum.each(tests, fn test ->
          test_id = test["id"]
          delete_test(tenant_id, test_id, api_key)
        end)

      _ ->
        :ok
    end
  end

  # More aggressive cleanup at start
  defp cleanup_all_tests_aggressive(tenant_id, api_key) do
    cleanup_all_tests(tenant_id, api_key)
    Process.sleep(500)
    cleanup_all_tests(tenant_id, api_key)
  end

  # Wait for test to propagate to cache
  defp wait_for_test_propagation do
    Process.sleep(500)
  end

  # Helper to find a header value from a list of tuples (case-insensitive)
  defp find_header(headers, name) when is_list(headers) and is_binary(name) do
    name_lower = String.downcase(name)

    Enum.find_value(headers, fn
      {key, value} when is_binary(key) ->
        if String.downcase(key) == name_lower, do: value

      _ ->
        nil
    end)
  end

  describe "Small mock body (inline storage)" do
    @describetag :mock_streaming

    test "returns small body correctly", %{tenant: tenant, api_key: api_key} do
      # Create a small payload (under 64KB threshold)
      small_body = generate_payload(@small_body_size)

      # Create mock with small body - match on URL containing the path
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: small-body-mock",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/small-body-test"
              }
            },
            response_text_body: small_body
          },
          api_key
        )

      assert mock.id != nil

      # Make request through proxy using SystemTestHelper
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/small-body-test"))

      assert response.status == 200
      assert response.body == small_body
      assert byte_size(response.body) == @small_body_size

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end
  end

  describe "Large mock body (file storage, streamed)" do
    @describetag :mock_streaming

    test "returns large body correctly via chunked streaming", %{tenant: tenant, api_key: api_key} do
      # Create a large payload (over 64KB threshold)
      large_body = generate_payload(@large_body_size)

      # Create mock with large body - match on URL containing the path
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: large-body-mock",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/large-body-test"
              }
            },
            response_text_body: large_body
          },
          api_key
        )

      assert mock.id != nil

      # Make request through proxy using SystemTestHelper
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/large-body-test"))

      assert response.status == 200
      assert response.body == large_body
      assert byte_size(response.body) == @large_body_size

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify chunked transfer encoding is used (no content-length)
      # Note: Mint HTTP client returns headers as list of tuples
      # For large file-backed bodies, we use chunked encoding
      transfer_encoding = find_header(response.headers, "transfer-encoding")
      content_length = find_header(response.headers, "content-length")

      assert content_length == nil or transfer_encoding == "chunked",
             "Expected chunked transfer encoding for large body"
    end

    test "returns very large body (1MB) correctly via chunked streaming", %{
      tenant: tenant,
      api_key: api_key
    } do
      # Create a 1MB payload
      very_large_body = generate_payload(@very_large_body_size)

      # Create mock with very large body
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: very-large-body-mock",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/very-large-body-test"
              }
            },
            response_text_body: very_large_body
          },
          api_key
        )

      assert mock.id != nil

      # Make request through proxy using SystemTestHelper
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/very-large-body-test"))

      assert response.status == 200
      assert byte_size(response.body) == @very_large_body_size

      # Verify content matches (compare hashes for efficiency)
      assert :crypto.hash(:sha256, response.body) == :crypto.hash(:sha256, very_large_body)

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify chunked encoding was used
      transfer_encoding = find_header(response.headers, "transfer-encoding")
      content_length = find_header(response.headers, "content-length")

      assert content_length == nil or transfer_encoding == "chunked",
             "Expected chunked transfer encoding for 1MB body"
    end

    test "large mock body with custom headers is streamed correctly", %{
      tenant: tenant,
      api_key: api_key
    } do
      large_body = generate_payload(@large_body_size)

      # Create mock with large body and custom headers
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: large-body-headers-mock",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/large-body-headers-test"
              }
            },
            response_text_body: large_body,
            response_headers: %{
              "x-custom-header" => "custom-value",
              "content-type" => "application/octet-stream"
            }
          },
          api_key
        )

      assert mock.id != nil

      # Make request through proxy using SystemTestHelper
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/large-body-headers-test"))

      assert response.status == 200
      assert byte_size(response.body) == @large_body_size
      assert response.body == large_body

      # Verify custom headers are present
      custom_header = find_header(response.headers, "x-custom-header")
      assert custom_header == "custom-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "multiple concurrent requests for large mock body", %{tenant: tenant, api_key: api_key} do
      large_body = generate_payload(@large_body_size)

      # Create mock with large body
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: concurrent-large-body-mock",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/concurrent-large-test"
              }
            },
            response_text_body: large_body
          },
          api_key
        )

      assert mock.id != nil

      # Capture TestServer URL before spawning tasks (TestServer is process-bound)
      test_url = TestServer.url("/concurrent-large-test")

      # Make 5 concurrent requests
      tasks =
        for _ <- 1..5 do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: test_url)
          end)
        end

      # Wait for all requests to complete
      results = Enum.map(tasks, &Task.await(&1, 30_000))

      # Verify all responses are correct
      for {response, _test_id} <- results do
        assert response.status == 200
        assert byte_size(response.body) == @large_body_size
        assert response.body == large_body
      end
    end
  end

  describe "Mock body with binary content" do
    @describetag :mock_streaming

    test "returns binary body correctly", %{tenant: tenant, api_key: api_key} do
      # Create binary content (not valid UTF-8)
      binary_body = :crypto.strong_rand_bytes(1024)

      # Base64 encode for API transport
      encoded_body = Base.encode64(binary_body)

      # Create mock with binary body
      # Note: The API accepts response_text_body but we're sending base64 encoded data
      # For true binary support, we'd need response_binary_body support in the API
      {:ok, mock} =
        create_mock(
          tenant.id,
          %{
            name: "Test: binary-body-mock",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/binary-body-test"
              }
            },
            response_text_body: encoded_body,
            response_headers: %{
              "content-type" => "application/octet-stream",
              "content-transfer-encoding" => "base64"
            }
          },
          api_key
        )

      assert mock.id != nil

      # Make request through proxy using SystemTestHelper
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/binary-body-test"))

      assert response.status == 200
      # Response is base64 encoded
      assert response.body == encoded_body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end
  end
end

# Run the tests
# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
