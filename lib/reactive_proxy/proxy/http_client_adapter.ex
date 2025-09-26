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
      :tenant_pool ->
        # Use tenant-isolated pools with direct access (RECOMMENDED)
        make_tenant_pool_request(method, url, headers, body, opts)

      :fast_http ->
        # Use the FastHttpClient (single global pool, no tenant isolation)
        make_fast_http_request(method, url, headers, body, opts)

      :worker_pool ->
        # Use the worker pool for message-passing based requests
        make_worker_pool_request(method, url, headers, body, opts)

      :mint ->
        # Use Mint-based client (SimpleHttp2Client with GenServer bottleneck)
        make_mint_request(method, url, headers, body, opts)

      :req ->
        # Use Req directly
        make_req_request(method, url, headers, body, opts)

      _ ->
        # Default to tenant-isolated pools for security and performance
        make_tenant_pool_request(method, url, headers, body, opts)
    end
  end

  # Get the configured client implementation
  defp get_client_implementation do
    # Can be configured via environment variable or application config
    case System.get_env("HTTP_CLIENT_IMPL") do
      "tenant_pool" ->
        :tenant_pool

      "fast" ->
        :fast_http

      "worker_pool" ->
        :worker_pool

      "mint" ->
        :mint

      "req" ->
        :req

      nil ->
        # Default to tenant_pool for both performance and tenant isolation
        Application.get_env(:reactive_proxy, :http_client, :tenant_pool)

      impl ->
        String.to_atom(impl)
    end
  end

  # Make request using tenant-isolated pools (RECOMMENDED)
  defp make_tenant_pool_request(method, url, headers, body, opts) do
    case ReactiveProxy.Proxy.TenantPoolHttpClient.request(method, url, headers, body, opts) do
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

  defp convert_error_to_req_format(reason), do: %Req.TransportError{reason: inspect(reason)}

  # Make request using the new Mint-based client with HTTP/2 support
  defp make_mint_request(method, url, headers, body, opts) do
    # Pass through all options including protocols preference
    # Use the simple HTTP/2 client that actually works
    case ReactiveProxy.Proxy.SimpleHttp2Client.request(method, url, headers, body, opts) do
      {:ok, response} ->
        # Convert headers from list of tuples to map format that Req uses
        headers_map = convert_headers_to_map(response.headers)

        # Extract protocol information from response (already a string from SimpleHttp2Client)
        protocol_version = Map.get(response, :protocol, "HTTP/1.1")
        negotiated = Map.get(response, :negotiated, false)

        # Convert to Req.Response format for compatibility with protocol tracking
        req_response = %Req.Response{
          status: response.status,
          headers: headers_map,
          body: response.body,
          # Add private data for protocol tracking
          private: %{
            protocol_version: protocol_version,
            protocol_negotiated: negotiated,
            alpn_protocol: Map.get(response, :alpn_protocol),
            http2_stream_id: Map.get(response, :stream_id),
            http2_multiplexed: Map.get(response, :multiplexed, false)
          }
        }

        {:ok, req_response}

      {:error, reason} ->
        {:error, convert_mint_error(reason)}
    end
  end

  # Convert headers from list of tuples to map with list values
  defp convert_headers_to_map(headers) when is_list(headers) do
    headers
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      key_lower = String.downcase(key)
      Map.update(acc, key_lower, [value], fn existing -> existing ++ [value] end)
    end)
  end

  defp convert_headers_to_map(headers) when is_map(headers), do: headers

  # Make request using the existing Req client
  defp make_req_request(method, url, headers, body, opts) do
    # Extract options
    timeout = Keyword.get(opts, :timeout, 600_000)
    follow_redirects = Keyword.get(opts, :follow_redirects, false)
    decode_body = Keyword.get(opts, :decode_body, false)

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
        transport_opts: [
          verify: :verify_none,
          versions: [:"tlsv1.2", :"tlsv1.3"]
        ]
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

  # Convert Mint errors to Req-compatible error types
  defp convert_mint_error(:timeout), do: %Req.TransportError{reason: :timeout}
  defp convert_mint_error(:connection_refused), do: %Req.TransportError{reason: :econnrefused}
  defp convert_mint_error(:dns_resolution_failed), do: %Req.TransportError{reason: :nxdomain}
  defp convert_mint_error(:no_route_to_host), do: %Req.TransportError{reason: :ehostunreach}
  defp convert_mint_error(:pool_timeout), do: %Req.TransportError{reason: :timeout}

  defp convert_mint_error({:http_error, status}) do
    %Req.HTTPError{reason: {:http_error, status}}
  end

  defp convert_mint_error({:protocol_error, reason}) do
    %Req.HTTPError{reason: reason}
  end

  defp convert_mint_error({:unknown, reason}) do
    %Req.TransportError{reason: reason}
  end

  defp convert_mint_error(reason) do
    %Req.TransportError{reason: reason}
  end

  @doc """
  Get pool statistics for monitoring.
  """
  def get_pool_stats(host, port) do
    case get_client_implementation() do
      :fast_http ->
        ReactiveProxy.Proxy.FastHttpClient.get_pool_stats()

      :worker_pool ->
        ReactiveProxy.Proxy.HttpWorkerPool.get_stats()

      :mint ->
        # Use enhanced client for pool stats if available
        if Code.ensure_loaded?(ReactiveProxy.Proxy.HttpClientV2Enhanced) do
          ReactiveProxy.Proxy.HttpClientV2Enhanced.get_pool_stats(host, port)
        else
          nil
        end

      _ ->
        nil
    end
  end

  @doc """
  Check if using Mint client.
  """
  def using_mint_client? do
    get_client_implementation() == :mint
  end
end
