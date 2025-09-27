defmodule ReactiveProxy.Proxy.TenantPoolHttpClient do
  @moduledoc """
  High-performance HTTP client with per-tenant connection pool isolation.

  Combines the best of both worlds:
  - Per-tenant isolation (security/compliance requirement)
  - Direct pool access without GenServer bottleneck (performance requirement)

  Uses ETS for O(1) pool lookups and lazy pool creation with minimal locking.
  """

  require Logger

  @pool_registry :tenant_pool_registry
  @pool_supervisor ReactiveProxy.TenantPoolSupervisor
  @default_pool_size 25
  @default_pool_count 4

  @doc """
  Start the supervision tree for tenant pools.
  Called from application supervisor.
  """
  def child_spec(_opts) do
    children = [
      # Supervisor for Finch instances
      {DynamicSupervisor, name: @pool_supervisor, strategy: :one_for_one},
      # ETS owner process
      {ReactiveProxy.Proxy.TenantPoolHttpClient.ETSOwner, []}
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
      # Public table allows direct reads without going through GenServer
      :ets.new(:tenant_pool_registry, [
        :set,
        :public,
        :named_table,
        {:read_concurrency, true},
        {:write_concurrency, true}
      ])

      # Create cache for HTTP/2 support tracking
      :ets.new(:http2_support_cache, [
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

  Protocol selection can be controlled by:
  1. Client headers (Upgrade: h2c or X-Upstream-Protocol)
  2. The `:protocol_preference` option
  3. Default behavior (auto-detect)

  This is the fast path - direct ETS lookup, no GenServer.
  """
  def request(method, url, headers, body, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant_id, "default")

    # Detect client preference from headers or use configured preference
    client_preference = ReactiveProxy.Proxy.ProtocolDetector.detect_client_preference(headers)
    protocol_pref = Keyword.get(opts, :protocol_preference, client_preference)

    # Parse URL to determine scheme
    uri = URI.parse(url)

    # Log what's happening for debugging
    Logger.debug("TenantPoolHttpClient.request for #{url}")
    Logger.debug("  Protocol preference: #{inspect(protocol_pref)}")
    Logger.debug("  URI scheme: #{uri.scheme}")

    case protocol_pref do
      :http1 ->
        # Client explicitly wants HTTP/1.1
        make_http1_request(tenant_id, method, url, headers, body, opts)

      :http2 when uri.scheme == "https" ->
        # Client wants HTTP/2 (only possible with HTTPS)
        try_http2_with_fallback(tenant_id, method, url, headers, body, opts)

      :http2 when uri.scheme == "http" ->
        # Client wants h2c (HTTP/2 over cleartext)
        # For now, fallback to HTTP/1.1 as h2c requires special handling
        # TODO: Implement h2c upgrade mechanism
        make_http1_request(tenant_id, method, url, headers, body, opts)

      :auto ->
        # Auto mode: try HTTP/2 for HTTPS with caching
        should_try = should_try_http2?(uri.host, uri.port || 443)

        Logger.debug(
          "  Auto mode: should_try_http2?(#{uri.host}, #{uri.port || 443}) = #{should_try}"
        )

        if uri.scheme == "https" && should_try do
          Logger.debug("  -> Trying HTTP/2 with fallback")
          try_http2_with_fallback(tenant_id, method, url, headers, body, opts)
        else
          Logger.debug("  -> Using HTTP/1.1 (scheme=#{uri.scheme}, should_try=#{should_try})")
          make_http1_request(tenant_id, method, url, headers, body, opts)
        end

      _ ->
        # Default to HTTP/1.1 for HTTP URLs or when HTTP/2 not applicable
        make_http1_request(tenant_id, method, url, headers, body, opts)
    end
  end

  defp try_http2_with_fallback(tenant_id, method, url, headers, body, opts) do
    Logger.debug("try_http2_with_fallback: Attempting HTTP/2 for #{url}")

    case ReactiveProxy.Proxy.TenantHttp2Client.request(method, url, headers, body, opts) do
      {:ok, response} ->
        # HTTP/2 succeeded - convert response format
        Logger.debug("try_http2_with_fallback: HTTP/2 SUCCESS! Protocol: #{response[:protocol]}")
        {:ok, convert_http2_response(response)}

      {:error, :http2_not_supported} ->
        # Mark this host as not supporting HTTP/2 and fallback
        Logger.debug("try_http2_with_fallback: Server doesn't support HTTP/2, falling back")
        uri = URI.parse(url)
        mark_http2_not_supported(uri.host, uri.port)
        make_http1_request(tenant_id, method, url, headers, body, opts)

      {:error, %Mint.TransportError{reason: :closed}} ->
        # Connection was closed - retry once with HTTP/2 before falling back
        Logger.debug("try_http2_with_fallback: HTTP/2 connection closed, retrying once")

        case ReactiveProxy.Proxy.TenantHttp2Client.request(method, url, headers, body, opts) do
          {:ok, response} ->
            Logger.debug("try_http2_with_fallback: Retry succeeded with HTTP/2")
            {:ok, convert_http2_response(response)}

          {:error, reason} ->
            # Second attempt failed, fallback to HTTP/1.1
            Logger.debug(
              "try_http2_with_fallback: Retry failed (#{inspect(reason)}), falling back to HTTP/1.1"
            )

            make_http1_request(tenant_id, method, url, headers, body, opts)
        end

      {:error, reason} ->
        # For other errors, fallback to HTTP/1.1 for reliability
        Logger.debug(
          "try_http2_with_fallback: HTTP/2 error (#{inspect(reason)}), falling back to HTTP/1.1"
        )

        make_http1_request(tenant_id, method, url, headers, body, opts)
    end
  end

  defp make_http1_request(tenant_id, method, url, headers, body, opts) do
    # Fast path: Check ETS first (no blocking)
    finch_name =
      case :ets.lookup(@pool_registry, tenant_id) do
        [{^tenant_id, name}] ->
          name

        [] ->
          # Slow path: Create pool if needed (rare, only on first request per tenant)
          ensure_pool_exists(tenant_id, opts)
      end

    # Make request directly with Finch (no GenServer)
    make_request(finch_name, method, url, headers, body, opts)
  end

  # Track hosts that don't support HTTP/2 to avoid unnecessary attempts
  @http2_support_cache :http2_support_cache

  defp should_try_http2?(host, port) do
    # Check if we've previously determined this host doesn't support HTTP/2
    case :ets.lookup(@http2_support_cache, {host, port}) do
      [{_, false}] -> false
      _ -> true
    end
  end

  defp mark_http2_not_supported(host, port) do
    # Cache for 1 hour that this host doesn't support HTTP/2
    :ets.insert(@http2_support_cache, {{host, port}, false})
    # Could add TTL logic here if needed
  end

  defp convert_http2_response(response) do
    # Convert HTTP/2 response to Req.Response format
    %Req.Response{
      status: response.status,
      headers: response.headers,
      body: response.body,
      private: %{
        protocol_version: response.protocol || "HTTP/2",
        tenant_isolated: true,
        pool_based: true,
        http2_multiplexed: Map.get(response, :multiplexed, true),
        multiplexed: Map.get(response, :multiplexed, true),
        connection_reused: Map.get(response, :connection_reused, true),
        protocol_negotiated: true,
        alpn_protocol: "h2"
      }
    }
  end

  @doc """
  Pre-create pools for known tenants at startup to avoid lazy creation delays.
  """
  def warm_up_tenants(tenant_ids, opts \\ []) do
    Enum.each(tenant_ids, fn tenant_id ->
      ensure_pool_exists(tenant_id, opts)
    end)

    Logger.info("Pre-created pools for #{length(tenant_ids)} tenants")
  end

  # Private functions

  defp ensure_pool_exists(tenant_id, opts) do
    # Double-check pattern for thread safety
    case :ets.lookup(@pool_registry, tenant_id) do
      [{^tenant_id, name}] ->
        name

      [] ->
        # Use a named lock per tenant to prevent duplicate pool creation
        lock_key = {:pool_creation, tenant_id}

        :global.trans(lock_key, fn ->
          # Check again inside the lock
          case :ets.lookup(@pool_registry, tenant_id) do
            [{^tenant_id, name}] ->
              name

            [] ->
              # Create the pool
              create_pool_for_tenant(tenant_id, opts)
          end
        end)
    end
  end

  defp create_pool_for_tenant(tenant_id, opts) do
    finch_name = :"ReactiveProxy.Finch.Tenant.#{tenant_id}"

    pool_config = %{
      default: [
        size: Keyword.get(opts, :pool_size, @default_pool_size),
        count: Keyword.get(opts, :pool_count, @default_pool_count),
        max_idle_time: 30_000,
        conn_opts: [
          transport_opts: [
            verify: :verify_none,
            reuse_sessions: true
          ]
        ]
      ]
    }

    child_spec = %{
      id: finch_name,
      start: {Finch, :start_link, [[name: finch_name, pools: pool_config]]},
      restart: :permanent
    }

    case DynamicSupervisor.start_child(@pool_supervisor, child_spec) do
      {:ok, _pid} ->
        # Store in ETS for fast lookup
        :ets.insert(@pool_registry, {tenant_id, finch_name})
        Logger.info("Created HTTP pool for tenant: #{tenant_id}")
        finch_name

      {:error, {:already_started, _pid}} ->
        # Pool already exists (race condition, but harmless)
        :ets.insert(@pool_registry, {tenant_id, finch_name})
        finch_name

      {:error, reason} ->
        Logger.error("Failed to create pool for tenant #{tenant_id}: #{inspect(reason)}")
        raise "Failed to create tenant pool: #{inspect(reason)}"
    end
  end

  defp make_request(finch_name, method, url, headers, body, opts) do
    finch_method = normalize_method(method)
    request = Finch.build(finch_method, url, headers, body)

    finch_opts = [
      receive_timeout: Keyword.get(opts, :timeout, 30_000),
      pool_timeout: Keyword.get(opts, :pool_timeout, 5_000)
    ]

    start_time = System.monotonic_time(:millisecond)

    case Finch.request(request, finch_name, finch_opts) do
      {:ok, response} ->
        duration = System.monotonic_time(:millisecond) - start_time
        Logger.debug("TenantPool request completed in #{duration}ms")
        {:ok, build_response(response)}

      {:error, reason} = error ->
        duration = System.monotonic_time(:millisecond) - start_time
        Logger.warning("TenantPool request failed after #{duration}ms: #{inspect(reason)}")
        error
    end
  end

  defp normalize_method(method) when is_binary(method) do
    String.upcase(method)
  end

  defp normalize_method(method) when is_atom(method) do
    method |> Atom.to_string() |> String.upcase()
  end

  defp build_response(%Finch.Response{status: status, headers: headers, body: body}) do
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
        tenant_isolated: true,
        pool_based: true
      }
    }
  end

  @doc """
  Remove a tenant's pool (for cleanup).
  """
  def remove_pool(tenant_id) do
    case :ets.lookup(@pool_registry, tenant_id) do
      [{^tenant_id, finch_name}] ->
        # Find and terminate the Finch process
        case Process.whereis(finch_name) do
          nil ->
            :ok

          pid ->
            DynamicSupervisor.terminate_child(@pool_supervisor, pid)
            :ets.delete(@pool_registry, tenant_id)
            Logger.info("Removed pool for tenant: #{tenant_id}")
        end

      [] ->
        :ok
    end
  end

  @doc """
  Get statistics about tenant pools.
  """
  def get_stats do
    tenants = :ets.tab2list(@pool_registry)

    %{
      tenant_count: length(tenants),
      tenants: Enum.map(tenants, fn {id, name} -> %{tenant_id: id, pool_name: name} end)
    }
  end
end
