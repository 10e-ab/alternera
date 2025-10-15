defmodule ReactiveProxy.Proxy.HttpClientAdapter do
  @moduledoc """
  Adapter module that switches between Req and Mint-based HTTP clients
  based on feature flag configuration.
  """

  require Logger

  @doc """
  Make an HTTP request using the configured client implementation.

  Returns a normalized response structure that works with the existing proxy server.

  ## Options

    * `:tenant_id` - The tenant ID for connection pooling isolation (defaults to "default")
    * `:timeout` - Request timeout in milliseconds
    * `:follow_redirects` - Whether to follow redirects
    * `:decode_body` - Whether to decode the response body

  """
  def request(method, url, headers, body, opts \\ []) do
    case get_client_implementation() do
      :mint_pool ->
        # Use Mint-based pools with direct protocol detection (RECOMMENDED)
        make_mint_pool_request(method, url, headers, body, opts)

      :tenant_pool ->
        # Use tenant-isolated pools with direct access
        make_tenant_pool_request(method, url, headers, body, opts)

      :fast_http ->
        # Use the FastHttpClient (single global pool, no tenant isolation)
        make_fast_http_request(method, url, headers, body, opts)

      :worker_pool ->
        # Use the worker pool for message-passing based requests
        make_worker_pool_request(method, url, headers, body, opts)

      :req ->
        # Use Req directly
        make_req_request(method, url, headers, body, opts)

      _ ->
        # Default to Mint-based pools for accurate protocol detection
        make_mint_pool_request(method, url, headers, body, opts)
    end
  end

  # Get the configured client implementation
  defp get_client_implementation do
    # Can be configured via environment variable or application config
    case System.get_env("HTTP_CLIENT_IMPL") do
      "mint_pool" ->
        :mint_pool

      "tenant_pool" ->
        :tenant_pool

      "fast" ->
        :fast_http

      "worker_pool" ->
        :worker_pool

      "req" ->
        :req

      nil ->
        # Default to mint_pool for direct protocol detection
        Application.get_env(:reactive_proxy, :http_client, :mint_pool)

      impl ->
        String.to_atom(impl)
    end
  end

  # Make request using Mint-based pools with protocol detection
  defp make_mint_pool_request(method, url, headers, body, opts) do
    # Get tenant's protocol preference and retry policy from settings cache
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    settings = ReactiveProxy.SettingsCache.get_settings(tenant_id)

    # Add protocol preference to options if not already specified
    opts_with_protocol =
      if Keyword.has_key?(opts, :protocol_preference) do
        opts
      else
        protocol_pref = Map.get(settings, :protocol_preference, :auto)

        Logger.debug(
          "HttpClientAdapter: Tenant #{tenant_id} has protocol_preference: #{inspect(protocol_pref)}"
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

    case ReactiveProxy.Proxy.MintPoolHttpClient.request(
           method,
           url,
           headers,
           body,
           opts_with_retry
         ) do
      {:ok, response} ->
        {:ok, response}

      {:error, reason} ->
        {:error, convert_error_to_req_format(reason)}
    end
  end

  # Make request using tenant-isolated pools (RECOMMENDED)
  defp make_tenant_pool_request(method, url, headers, body, opts) do
    # Get tenant's protocol preference from settings cache
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    settings = ReactiveProxy.SettingsCache.get_settings(tenant_id)

    # Add protocol preference to options if not already specified
    opts_with_protocol =
      if Keyword.has_key?(opts, :protocol_preference) do
        opts
      else
        protocol_pref = Map.get(settings, :protocol_preference, :auto)

        Logger.debug(
          "HttpClientAdapter: Tenant #{tenant_id} has protocol_preference: #{inspect(protocol_pref)}"
        )

        Keyword.put(opts, :protocol_preference, protocol_pref)
      end

    case ReactiveProxy.Proxy.TenantPoolHttpClient.request(
           method,
           url,
           headers,
           body,
           opts_with_protocol
         ) do
      {:ok, response} ->
        {:ok, response}

      {:error, reason} ->
        {:error, convert_error_to_req_format(reason)}
    end
  end

  # Make request using the FastHttpClient (single global pool)
  defp make_fast_http_request(method, url, headers, body, opts) do
    case ReactiveProxy.Proxy.FastHttpClient.request(method, url, headers, body, opts) do
      {:ok, response} ->
        {:ok, response}

      {:error, reason} ->
        {:error, convert_error_to_req_format(reason)}
    end
  end

  # Make request using the worker pool (true non-blocking with message passing)
  defp make_worker_pool_request(method, url, headers, body, opts) do
    case ReactiveProxy.Proxy.HttpWorkerPool.request(method, url, headers, body, opts) do
      {:ok, response} ->
        # Convert response to Req.Response format
        req_response = %Req.Response{
          status: response.status,
          headers: response.headers,
          body: response.body,
          private: %{
            protocol_version: response.protocol || "HTTP/1.1",
            worker_processed: true
          }
        }

        {:ok, req_response}

      {:error, reason} ->
        {:error, convert_error_to_req_format(reason)}
    end
  end

  # Convert generic errors to Req-compatible format
  defp convert_error_to_req_format(:timeout), do: %Req.TransportError{reason: :timeout}
  defp convert_error_to_req_format(:pool_timeout), do: %Req.TransportError{reason: :timeout}
  defp convert_error_to_req_format({:error, reason}), do: %Req.TransportError{reason: reason}

  defp convert_error_to_req_format(reason) when is_atom(reason),
    do: %Req.TransportError{reason: reason}

  # Keep error structure intact instead of stringifying it
  defp convert_error_to_req_format(reason), do: %Req.TransportError{reason: reason}

  # Make request using the existing Req client
  defp make_req_request(method, url, headers, body, opts) do
    # Extract options
    timeout = Keyword.get(opts, :timeout, 600_000)
    follow_redirects = Keyword.get(opts, :follow_redirects, false)
    decode_body = Keyword.get(opts, :decode_body, false)
    tenant_id = Keyword.get(opts, :tenant_id, "default")

    # Extract hostname from URL for SSL verification
    hostname = extract_hostname(url)

    # Get SSL options from CertificateVerifier
    ssl_opts =
      case ReactiveProxy.SSL.CertificateVerifier.get_ssl_options(tenant_id, hostname) do
        {:ok, opts} -> opts ++ [versions: [:"tlsv1.2", :"tlsv1.3"]]
        {:error, _reason} -> [verify: :verify_none, versions: [:"tlsv1.2", :"tlsv1.3"]]
      end

    req_opts = [
      body: body,
      headers: headers,
      receive_timeout: timeout,
      retry: :safe_transient,
      max_retries: 0,
      retry_delay: 1000,
      retry_log_level: :info,
      decode_body: decode_body,
      redirect: follow_redirects,
      connect_options: [
        transport_opts: ssl_opts
      ]
    ]

    method_atom = if is_binary(method), do: String.to_atom(String.downcase(method)), else: method

    try do
      case apply(Req, method_atom, [url, req_opts]) do
        {:ok, %Req.Response{} = response} ->
          {:ok, response}

        {:error, exception} ->
          {:error, exception}
      end
    rescue
      error ->
        Logger.error("Req request failed: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Get pool statistics for monitoring.
  """
  def get_pool_stats(_host, _port) do
    case get_client_implementation() do
      :mint_pool ->
        ReactiveProxy.Proxy.MintPoolHttpClient.get_stats()

      :fast_http ->
        ReactiveProxy.Proxy.FastHttpClient.get_pool_stats()

      :worker_pool ->
        ReactiveProxy.Proxy.HttpWorkerPool.get_stats()

      :tenant_pool ->
        ReactiveProxy.Proxy.TenantPoolHttpClient.get_stats()

      _ ->
        nil
    end
  end

  # Extract hostname from URL for SSL verification
  defp extract_hostname(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) -> host
      _ -> "unknown"
    end
  end

  defp extract_hostname(_), do: "unknown"
end
