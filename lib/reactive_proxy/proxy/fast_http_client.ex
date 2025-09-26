defmodule ReactiveProxy.Proxy.FastHttpClient do
  @moduledoc """
  High-performance HTTP/1 client using Finch directly with non-blocking operations.

  Key optimizations:
  - Single global Finch instance (no per-tenant overhead)
  - No GenServer bottlenecks
  - Direct access to connection pools
  - Optimized for high concurrency
  """

  require Logger

  @finch_name ReactiveProxy.FastFinch

  # Default pool configuration optimized for high throughput
  @default_pool_config %{
    default: [
      # Connections per pool (higher for better concurrency)
      size: 50,
      # Number of pools (CPU count * 2 is good default)
      count: 10,
      # Keep connections alive for 30s
      max_idle_time: 30_000,
      conn_opts: [
        transport_opts: [
          verify: :verify_none,
          # Reuse SSL sessions
          reuse_sessions: true,
          # Use system CA certs
          cacerts: :public_key.cacerts_get()
        ]
      ]
    ]
  }

  @doc """
  Starts the Finch instance. Called from application supervisor.
  """
  def child_spec(opts) do
    pools = Keyword.get(opts, :pools, @default_pool_config)

    Finch.child_spec(
      name: @finch_name,
      pools: pools
    )
  end

  @doc """
  Make an HTTP request with optimal performance.

  This bypasses all GenServer calls and uses Finch directly.
  """
  def request(method, url, headers, body, opts \\ []) do
    # Build request
    finch_method = normalize_method(method)
    request = Finch.build(finch_method, url, headers, body)

    # Configure timeouts
    receive_timeout = Keyword.get(opts, :timeout, 30_000)
    pool_timeout = Keyword.get(opts, :pool_timeout, 5_000)

    # Execute request with Finch directly - no blocking!
    finch_opts = [
      receive_timeout: receive_timeout,
      pool_timeout: pool_timeout
    ]

    # Make the request
    start_time = System.monotonic_time(:millisecond)

    case Finch.request(request, @finch_name, finch_opts) do
      {:ok, response} ->
        duration = System.monotonic_time(:millisecond) - start_time
        Logger.debug("FastHttpClient: Request completed in #{duration}ms")
        {:ok, build_response(response)}

      {:error, reason} = error ->
        duration = System.monotonic_time(:millisecond) - start_time
        Logger.warning("FastHttpClient: Request failed after #{duration}ms: #{inspect(reason)}")
        error
    end
  rescue
    error ->
      Logger.error("FastHttpClient: Unexpected error: #{inspect(error)}")
      {:error, error}
  end

  @doc """
  Make concurrent requests efficiently using Task.async_stream.

  This is useful for making multiple requests in parallel without blocking.
  """
  def concurrent_requests(requests, opts \\ []) do
    max_concurrency = Keyword.get(opts, :max_concurrency, 50)
    timeout = Keyword.get(opts, :timeout, 30_000)

    requests
    |> Task.async_stream(
      fn {method, url, headers, body, req_opts} ->
        request(method, url, headers, body, req_opts)
      end,
      max_concurrency: max_concurrency,
      timeout: timeout,
      on_timeout: :kill_task
    )
    |> Enum.map(fn
      {:ok, result} -> result
      {:exit, :timeout} -> {:error, :timeout}
      {:exit, reason} -> {:error, reason}
    end)
  end

  @doc """
  Warm up connection pools by pre-establishing connections.

  This can be called at startup to avoid cold start delays.
  """
  def warm_up_pools(hosts, opts \\ []) do
    warm_up_requests =
      for host <- hosts do
        {:head, "https://#{host}/", [], "", [timeout: 5_000]}
      end

    # Make concurrent warm-up requests
    concurrent_requests(warm_up_requests, opts)

    Logger.info("FastHttpClient: Warmed up pools for #{length(hosts)} hosts")
    :ok
  end

  @doc """
  Get pool statistics for monitoring.
  """
  def get_pool_stats do
    # Finch doesn't expose pool stats directly, but we can track our own metrics
    %{
      finch_name: @finch_name,
      status: :running,
      config: @default_pool_config
    }
  end

  # Private functions

  defp normalize_method(method) when is_binary(method) do
    String.upcase(method)
  end

  defp normalize_method(method) when is_atom(method) do
    method |> Atom.to_string() |> String.upcase()
  end

  defp build_response(%Finch.Response{status: status, headers: headers, body: body}) do
    # Convert headers to map format for compatibility
    headers_map =
      headers
      |> Enum.reduce(%{}, fn {key, value}, acc ->
        key_lower = String.downcase(key)
        Map.update(acc, key_lower, [value], fn existing -> existing ++ [value] end)
      end)

    %Req.Response{
      status: status,
      headers: headers_map,
      body: body,
      private: %{
        protocol_version: "HTTP/1.1",
        protocol_negotiated: false,
        # Finch handles connection pooling
        connection_reused: true,
        pool_based: true
      }
    }
  end
end
