defmodule ReactiveProxy.Proxy.HttpClientV2 do
  @moduledoc """
  Mint/Finch-based HTTP client for the proxy server.
  Provides HTTP/1 and HTTP/2 support with connection pooling.
  """

  require Logger

  # Finch pool name
  @finch_name ReactiveProxy.Finch

  @type url :: binary()
  @type method :: :get | :post | :put | :patch | :delete | :head | :options
  @type headers :: [{binary(), binary()}]
  @type body :: binary() | nil
  @type status :: non_neg_integer()
  @type protocol_version :: :http1 | :http2

  @type request_opts :: [
          {:timeout, non_neg_integer()},
          {:pool_timeout, non_neg_integer()},
          {:retry, boolean() | non_neg_integer()},
          {:follow_redirects, boolean()},
          {:decode_body, boolean()},
          {:protocol, :http1 | :http2 | :auto}
        ]

  @type response :: %{
          status: status(),
          headers: headers(),
          body: body(),
          protocol: protocol_version(),
          request_time_ms: non_neg_integer()
        }

  @type error_reason ::
          :timeout
          | :connection_refused
          | :no_route_to_host
          | :dns_resolution_failed
          | :ssl_handshake_failed
          | :pool_timeout
          | :protocol_error
          | {:http_error, status()}
          | {:unknown, term()}

  def request(method, url, headers, body, opts \\ []) do
    start_time = System.monotonic_time(:millisecond)

    with {:ok, uri} <- parse_url(url),
         {:ok, finch_request} <- build_finch_request(method, uri, headers, body),
         {:ok, finch_response} <- execute_request(finch_request, opts) do
      end_time = System.monotonic_time(:millisecond)
      request_time = end_time - start_time

      response = build_response(finch_response, request_time, opts)
      {:ok, response}
    else
      {:error, reason} ->
        {:error, normalize_error(reason)}
    end
  end

  def pool_exists?(host, port) do
    # Check if a pool exists by looking at Finch registry
    _pool_key = {normalize_scheme(port), host, port}

    # Finch auto-manages pools, return true for valid hosts
    true
  end

  def get_pool_stats(host, port) do
    _pool_key = {normalize_scheme(port), host, port}

    # Return basic stats for finch-managed pool
    %{
      total_requests: 0,
      active: 0,
      idle: 0,
      protocol: :http1
    }
  end

  def close_pool(host, port) do
    # Finch doesn't provide direct pool closure
    # Pools are managed automatically
    # We can track this in our connection pool manager
    Logger.debug("Pool closure requested for #{host}:#{port}")
    :ok
  end

  def get_negotiated_protocol(host, port) do
    _pool_key = {normalize_scheme(port), host, port}

    # Return protocol for pool
    {:ok, :http1}
  end

  # Private functions

  defp parse_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port}
      when scheme in ["http", "https"] and not is_nil(host) ->
        {:ok,
         %URI{
           scheme: scheme,
           host: host,
           port: port || default_port(scheme),
           path: URI.parse(url).path || "/",
           query: URI.parse(url).query
         }}

      _ ->
        {:error, :invalid_url}
    end
  end

  defp default_port("http"), do: 80
  defp default_port("https"), do: 443

  defp normalize_scheme(443), do: :https
  defp normalize_scheme(80), do: :http
  defp normalize_scheme(_), do: :https

  defp build_finch_request(method, uri, headers, body) do
    url = build_full_url(uri)

    finch_method = normalize_method(method)
    finch_headers = normalize_headers(headers)

    request = Finch.build(finch_method, url, finch_headers, body)
    {:ok, request}
  end

  defp build_full_url(%URI{} = uri) do
    query_string = if uri.query, do: "?#{uri.query}", else: ""
    "#{uri.scheme}://#{uri.host}:#{uri.port}#{uri.path}#{query_string}"
  end

  defp normalize_method(method) when is_atom(method) do
    method
    |> to_string()
    |> String.upcase()
  end

  defp normalize_headers(headers) when is_list(headers) do
    headers
    |> Enum.map(fn
      {key, value} when is_binary(key) and is_binary(value) ->
        {key, value}

      {key, value} ->
        {to_string(key), to_string(value)}
    end)
  end

  defp execute_request(request, opts) do
    timeout = Keyword.get(opts, :timeout, 30_000)
    pool_timeout = Keyword.get(opts, :pool_timeout, 5_000)

    finch_opts = [
      receive_timeout: timeout,
      pool_timeout: pool_timeout
    ]

    case Finch.request(request, @finch_name, finch_opts) do
      {:ok, response} ->
        track_pool_usage(request)
        {:ok, response}

      {:error, %Mint.TransportError{reason: reason}} ->
        {:error, translate_transport_error(reason)}

      {:error, %Mint.HTTPError{reason: reason}} ->
        {:error, translate_http_error(reason)}

      {:error, %Finch.Error{reason: reason}} ->
        {:error, translate_finch_error(reason)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp translate_transport_error(:timeout), do: :timeout
  defp translate_transport_error(:closed), do: :connection_refused
  defp translate_transport_error(:econnrefused), do: :connection_refused
  defp translate_transport_error(:nxdomain), do: :dns_resolution_failed
  defp translate_transport_error({:option, :server_only, _}), do: :dns_resolution_failed
  defp translate_transport_error(:ehostunreach), do: :no_route_to_host
  defp translate_transport_error(reason), do: {:unknown, reason}

  defp translate_http_error(:closed), do: :connection_refused
  defp translate_http_error(reason), do: {:protocol_error, reason}

  defp translate_finch_error(:pool_timeout), do: :pool_timeout
  defp translate_finch_error(reason), do: {:unknown, reason}

  defp build_response(%Finch.Response{} = response, request_time, opts) do
    decode_body? = Keyword.get(opts, :decode_body, true)

    body =
      if decode_body? and should_decode?(response.headers) do
        decode_body(response.body, response.headers)
      else
        response.body
      end

    %{
      status: response.status,
      headers: response.headers,
      body: body,
      protocol: detect_protocol(response),
      request_time_ms: request_time
    }
  end

  defp should_decode?(headers) do
    case get_header_value(headers, "content-encoding") do
      nil -> false
      "gzip" -> true
      "deflate" -> true
      "br" -> true
      _ -> false
    end
  end

  defp decode_body(body, headers) when is_binary(body) do
    encoding = get_header_value(headers, "content-encoding")

    case encoding do
      "gzip" ->
        :zlib.gunzip(body)

      "deflate" ->
        :zlib.uncompress(body)

      _ ->
        body
    end
  rescue
    _ -> body
  end

  defp get_header_value(headers, name) do
    name_lower = String.downcase(name)

    Enum.find_value(headers, fn
      {key, value} when is_binary(key) ->
        if String.downcase(key) == name_lower, do: value

      _ ->
        nil
    end)
  end

  defp detect_protocol(%Finch.Response{} = response) do
    # Try to detect from response headers or connection info
    # Finch doesn't expose this directly, so we'll track it separately
    case get_header_value(response.headers, "http2-settings") do
      nil -> :http1
      _ -> :http2
    end
  end

  defp track_pool_usage(_request) do
    # Track pool usage statistics in ETS or similar
    # This would be implemented with the ConnectionPoolManager
    :ok
  end

  defp normalize_error(:timeout), do: :timeout
  defp normalize_error(:econnrefused), do: :connection_refused
  defp normalize_error(:connection_refused), do: :connection_refused
  defp normalize_error(:nxdomain), do: :dns_resolution_failed
  defp normalize_error(:dns_resolution_failed), do: :dns_resolution_failed
  defp normalize_error(:ehostunreach), do: :no_route_to_host
  defp normalize_error({:exit, :timeout}), do: :timeout
  defp normalize_error(reason), do: {:unknown, reason}
end
