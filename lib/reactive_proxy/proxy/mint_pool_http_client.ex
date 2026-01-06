defmodule ReactiveProxy.Proxy.MintPoolHttpClient do
  @moduledoc """
  High-performance HTTP client using Mint directly with per-tenant connection pool isolation.

  This implementation provides:
  - Direct control over Mint connections for accurate protocol detection
  - Per-tenant isolation (security/compliance requirement)
  - Connection pooling for HTTP/1.1
  - Connection multiplexing for HTTP/2
  - Accurate protocol detection using Mint.HTTP.protocol/1
  """

  require Logger

  alias ReactiveProxy.Proxy.MintHttp1Pool
  alias ReactiveProxy.Proxy.MintHttp2Pool
  alias ReactiveProxy.Proxy.ProtocolCache
  alias ReactiveProxy.Proxy.ProtocolDetector

  @pool_registry :mint_tenant_pool_registry
  @pool_supervisor ReactiveProxy.MintTenantPoolSupervisor
  @max_pool_lock_retries 10
  @base_backoff_ms 10

  # Outbound pool configuration - read from application config
  defp outbound_config do
    Application.get_env(:reactive_proxy, :outbound, [])
  end

  # Outbound HTTP/1.1 specific settings
  defp default_outbound_http1_pool_size do
    Keyword.get(outbound_config(), :http1_pool_size, 10)
  end

  defp default_outbound_http1_idle_timeout do
    Keyword.get(outbound_config(), :http1_idle_timeout_ms, 10_000)
  end

  defp default_outbound_http1_pool_timeout do
    Keyword.get(outbound_config(), :http1_pool_timeout_ms, 5_000)
  end

  # Outbound HTTP/2 specific settings
  defp default_outbound_http2_max_concurrent_streams do
    Keyword.get(outbound_config(), :http2_max_concurrent_streams, 100)
  end

  # Shared outbound settings
  defp default_outbound_response_timeout do
    Keyword.get(outbound_config(), :response_timeout_ms, 30_000)
  end

  @doc """
  Returns the current outbound pool configuration.
  Useful for debugging and performance tuning.
  """
  def get_outbound_config do
    %{
      http1_pool_size: default_outbound_http1_pool_size(),
      http1_idle_timeout_ms: default_outbound_http1_idle_timeout(),
      http1_pool_timeout_ms: default_outbound_http1_pool_timeout(),
      http2_max_concurrent_streams: default_outbound_http2_max_concurrent_streams(),
      response_timeout_ms: default_outbound_response_timeout()
    }
  end

  # Known HTTP schemes - prevents atom table exhaustion from malicious input
  @known_schemes %{
    "http" => :http,
    "https" => :https,
    "ws" => :ws,
    "wss" => :wss
  }

  # Known HTTP methods (RFC 9110 + RFC 5789) - prevents atom table exhaustion
  @known_methods %{
    "GET" => :GET,
    "HEAD" => :HEAD,
    "POST" => :POST,
    "PUT" => :PUT,
    "DELETE" => :DELETE,
    "CONNECT" => :CONNECT,
    "OPTIONS" => :OPTIONS,
    "TRACE" => :TRACE,
    "PATCH" => :PATCH
  }

  @doc """
  Convert HTTP method string to atom safely.

  Prevents atom table exhaustion by only allowing known HTTP methods.
  Returns the uppercase atom version of known methods, or :UNKNOWN for others.

  ## Examples

      iex> MintPoolHttpClient.method_to_atom("GET")
      :GET

      iex> MintPoolHttpClient.method_to_atom("get")
      :GET

      iex> MintPoolHttpClient.method_to_atom("CUSTOM")
      :UNKNOWN
  """
  @spec method_to_atom(String.t() | atom()) :: atom()
  def method_to_atom(method) when is_atom(method), do: method

  def method_to_atom(method) when is_binary(method) do
    Map.get(@known_methods, String.upcase(method), :UNKNOWN)
  end

  @doc """
  Start the supervision tree for tenant pools.
  Called from application supervisor.
  """
  def child_spec(_opts) do
    children = [
      # Supervisor for pool instances
      {DynamicSupervisor, name: @pool_supervisor, strategy: :one_for_one},
      # ETS owner process
      {ReactiveProxy.Proxy.MintPoolHttpClient.ETSOwner, []}
    ]

    %{
      id: __MODULE__,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one, name: __MODULE__]]}
    }
  end

  defmodule ETSOwner do
    @moduledoc false
    use GenServer

    def start_link(_opts) do
      GenServer.start_link(__MODULE__, [], name: __MODULE__)
    end

    def init(_) do
      # Create ETS table owned by this process
      :ets.new(:mint_tenant_pool_registry, [
        :set,
        :public,
        :named_table,
        {:read_concurrency, true},
        {:write_concurrency, true}
      ])

      {:ok, %{}}
    end
  end

  @doc """
  Make an HTTP request using the tenant's isolated connection pool.

  Returns the response with accurate protocol information in the private metadata.
  """
  def request(method, url, headers, body, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant_id, "default")

    # Parse the URL
    uri = URI.parse(url)
    scheme = Map.get(@known_schemes, uri.scheme || "http", :http)
    host = uri.host
    port = uri.port || default_port(scheme)
    path = uri.path || "/"

    # Preserve query string as-is for proper proxy behavior
    # Mint.HTTP1 is configured with skip_target_validation: true to accept non-RFC-compliant URIs
    path = if uri.query, do: "#{path}?#{uri.query}", else: path

    # Detect client preference from headers or use configured preference
    client_preference = ProtocolDetector.detect_client_preference(headers)
    protocol_pref = Keyword.get(opts, :protocol_preference, client_preference)

    Logger.debug("MintPoolHttpClient.request for #{url}")
    Logger.debug("  Tenant: #{tenant_id}, Protocol preference: #{inspect(protocol_pref)}")

    # Check if explicitly forced to HTTP/1.1
    if protocol_pref == :http1 do
      make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)
    else
      # Use protocol detection to determine the best protocol
      protocol = ProtocolCache.get_protocol(scheme, host, port, tenant_id)

      case protocol do
        :http1 ->
          Logger.debug("Using HTTP/1.1 for #{host}:#{port} (detected/cached)")
          make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)

        :http2 ->
          Logger.debug("Using HTTP/2 for #{host}:#{port} (detected/cached)")

          make_http2_request_with_fallback(
            tenant_id,
            scheme,
            host,
            port,
            path,
            method,
            headers,
            body,
            opts
          )
      end
    end
  end

  # Private functions

  defp default_port(:http), do: 80
  defp default_port(:https), do: 443

  defp make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts) do
    pool_name = ensure_http1_pool_exists(tenant_id, host, port, opts)
    retry_policy = Keyword.get(opts, :retry_policy, :safe)

    # Add pool timeouts from config if not already specified
    opts =
      opts
      |> Keyword.put_new(:pool_timeout, default_outbound_http1_pool_timeout())
      |> Keyword.put_new(:timeout, default_outbound_response_timeout())

    try do
      case MintHttp1Pool.request(
             pool_name,
             scheme,
             host,
             port,
             path,
             method,
             headers,
             body,
             opts
           ) do
        {:ok, response} ->
          # Add retry_count to response metadata
          {:ok, add_retry_count_to_response(response, 0)}

        {:error, %Mint.TransportError{reason: :closed} = reason} ->
          # Check if we should retry this request
          if should_retry?(method, :closed, retry_policy) do
            Logger.info("Retrying #{method} request to #{host}:#{port} after connection closed")

            # Retry once with a fresh connection
            case MintHttp1Pool.request(
                   pool_name,
                   scheme,
                   host,
                   port,
                   path,
                   method,
                   headers,
                   body,
                   opts
                 ) do
              {:ok, response} ->
                Logger.debug("Retry successful for #{method} #{host}:#{port}")
                {:ok, add_retry_count_to_response(response, 1)}

              {:error, retry_reason} ->
                Logger.error("HTTP/1.1 request failed after retry: #{inspect(retry_reason)}")
                {:error, convert_error(retry_reason)}
            end
          else
            Logger.debug(
              "Not retrying #{method} request to #{host}:#{port} (policy: #{retry_policy})"
            )

            {:error, convert_error(reason)}
          end

        {:error, reason} ->
          Logger.error("HTTP/1.1 request failed: #{inspect(reason)}")
          {:error, convert_error(reason)}
      end
    catch
      :exit, {:noproc, {NimblePool, :checkout, [^pool_name]}} ->
        # Pool crashed between check and checkout - clean up and retry once
        Logger.warning(
          "Pool #{pool_name} crashed between check and checkout, cleaning up and retrying"
        )

        pool_key = {tenant_id, host, port, :http1}
        :ets.delete(@pool_registry, pool_key)

        # Retry once with fresh pool
        pool_name = ensure_http1_pool_exists(tenant_id, host, port, opts)

        case MintHttp1Pool.request(
               pool_name,
               scheme,
               host,
               port,
               path,
               method,
               headers,
               body,
               opts
             ) do
          {:ok, response} ->
            # Pool crash recovery counts as a retry
            {:ok, add_retry_count_to_response(response, 1)}

          {:error, reason} ->
            Logger.error("HTTP/1.1 request failed after retry: #{inspect(reason)}")
            {:error, convert_error(reason)}
        end
    end
  end

  defp make_http2_request_with_fallback(
         tenant_id,
         scheme,
         host,
         port,
         path,
         method,
         headers,
         body,
         opts
       ) do
    case make_http2_request(tenant_id, scheme, host, port, path, method, headers, body, opts) do
      {:ok, %Req.Response{status: 0, private: %{error: error}}} ->
        # Protocol/connection error - blacklist and fallback
        Logger.warning(
          "HTTP/2 failed for #{host}:#{port} with error: #{inspect(error)}, blacklisting and using HTTP/1.1"
        )

        ProtocolCache.blacklist_http2(host, port)
        make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)

      {:ok, response} ->
        {:ok, response}

      {:error, reason} ->
        # HTTP/2 request failed - try fallback to HTTP/1.1
        # Note: Mint.HTTPError protocol errors are already handled in make_http2_request
        Logger.debug(
          "HTTP/2 request failed for #{host}:#{port}: #{inspect(reason)}, trying HTTP/1.1"
        )

        make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)
    end
  end

  defp make_http2_request(tenant_id, scheme, host, port, path, method, headers, body, opts) do
    pool_name = ensure_http2_pool_exists(tenant_id, host, port, opts)
    pool_key = {tenant_id, host, port, :http2}

    # Check if the process exists before calling it
    case Process.whereis(pool_name) do
      nil ->
        # Pool process is dead, recreate it
        Logger.warning(
          "HTTP/2 pool #{pool_name} is dead, recreating and falling back to HTTP/1.1"
        )

        # Remove dead pool from registry
        :ets.delete(@pool_registry, pool_key)
        # Try HTTP/1.1 instead
        make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)

      _pid ->
        # Pool exists, try to use it
        try do
          MintHttp2Pool.request(
            pool_name,
            scheme,
            host,
            port,
            path,
            method,
            headers,
            body,
            opts
          )
        catch
          :exit, {:noproc, _} ->
            # Process died during the call
            Logger.warning("HTTP/2 pool died during request, falling back to HTTP/1.1")
            :ets.delete(@pool_registry, pool_key)
            make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)

          :exit, {:shutdown, _} ->
            # Process shutting down
            Logger.warning("HTTP/2 pool shutting down, falling back to HTTP/1.1")
            :ets.delete(@pool_registry, pool_key)
            make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)

          :exit, reason ->
            Logger.error("HTTP/2 pool crashed: #{inspect(reason)}, falling back to HTTP/1.1")
            :ets.delete(@pool_registry, pool_key)
            make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)
        end
        |> case do
          {:ok, response} ->
            {:ok, response}

          {:error, %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}}} ->
            # HTTP/2 not supported, fallback to HTTP/1.1
            Logger.debug("HTTP/2 not supported for #{host}, falling back to HTTP/1.1")
            make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)

          {:error, %Mint.HTTPError{reason: {:protocol_error, _}}} ->
            # Other protocol error, fallback to HTTP/1.1
            Logger.debug("HTTP/2 protocol error for #{host}, falling back to HTTP/1.1")
            make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)

          {:error, reason} ->
            Logger.error("HTTP/2 request failed: #{inspect(reason)}")
            # For any error, try HTTP/1.1 as fallback
            Logger.debug("Falling back to HTTP/1.1 after error")
            make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)
        end
    end
  end

  defp ensure_http1_pool_exists(tenant_id, host, port, opts) do
    pool_key = {tenant_id, host, port, :http1}

    case :ets.lookup(@pool_registry, pool_key) do
      [{^pool_key, name}] ->
        # Verify the pool process is actually alive
        case Process.whereis(name) do
          nil ->
            # Pool process doesn't exist, clean up stale ETS entry and recreate
            Logger.warning("Found stale pool entry for #{name}, cleaning up and recreating pool")

            :ets.delete(@pool_registry, pool_key)
            create_http1_pool(tenant_id, host, port, opts, 0)

          _pid ->
            # Pool exists and is alive
            name
        end

      [] ->
        create_http1_pool(tenant_id, host, port, opts, 0)
    end
  end

  defp ensure_http2_pool_exists(tenant_id, host, port, opts) do
    pool_key = {tenant_id, host, port, :http2}

    case :ets.lookup(@pool_registry, pool_key) do
      [{^pool_key, name}] ->
        # Verify the pool process is actually alive
        case Process.whereis(name) do
          nil ->
            # Pool process doesn't exist, clean up stale ETS entry and recreate
            Logger.warning("Found stale pool entry for #{name}, cleaning up and recreating pool")

            :ets.delete(@pool_registry, pool_key)
            create_http2_pool(tenant_id, host, port, opts, 0)

          _pid ->
            # Pool exists and is alive
            name
        end

      [] ->
        create_http2_pool(tenant_id, host, port, opts, 0)
    end
  end

  defp create_http1_pool(tenant_id, host, port, _opts, attempt)
       when attempt >= @max_pool_lock_retries do
    Logger.error(
      "Failed to acquire pool lock for tenant #{tenant_id} host #{host}:#{port} after #{attempt} attempts"
    )

    raise "Failed to acquire HTTP/1.1 pool lock after #{@max_pool_lock_retries} attempts"
  end

  defp create_http1_pool(tenant_id, host, port, opts, attempt) do
    pool_key = {tenant_id, host, port, :http1}
    # Create unique pool name including host and port
    pool_name = :"ReactiveProxy.MintPool.#{tenant_id}.#{host}.#{port}.HTTP1"

    # Use a lock to prevent race conditions
    lock_key = {:lock, pool_key}
    lock_ref = make_ref()

    if :ets.insert_new(@pool_registry, {lock_key, lock_ref}) do
      try do
        # Double-check after acquiring lock
        case :ets.lookup(@pool_registry, pool_key) do
          [{^pool_key, name}] ->
            name

          [] ->
            # Create the HTTP/1.1 pool
            pool_opts = [
              name: pool_name,
              pool_size: Keyword.get(opts, :pool_size, default_outbound_http1_pool_size()),
              conn_max_idle_time:
                Keyword.get(opts, :conn_max_idle_time, default_outbound_http1_idle_timeout())
            ]

            child_spec = MintHttp1Pool.child_spec(pool_opts)

            case DynamicSupervisor.start_child(@pool_supervisor, child_spec) do
              {:ok, _pid} ->
                :ets.insert(@pool_registry, {pool_key, pool_name})
                Logger.info("Created HTTP/1.1 pool for tenant #{tenant_id}")
                pool_name

              {:error, {:already_started, _pid}} ->
                :ets.insert(@pool_registry, {pool_key, pool_name})
                pool_name

              {:error, reason} ->
                Logger.error(
                  "Failed to create HTTP/1.1 pool for tenant #{tenant_id}: #{inspect(reason)}"
                )

                raise "Failed to create HTTP/1.1 pool: #{inspect(reason)}"
            end
        end
      after
        :ets.delete(@pool_registry, lock_key)
      end
    else
      # Someone else has the lock, wait with exponential backoff and retry
      backoff_ms = min(@base_backoff_ms * :math.pow(2, attempt), 500) |> round()
      Process.sleep(backoff_ms)
      create_http1_pool(tenant_id, host, port, opts, attempt + 1)
    end
  end

  defp create_http2_pool(tenant_id, host, port, _opts, attempt)
       when attempt >= @max_pool_lock_retries do
    Logger.error(
      "Failed to acquire pool lock for tenant #{tenant_id} host #{host}:#{port} after #{attempt} attempts"
    )

    raise "Failed to acquire HTTP/2 pool lock after #{@max_pool_lock_retries} attempts"
  end

  defp create_http2_pool(tenant_id, host, port, opts, attempt) do
    pool_key = {tenant_id, host, port, :http2}
    # Create unique pool name including host and port
    pool_name = :"ReactiveProxy.MintPool.#{tenant_id}.#{host}.#{port}.HTTP2"

    # Use a lock to prevent race conditions
    lock_key = {:lock, pool_key}
    lock_ref = make_ref()

    if :ets.insert_new(@pool_registry, {lock_key, lock_ref}) do
      try do
        # Double-check after acquiring lock
        case :ets.lookup(@pool_registry, pool_key) do
          [{^pool_key, name}] ->
            name

          [] ->
            # Create the HTTP/2 pool
            pool_opts = [
              name: pool_name,
              max_concurrent_streams:
                Keyword.get(
                  opts,
                  :max_concurrent_streams,
                  default_outbound_http2_max_concurrent_streams()
                )
            ]

            child_spec = MintHttp2Pool.child_spec(pool_opts)

            case DynamicSupervisor.start_child(@pool_supervisor, child_spec) do
              {:ok, _pid} ->
                :ets.insert(@pool_registry, {pool_key, pool_name})
                Logger.info("Created HTTP/2 pool for tenant #{tenant_id}")
                pool_name

              {:error, {:already_started, _pid}} ->
                :ets.insert(@pool_registry, {pool_key, pool_name})
                pool_name

              {:error, reason} ->
                Logger.error(
                  "Failed to create HTTP/2 pool for tenant #{tenant_id}: #{inspect(reason)}"
                )

                raise "Failed to create HTTP/2 pool: #{inspect(reason)}"
            end
        end
      after
        :ets.delete(@pool_registry, lock_key)
      end
    else
      # Someone else has the lock, wait with exponential backoff and retry
      backoff_ms = min(@base_backoff_ms * :math.pow(2, attempt), 500) |> round()
      Process.sleep(backoff_ms)
      create_http2_pool(tenant_id, host, port, opts, attempt + 1)
    end
  end

  alias ReactiveProxy.Proxy.TransportError

  defp convert_error(%Mint.TransportError{reason: reason}),
    do: %TransportError{reason: reason}

  defp convert_error(%Mint.HTTPError{reason: reason}), do: %TransportError{reason: reason}
  defp convert_error(:timeout), do: %TransportError{reason: :timeout}
  defp convert_error(reason) when is_atom(reason), do: %TransportError{reason: reason}
  defp convert_error(reason), do: %TransportError{reason: reason}

  @doc """
  Remove all pools for a tenant (for cleanup).
  """
  def remove_pools(tenant_id) do
    # Find all pools for this tenant
    pools_to_remove =
      :ets.tab2list(@pool_registry)
      |> Enum.filter(fn
        {{^tenant_id, _host, _port, _protocol}, _} -> true
        _ -> false
      end)

    # Remove each pool
    Enum.each(pools_to_remove, fn {key = {^tenant_id, host, port, protocol}, pool_name} ->
      case Process.whereis(pool_name) do
        nil ->
          :ok

        pid ->
          DynamicSupervisor.terminate_child(@pool_supervisor, pid)
          :ets.delete(@pool_registry, key)
          Logger.info("Removed #{protocol} pool for tenant #{tenant_id}, host #{host}:#{port}")
      end
    end)

    Logger.info("Removed #{length(pools_to_remove)} pools for tenant: #{tenant_id}")
  end

  @doc """
  Get statistics about tenant pools.
  """
  def get_stats do
    pools =
      :ets.tab2list(@pool_registry)
      |> Enum.reject(fn
        {{:lock, _}, _} -> true
        _ -> false
      end)

    %{
      pool_count: length(pools),
      pools:
        Enum.map(pools, fn {{tenant_id, host, port, protocol}, name} ->
          %{tenant_id: tenant_id, host: host, port: port, protocol: protocol, pool_name: name}
        end)
    }
  end

  # Determine if a request should be retried based on method and retry policy
  defp should_retry?(method, :closed, retry_policy) do
    method_atom =
      if is_binary(method) do
        Map.get(@known_methods, String.upcase(method), :UNKNOWN)
      else
        method
      end

    case retry_policy do
      :disabled -> false
      :safe -> method_atom in [:GET, :HEAD]
      :idempotent -> method_atom in [:GET, :HEAD, :PUT, :DELETE, :OPTIONS, :TRACE]
      :all_methods -> true
      _ -> false
    end
  end

  defp should_retry?(_method, _reason, _retry_policy), do: false

  # Add retry_count to response private metadata
  defp add_retry_count_to_response(%Req.Response{} = response, retry_count) do
    %{response | private: Map.put(response.private, :retry_count, retry_count)}
  end

  defp add_retry_count_to_response(response, _retry_count), do: response
end
