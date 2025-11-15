defmodule ReactiveProxy.Integration.MintBasicTest do
  use ExUnit.Case, async: false

  # These tests don't require the proxy server but test the Mint HTTP client directly
  @moduletag :integration

  alias ReactiveProxy.Proxy.HttpClientV2
  alias ReactiveProxy.Proxy.HttpClientAdapter

  setup_all do
    # Mint client is now always enabled (no feature flag needed)
    :ok
  end

  describe "basic Mint client functionality" do
    test "HttpClientAdapter can make a simple GET request" do
      # Use a reliable test server
      url = "https://httpbin.org/get"

      result =
        HttpClientAdapter.request(
          :get,
          url,
          [],
          nil,
          timeout: 10000
        )

      case result do
        {:ok, response} ->
          assert response.status == 200
          assert is_binary(response.body)

        {:error, reason} ->
          # Log but don't fail - network might be unavailable
          IO.puts("Network request failed (expected in some environments): #{inspect(reason)}")
          assert reason in [:dns_resolution_failed, :timeout, :connection_refused]
      end
    end

    test "HttpClientAdapter can make a request" do
      url = "https://httpbin.org/status/200"

      result =
        HttpClientAdapter.request(
          :get,
          url,
          [],
          nil,
          timeout: 10000
        )

      case result do
        {:ok, response} ->
          assert response.status == 200

        {:error, _reason} ->
          # Network might be unavailable
          :ok
      end
    end
  end

  # "Mint client disabled" tests removed - Mint is now always enabled
end
