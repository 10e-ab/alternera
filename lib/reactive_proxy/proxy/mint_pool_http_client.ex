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
  alias ReactiveProxy.Proxy.Response
  alias ReactiveProxy.Proxy.StreamBudget
  alias ReactiveProxy.Settings.Defaults

  @pool_registry :mint_tenant_pool_registry
  @pool_supervisor ReactiveProxy.MintTenantPoolSupervisor

  # Outbound pool configuration - cached in persistent_term for fast access.
  # Precedence: :outbound (env var overrides) -> :proxy_defaults (config.exs)
  @outbound_config_key {__MODULE__, :outbound_config}

  defp outbound_config do
    case :persistent_term.get(@outbound_config_key, nil) do
      nil -> build_and_cache_outbound_config()
      config -> config
    end
  end

  @doc false
  def refresh_outbound_config do
    build_and_cache_outbound_config()
  end

  defp build_and_cache_outbound_config do
    outbound = Application.get_env(:reactive_proxy, :outbound, [])
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])

    # Build defaults from proxy_defaults (with outbound_ prefix)
    defaults = [
      http1_pool_size: Keyword.get(proxy_defaults, :outbound_http1_pool_size, 20),
      http1_pool_timeout_ms: Keyword.get(proxy_defaults, :outbound_http1_pool_timeout_ms, 5_000),
      http1_idle_timeout_ms: Keyword.get(proxy_defaults, :outbound_http1_idle_timeout_ms, 10_000),
      http2_max_concurrent_streams_fallback:
        Keyword.get(proxy_defaults, :outbound_http2_max_concurrent_streams_fallback, 100),
      http2_max_connections_per_host:
        Keyword.get(proxy_defaults, :outbound_http2_max_connections_per_host, 20),
      http2_busy_threshold: Keyword.get(proxy_defaults, :outbound_http2_busy_threshold, 0.8),
      http2_call_timeout_ms: Keyword.get(proxy_defaults, :outbound_http2_call_timeout_ms, 30_000),
      http2_queue_timeout_ms:
        Keyword.get(proxy_defaults, :outbound_http2_queue_timeout_ms, 2_000),
      http2_retry_max_attempts:
        Keyword.get(proxy_defaults, :outbound_http2_retry_max_attempts, 3),
      http2_retry_wait_increment_ms:
        Keyword.get(proxy_defaults, :outbound_http2_retry_wait_increment_ms, 1_000),
      read_timeout_ms: Keyword.get(proxy_defaults, :outbound_read_timeout_ms, 60_000)
    ]

    # Merge: env var overrides (outbound) take precedence over defaults
    config = Keyword.merge(defaults, outbound)
    :persistent_term.put(@outbound_config_key, config)
    config
  end

  # Outbound HTTP/1.1 specific settings
  defp default_outbound_http1_pool_size do
    Keyword.get(outbound_config(), :http1_pool_size, 20)
  end

  defp default_outbound_http1_idle_timeout do
    Keyword.get(outbound_config(), :http1_idle_timeout_ms, 10_000)
  end

  defp default_outbound_http1_pool_timeout do
    Keyword.get(outbound_config(), :http1_pool_timeout_ms, 5_000)
  end

  # Outbound HTTP/2 specific settings
  # Fallback value used when upstream server doesn't advertise max_concurrent_streams in SETTINGS
  defp default_outbound_http2_max_concurrent_streams_fallback do
    Keyword.get(outbound_config(), :http2_max_concurrent_streams_fallback, 100)
  end

  # Max HTTP/2 connections per host (grown on demand when connections are busy)
  defp default_outbound_http2_max_connections_per_host do
    Keyword.get(outbound_config(), :http2_max_connections_per_host, 20)
  end

  # Threshold (0.0-1.0) at which a connection is considered "busy"
  # E.g., 0.8 means 80% of max_concurrent_streams
  defp default_outbound_http2_busy_threshold do
    Keyword.get(outbound_config(), :http2_busy_threshold, 0.8)
  end

  # Timeout for waiting in HTTP/2 queue when all connections are busy (ms)
  # Set to 0 to disable queuing and fall back to HTTP/1.1 immediately
  defp default_outbound_http2_queue_timeout do
    Keyword.get(outbound_config(), :http2_queue_timeout_ms, 2_000)
  end

  # Shared outbound settings
  defp default_outbound_read_timeout do
    Keyword.get(outbound_config(), :read_timeout_ms, 60_000)
  end

  # Get per-tenant pool configuration with fallback to global defaults
  defp get_tenant_pool_config(tenant_id) do
    ReactiveProxy.Settings.get_pool_config(tenant_id)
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
      http2_max_concurrent_streams_fallback:
        default_outbound_http2_max_concurrent_streams_fallback(),
      http2_max_connections_per_host: default_outbound_http2_max_connections_per_host(),
      http2_busy_threshold: default_outbound_http2_busy_threshold(),
      http2_queue_timeout_ms: default_outbound_http2_queue_timeout(),
      read_timeout_ms: default_outbound_read_timeout()
    }
  end

  @doc """
  Returns the fallback value for HTTP/2 max concurrent streams.
  Used when upstream server doesn't advertise the setting.
  """
  def http2_max_concurrent_streams_fallback do
    default_outbound_http2_max_concurrent_streams_fallback()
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
      # Supervisor for pool instances. Children use restart: :temporary (never
      # auto-restarted), so pool crashes don't increment the restart intensity
      # counter. Pools are recreated on demand by ensure_http1/http2_pool_exists.
      {DynamicSupervisor, name: @pool_supervisor, strategy: :one_for_one},
      # ETS owner process
      {ReactiveProxy.Proxy.MintPoolHttpClient.ETSOwner, []},
      # Periodic pool sweeper - cleans up zombie and idle pools
      {ReactiveProxy.Proxy.MintPoolHttpClient.PoolSweeper, []}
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

  defmodule PoolSweeper do
    @moduledoc """
    Periodic sweeper that cleans up idle and zombie outbound connection pools.

    Handles two categories of pool leak:
    1. **Zombie pools**: ETS registry entries where the process has died but the
       entry was not cleaned up (e.g., crash before terminate callback)
    2. **Idle HTTP/1 pools**: NimblePool processes that have no active connections
       and haven't served a request in a configurable period. Unlike HTTP/2 pools
       (which have built-in idle self-termination via gen_statem state_timeout),
       NimblePool processes live forever.

    Pool activity is tracked via `{:last_used, pool_name}` entries in the shared
    ETS registry, updated on each HTTP/1 request.
    """
    use GenServer

    require Logger

    alias ReactiveProxy.Settings.Defaults

    @pool_registry :mint_tenant_pool_registry
    @pool_supervisor ReactiveProxy.MintTenantPoolSupervisor

    def start_link(_opts) do
      GenServer.start_link(__MODULE__, [], name: __MODULE__)
    end

    @doc "Trigger a sweep manually (for testing or load test teardown)."
    def sweep_now do
      GenServer.call(__MODULE__, :sweep, 30_000)
    end

    @impl true
    def init(_) do
      schedule_sweep()
      {:ok, %{}}
    end

    @impl true
    def handle_info(:sweep, state) do
      do_sweep()
      schedule_sweep()
      {:noreply, state}
    end

    @impl true
    def handle_call(:sweep, _from, state) do
      stats = do_sweep()
      {:reply, stats, state}
    end

    defp schedule_sweep do
      Process.send_after(self(), :sweep, Defaults.pool_sweep_interval_ms())
    end

    defp do_sweep do
      now = System.monotonic_time(:millisecond)

      # Get all pool entries (excluding metadata: locks, counts, capacity, last_used).
      # Pool keys always have a binary tenant_id as the first element, while metadata
      # entries use atoms (:http2_count, :last_used, :capacity, :lock).
      all_entries =
        :ets.tab2list(@pool_registry)
        |> Enum.filter(fn
          {{tenant, _host, _port, _proto}, _name} when is_binary(tenant) -> true
          {{tenant, _host, _port, :http2, _idx}, _name} when is_binary(tenant) -> true
          _ -> false
        end)

      {zombie_count, idle_http1_count} =
        Enum.reduce(all_entries, {0, 0}, fn entry, {zombies, idles} ->
          {key, pool_name} = entry

          case Process.whereis(pool_name) do
            nil ->
              # Zombie: process dead, ETS entry alive
              :ets.delete(@pool_registry, key)
              :ets.delete(@pool_registry, {:capacity, pool_name})
              :ets.delete(@pool_registry, {:last_used, pool_name})

              # Clean up http2 count if this was an HTTP/2 pool
              maybe_cleanup_http2_count(key)

              {zombies + 1, idles}

            pid ->
              # Process alive - check if it's an idle HTTP/1 pool
              case key do
                {_tenant, _host, _port, :http1} ->
                  if http1_pool_idle?(pool_name, now) do
                    DynamicSupervisor.terminate_child(@pool_supervisor, pid)
                    :ets.delete(@pool_registry, key)
                    :ets.delete(@pool_registry, {:last_used, pool_name})
                    {zombies, idles + 1}
                  else
                    {zombies, idles}
                  end

                _ ->
                  {zombies, idles}
              end
          end
        end)

      if zombie_count > 0 or idle_http1_count > 0 do
        Logger.info(
          "[PoolSweeper] Cleaned up #{zombie_count} zombie + #{idle_http1_count} idle HTTP/1 pools " <>
            "(#{length(all_entries)} total scanned)"
        )
      end

      %{zombie: zombie_count, idle_http1: idle_http1_count, scanned: length(all_entries)}
    end

    defp http1_pool_idle?(pool_name, now) do
      case :ets.lookup(@pool_registry, {:last_used, pool_name}) do
        [{_, last_used_at}] ->
          now - last_used_at > Defaults.pool_http1_idle_threshold_ms()

        [] ->
          # No last_used entry means pool was never used or predates tracking.
          # Be conservative: mark as idle (it'll be recreated on demand if needed).
          true
      end
    end

    defp maybe_cleanup_http2_count({tenant_id, host, port, :http2, _index}) do
      count_key = {:http2_count, tenant_id, host, port}

      case :ets.lookup(@pool_registry, count_key) do
        [{^count_key, count}] when count > 0 ->
          # Recalculate from remaining live entries using match_object (avoids full table scan)
          remaining =
            :ets.match_object(@pool_registry, {{tenant_id, host, port, :http2, :_}, :_})
            |> length()

          if remaining == 0 do
            :ets.delete(@pool_registry, count_key)
          else
            :ets.insert(@pool_registry, {count_key, remaining})
          end

        _ ->
          :ok
      end
    end

    defp maybe_cleanup_http2_count(_non_http2_key), do: :ok
  end

  @doc """
  Record that an HTTP/1 pool was just used (for idle pool sweeping).
  """
  def touch_http1_pool(pool_name) do
    :ets.insert(@pool_registry, {{:last_used, pool_name}, System.monotonic_time(:millisecond)})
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

    request_with_protocol(
      protocol_pref,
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

  defp request_with_protocol(
         :http1,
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
    outbound_protocol = outbound_protocol_atom(scheme, :http1)

    case check_outbound_policy(outbound_protocol, opts, tenant_id) do
      :ok ->
        make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)

      {:error, _} = error ->
        error
    end
  end

  defp request_with_protocol(
         _pref,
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
    # For plain HTTP with explicit :http2 preference, enable h2c (HTTP/2 cleartext)
    # Only force h2c when explicitly configured - :auto defaults to HTTP/1.1
    # since h2c is rarely supported by servers
    protocol_pref = Keyword.get(opts, :protocol_preference)
    force_http2 = scheme == :http and protocol_pref == :http2

    # Use protocol detection to determine the best protocol
    protocol =
      ProtocolCache.get_protocol(scheme, host, port, tenant_id, force_http2: force_http2)

    request_with_detected_protocol(
      protocol,
      tenant_id,
      scheme,
      host,
      port,
      path,
      method,
      headers,
      body,
      opts,
      force_http2
    )
  end

  defp request_with_detected_protocol(
         :http1,
         tenant_id,
         scheme,
         host,
         port,
         path,
         method,
         headers,
         body,
         opts,
         _force_http2
       ) do
    outbound_protocol = outbound_protocol_atom(scheme, :http1)

    case check_outbound_policy(outbound_protocol, opts, tenant_id) do
      :ok ->
        Logger.debug("Using HTTP/1.1 for #{host}:#{port} (detected/cached)")
        make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)

      {:error, _} = error ->
        error
    end
  end

  defp request_with_detected_protocol(
         :http2,
         tenant_id,
         scheme,
         host,
         port,
         path,
         method,
         headers,
         body,
         opts,
         force_http2
       ) do
    outbound_protocol = outbound_protocol_atom(scheme, :http2)

    case check_outbound_policy(outbound_protocol, opts, tenant_id) do
      :ok ->
        Logger.debug("Using HTTP/2 for #{host}:#{port} (detected/cached, h2c=#{force_http2})")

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

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Make an async HTTP/2 request that returns immediately.

  Returns:
  - `{:ok, caller_ref, :http2}` - Request started, caller will receive
    `{:http2_completion, caller_ref, result}` when complete
  - `{:fallback_to_sync, reason}` - Cannot use async (HTTP/1.1 or error),
    caller should use sync `request/5` instead

  This is used for true streaming where we need to handle response chunks
  in real-time instead of waiting for the full response.
  """
  def request_async(method, url, headers, body, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant_id, "default")

    # Parse the URL
    uri = URI.parse(url)
    scheme = Map.get(@known_schemes, uri.scheme || "http", :http)
    host = uri.host
    port = uri.port || default_port(scheme)
    path = uri.path || "/"
    path = if uri.query, do: "#{path}?#{uri.query}", else: path

    # Check protocol - async only works for HTTP/2
    client_preference = ProtocolDetector.detect_client_preference(headers)
    protocol_pref = Keyword.get(opts, :protocol_preference, client_preference)

    request_async_with_protocol(
      protocol_pref,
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

  defp request_async_with_protocol(
         :http1,
         _tenant_id,
         _scheme,
         _host,
         _port,
         _path,
         _method,
         _headers,
         _body,
         _opts
       ) do
    {:fallback_to_sync, :http1_forced}
  end

  defp request_async_with_protocol(
         _pref,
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
    # For plain HTTP with explicit :http2 preference, enable h2c (HTTP/2 cleartext)
    # Only force h2c when explicitly configured - :auto defaults to HTTP/1.1
    protocol_pref = Keyword.get(opts, :protocol_preference)
    force_http2 = scheme == :http and protocol_pref == :http2

    protocol =
      ProtocolCache.get_protocol(scheme, host, port, tenant_id, force_http2: force_http2)

    case protocol do
      :http1 ->
        {:fallback_to_sync, :http1_detected}

      :http2 ->
        outbound_protocol = outbound_protocol_atom(scheme, :http2)

        case check_outbound_policy(outbound_protocol, opts, tenant_id) do
          :ok ->
            do_http2_request_async(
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

          {:error, _} = error ->
            error
        end
    end
  end

  # Async HTTP/2 request - returns immediately with caller_ref
  defp do_http2_request_async(tenant_id, scheme, host, port, path, method, headers, body, opts) do
    pool_name = ensure_http2_pool_exists(tenant_id, host, port, opts)

    caller = self()
    caller_ref = make_ref()
    tenant_config = get_tenant_pool_config(tenant_id)

    # Completion callback sends result to caller
    completion_callback = fn
      {:activity, _ref, _bytes} ->
        :ok

      {result, ref} ->
        send(caller, {:http2_completion, ref, result})
    end

    opts =
      opts
      |> Keyword.put(:completion_callback, completion_callback)
      |> Keyword.put(:caller_ref, caller_ref)
      |> Keyword.put_new(:timeout, tenant_config.read_timeout_ms)
      |> Keyword.put_new(:call_timeout_ms, tenant_config.http2_call_timeout_ms)

    case MintHttp2Pool.request(pool_name, scheme, host, port, path, method, headers, body, opts) do
      {:ok, ^caller_ref} ->
        # Fast-fail on pool death is handled by MintHttp2Pool.terminate/3, which calls
        # signal_error_to_pending_requests — sending {:http2_completion, caller_ref, {:error, ...}}
        # to all waiting callers. No monitor needed here; a Process.monitor would produce
        # unmatched {:DOWN, ...} messages in wait_for_http2_completion and leak a monitor
        # reference per request.

        # Return immediately - don't wait for completion!
        {:ok, caller_ref, :http2}

      {:error, :too_many_concurrent_requests} ->
        {:fallback_to_sync, :too_many_streams}

      {:error, reason} ->
        {:fallback_to_sync, reason}
    end
  catch
    :exit, {:noproc, _} ->
      {:fallback_to_sync, :pool_not_found}

    :exit, {:shutdown, _} ->
      {:fallback_to_sync, :pool_shutdown}

    :exit, reason ->
      Logger.warning("[HTTP/2] Async request failed with exit: #{inspect(reason)}")
      {:fallback_to_sync, {:pool_exit, reason}}
  end

  # Private functions

  # Map scheme + protocol version to outbound protocol atom
  defp outbound_protocol_atom(:http, :http1), do: :http1
  defp outbound_protocol_atom(:https, :http1), do: :https1
  defp outbound_protocol_atom(:http, :http2), do: :h2c
  defp outbound_protocol_atom(:https, :http2), do: :h2

  # Check outbound protocol against allowed set and bridge policy
  defp check_outbound_policy(outbound_protocol, opts, tenant_id) do
    allowed_set = Keyword.get(opts, :allowed_outbound_protocols_set)

    # Skip checks if no allowed set provided — this happens when callers invoke
    # MintPoolHttpClient directly without going through HttpClientAdapter (e.g. internal
    # health checks, pool warmup). HttpClientAdapter always injects the set from tenant
    # settings. Once all external callers go through HttpClientAdapter, this bypass can
    # be removed.
    if allowed_set == nil do
      Logger.debug("Protocol policy bypass: no allowed_outbound_protocols_set in opts")
      :ok
    else
      case check_outbound_allowed(outbound_protocol, allowed_set, tenant_id) do
        :ok -> check_bridge_policy(outbound_protocol, opts, tenant_id)
        error -> error
      end
    end
  end

  defp check_outbound_allowed(outbound_protocol, allowed_set, tenant_id) do
    if MapSet.member?(allowed_set, outbound_protocol) do
      :ok
    else
      Logger.warning(
        "Outbound protocol not allowed: tenant=#{tenant_id} protocol=#{outbound_protocol} allowed=#{inspect(MapSet.to_list(allowed_set))}"
      )

      {:error, :protocol_not_allowed}
    end
  end

  defp check_bridge_policy(outbound_protocol, opts, tenant_id) do
    bridging = Keyword.get(opts, :protocol_bridging, :any)

    case bridging do
      :any ->
        :ok

      policy ->
        inbound = resolve_inbound_protocol(opts, tenant_id)
        enforce_bridge_policy(policy, inbound, outbound_protocol, opts, tenant_id)
    end
  end

  defp resolve_inbound_protocol(opts, tenant_id) do
    case Keyword.fetch(opts, :inbound_protocol) do
      {:ok, value} ->
        value

      :error ->
        Logger.warning(
          "Missing :inbound_protocol in opts for bridge policy check (tenant=#{tenant_id}), defaulting to HTTP/1.1"
        )

        "HTTP/1.1"
    end
  end

  defp enforce_bridge_policy(:same_only, inbound, outbound_protocol, _opts, tenant_id) do
    if inbound_protocol_version(inbound) == outbound_protocol_version(outbound_protocol) do
      :ok
    else
      Logger.warning(
        "Protocol bridge not allowed: tenant=#{tenant_id} policy=same_only inbound=#{inbound} outbound=#{outbound_protocol}"
      )

      {:error, :bridge_not_allowed}
    end
  end

  defp enforce_bridge_policy(:upgrade_only, inbound, outbound_protocol, _opts, tenant_id) do
    if inbound_protocol_version(inbound) <= outbound_protocol_version(outbound_protocol) do
      :ok
    else
      Logger.warning(
        "Protocol bridge not allowed: tenant=#{tenant_id} policy=upgrade_only inbound=#{inbound} outbound=#{outbound_protocol} (downgrade rejected)"
      )

      {:error, :bridge_not_allowed}
    end
  end

  defp enforce_bridge_policy(:explicit, inbound, outbound_protocol, opts, tenant_id) do
    bridges = Keyword.get(opts, :allowed_protocol_bridges, [])
    bridge_key = bridge_key(inbound, outbound_protocol)

    if bridge_key in bridges do
      :ok
    else
      Logger.warning(
        "Protocol bridge not allowed: tenant=#{tenant_id} policy=explicit bridge=#{bridge_key} allowed=#{inspect(bridges)}"
      )

      {:error, :bridge_not_allowed}
    end
  end

  # Map inbound protocol string to version number (1 = HTTP/1.x, 2 = HTTP/2)
  defp inbound_protocol_version("HTTP/1.1"), do: 1
  defp inbound_protocol_version("HTTP/2"), do: 2

  defp inbound_protocol_version(unknown) do
    Logger.warning("Unknown inbound protocol version: #{inspect(unknown)}, defaulting to 1")
    1
  end

  # Map outbound protocol atom to version number
  defp outbound_protocol_version(:http1), do: 1
  defp outbound_protocol_version(:https1), do: 1
  defp outbound_protocol_version(:h2c), do: 2
  defp outbound_protocol_version(:h2), do: 2

  # Build bridge key atom from inbound protocol string + outbound protocol atom.
  # For TLS context: if outbound is TLS (:https1/:h2), inbound is TLS too (:https1/:h2).
  # For cleartext context: if outbound is cleartext (:http1/:h2c), inbound is cleartext (:http1/:h2c).
  defp bridge_key("HTTP/1.1", :http1), do: :http1_http1
  defp bridge_key("HTTP/1.1", :https1), do: :https1_https1
  defp bridge_key("HTTP/1.1", :h2c), do: :http1_h2c
  defp bridge_key("HTTP/1.1", :h2), do: :https1_h2
  defp bridge_key("HTTP/2", :http1), do: :h2c_http1
  defp bridge_key("HTTP/2", :https1), do: :h2_https1
  defp bridge_key("HTTP/2", :h2c), do: :h2c_h2c
  defp bridge_key("HTTP/2", :h2), do: :h2_h2
  defp bridge_key(_, _), do: :unknown_bridge

  defp default_port(:http), do: 80
  defp default_port(:https), do: 443

  defp make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts) do
    # Ensure persistent connections are requested — some servers only keep the connection
    # alive when the client explicitly asks. This header is HTTP/1.1-only (RFC 7540 §8.1.2.2
    # forbids connection-specific headers in HTTP/2), so it must be injected here rather than
    # in the protocol-agnostic request-building layer.
    # Don't override if the caller already set a Connection header (e.g., "Upgrade" for WebSocket).
    has_connection =
      Enum.any?(headers, fn {k, _} -> String.downcase(k) == "connection" end)

    headers = if has_connection, do: headers, else: [{"connection", "keep-alive"} | headers]
    pool_name = ensure_http1_pool_exists(tenant_id, host, port, opts)
    touch_http1_pool(pool_name)
    retry_policy = Keyword.get(opts, :retry_policy, :safe)

    # Get per-tenant pool configuration
    tenant_config = get_tenant_pool_config(tenant_id)

    # Add pool timeouts from tenant config if not already specified
    opts =
      opts
      |> Keyword.put_new(:pool_timeout, tenant_config.http1_pool_timeout_ms)
      |> Keyword.put_new(:timeout, tenant_config.read_timeout_ms)

    request_args = {pool_name, scheme, host, port, path, method, headers, body, opts}

    execute_http1_request(
      tenant_id,
      host,
      port,
      pool_name,
      request_args,
      method,
      retry_policy,
      opts
    )
  end

  defp execute_http1_request(
         tenant_id,
         host,
         port,
         pool_name,
         request_args,
         method,
         retry_policy,
         opts
       ) do
    case do_http1_pool_request(request_args) do
      {:ok, response} ->
        {:ok, add_retry_count_to_response(response, 0)}

      {:error, %Mint.TransportError{reason: :closed} = reason} ->
        maybe_retry_http1_closed(request_args, reason, method, retry_policy)

      {:error, reason} ->
        Logger.warning("HTTP/1.1 request failed: #{inspect(reason)}")
        {:error, convert_error(reason)}
    end
  catch
    :exit, {:timeout, {NimblePool, :checkout, _}} ->
      timeout_ms = Keyword.get(opts, :pool_timeout, 5_000)

      Logger.warning(
        "HTTP/1.1 pool checkout timed out for #{host}:#{port} (timeout: #{timeout_ms}ms)"
      )

      {:error, %ReactiveProxy.Proxy.TransportError{reason: :pool_checkout_timeout}}

    :exit, {:noproc, {NimblePool, :checkout, [^pool_name]}} ->
      handle_pool_crash_retry(tenant_id, host, port, request_args, opts)

    # Defensive: with {:remove, :idle_timeout} fix this should no longer fire for normal
    # idle timeout, but covers external pool shutdown or DynamicSupervisor teardown.
    :exit, {{:shutdown, :idle_timeout}, {NimblePool, :checkout, [^pool_name]}} ->
      Logger.warning(
        "HTTP/1.1 pool shut down due to idle timeout for #{host}:#{port}, retrying request"
      )

      handle_pool_crash_retry(tenant_id, host, port, request_args, opts)
  end

  defp do_http1_pool_request({pool_name, scheme, host, port, path, method, headers, body, opts}) do
    MintHttp1Pool.request(pool_name, scheme, host, port, path, method, headers, body, opts)
  end

  defp maybe_retry_http1_closed(request_args, reason, method, retry_policy) do
    {_pool, _scheme, host, port, _path, _method, _headers, _body, _opts} = request_args

    if should_retry?(method, :closed, retry_policy) do
      Logger.info("Retrying #{method} request to #{host}:#{port} after connection closed")

      case do_http1_pool_request(request_args) do
        {:ok, response} ->
          Logger.debug("Retry successful for #{method} #{host}:#{port}")
          {:ok, add_retry_count_to_response(response, 1)}

        {:error, retry_reason} ->
          Logger.warning("HTTP/1.1 request failed after retry: #{inspect(retry_reason)}")
          {:error, convert_error(retry_reason)}
      end
    else
      Logger.debug("Not retrying #{method} request to #{host}:#{port} (policy: #{retry_policy})")

      {:error, convert_error(reason)}
    end
  end

  defp handle_pool_crash_retry(tenant_id, host, port, request_args, opts) do
    {pool_name, _scheme, _host, _port, _path, _method, _headers, _body, _opts} = request_args

    Logger.warning(
      "Pool #{pool_name} crashed between check and checkout, cleaning up and retrying"
    )

    pool_key = {tenant_id, host, port, :http1}
    :ets.delete(@pool_registry, pool_key)

    new_pool = ensure_http1_pool_exists(tenant_id, host, port, opts)
    new_args = put_elem(request_args, 0, new_pool)

    case do_http1_pool_request(new_args) do
      {:ok, response} ->
        {:ok, add_retry_count_to_response(response, 1)}

      {:error, reason} ->
        Logger.warning("HTTP/1.1 request failed after retry: #{inspect(reason)}")
        {:error, convert_error(reason)}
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
      # HTTP/1.1 fallback was already attempted - don't retry, just return the result
      {:http1_fallback_final, result} ->
        result

      {:ok, %Response{status: 0, private: %{error: error}}} ->
        # Protocol/connection error - blacklist and fallback
        Logger.warning(
          "HTTP/2 failed for #{host}:#{port} with error: #{inspect(error)}, blacklisting and using HTTP/1.1"
        )

        emit_http1_fallback_telemetry(host, port, tenant_id, :blacklisted, error)
        ProtocolCache.blacklist_http2(host, port)
        make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)

      {:ok, response} ->
        {:ok, response}

      {:error, %Mint.HTTPError{reason: :too_many_concurrent_requests}} ->
        # Stream capacity hit - try to create more connections or wait
        handle_too_many_streams(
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

      {:error, :http2_capacity_exhausted} = error ->
        # Config says don't fallback - return error to client
        error

      {:error, reason} ->
        # HTTP/2 request failed - delegate to fallback handler (respects per-tenant config)
        Logger.warning("[HTTP/2] request_error for #{host}:#{port}: #{inspect(reason)}")
        emit_http1_fallback_telemetry(host, port, tenant_id, :request_error, reason)
        http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
    end
  end

  defp make_http2_request(tenant_id, scheme, host, port, path, method, headers, body, opts) do
    pool_name = ensure_http2_pool_exists(tenant_id, host, port, opts)
    pool_key = {tenant_id, host, port, :http2}

    # Check if the process exists before calling it
    case Process.whereis(pool_name) do
      nil ->
        # Pool process was closed (likely due to idle timeout)
        # Clean up the dead pool entry and recreate
        Logger.warning(
          "[HTTP/2] Pool #{pool_name} dead for #{host}:#{port}, attempting recreation"
        )

        # Find and remove the dead pool entry from registry (it has index in key)
        cleanup_dead_http2_pool(tenant_id, host, port, pool_name)

        # Recreate pool and retry the request
        new_pool_name = ensure_http2_pool_exists(tenant_id, host, port, opts)

        case Process.whereis(new_pool_name) do
          nil ->
            # Still can't create pool, fall back to HTTP/1.1
            # Log why: check if we're at max connections with all dead pools
            count_key = {:http2_count, tenant_id, host, port}

            current_count =
              case :ets.lookup(@pool_registry, count_key) do
                [{^count_key, count}] -> count
                [] -> 0
              end

            tenant_config = get_tenant_pool_config(tenant_id)
            max_connections = tenant_config.http2_max_connections_per_host

            Logger.warning(
              "[HTTP/2] Pool recreation failed for #{host}:#{port} - " <>
                "registered=#{current_count}/#{max_connections}, " <>
                "new_pool_name=#{new_pool_name}, pid=nil"
            )

            emit_http1_fallback_telemetry(host, port, tenant_id, :pool_recreation_failed, nil)

            protocol_fallback_result(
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

          _pid ->
            # Pool recreated, retry HTTP/2 request
            do_async_http2_request(
              new_pool_name,
              pool_key,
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

      _pid ->
        # Pool exists, send async request and wait for completion
        do_async_http2_request(
          pool_name,
          pool_key,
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

  # Send async HTTP/2 request and wait for completion via callback
  defp do_async_http2_request(
         pool_name,
         pool_key,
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
    caller = self()
    caller_ref = make_ref()
    tenant_config = get_tenant_pool_config(tenant_id)
    timeout = Keyword.get(opts, :timeout, tenant_config.read_timeout_ms)

    # Completion callback sends result and activity notifications to caller
    # Activity notifications allow the timeout to reset when data is being received
    completion_callback = fn
      {:activity, ref, _bytes} ->
        send(caller, {:http2_activity, ref})

      {result, ref} ->
        send(caller, {:http2_completion, ref, result})
    end

    # Add completion callback and caller_ref to opts
    opts =
      opts
      |> Keyword.put(:completion_callback, completion_callback)
      |> Keyword.put(:caller_ref, caller_ref)
      |> Keyword.put_new(:call_timeout_ms, tenant_config.http2_call_timeout_ms)

    # Note: Large body streaming is handled dynamically by MintHttp2Pool.make_request
    # based on the actual server-advertised initial_window_size setting

    # Send async request (returns immediately)
    request_start = System.monotonic_time(:millisecond)

    result =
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

    ctx = %{
      pool_name: pool_name,
      pool_key: pool_key,
      tenant_id: tenant_id,
      scheme: scheme,
      host: host,
      port: port,
      path: path,
      method: method,
      headers: headers,
      body: body,
      opts: opts
    }

    handle_pool_request_result(result, caller_ref, timeout, request_start, ctx)
  catch
    :exit, reason ->
      handle_pool_exit(
        reason,
        pool_key,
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

  defp handle_pool_request_result({:ok, caller_ref}, caller_ref, timeout, request_start, ctx) do
    %{
      pool_name: pool_name,
      tenant_id: tenant_id,
      scheme: scheme,
      host: host,
      port: port,
      path: path,
      method: method,
      headers: headers,
      body: body,
      opts: opts
    } = ctx

    wait_for_http2_completion(
      caller_ref,
      timeout,
      request_start,
      host,
      port,
      path,
      pool_name,
      tenant_id,
      scheme,
      method,
      headers,
      body,
      opts
    )
  end

  defp handle_pool_request_result(
         {:error, :not_connected},
         _caller_ref,
         _timeout,
         _request_start,
         ctx
       ) do
    %{
      pool_name: pool_name,
      pool_key: pool_key,
      tenant_id: tenant_id,
      scheme: scheme,
      host: host,
      port: port,
      path: path,
      method: method,
      headers: headers,
      body: body,
      opts: opts
    } = ctx

    handle_not_connected(
      pool_name,
      pool_key,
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

  defp handle_pool_request_result({:error, reason}, _caller_ref, _timeout, _request_start, ctx) do
    %{
      pool_name: pool_name,
      tenant_id: tenant_id,
      scheme: scheme,
      host: host,
      port: port,
      path: path,
      method: method,
      headers: headers,
      body: body,
      opts: opts
    } = ctx

    handle_pool_error(
      reason,
      pool_name,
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

  defp handle_pool_request_result({:ok, _other_ref}, _caller_ref, _timeout, _request_start, ctx) do
    %{
      tenant_id: tenant_id,
      scheme: scheme,
      host: host,
      port: port,
      path: path,
      method: method,
      headers: headers,
      body: body,
      opts: opts
    } = ctx

    Logger.error("HTTP/2 request returned unexpected ref")
    http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
  end

  defp handle_pool_error(
         :noproc,
         pool_name,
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
    fallback_to_http1(
      :pool_not_found,
      pool_name,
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

  defp handle_pool_error(
         :too_many_concurrent_requests,
         _pool_name,
         _tenant_id,
         _scheme,
         _host,
         _port,
         _path,
         _method,
         _headers,
         _body,
         _opts
       ) do
    {:error, %Mint.HTTPError{reason: :too_many_concurrent_requests, module: Mint.HTTP2}}
  end

  defp handle_pool_error(
         :timeout,
         pool_name,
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
    fallback_to_http1(
      :call_timeout,
      pool_name,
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

  defp handle_pool_error(
         {:shutdown, _},
         pool_name,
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
    fallback_to_http1(
      :pool_shutdown,
      pool_name,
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

  defp handle_pool_error(
         %Mint.HTTPError{reason: :too_many_concurrent_requests} = error,
         _pool_name,
         _tenant_id,
         _scheme,
         _host,
         _port,
         _path,
         _method,
         _headers,
         _body,
         _opts
       ) do
    {:error, error}
  end

  defp handle_pool_error(
         %Mint.TransportError{reason: reason},
         _pool_name,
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
    Logger.warning("[HTTP/2] Transport error #{inspect(reason)}, attempting HTTP/1.1 fallback")
    emit_http1_fallback_telemetry(host, port, tenant_id, :transport_error, reason)
    http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
  end

  defp handle_pool_error(
         %Mint.HTTPError{reason: reason},
         _pool_name,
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
    handle_http2_error_reason(
      reason,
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

  # Catch-all for unrecognized error types - prevents FunctionClauseError crashes
  defp handle_pool_error(
         reason,
         pool_name,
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
    Logger.error(
      "[HTTP/2] Unhandled pool error for #{host}:#{port}: #{inspect(reason)}, " <>
        "falling back to HTTP/1.1"
    )

    fallback_to_http1(
      :unhandled_error,
      pool_name,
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

  defp handle_pool_exit(
         {:noproc, _},
         pool_key,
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
    Logger.warning("HTTP/2 pool died during request, attempting HTTP/1.1 fallback")
    emit_http1_fallback_telemetry(host, port, tenant_id, :pool_died_during_request, nil)
    :ets.delete(@pool_registry, pool_key)
    http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
  end

  defp handle_pool_exit(
         {:shutdown, _},
         pool_key,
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
    Logger.warning("HTTP/2 pool shutting down, attempting HTTP/1.1 fallback")
    emit_http1_fallback_telemetry(host, port, tenant_id, :pool_shutdown, nil)
    :ets.delete(@pool_registry, pool_key)
    http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
  end

  defp handle_pool_exit(
         {:timeout, _} = reason,
         _pool_key,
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
    Logger.warning("HTTP/2 pool checkout timed out, attempting HTTP/1.1 fallback")
    emit_http1_fallback_telemetry(host, port, tenant_id, :pool_timeout, reason)
    http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
  end

  defp handle_pool_exit(
         reason,
         pool_key,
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
    Logger.error("HTTP/2 pool crashed: #{inspect(reason)}, attempting HTTP/1.1 fallback")
    emit_http1_fallback_telemetry(host, port, tenant_id, :pool_crashed, reason)
    :ets.delete(@pool_registry, pool_key)
    http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
  end

  defp fallback_to_http1(
         reason,
         pool_name,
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
    Logger.warning("[HTTP/2] Pool #{pool_name} #{reason}, attempting fallback to HTTP/1.1")
    emit_http1_fallback_telemetry(host, port, tenant_id, reason, nil)
    http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
  end

  # For protocol incompatibility - ALWAYS falls back (server doesn't speak HTTP/2)
  defp protocol_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts) do
    {:http1_fallback_final,
     make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)}
  end

  # For load/capacity issues - respects tenant config
  defp http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts) do
    tenant_config = get_tenant_pool_config(tenant_id)

    if tenant_config.http2_fallback_to_http1 do
      {:http1_fallback_final,
       make_http1_request(tenant_id, scheme, host, port, path, method, headers, body, opts)}
    else
      {:error, :http2_capacity_exhausted}
    end
  end

  defp handle_not_connected(
         pool_name,
         pool_key,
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
    Logger.debug("[HTTP/2] Pool #{pool_name} not connected, trying other pools")

    count_key = {:http2_count, tenant_id, host, port}
    pool_count = get_pool_count(count_key)
    tenant_config = get_tenant_pool_config(tenant_id)
    max_connections = tenant_config.http2_max_connections_per_host

    if pool_count < max_connections do
      case try_create_new_http2_connection(
             tenant_id,
             host,
             port,
             count_key,
             max_connections,
             opts
           ) do
        {:ok, new_pool_name} ->
          Logger.debug("[HTTP/2] Created new pool #{new_pool_name} after disconnect")

          do_async_http2_request(
            new_pool_name,
            pool_key,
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

        :at_max_connections ->
          Logger.debug(
            "[HTTP/2] At max connections, falling back to HTTP/1.1 for #{host}:#{port}"
          )

          emit_http1_fallback_telemetry(host, port, tenant_id, :not_connected_at_max, nil)
          http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
      end
    else
      Logger.debug(
        "[HTTP/2] Pool not connected and at max, falling back to HTTP/1.1 for #{host}:#{port}"
      )

      emit_http1_fallback_telemetry(host, port, tenant_id, :not_connected_at_max, nil)
      http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
    end
  end

  # Handle specific HTTP/2 error reasons from Mint.HTTPError
  # Transient errors fall back to HTTP/1.1, fatal errors fail fast
  defp handle_http2_error_reason(
         reason,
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
    case classify_http2_error(reason) do
      {:transient, telemetry_key, log_msg} ->
        Logger.warning(log_msg)
        emit_http1_fallback_telemetry(host, port, tenant_id, telemetry_key, nil)
        http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)

      {:transient_with_detail, telemetry_key, detail, log_msg} ->
        Logger.warning(log_msg)
        emit_http1_fallback_telemetry(host, port, tenant_id, telemetry_key, detail)
        http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)

      {:protocol_fallback, telemetry_key, log_msg} ->
        Logger.warning(log_msg)
        emit_http1_fallback_telemetry(host, port, tenant_id, telemetry_key, nil)
        protocol_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)

      {:fatal, error_tuple, log_msg} ->
        Logger.error(log_msg)
        {:error, error_tuple}

      {:fatal_with_telemetry, telemetry_key, detail, error_tuple, log_msg} ->
        Logger.error(log_msg)
        emit_http1_fallback_telemetry(host, port, tenant_id, telemetry_key, detail)
        {:error, error_tuple}
    end
  end

  defp classify_http2_error(:closed),
    do: {:transient, :closed, "[HTTP/2] Connection closed, attempting HTTP/1.1 fallback"}

  defp classify_http2_error(:read_only),
    do:
      {:transient, :read_only,
       "[HTTP/2] Connection in read-only mode (GOAWAY), attempting HTTP/1.1 fallback"}

  defp classify_http2_error(:closed_for_writing),
    do:
      {:transient, :closed_for_writing,
       "[HTTP/2] Connection closed for writing, attempting HTTP/1.1 fallback"}

  defp classify_http2_error(:too_many_concurrent_requests),
    do:
      {:transient, :too_many_concurrent,
       "[HTTP/2] Too many concurrent requests, attempting HTTP/1.1 fallback"}

  defp classify_http2_error(:unprocessed),
    do:
      {:transient, :unprocessed,
       "[HTTP/2] Request unprocessed by server, attempting HTTP/1.1 fallback"}

  defp classify_http2_error({:max_header_list_size_exceeded, size, max_size}),
    do:
      {:protocol_fallback, :header_size_exceeded,
       "[HTTP/2] Header list size exceeded (#{size} > #{max_size}), protocol fallback to HTTP/1.1"}

  defp classify_http2_error({:server_closed_connection, error_code, _debug_data}),
    do:
      {:transient_with_detail, :server_closed, error_code,
       "[HTTP/2] Server closed connection (#{inspect(error_code)}), attempting HTTP/1.1 fallback"}

  defp classify_http2_error({:exceeds_window_size, what, window_size}),
    do:
      {:fatal_with_telemetry, :window_exceeded_no_retry, what,
       {:http2_window_exceeded, what, window_size},
       "[HTTP/2] Flow control window exceeded (#{what}: #{window_size} bytes), request too large - NOT retrying"}

  defp classify_http2_error({:stream_not_found, stream_id}),
    do:
      {:fatal, {:http2_stream_not_found, stream_id},
       "[HTTP/2] Stream not found: #{stream_id} (programming error)"}

  defp classify_http2_error(:unknown_request_to_stream),
    do: {:fatal, :http2_unknown_request, "[HTTP/2] Unknown request to stream (programming error)"}

  defp classify_http2_error(:request_is_not_streaming),
    do: {:fatal, :http2_not_streaming, "[HTTP/2] Request is not streaming (programming error)"}

  defp classify_http2_error({:server_closed_request, error_code}),
    do:
      {:fatal, {:http2_server_closed_request, error_code},
       "[HTTP/2] Server closed request with code: #{inspect(error_code)}"}

  defp classify_http2_error({:frame_size_error, frame}),
    do: {:fatal, {:http2_frame_size_error, frame}, "[HTTP/2] Frame size error: #{inspect(frame)}"}

  defp classify_http2_error({:protocol_error, debug_data}),
    do:
      {:fatal, {:http2_protocol_error, debug_data},
       "[HTTP/2] Protocol error: #{inspect(debug_data)}"}

  defp classify_http2_error({:compression_error, debug_data}),
    do:
      {:fatal, {:http2_compression_error, debug_data},
       "[HTTP/2] Compression error: #{inspect(debug_data)}"}

  defp classify_http2_error({:flow_control_error, debug_data}),
    do:
      {:fatal, {:http2_flow_control_error, debug_data},
       "[HTTP/2] Flow control error: #{inspect(debug_data)}"}

  defp classify_http2_error(other),
    do:
      {:fatal, {:http2_unknown_error, other},
       "[HTTP/2] Unknown HTTP error: #{inspect(other)} - NOT retrying"}

  # Wait for HTTP/2 completion with activity-based timeout
  # The timeout resets each time data is received, so large streaming responses don't timeout
  # as long as data keeps flowing
  defp wait_for_http2_completion(
         caller_ref,
         timeout,
         request_start,
         host,
         port,
         path,
         pool_name,
         tenant_id,
         scheme,
         method,
         headers,
         body,
         opts
       ) do
    receive do
      {:http2_completion, ^caller_ref, result} ->
        elapsed = System.monotonic_time(:millisecond) - request_start

        if elapsed > 10_000 do
          Logger.warning(
            "[HTTP/2] Slow request completed after #{elapsed}ms for #{host}:#{port} path=#{path}"
          )
        end

        handle_http2_result(
          result,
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

      {:http2_activity, ^caller_ref} ->
        # Data received - reset timeout and continue waiting
        wait_for_http2_completion(
          caller_ref,
          timeout,
          request_start,
          host,
          port,
          path,
          pool_name,
          tenant_id,
          scheme,
          method,
          headers,
          body,
          opts
        )
    after
      timeout ->
        elapsed = System.monotonic_time(:millisecond) - request_start

        pool_diag = get_pool_diagnostic(pool_name)

        Logger.error("""
        [HTTP/2] REQUEST TIMEOUT after #{elapsed}ms (idle for #{timeout}ms)
          host=#{host}:#{port} path=#{path} pool=#{pool_name}
          POOL DIAGNOSTIC STATE:
            gen_statem_state=#{Map.get(pool_diag, :gen_statem_state, "?")}
            conn_open=#{Map.get(pool_diag, :conn_open, "?")}
            conn_writable=#{Map.get(pool_diag, :conn_writable, "?")}
            open_streams=#{Map.get(pool_diag, :open_streams, "?")}
            max_streams=#{inspect(Map.get(pool_diag, :max_streams, "?"))}
            mailbox_len=#{Map.get(pool_diag, :mailbox_len, "?")}
            fc_pending_conn_ack=#{Map.get(pool_diag, :fc_pending_connection_ack, "?")}
            fc_conn_buffer=#{Map.get(pool_diag, :fc_connection_buffer_size, "?")}
            fc_alarmed=#{Map.get(pool_diag, :fc_connection_alarmed, "?")}
            fc_cached_window=#{Map.get(pool_diag, :fc_cached_window_bytes, "?")}
            fc_expanded=#{Map.get(pool_diag, :fc_inbound_windows_expanded, "?")}
            pending_body_chunks=#{Map.get(pool_diag, :pending_body_chunks, "?")}
        """)

        # Log individual stream states if available
        case Map.get(pool_diag, :streams) do
          [_ | _] = streams ->
            Enum.each(streams, fn s ->
              Logger.error(
                "[TIMEOUT STREAM] age=#{s.age_ms}ms bytes=#{s.bytes_received} " <>
                  "status=#{s.has_status} headers=#{s.has_headers} done=#{s.has_done} " <>
                  "responses=#{s.response_count} fc_ack=#{s.fc_pending_ack} fc_buf=#{s.fc_buffer_size} paused=#{s.fc_paused}"
              )
            end)

          _ ->
            :ok
        end

        emit_http1_fallback_telemetry(host, port, tenant_id, :timeout, nil)
        http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
    end
  end

  defp get_pool_diagnostic(pool_name) do
    case MintHttp2Pool.get_diagnostic_state(pool_name) do
      {:ok, diag} ->
        diag

      {:error, :timeout_getting_diagnostics} ->
        get_unresponsive_pool_info(pool_name)

      {:error, reason} ->
        %{error: reason}
    end
  end

  defp get_unresponsive_pool_info(pool_name) do
    # Pool can't even respond to diagnostic call — likely mailbox overwhelmed
    case Process.whereis(pool_name) do
      nil ->
        %{error: :pool_dead_no_process}

      pid ->
        info = Process.info(pid, [:message_queue_len, :status, :current_function])

        %{
          error: :diagnostic_timeout_pool_unresponsive,
          pid: inspect(pid),
          mailbox_len: Keyword.get(info || [], :message_queue_len, "?"),
          status: Keyword.get(info || [], :status, "?"),
          current_function: inspect(Keyword.get(info || [], :current_function, "?"))
        }
    end
  end

  # Handle result from async HTTP/2 request
  defp handle_http2_result(
         result,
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
    Logger.debug("[handle_http2_result] Received result: #{inspect(result)}")

    case result do
      {:ok, response} ->
        {:ok, response}

      {:error, %Mint.HTTPError{reason: {:protocol_error, :http1_fallback}} = error} ->
        # HTTP/2 not supported, fallback to HTTP/1.1 - always (protocol incompatibility)
        Logger.debug(
          "[handle_http2_result] MATCHED h2c fallback error: #{inspect(error)}, falling back to HTTP/1.1"
        )

        emit_http1_fallback_telemetry(host, port, tenant_id, :http2_not_supported, nil)
        protocol_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)

      {:error, %Mint.HTTPError{reason: {:protocol_error, proto_error}}} ->
        # Other protocol error, fallback to HTTP/1.1 - always (protocol incompatibility)
        Logger.debug("HTTP/2 protocol error for #{host}, falling back to HTTP/1.1")
        emit_http1_fallback_telemetry(host, port, tenant_id, :protocol_error, proto_error)
        protocol_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)

      {:error, %Mint.HTTPError{reason: :too_many_concurrent_requests}} ->
        # Stream limit hit - try to create new connection if under max
        handle_too_many_streams(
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

      {:error, reason} ->
        Logger.error("HTTP/2 request failed: #{inspect(reason)}")
        # Generic HTTP/2 errors from pool - respect fallback config
        emit_http1_fallback_telemetry(host, port, tenant_id, :other_error, reason)
        http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
    end
  end

  # Send async request to HTTP/2 pool and wait for completion
  # This is a helper used by handle_too_many_streams and retry_request_on_pool
  # Returns {:ok, response} or {:error, reason}
  defp do_http2_pool_request(pool_name, scheme, host, port, path, method, headers, body, opts) do
    caller = self()
    caller_ref = make_ref()
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    tenant_config = get_tenant_pool_config(tenant_id)
    timeout = Keyword.get(opts, :timeout, tenant_config.read_timeout_ms)

    # Completion callback sends result to caller
    # Also handles activity notifications (ignored for this sync helper)
    completion_callback = fn
      {:activity, _ref, _bytes} ->
        # Activity notification - ignored for sync path, we just wait for completion
        :ok

      {result, ref} ->
        send(caller, {:http2_completion, ref, result})
    end

    # Add completion callback and caller_ref to opts
    opts =
      opts
      |> Keyword.put(:completion_callback, completion_callback)
      |> Keyword.put(:caller_ref, caller_ref)
      |> Keyword.put_new(:call_timeout_ms, tenant_config.http2_call_timeout_ms)

    # Send request (call-based - blocks until accepted/rejected)
    case MintHttp2Pool.request(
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
      {:ok, ^caller_ref} ->
        # Wait for completion
        receive do
          {:http2_completion, ^caller_ref, result} ->
            result
        after
          timeout ->
            {:error, :timeout}
        end

      {:error, :too_many_concurrent_requests} ->
        # Pool is at stream capacity - convert to HTTPError for consistent handling
        {:error, %Mint.HTTPError{reason: :too_many_concurrent_requests, module: Mint.HTTP2}}

      {:error, %Mint.HTTPError{}} = error ->
        # Pass through Mint errors directly
        error

      {:error, :noproc} ->
        # Pool doesn't exist
        {:error, :noproc}

      {:error, :not_connected} ->
        # Pool is not connected
        {:error, :not_connected}

      {:error, :timeout} ->
        # Call timeout
        {:error, :timeout}

      {:ok, _other_ref} ->
        # Unexpected ref - should not happen
        {:error, :unexpected_ref}

      {:error, reason} ->
        # Catch-all for other errors (e.g., pool shutdown, connection closed)
        Logger.error("HTTP/2 request failed for #{host}:#{port} #{path}: #{inspect(reason)}")
        {:error, reason}
    end
  catch
    :exit, {:noproc, _} ->
      # Process died during the call
      Logger.warning("[HTTP/2] Pool #{pool_name} died during request")
      {:error, :noproc}

    :exit, {:shutdown, _} ->
      # Process shutting down
      Logger.warning("[HTTP/2] Pool #{pool_name} shutting down during request")
      {:error, :pool_shutdown}

    :exit, {:timeout, _} ->
      # Pool call timed out
      Logger.warning("[HTTP/2] Pool #{pool_name} call timeout")
      {:error, :timeout}

    :exit, reason ->
      # Pool crashed or other exit
      Logger.error("[HTTP/2] Pool #{pool_name} exited: #{inspect(reason)}")
      {:error, {:pool_exit, reason}}
  end

  # Handle too_many_concurrent_requests by trying to create a new connection or waiting for capacity
  # Uses atomic increment to avoid race conditions in index allocation
  defp handle_too_many_streams(tenant_id, scheme, host, port, path, method, headers, body, opts) do
    # Get per-tenant pool configuration
    tenant_config = get_tenant_pool_config(tenant_id)
    max_connections = tenant_config.http2_max_connections_per_host
    count_key = {:http2_count, tenant_id, host, port}
    busy_threshold = tenant_config.http2_busy_threshold
    queue_timeout = tenant_config.http2_queue_timeout_ms

    # Emit telemetry for stream contention (race condition hit)
    :telemetry.execute(
      [:reactive_proxy, :outbound, :http2, :stream_contention],
      %{count: 1},
      %{host: host, port: port, tenant_id: tenant_id}
    )

    # Try to atomically reserve an index for a new connection
    case try_create_new_http2_connection(tenant_id, host, port, count_key, max_connections, opts) do
      {:ok, pool_name} ->
        # Successfully created or found a new connection, retry the request
        case do_http2_pool_request(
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
            # Immediate retry succeeded on new/different connection
            :telemetry.execute(
              [:reactive_proxy, :outbound, :http2, :immediate_retry_success],
              %{count: 1},
              %{host: host, port: port, tenant_id: tenant_id, reason: :new_connection}
            )

            {:ok, response}

          {:error, %Mint.HTTPError{reason: :too_many_concurrent_requests}} ->
            # New connection also full - try to find any available pool or wait
            current_count = get_pool_count(count_key)

            case find_available_http2_pool(tenant_id, host, port, current_count, busy_threshold) do
              {:ok, available_pool} ->
                # Found one with capacity - retry once, then wait or fallback
                retry_request_on_pool(
                  available_pool,
                  tenant_id,
                  scheme,
                  host,
                  port,
                  path,
                  method,
                  headers,
                  body,
                  opts,
                  current_count,
                  busy_threshold,
                  queue_timeout
                )

              _ ->
                # No available pools - wait for capacity or fallback
                wait_or_fallback(
                  tenant_id,
                  scheme,
                  host,
                  port,
                  path,
                  method,
                  headers,
                  body,
                  opts,
                  current_count,
                  busy_threshold,
                  queue_timeout,
                  :too_many_concurrent_requests_after_retry
                )
            end

          {:error, reason} ->
            # Other error - respect config before falling back
            Logger.debug("HTTP/2 request failed on new connection: #{inspect(reason)}")
            emit_http1_fallback_telemetry(host, port, tenant_id, :new_connection_error, reason)

            http1_fallback_result(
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

      :at_max_connections ->
        # At max connections - try to find any available pool or wait for capacity
        current_count = get_pool_count(count_key)

        case find_available_http2_pool(tenant_id, host, port, current_count, busy_threshold) do
          {:ok, available_pool} ->
            # Found one with capacity - retry once, then wait or fallback
            retry_request_on_pool(
              available_pool,
              tenant_id,
              scheme,
              host,
              port,
              path,
              method,
              headers,
              body,
              opts,
              current_count,
              busy_threshold,
              queue_timeout
            )

          _ ->
            # No available HTTP/2 pools — all connections are at capacity.
            # This branch is only reached from the :at_max_connections HTTP/2 pool
            # path, so it won't fire for HTTP/1 tenants.
            # Signal the inbound stream budget to gently reduce concurrency so
            # clients back off before we start hitting timeouts. The call is a
            # GenServer.cast (async) and the server debounces with a half-tick
            # cooldown (~1s), so redundant casts are discarded without side effects.
            StreamBudget.report_outbound_pressure(tenant_id)

            # No available pools - wait for capacity or fallback
            wait_or_fallback(
              tenant_id,
              scheme,
              host,
              port,
              path,
              method,
              headers,
              body,
              opts,
              current_count,
              busy_threshold,
              queue_timeout,
              :at_max_connections
            )
        end
    end
  end

  # Retry request on a specific pool, with fallback to waiting or HTTP/1.1
  defp retry_request_on_pool(
         pool_name,
         tenant_id,
         scheme,
         host,
         port,
         path,
         method,
         headers,
         body,
         opts,
         current_count,
         busy_threshold,
         queue_timeout
       ) do
    case do_http2_pool_request(pool_name, scheme, host, port, path, method, headers, body, opts) do
      {:ok, response} ->
        # Immediate retry succeeded on available pool
        :telemetry.execute(
          [:reactive_proxy, :outbound, :http2, :immediate_retry_success],
          %{count: 1},
          %{host: host, port: port, tenant_id: tenant_id, reason: :available_pool}
        )

        {:ok, response}

      {:error, %Mint.HTTPError{reason: :too_many_concurrent_requests}} ->
        # Pool became full between capacity check and request - wait or fallback
        wait_or_fallback(
          tenant_id,
          scheme,
          host,
          port,
          path,
          method,
          headers,
          body,
          opts,
          current_count,
          busy_threshold,
          queue_timeout,
          :too_many_concurrent_requests_after_available
        )

      {:error, reason} ->
        # Other error - return as-is for caller to handle
        {:error, reason}
    end
  end

  # Wait for HTTP/2 capacity or fallback to HTTP/1.1
  # Maximum retries after queue wait before falling back to HTTP/1.1
  # When requests race for the same capacity slot, retry instead of immediate fallback
  # Uses progressive backoff: 1s, 2s, 3s (configurable via outbound_http2_retry_*)

  defp wait_or_fallback(
         tenant_id,
         scheme,
         host,
         port,
         path,
         method,
         headers,
         body,
         opts,
         _current_count,
         busy_threshold,
         queue_timeout,
         fallback_reason
       ) do
    if queue_timeout > 0 do
      # Try to wait for capacity - returns pool_name directly (atom)
      # The function emits its own telemetry for success/timeout
      pool_count = get_pool_count({:http2_count, tenant_id, host, port})

      pool_name =
        wait_for_http2_capacity(
          tenant_id,
          host,
          port,
          pool_count,
          busy_threshold,
          queue_timeout
        )

      # Try the request with retries - race conditions can cause first attempt to fail
      # Use per-tenant retry config with fallback to global defaults
      tenant_config = get_tenant_pool_config(tenant_id)
      max_retries = tenant_config.http2_retry_max_attempts
      wait_increment = tenant_config.http2_retry_wait_increment_ms
      fallback_enabled = tenant_config.http2_fallback_to_http1

      retry_opts = %{
        pool_count: pool_count,
        busy_threshold: busy_threshold,
        max_retries: max_retries,
        wait_increment_ms: wait_increment,
        fallback_enabled: fallback_enabled,
        retries_left: max_retries
      }

      retry_http2_after_queue_wait(
        pool_name,
        tenant_id,
        scheme,
        host,
        port,
        path,
        method,
        headers,
        body,
        opts,
        retry_opts
      )
    else
      # Queuing disabled - delegate to fallback handler (respects per-tenant config)
      Logger.debug("HTTP/2 all pools at capacity for #{host}:#{port}, queuing disabled")
      emit_http1_fallback_telemetry(host, port, tenant_id, fallback_reason, nil)
      http1_fallback_result(tenant_id, scheme, host, port, path, method, headers, body, opts)
    end
  end

  # Retry HTTP/2 request after queue wait with multiple attempts
  # Tries different pools on each retry to handle race conditions
  # retry_opts map contains: pool_count, busy_threshold, max_retries, wait_increment_ms,
  #                          fallback_enabled, retries_left
  defp retry_http2_after_queue_wait(
         pool_name,
         tenant_id,
         scheme,
         host,
         port,
         path,
         method,
         headers,
         body,
         opts,
         retry_opts
       ) do
    %{
      pool_count: pool_count,
      busy_threshold: busy_threshold,
      max_retries: max_retries,
      wait_increment_ms: wait_increment_ms,
      fallback_enabled: fallback_enabled,
      retries_left: retries_left
    } = retry_opts

    case do_http2_pool_request(pool_name, scheme, host, port, path, method, headers, body, opts) do
      {:ok, response} ->
        # Track if this was a retry (less than max retries remaining)
        if retries_left < max_retries do
          :telemetry.execute(
            [:reactive_proxy, :outbound, :http2, :post_queue_retry_success],
            %{count: 1},
            %{
              host: host,
              port: port,
              tenant_id: tenant_id,
              attempts: max_retries - retries_left + 1
            }
          )
        end

        {:ok, response}

      {:error, _reason} when retries_left > 0 ->
        # Any error - wait with progressive backoff, then retry
        # Wait time increases: 1s, 2s, 3s for each retry (configurable)
        wait_ms = (max_retries - retries_left + 1) * wait_increment_ms
        Process.sleep(wait_ms)

        # Try to find a pool with capacity, or retry on same pool
        next_pool =
          case find_available_http2_pool(tenant_id, host, port, pool_count, busy_threshold) do
            {:ok, available_pool} -> available_pool
            _no_capacity -> pool_name
          end

        retry_http2_after_queue_wait(
          next_pool,
          tenant_id,
          scheme,
          host,
          port,
          path,
          method,
          headers,
          body,
          opts,
          %{retry_opts | retries_left: retries_left - 1}
        )

      {:error, _reason} ->
        # No retries left - check if fallback is enabled
        if fallback_enabled do
          Logger.debug(
            "HTTP/2 request failed after queue wait for #{host}:#{port}, falling back to HTTP/1.1"
          )

          emit_http1_fallback_telemetry(
            host,
            port,
            tenant_id,
            :failed_after_queue_wait,
            nil
          )

          {:http1_fallback_final,
           make_http1_request(
             tenant_id,
             scheme,
             host,
             port,
             path,
             method,
             headers,
             body,
             opts
           )}
        else
          Logger.debug(
            "HTTP/2 request failed after queue wait for #{host}:#{port}, fallback disabled - returning error"
          )

          {:error, :http2_capacity_exhausted}
        end
    end
  end

  defp get_pool_count(count_key) do
    case :ets.lookup(@pool_registry, count_key) do
      [{^count_key, count}] -> count
      [] -> 0
    end
  end

  # Try to create a new HTTP/2 connection or find an existing one with capacity
  # Scans indices 0..max to find first slot that either doesn't exist or has capacity
  # Returns {:ok, pool_name} or :at_max_connections
  defp try_create_new_http2_connection(tenant_id, host, port, count_key, max_connections, opts) do
    # Scan all possible indices to find one where we can create a new pool
    result =
      Enum.reduce_while(0..(max_connections - 1), :at_max_connections, fn index, _acc ->
        pool_key = {tenant_id, host, port, :http2, index}

        case :ets.lookup(@pool_registry, pool_key) do
          [] ->
            # This index doesn't have a pool yet - try to create one
            {pool_name, status} =
              create_http2_pool_at_index(tenant_id, host, port, index, opts, 0)

            if status == :created do
              # Update count to track total pools (for other code paths)
              current_count = get_pool_count(count_key)
              :ets.insert(@pool_registry, {count_key, max(current_count, index + 1)})

              # Emit telemetry for new connection
              :telemetry.execute(
                [:reactive_proxy, :outbound, :http2, :connection_created],
                %{count: 1, total_connections: index + 1},
                %{host: host, port: port, tenant_id: tenant_id, reason: :stream_limit_hit}
              )

              Logger.info(
                "[HTTP/2] Created new connection #{index + 1}/#{max_connections} to #{host}:#{port} after stream limit hit"
              )
            end

            {:halt, {:ok, pool_name}}

          [{^pool_key, _name}] ->
            # Pool exists at this index, try next
            {:cont, :at_max_connections}
        end
      end)

    result
  end

  defp ensure_http1_pool_exists(tenant_id, host, port, opts) do
    pool_key = {tenant_id, host, port, :http1}

    case :ets.lookup(@pool_registry, pool_key) do
      [{^pool_key, name}] ->
        # Verify the pool process is actually alive
        case Process.whereis(name) do
          nil ->
            # Pool process doesn't exist — delete stale entry and delegate to
            # create_http1_pool which has proper locking to prevent thundering herd.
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
    # Envoy-style connection management:
    # 1. Find first connection that's not busy
    # 2. If all busy and under max, create new connection
    # 3. If at max and all busy, return error (backpressure)

    # Get per-tenant pool configuration
    tenant_config = get_tenant_pool_config(tenant_id)
    max_connections = tenant_config.http2_max_connections_per_host
    busy_threshold = tenant_config.http2_busy_threshold

    # Get existing connection count for this host
    count_key = {:http2_count, tenant_id, host, port}

    current_count =
      case :ets.lookup(@pool_registry, count_key) do
        [{^count_key, count}] -> count
        [] -> 0
      end

    # Try to find an available connection
    case find_available_http2_pool(tenant_id, host, port, current_count, busy_threshold) do
      {:ok, pool_name} ->
        pool_name

      :all_busy when current_count < max_connections ->
        # All existing connections are busy, create a new one
        # Use next_http2_pool_index to handle sparse indices after pool cleanup
        new_index = next_http2_pool_index(tenant_id, host, port)

        {pool_name, status} =
          create_http2_pool_at_index(tenant_id, host, port, new_index, opts, 0)

        if status == :created do
          new_count = max(current_count, new_index) + 1
          # Update connection count to max(current, index + 1) for sparse index support
          :ets.insert(@pool_registry, {count_key, new_count})

          # Emit telemetry for new connection
          :telemetry.execute(
            [:reactive_proxy, :outbound, :http2, :connection_created],
            %{count: 1, total_connections: new_count},
            %{host: host, port: port, tenant_id: tenant_id, reason: :capacity, index: new_index}
          )

          Logger.debug(
            "[HTTP/2 Pool] Created connection index=#{new_index} for #{host}:#{port} " <>
              "(#{new_count}/#{max_connections}, reason=capacity)"
          )
        end

        pool_name

      :all_busy ->
        # At max connections and all are busy - wait for capacity with queue timeout
        queue_timeout = tenant_config.http2_queue_timeout_ms

        if queue_timeout > 0 do
          wait_for_http2_capacity(
            tenant_id,
            host,
            port,
            current_count,
            busy_threshold,
            queue_timeout
          )
        else
          # Queuing disabled - return first pool to trigger HTTP/1.1 fallback
          Logger.debug("[HTTP/2] Queuing disabled, falling back to HTTP/1.1 for #{host}:#{port}")

          get_http2_pool_name(tenant_id, host, port, 0)
        end

      :no_connections ->
        # No connections exist yet, create the first one
        {pool_name, status} = create_http2_pool_at_index(tenant_id, host, port, 0, opts, 0)

        if status == :created do
          :ets.insert(@pool_registry, {count_key, 1})

          # Emit telemetry for first connection
          :telemetry.execute(
            [:reactive_proxy, :outbound, :http2, :connection_created],
            %{count: 1, total_connections: 1},
            %{host: host, port: port, tenant_id: tenant_id, reason: :initial, index: 0}
          )

          Logger.debug(
            "[HTTP/2 Pool] Created connection index=0 for #{host}:#{port} (1/#{max_connections}, reason=initial)"
          )
        end

        pool_name
    end
  end

  # Find HTTP/2 pool with most available capacity using ETS-cached capacity data.
  # Scans all pools via O(1) ETS lookups (no GenServer calls) and picks the
  # least-loaded pool below the busy threshold. Returns :all_busy if all pools
  # are at or above threshold, triggering the queue/wait path.
  defp find_available_http2_pool(_tenant_id, _host, _port, 0, _threshold), do: :no_connections

  defp find_available_http2_pool(tenant_id, host, port, _count, threshold) do
    # Scan actual registered pools from ETS to handle sparse indices after cleanup.
    # Previously scanned 0..(count-1) which missed pools at higher indices when
    # lower-indexed pools died and the count was decremented.
    pool_entries = registered_http2_pools(tenant_id, host, port)

    case pool_entries do
      [] ->
        :no_connections

      entries ->
        {best_pool, best_ratio, alive_count} =
          scan_pool_capacity(entries)

        maybe_warn_dead_pools(entries, alive_count, host, port)
        select_best_pool(best_pool, best_ratio, alive_count, threshold)
    end
  end

  # Scan all registered pools and find the one with most available capacity.
  defp scan_pool_capacity(pool_entries) do
    Enum.reduce(pool_entries, {nil, 1.0, 0}, fn {_key, pool_name}, {best, best_r, alive} ->
      case pool_capacity_ratio(pool_name) do
        {:alive, ratio} ->
          if ratio < best_r,
            do: {pool_name, ratio, alive + 1},
            else: {best, best_r, alive + 1}

        :dead ->
          {best, best_r, alive}
      end
    end)
  end

  # Get a pool's load ratio from ETS cache, falling back to liveness check.
  defp pool_capacity_ratio(pool_name) do
    case MintHttp2Pool.get_capacity_cached(pool_name) do
      {:ok, open, max} when max > 0 ->
        {:alive, open / max}

      _ ->
        # Pool not in ETS cache — check if alive and treat as empty (fresh pool)
        if Process.whereis(pool_name), do: {:alive, 0.0}, else: :dead
    end
  end

  defp maybe_warn_dead_pools(entries, alive_count, host, port) do
    registered_count = length(entries)

    if alive_count < registered_count do
      dead_count = registered_count - alive_count

      Logger.warning(
        "[HTTP/2 Pool] #{dead_count} dead pool(s) detected for #{host}:#{port} " <>
          "(#{alive_count}/#{registered_count} alive)"
      )
    end
  end

  defp select_best_pool(_best_pool, _best_ratio, 0, _threshold), do: :no_connections
  defp select_best_pool(nil, _best_ratio, _alive, _threshold), do: :no_connections

  defp select_best_pool(best_pool, best_ratio, _alive, threshold) do
    if best_ratio < threshold, do: {:ok, best_pool}, else: :all_busy
  end

  # Returns all registered HTTP/2 pool entries from ETS for a tenant/host/port.
  # Handles sparse indices that occur when pools at lower indices die and are cleaned up.
  defp registered_http2_pools(tenant_id, host, port) do
    :ets.match_object(@pool_registry, {{tenant_id, host, port, :http2, :_}, :_})
  end

  # Returns the next available pool index (max existing + 1, or 0 if none exist).
  defp next_http2_pool_index(tenant_id, host, port) do
    case registered_http2_pools(tenant_id, host, port) do
      [] ->
        0

      entries ->
        entries |> Enum.map(fn {{_, _, _, _, i}, _} -> i end) |> Enum.max() |> Kernel.+(1)
    end
  end

  # Wait for HTTP/2 capacity with polling
  # Returns pool_name if capacity found, otherwise returns first pool to trigger fallback

  defp wait_for_http2_capacity(tenant_id, host, port, count, threshold, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    max_connections = default_outbound_http2_max_connections_per_host()

    result = poll_for_http2_capacity(tenant_id, host, port, count, threshold, deadline)

    case result do
      {:ok, pool_name, wait_time} when wait_time > 0 ->
        # Only emit telemetry for actual waits (not immediate capacity found)
        :telemetry.execute(
          [:reactive_proxy, :outbound, :http2, :queue_wait_success],
          %{wait_time_ms: wait_time},
          %{host: host, port: port, tenant_id: tenant_id, max_connections: max_connections}
        )

        Logger.debug("[HTTP/2] Queue wait succeeded for #{host}:#{port} after #{wait_time}ms")
        pool_name

      {:ok, pool_name, _wait_time} ->
        # Immediate capacity found (0ms wait) - no telemetry needed
        pool_name

      {:timeout, wait_time} ->
        # Emit timeout telemetry
        :telemetry.execute(
          [:reactive_proxy, :outbound, :http2, :queue_wait_timeout],
          %{wait_time_ms: wait_time},
          %{host: host, port: port, tenant_id: tenant_id}
        )

        Logger.warning(
          "[HTTP/2] Queue timeout for #{host}:#{port} after #{wait_time}ms, falling back to HTTP/1.1"
        )

        # Return first pool to trigger HTTP/1.1 fallback
        get_http2_pool_name(tenant_id, host, port, 0)
    end
  end

  defp poll_for_http2_capacity(tenant_id, host, port, count, threshold, deadline) do
    start_time = System.monotonic_time(:millisecond)
    # Cache poll interval before entering the loop to avoid Application.get_env per iteration
    poll_interval_ms = Defaults.http2_queue_poll_interval_ms()
    # Pass emitted_start? = false to track if we've emitted queue_wait_start
    do_poll_for_http2_capacity(
      tenant_id,
      host,
      port,
      count,
      threshold,
      deadline,
      start_time,
      false,
      poll_interval_ms
    )
  end

  defp do_poll_for_http2_capacity(
         tenant_id,
         host,
         port,
         count,
         threshold,
         deadline,
         start_time,
         emitted_start?,
         poll_interval_ms
       ) do
    now = System.monotonic_time(:millisecond)

    if now >= deadline do
      {:timeout, now - start_time}
    else
      case find_available_http2_pool(tenant_id, host, port, count, threshold) do
        {:ok, pool_name} ->
          {:ok, pool_name, now - start_time}

        :all_busy ->
          # Emit queue_wait_start on first wait only
          emitted_start? =
            if emitted_start? do
              emitted_start?
            else
              max_connections = default_outbound_http2_max_connections_per_host()

              :telemetry.execute(
                [:reactive_proxy, :outbound, :http2, :queue_wait_start],
                %{count: 1},
                %{host: host, port: port, tenant_id: tenant_id, max_connections: max_connections}
              )

              Logger.debug(
                "[HTTP/2] Queuing request for #{host}:#{port} (all #{count} connections busy)"
              )

              true
            end

          # Sleep and retry
          Process.sleep(poll_interval_ms)

          do_poll_for_http2_capacity(
            tenant_id,
            host,
            port,
            count,
            threshold,
            deadline,
            start_time,
            emitted_start?,
            poll_interval_ms
          )

        :no_connections ->
          # Something went wrong - no connections exist
          # This shouldn't happen but return first pool as fallback
          {:timeout, now - start_time}
      end
    end
  end

  defp get_http2_pool_name(tenant_id, host, port, index) do
    :"ReactiveProxy.MintPool.#{tenant_id}.#{host}.#{port}.HTTP2.#{index}"
  end

  # Helper to clean up stale locks before attempting to acquire a new one
  defp cleanup_stale_lock(lock_key, now, context) do
    case :ets.lookup(@pool_registry, lock_key) do
      [{^lock_key, {_old_ref, lock_time}}] when is_integer(lock_time) ->
        age = now - lock_time

        if age > Defaults.pool_lock_ttl_ms() do
          Logger.warning("[#{context}] Cleaning up stale lock (age: #{age}ms)")
          :ets.delete(@pool_registry, lock_key)
        end

      [{^lock_key, _other}] ->
        Logger.warning("[#{context}] Cleaning up malformed lock")
        :ets.delete(@pool_registry, lock_key)

      [] ->
        :ok
    end
  end

  # Helper to start an HTTP/1.1 pool under the supervisor
  defp start_http1_pool_child(tenant_id, pool_key, pool_name, opts) do
    tenant_config = get_tenant_pool_config(tenant_id)

    pool_opts = [
      name: pool_name,
      pool_size: Keyword.get(opts, :pool_size, tenant_config.http1_pool_size),
      conn_max_idle_time:
        Keyword.get(opts, :conn_max_idle_time, tenant_config.http1_idle_timeout_ms)
    ]

    child_spec = MintHttp1Pool.child_spec(pool_opts)

    case DynamicSupervisor.start_child(@pool_supervisor, child_spec) do
      {:ok, _pid} ->
        :ets.insert(@pool_registry, {pool_key, pool_name})
        touch_http1_pool(pool_name)
        Logger.debug("Created HTTP/1.1 pool for tenant #{tenant_id}")
        pool_name

      {:error, {:already_started, _pid}} ->
        :ets.insert(@pool_registry, {pool_key, pool_name})
        touch_http1_pool(pool_name)
        pool_name

      {:error, reason} ->
        Logger.error("Failed to create HTTP/1.1 pool for tenant #{tenant_id}: #{inspect(reason)}")
        raise "Failed to create HTTP/1.1 pool: #{inspect(reason)}"
    end
  end

  # Helper to start an HTTP/2 pool under the supervisor
  defp start_http2_pool_child(tenant_id, host, port, pool_index, pool_key, pool_name, opts) do
    tenant_config = get_tenant_pool_config(tenant_id)

    pool_opts = [
      name: pool_name,
      max_concurrent_streams_fallback:
        Keyword.get(
          opts,
          :max_concurrent_streams_fallback,
          default_outbound_http2_max_concurrent_streams_fallback()
        ),
      idle_timeout_ms: tenant_config.http2_idle_timeout_ms,
      registry_key: pool_key
    ]

    child_spec = MintHttp2Pool.child_spec(pool_opts)

    case DynamicSupervisor.start_child(@pool_supervisor, child_spec) do
      {:ok, _pid} ->
        :ets.insert(@pool_registry, {pool_key, pool_name})

        Logger.debug(
          "[HTTP/2] Created pool #{pool_index} for tenant #{tenant_id} host #{host}:#{port}"
        )

        # ETS capacity is now initialized in pool init, no need to wait
        {pool_name, :created}

      {:error, {:already_started, _pid}} ->
        :ets.insert(@pool_registry, {pool_key, pool_name})
        {pool_name, :existing}

      {:error, reason} ->
        Logger.error(
          "Failed to create HTTP/2 pool #{pool_index} for tenant #{tenant_id}: #{inspect(reason)}"
        )

        raise "Failed to create HTTP/2 pool: #{inspect(reason)}"
    end
  end

  defp create_http1_pool(tenant_id, host, port, opts, attempt) do
    # Read once before the retry loop to avoid Application.get_env per retry
    max_retries = Defaults.pool_lock_max_retries()
    base_backoff_ms = Defaults.pool_lock_base_backoff_ms()
    create_http1_pool(tenant_id, host, port, opts, attempt, max_retries, base_backoff_ms)
  end

  defp create_http1_pool(tenant_id, host, port, opts, attempt, max_retries, base_backoff_ms) do
    if attempt >= max_retries do
      Logger.error(
        "Failed to acquire pool lock for tenant #{tenant_id} host #{host}:#{port} after #{attempt} attempts"
      )

      raise "Failed to acquire HTTP/1.1 pool lock after #{max_retries} attempts"
    end

    pool_key = {tenant_id, host, port, :http1}
    pool_name = :"ReactiveProxy.MintPool.#{tenant_id}.#{host}.#{port}.HTTP1"

    # Fast path: check if pool was already created by another caller before
    # attempting lock acquisition. This avoids unnecessary lock contention when
    # many concurrent requests arrive for the same host:port.
    case :ets.lookup(@pool_registry, pool_key) do
      [{^pool_key, name}] ->
        name

      [] ->
        lock_key = {:lock, pool_key}
        lock_ref = make_ref()
        now = System.monotonic_time(:millisecond)

        cleanup_stale_lock(lock_key, now, "HTTP/1.1 #{host}:#{port}")

        if :ets.insert_new(@pool_registry, {lock_key, {lock_ref, now}}) do
          try do
            # Double-check under lock
            case :ets.lookup(@pool_registry, pool_key) do
              [{^pool_key, name}] -> name
              [] -> start_http1_pool_child(tenant_id, pool_key, pool_name, opts)
            end
          after
            :ets.delete(@pool_registry, lock_key)
          end
        else
          backoff_ms =
            min(base_backoff_ms * :math.pow(2, attempt), 500) |> round()

          Process.sleep(backoff_ms)

          create_http1_pool(
            tenant_id,
            host,
            port,
            opts,
            attempt + 1,
            max_retries,
            base_backoff_ms
          )
        end
    end
  end

  # Returns {pool_name, :created | :existing} to allow callers to emit telemetry only for new pools
  defp create_http2_pool_at_index(tenant_id, host, port, pool_index, opts, attempt) do
    # Read once before the retry loop to avoid Application.get_env per retry
    max_retries = Defaults.pool_lock_max_retries()
    base_backoff_ms = Defaults.pool_lock_base_backoff_ms()

    create_http2_pool_at_index(
      tenant_id,
      host,
      port,
      pool_index,
      opts,
      attempt,
      max_retries,
      base_backoff_ms
    )
  end

  defp create_http2_pool_at_index(
         tenant_id,
         host,
         port,
         pool_index,
         opts,
         attempt,
         max_retries,
         base_backoff_ms
       ) do
    if attempt >= max_retries do
      Logger.error(
        "Failed to acquire pool lock for tenant #{tenant_id} host #{host}:#{port} pool #{pool_index} after #{attempt} attempts"
      )

      raise "Failed to acquire HTTP/2 pool lock after #{max_retries} attempts"
    end

    pool_key = {tenant_id, host, port, :http2, pool_index}
    pool_name = get_http2_pool_name(tenant_id, host, port, pool_index)

    # Fast path: check if pool was already created by another caller before
    # attempting lock acquisition. This avoids unnecessary lock contention when
    # many concurrent requests arrive for the same host:port — the first caller
    # creates the pool under lock, and all subsequent callers find it here
    # without needing to serialize through the lock.
    # No liveness check here — if the pool was :kill'd (bypassing terminate/3),
    # the ETS entry is stale. Callers handle :noproc and retry via the locked path
    # which performs cleanup.
    case :ets.lookup(@pool_registry, pool_key) do
      [{^pool_key, name}] ->
        {name, :existing}

      [] ->
        lock_key = {:lock, pool_key}
        lock_ref = make_ref()
        now = System.monotonic_time(:millisecond)

        cleanup_stale_lock(lock_key, now, "HTTP/2 #{host}:#{port} pool #{pool_index}")

        if :ets.insert_new(@pool_registry, {lock_key, {lock_ref, now}}) do
          try do
            # Double-check under lock (another caller may have created it
            # between our check above and lock acquisition)
            case :ets.lookup(@pool_registry, pool_key) do
              [{^pool_key, name}] ->
                {name, :existing}

              [] ->
                start_http2_pool_child(
                  tenant_id,
                  host,
                  port,
                  pool_index,
                  pool_key,
                  pool_name,
                  opts
                )
            end
          after
            :ets.delete(@pool_registry, lock_key)
          end
        else
          backoff_ms =
            min(base_backoff_ms * :math.pow(2, attempt), 500) |> round()

          Process.sleep(backoff_ms)

          create_http2_pool_at_index(
            tenant_id,
            host,
            port,
            pool_index,
            opts,
            attempt + 1,
            max_retries,
            base_backoff_ms
          )
        end
    end
  end

  alias ReactiveProxy.Proxy.TransportError

  defp convert_error(%Mint.TransportError{reason: reason}),
    do: %TransportError{reason: reason}

  defp convert_error(%Mint.HTTPError{reason: reason}), do: %TransportError{reason: reason}
  defp convert_error(:timeout), do: %TransportError{reason: :timeout}
  defp convert_error(reason) when is_atom(reason), do: %TransportError{reason: reason}
  defp convert_error(reason), do: %TransportError{reason: reason}

  # Clean up a dead HTTP/2 pool entry from the registry
  # Called when we detect a pool process has died (e.g., from idle timeout)
  defp cleanup_dead_http2_pool(tenant_id, host, port, dead_pool_name) do
    # Find the entry matching this pool_name
    entry =
      :ets.tab2list(@pool_registry)
      |> Enum.find(fn
        {{^tenant_id, ^host, ^port, :http2, _index}, ^dead_pool_name} -> true
        _ -> false
      end)

    case entry do
      {{^tenant_id, ^host, ^port, :http2, index} = key, ^dead_pool_name} ->
        :ets.delete(@pool_registry, key)

        # Remove capacity cache entry
        :ets.delete(@pool_registry, {:capacity, dead_pool_name})

        # Recalculate pool count from actual remaining entries.
        # Simple decrement created sparse indices where higher-indexed pools
        # became invisible to the scanner (ghost pool bug).
        count_key = {:http2_count, tenant_id, host, port}
        remaining = registered_http2_pools(tenant_id, host, port)

        new_count =
          case remaining do
            [] ->
              0

            entries ->
              # Count = max_index + 1 so the scanner covers all surviving indices
              entries
              |> Enum.map(fn {{_, _, _, _, i}, _} -> i end)
              |> Enum.max()
              |> Kernel.+(1)
          end

        :ets.insert(@pool_registry, {count_key, new_count})

        remaining_indices =
          remaining |> Enum.map(fn {{_, _, _, _, i}, _} -> i end) |> Enum.sort()

        has_gaps =
          remaining_indices != [] and
            Enum.count(remaining_indices) != List.last(remaining_indices) + 1

        Logger.info(
          "[HTTP/2 Pool] Cleaned up dead pool index=#{index} for #{host}:#{port} " <>
            "(remaining=#{inspect(remaining_indices)}, count=#{new_count}" <>
            if(has_gaps, do: ", SPARSE_INDICES", else: "") <>
            ")"
        )

        :telemetry.execute(
          [:reactive_proxy, :outbound, :http2, :pool_cleanup],
          %{
            removed_index: index,
            remaining_count: length(remaining_indices),
            count_key_value: new_count
          },
          %{
            host: host,
            port: port,
            tenant_id: tenant_id,
            remaining_indices: remaining_indices,
            has_gaps: has_gaps
          }
        )

      nil ->
        # Entry not found, might have been cleaned up already
        :ok
    end
  end

  @doc """
  Remove all pools for a tenant (for cleanup).
  """
  def remove_pools(tenant_id) do
    # Find all pools for this tenant (both 4-tuple HTTP/1 and 5-tuple HTTP/2 keys)
    pools_to_remove =
      :ets.tab2list(@pool_registry)
      |> Enum.filter(fn
        # HTTP/2 pools have 5-tuple keys
        {{^tenant_id, _host, _port, :http2, _index}, _} ->
          true

        # HTTP/1 pools have 4-tuple keys
        {{^tenant_id, _host, _port, _protocol}, _} ->
          true

        # Also remove HTTP/2 count keys for this tenant
        {{:http2_count, ^tenant_id, _host, _port}, _} ->
          true

        # Also remove capacity cache keys for this tenant's pools
        {{:capacity, pool_name}, _, _} when is_atom(pool_name) ->
          pool_str = Atom.to_string(pool_name)
          String.contains?(pool_str, tenant_id)

        _ ->
          false
      end)

    # Remove each pool
    Enum.each(pools_to_remove, fn
      # HTTP/2 pools with 5-tuple key
      {key = {^tenant_id, host, port, :http2, index}, pool_name} ->
        case Process.whereis(pool_name) do
          nil ->
            :ets.delete(@pool_registry, key)

          pid ->
            DynamicSupervisor.terminate_child(@pool_supervisor, pid)
            :ets.delete(@pool_registry, key)

            Logger.info(
              "Removed HTTP/2 pool #{index} for tenant #{tenant_id}, host #{host}:#{port}"
            )
        end

      # HTTP/1 pools with 4-tuple key
      {key = {^tenant_id, host, port, protocol}, pool_name} ->
        case Process.whereis(pool_name) do
          nil ->
            :ets.delete(@pool_registry, key)

          pid ->
            DynamicSupervisor.terminate_child(@pool_supervisor, pid)
            :ets.delete(@pool_registry, key)
            Logger.info("Removed #{protocol} pool for tenant #{tenant_id}, host #{host}:#{port}")
        end

        # Clean up last_used tracking entry
        :ets.delete(@pool_registry, {:last_used, pool_name})

      # HTTP/2 count keys
      {key = {:http2_count, ^tenant_id, _host, _port}, _count} ->
        :ets.delete(@pool_registry, key)

      # Capacity cache keys
      {key = {:capacity, _pool_name}, _, _} ->
        :ets.delete(@pool_registry, key)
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
        # Filter out lock keys
        {{:lock, _}, _} -> true
        # Filter out HTTP/2 connection count keys
        {{:http2_count, _, _, _}, _} -> true
        # Filter out capacity cache keys
        {{:capacity, _}, _, _} -> true
        # Filter out last_used tracking keys
        {{:last_used, _}, _} -> true
        _ -> false
      end)

    %{
      pool_count: length(pools),
      pools:
        Enum.map(pools, fn
          # HTTP/2 pools have 5-tuple keys (with index)
          {{tenant_id, host, port, :http2, index}, name} ->
            %{
              tenant_id: tenant_id,
              host: host,
              port: port,
              protocol: :http2,
              index: index,
              pool_name: name
            }

          # HTTP/1 pools have 4-tuple keys
          {{tenant_id, host, port, protocol}, name} ->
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
  defp add_retry_count_to_response(%Response{} = response, retry_count) do
    %{response | private: Map.put(response.private, :retry_count, retry_count)}
  end

  defp add_retry_count_to_response(response, _retry_count), do: response

  # Emit telemetry when falling back from HTTP/2 to HTTP/1.1
  defp emit_http1_fallback_telemetry(host, port, tenant_id, reason, details) do
    :telemetry.execute(
      [:reactive_proxy, :outbound, :http2, :fallback_to_http1],
      %{count: 1},
      %{
        host: host,
        port: port,
        tenant_id: tenant_id,
        reason: reason,
        details: details
      }
    )
  end

  @doc """
  Get detailed HTTP/2 connection statistics per host.

  Returns a map with per-host connection counts and utilization.
  """
  def get_http2_connection_stats do
    # Get all HTTP/2 pool entries
    all_entries = :ets.tab2list(@pool_registry)

    # Get connection counts per host (stored in ETS for tracking)
    _count_entries =
      all_entries
      |> Enum.filter(fn
        {{:http2_count, _tenant_id, _host, _port}, _count} -> true
        _ -> false
      end)
      |> Enum.map(fn {{:http2_count, tenant_id, host, port}, count} ->
        %{tenant_id: tenant_id, host: host, port: port, connection_count: count}
      end)

    # Get individual pool entries with their capacity
    pool_entries =
      all_entries
      |> Enum.filter(fn
        {{_tenant_id, _host, _port, :http2, _index}, _name} -> true
        _ -> false
      end)
      |> Enum.map(fn {{tenant_id, host, port, :http2, index}, pool_name} ->
        capacity =
          case Process.whereis(pool_name) do
            nil ->
              %{status: :dead}

            _pid ->
              case MintHttp2Pool.get_capacity(pool_name) do
                {:ok, cap} ->
                  utilization = cap.open_streams / max(cap.max_streams, 1) * 100
                  Map.merge(cap, %{status: :connected, utilization: Float.round(utilization, 1)})

                {:error, reason} ->
                  %{status: :error, error: reason}
              end
          end

        %{
          tenant_id: tenant_id,
          host: host,
          port: port,
          index: index,
          pool_name: pool_name,
          capacity: capacity
        }
      end)

    # Group by host for summary
    hosts_summary =
      pool_entries
      |> Enum.group_by(fn e -> {e.tenant_id, e.host, e.port} end)
      |> Enum.map(fn {{tenant_id, host, port}, pools} ->
        total_open =
          pools
          |> Enum.map(fn p -> Map.get(p.capacity, :open_streams, 0) end)
          |> Enum.sum()

        total_max =
          pools
          |> Enum.map(fn p -> Map.get(p.capacity, :max_streams, 0) end)
          |> Enum.sum()

        avg_utilization =
          if total_max > 0 do
            Float.round(total_open / total_max * 100, 1)
          else
            0.0
          end

        %{
          tenant_id: tenant_id,
          host: host,
          port: port,
          connection_count: length(pools),
          total_open_streams: total_open,
          total_max_streams: total_max,
          avg_utilization: avg_utilization,
          pools: pools
        }
      end)

    %{
      hosts: hosts_summary,
      total_connections: length(pool_entries),
      max_connections_per_host: default_outbound_http2_max_connections_per_host(),
      busy_threshold: default_outbound_http2_busy_threshold()
    }
  end
end
