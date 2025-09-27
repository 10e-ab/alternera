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

      {:ok, %{}}
    end
  end

  @doc """
  Make an HTTP request using the tenant's isolated connection pool.

  Protocol selection is handled by Finch based on pool configuration:
  - :http1 preference -> pool configured with protocols: [:http1]
  - :http2/:auto preference -> pool configured with protocols: [:http2, :http1]

  Finch automatically handles ALPN negotiation and fallback to HTTP/1.1.
  """
  def request(method, url, headers, body, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant_id, "default")

    # Detect client preference from headers or use configured preference
    client_preference = ReactiveProxy.Proxy.ProtocolDetector.detect_client_preference(headers)
    protocol_pref = Keyword.get(opts, :protocol_preference, client_preference)

    Logger.debug("TenantPoolHttpClient.request for #{url}")
    Logger.debug("  Tenant: #{tenant_id}, Protocol preference: #{inspect(protocol_pref)}")

    # Get or create the appropriate pool for this tenant and protocol preference
    finch_name = ensure_pool_exists(tenant_id, protocol_pref, opts)

    # Make request directly with Finch (it handles protocol negotiation)
    # Pass the protocol preference so we can track what pool type was used
    make_request(
      finch_name,
      method,
      url,
      headers,
      body,
      Keyword.put(opts, :pool_protocol_pref, protocol_pref)
    )
  end

  # Simplified pool management - let Finch handle protocol negotiation

  @doc """
  Pre-create pools for known tenants at startup to avoid lazy creation delays.
  """
  def warm_up_tenants(tenant_ids, opts \\ []) do
    Enum.each(tenant_ids, fn tenant_id ->
      # Default to :auto protocol for warm-up
      ensure_pool_exists(tenant_id, :auto, opts)
    end)

    Logger.info("Pre-created pools for #{length(tenant_ids)} tenants")
  end

  # Private functions

  defp ensure_pool_exists(tenant_id, protocol_pref, opts) do
    # Determine pool key based on protocol preference
    pool_key =
      case protocol_pref do
        :http1 -> {tenant_id, :http1}
        # Both :http2 and :auto use the same pool config
        _ -> {tenant_id, :auto}
      end

    # Double-check pattern for thread safety
    case :ets.lookup(@pool_registry, pool_key) do
      [{^pool_key, name}] ->
        name

      [] ->
        # Use a simple mutex for local node operations
        lock_ref = make_ref()

        try do
          # Try to insert lock marker - if it succeeds, we own the lock
          if :ets.insert_new(@pool_registry, {{:lock, pool_key}, lock_ref}) do
            # We got the lock, create the pool
            try do
              # Check if pool was created while we were waiting
              case :ets.lookup(@pool_registry, pool_key) do
                [{^pool_key, name}] ->
                  name

                [] ->
                  # Create the pool with appropriate protocol config
                  create_pool_for_tenant(tenant_id, protocol_pref, opts)
              end
            after
              # Remove our lock
              :ets.delete(@pool_registry, {:lock, pool_key})
            end
          else
            # Someone else has the lock, wait a bit and try again
            Process.sleep(50)
            ensure_pool_exists(tenant_id, protocol_pref, opts)
          end
        catch
          _, _ ->
            # If anything goes wrong, try to remove lock and retry
            :ets.delete(@pool_registry, {:lock, pool_key})
            ensure_pool_exists(tenant_id, protocol_pref, opts)
        end
    end
  end

  defp create_pool_for_tenant(tenant_id, protocol_pref, opts) do
    # Determine pool configuration based on protocol preference
    {pool_key, finch_name, protocols} =
      case protocol_pref do
        :http1 ->
          # HTTP/1.1 only pool
          {
            {tenant_id, :http1},
            :"ReactiveProxy.Finch.Tenant.#{tenant_id}.HTTP1",
            [:http1]
          }

        _ ->
          # HTTP/2 with automatic fallback to HTTP/1.1
          {
            {tenant_id, :auto},
            :"ReactiveProxy.Finch.Tenant.#{tenant_id}.Auto",
            # Finch will use ALPN to negotiate
            [:http2, :http1]
          }
      end

    pool_config = %{
      default: [
        # Let Finch handle protocol negotiation
        protocols: protocols,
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
        :ets.insert(@pool_registry, {pool_key, finch_name})
        Logger.info("Created pool for tenant #{tenant_id} with protocols: #{inspect(protocols)}")
        finch_name

      {:error, {:already_started, _pid}} ->
        # Pool already exists (race condition, but harmless)
        :ets.insert(@pool_registry, {pool_key, finch_name})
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
        # Pass the protocol preference to build_response
        pool_protocol_pref = Keyword.get(opts, :pool_protocol_pref, :auto)
        {:ok, build_response(response, pool_protocol_pref)}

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

  defp build_response(
         %Finch.Response{status: status, headers: headers, body: body},
         pool_protocol_pref
       ) do
    headers_map =
      headers
      |> Enum.reduce(%{}, fn {key, value}, acc ->
        key_lower = String.downcase(key)
        Map.update(acc, key_lower, [value], fn existing -> existing ++ [value] end)
      end)

    # Determine protocol based on pool type and response characteristics
    # If pool is HTTP/1-only, it's definitely HTTP/1.1
    # If pool supports HTTP/2, we need to detect from headers
    protocol =
      case pool_protocol_pref do
        :http1 ->
          "HTTP/1.1"

        _ ->
          # For :auto or :http2 pools, check if response has HTTP/1.1-specific headers
          # HTTP/2 doesn't use Connection, Keep-Alive, Transfer-Encoding, Upgrade headers
          has_http1_headers =
            Enum.any?(headers, fn {key, _value} ->
              String.downcase(key) in [
                "connection",
                "keep-alive",
                "proxy-connection",
                "transfer-encoding",
                "upgrade"
              ]
            end)

          if has_http1_headers do
            "HTTP/1.1"
          else
            # No HTTP/1.1 specific headers, likely HTTP/2
            "HTTP/2"
          end
      end

    %Req.Response{
      status: status,
      headers: headers_map,
      body: body,
      private: %{
        protocol_version: protocol,
        tenant_isolated: true,
        pool_based: true,
        http2_multiplexed: protocol == "HTTP/2",
        protocol_negotiated: pool_protocol_pref != :http1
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
