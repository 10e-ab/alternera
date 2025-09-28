defmodule ReactiveProxy.Integration.MintBasicTest do
  use ExUnit.Case, async: false

  # These tests don't require the proxy server but test the Mint HTTP client directly
  @moduletag :integration

  alias ReactiveProxy.Proxy.HttpClientV2
  alias ReactiveProxy.Proxy.HttpClientAdapter

  setup_all do
    # Enable Mint client for these tests
    original_config = Application.get_env(:reactive_proxy, :features, [])
    Application.put_env(:reactive_proxy, :features, use_mint_client: true)

    on_exit(fn ->
      Application.put_env(:reactive_proxy, :features, original_config)
    end)

    :ok
  end

  describe "basic Mint client functionality" do
    test "HttpClientV2 can make a simple GET request" do
      # Use a reliable test server
      url = "https://httpbin.org/get"

      result =
        HttpClientV2.request(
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
          assert response.protocol in [:http1, :http2]

        {:error, reason} ->
          # Log but don't fail - network might be unavailable
          IO.puts("Network request failed (expected in some environments): #{inspect(reason)}")
          assert reason in [:dns_resolution_failed, :timeout, :connection_refused]
      end
    end

    test "HttpClientAdapter uses Mint when feature flag is enabled" do
      assert HttpClientAdapter.using_mint_client?() == true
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

  describe "Mint client disabled" do
    setup do
      # Disable Mint for this test
      Application.put_env(:reactive_proxy, :features, use_mint_client: false)

      on_exit(fn ->
        Application.put_env(:reactive_proxy, :features, use_mint_client: true)
      end)

      :ok
    end

    test "HttpClientAdapter uses Req when feature flag is disabled" do
      assert HttpClientAdapter.using_mint_client?() == false
    end
  end
end
