defmodule ReactiveProxy.Proxy.HttpClientAdapter do
  @moduledoc """
  Adapter module that switches between Req and Mint-based HTTP clients
  based on feature flag configuration.
  """

  require Logger

  @doc """
  Make an HTTP request using either Req or Mint client based on feature flag.

  Returns a normalized response structure that works with the existing proxy server.

  ## Options

    * `:tenant_id` - The tenant ID for connection pooling isolation (defaults to "default")
    * `:timeout` - Request timeout in milliseconds
    * `:follow_redirects` - Whether to follow redirects
    * `:decode_body` - Whether to decode the response body

  """
  def request(method, url, headers, body, opts \\ []) do
    if use_mint_client?() do
      make_mint_request(method, url, headers, body, opts)
    else
      make_req_request(method, url, headers, body, opts)
    end
  end

  # Check if Mint client should be used
  defp use_mint_client? do
    # Enable Mint client for HTTP/2 support
    true
  end

  # Make request using the new Mint-based client with HTTP/2 support
  defp make_mint_request(method, url, headers, body, opts) do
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
  Only available when using Mint client.
  """
  def get_pool_stats(host, port) do
    if use_mint_client?() do
      # Use enhanced client for pool stats
      ReactiveProxy.Proxy.HttpClientV2Enhanced.get_pool_stats(host, port)
    else
      nil
    end
  end

  @doc """
  Check if using Mint client.
  """
  def using_mint_client?, do: use_mint_client?()
end
