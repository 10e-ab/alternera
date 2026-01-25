defmodule ReactiveProxy.Proxy.HttpClientAdapter do
  @moduledoc """
  HTTP client adapter that uses MintPoolHttpClient for all requests.
  Provides tenant-specific settings integration and error handling.
  """

  require Logger
  alias ReactiveProxy.Proxy.MintPoolHttpClient
  alias ReactiveProxy.Settings

  @doc """
  Make an HTTP request using MintPoolHttpClient.

  Returns a normalized response structure that works with the existing proxy server.

  ## Options

    * `:tenant_id` - The tenant ID for connection pooling isolation (defaults to "default")
    * `:timeout` - Request timeout in milliseconds
    * `:follow_redirects` - Whether to follow redirects
    * `:decode_body` - Whether to decode the response body

  """
  def request(method, url, headers, body, opts \\ []) do
    # Get tenant's protocol preference and retry policy from settings cache
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    settings = Settings.get_settings(tenant_id)

    # Add protocol preference to options if not already specified (for outbound connections)
    opts_with_protocol =
      if Keyword.has_key?(opts, :protocol_preference) do
        opts
      else
        protocol_pref = Map.get(settings, :outbound_protocol_preference, :auto)

        Logger.debug(
          "HttpClientAdapter: Tenant #{tenant_id} has outbound_protocol_preference: #{inspect(protocol_pref)}"
        )

        Keyword.put(opts, :protocol_preference, protocol_pref)
      end

    # Add retry policy to options if not already specified
    opts_with_retry =
      if Keyword.has_key?(opts_with_protocol, :retry_policy) do
        opts_with_protocol
      else
        retry_policy = Map.get(settings, :retry_policy, :safe)

        Logger.debug(
          "HttpClientAdapter: Tenant #{tenant_id} has retry_policy: #{inspect(retry_policy)}"
        )

        Keyword.put(opts_with_protocol, :retry_policy, retry_policy)
      end

    # MintPoolHttpClient already returns errors wrapped in TransportError
    MintPoolHttpClient.request(
      method,
      url,
      headers,
      body,
      opts_with_retry
    )
  end

  @doc """
  Make an async HTTP/2 request that returns immediately.

  Returns:
  - `{:ok, caller_ref, :http2}` - Request started, caller will receive
    `{:http2_completion, caller_ref, result}` when complete
  - `{:fallback_to_sync, reason}` - Cannot use async, use sync `request/5` instead

  This enables true streaming for large responses - the caller can process
  chunks as they arrive via `{:streaming_response, ...}` messages while
  also waiting for the `{:http2_completion, ...}` message.
  """
  def request_async(method, url, headers, body, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    settings = Settings.get_settings(tenant_id)

    # Add protocol preference
    opts =
      if Keyword.has_key?(opts, :protocol_preference) do
        opts
      else
        protocol_pref = Map.get(settings, :outbound_protocol_preference, :auto)
        Keyword.put(opts, :protocol_preference, protocol_pref)
      end

    # Add retry policy
    opts =
      if Keyword.has_key?(opts, :retry_policy) do
        opts
      else
        retry_policy = Map.get(settings, :retry_policy, :safe)
        Keyword.put(opts, :retry_policy, retry_policy)
      end

    MintPoolHttpClient.request_async(method, url, headers, body, opts)
  end

  @doc """
  Get pool statistics for monitoring.
  """
  def get_pool_stats(_host, _port) do
    MintPoolHttpClient.get_stats()
  end
end
