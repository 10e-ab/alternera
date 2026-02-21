defmodule ReactiveProxy.Proxy.ProtocolCache do
  @moduledoc """
  Protocol detection and caching for HTTP/1.1 vs HTTP/2 support.

  Uses ALPN (Application-Layer Protocol Negotiation) to detect server capabilities
  and caches the results to avoid repeated detection overhead.

  Includes blacklisting mechanism for servers that fail with HTTP/2.
  """

  use GenServer
  require Logger

  alias ReactiveProxy.SSL.CertificateVerifier

  @protocol_cache_table :http_protocol_cache
  @detection_lock_table :http_protocol_detection_locks
  # Normal cache: 24 hours
  @cache_ttl_ms :timer.hours(24)
  # Blacklist: 1 hour
  @blacklist_ttl_ms :timer.hours(1)
  # 5 second timeout for detection
  @detection_timeout_ms 5_000
  # How long to wait for another process to finish detection
  @lock_wait_timeout_ms 10_000

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Get the protocol for a host, using cache if available or detecting if needed.
  Returns :http1 or :http2

  The tenant_id parameter is used for SSL verification during protocol detection.
  Defaults to "default" if not provided for backward compatibility.

  Options:
    - :force_http2 - When true and scheme is :http, returns :http2 for h2c (HTTP/2 cleartext)
  """
  def get_protocol(scheme, host, port, tenant_id \\ "default", opts \\ []) do
    force_http2 = Keyword.get(opts, :force_http2, false)

    # HTTP uses HTTP/1.1 by default, unless force_http2 is set (h2c mode)
    if scheme == :http do
      if force_http2 do
        Logger.debug("Using h2c (HTTP/2 cleartext) for #{host}:#{port} due to force_http2 option")
        :http2
      else
        :http1
      end
    else
      case lookup_cache(host, port) do
        {:ok, protocol, _source} ->
          protocol

        :not_found ->
          detect_and_cache(scheme, host, port, tenant_id)

        :expired ->
          # Re-detect for expired entries
          detect_and_cache(scheme, host, port, tenant_id)
      end
    end
  end

  @doc """
  Blacklist HTTP/2 for a host after repeated failures.
  Forces HTTP/1.1 for the blacklist duration.
  """
  def blacklist_http2(host, port) do
    GenServer.cast(__MODULE__, {:blacklist, host, port})
  end

  @doc """
  Clear the cache for a specific host or all hosts.
  """
  def clear_cache(host \\ nil, port \\ nil) do
    GenServer.call(__MODULE__, {:clear_cache, host, port})
  end

  @doc """
  Get cache statistics.
  """
  def get_stats do
    GenServer.call(__MODULE__, :get_stats)
  end

  # GenServer callbacks

  @impl true
  def init(_opts) do
    # Create the ETS table for caching
    :ets.new(@protocol_cache_table, [
      :set,
      :public,
      :named_table,
      {:read_concurrency, true},
      {:write_concurrency, true}
    ])

    # Create the ETS table for detection locks (prevents cache stampede)
    :ets.new(@detection_lock_table, [
      :set,
      :public,
      :named_table,
      {:write_concurrency, true}
    ])

    {:ok, %{detections: 0, hits: 0, blacklists: 0}}
  end

  @impl true
  def handle_call({:clear_cache, nil, nil}, _from, state) do
    :ets.delete_all_objects(@protocol_cache_table)
    {:reply, :ok, state}
  end

  def handle_call({:clear_cache, host, port}, _from, state) do
    :ets.delete(@protocol_cache_table, {host, port})
    {:reply, :ok, state}
  end

  def handle_call(:get_stats, _from, state) do
    cache_entries = :ets.info(@protocol_cache_table, :size)
    stats = Map.put(state, :cache_entries, cache_entries)
    {:reply, stats, state}
  end

  @impl true
  def handle_cast({:blacklist, host, port}, state) do
    Logger.warning("Blacklisting HTTP/2 for #{host}:#{port} for #{@blacklist_ttl_ms}ms")

    now = System.monotonic_time(:millisecond)
    entry = {:http1, now, now + @blacklist_ttl_ms, :blacklisted}
    :ets.insert(@protocol_cache_table, {{host, port}, entry})

    {:noreply, %{state | blacklists: state.blacklists + 1}}
  end

  @impl true
  def handle_cast({:record_detection}, state) do
    {:noreply, %{state | detections: state.detections + 1}}
  end

  def handle_cast({:record_hit}, state) do
    {:noreply, %{state | hits: state.hits + 1}}
  end

  # Private functions

  defp lookup_cache(host, port) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@protocol_cache_table, {host, port}) do
      [{{^host, ^port}, {protocol, _detected_at, expires_at, source}}] ->
        # Check if entry has expired
        if expires_at && now >= expires_at do
          :expired
        else
          # Entry is still valid
          GenServer.cast(__MODULE__, {:record_hit})
          {:ok, protocol, source}
        end

      [] ->
        :not_found
    end
  end

  defp detect_and_cache(scheme, host, port, tenant_id) do
    lock_key = {host, port}

    # Try to acquire the detection lock
    case :ets.insert_new(
           @detection_lock_table,
           {lock_key, self(), System.monotonic_time(:millisecond)}
         ) do
      true ->
        # We got the lock, do the detection
        try do
          do_detect_and_cache(scheme, host, port, tenant_id)
        after
          # Release the lock
          :ets.delete(@detection_lock_table, lock_key)
        end

      false ->
        # Another process is detecting, wait for it
        wait_for_detection(scheme, host, port, tenant_id, System.monotonic_time(:millisecond))
    end
  end

  defp wait_for_detection(scheme, host, port, tenant_id, start_time) do
    elapsed = System.monotonic_time(:millisecond) - start_time

    if elapsed > @lock_wait_timeout_ms do
      # Timeout waiting for detection, do our own
      Logger.warning(
        "Timeout waiting for protocol detection for #{host}:#{port}, doing own detection"
      )

      do_detect_and_cache(scheme, host, port, tenant_id)
    else
      # Check if result is now cached
      case lookup_cache(host, port) do
        {:ok, protocol, _source} ->
          protocol

        _ ->
          # Still not cached, wait a bit and retry
          Process.sleep(10)
          wait_for_detection(scheme, host, port, tenant_id, start_time)
      end
    end
  end

  defp do_detect_and_cache(scheme, host, port, tenant_id) do
    Logger.debug("Detecting protocol for #{scheme}://#{host}:#{port}")
    GenServer.cast(__MODULE__, {:record_detection})

    # Perform ALPN negotiation to detect protocol
    case test_connection_with_alpn(scheme, host, port, tenant_id) do
      {:ok, protocol} ->
        cache_protocol(host, port, protocol, :detected)
        protocol

      {:error, reason} ->
        Logger.warning(
          "Protocol detection failed for #{host}:#{port}: #{inspect(reason)}, defaulting to HTTP/1.1"
        )

        cache_protocol(host, port, :http1, :fallback)
        :http1
    end
  end

  defp test_connection_with_alpn(scheme, host, port, tenant_id) do
    t_opts = transport_opts(scheme, tenant_id, host)

    case t_opts do
      {:error, _reason} ->
        # transport_opts/3 already logged the CertificateVerifier error
        Logger.warning(
          "Protocol detection skipped for #{scheme}://#{host}:#{port}, falling back to HTTP/1.1"
        )

        # Safe default for protocol detection — fall back to HTTP/1.1
        {:ok, :http1}

      {:ok, opts} ->
        do_test_connection_with_alpn(scheme, host, port, opts)
    end
  end

  defp do_test_connection_with_alpn(scheme, host, port, t_opts) do
    # Connection options with ALPN
    conn_opts = [
      mode: :passive,
      # Order matters - prefer HTTP/2
      protocols: [:http2, :http1],
      transport_opts: t_opts,
      # Add a connection timeout
      connect_timeout: @detection_timeout_ms
    ]

    start_time = System.monotonic_time(:millisecond)

    case Mint.HTTP.connect(scheme, host, port, conn_opts) do
      {:ok, conn} ->
        duration = System.monotonic_time(:millisecond) - start_time

        # Check what protocol was negotiated
        protocol =
          case Mint.HTTP.protocol(conn) do
            :http2 ->
              Logger.info("ALPN negotiated HTTP/2 for #{host}:#{port} (#{duration}ms)")
              :http2

            :http1 ->
              Logger.info("ALPN negotiated HTTP/1.1 for #{host}:#{port} (#{duration}ms)")
              :http1

            nil ->
              Logger.debug("No ALPN negotiation for #{host}:#{port}, defaulting to HTTP/1.1")
              :http1
          end

        # Close the test connection
        Mint.HTTP.close(conn)

        {:ok, protocol}

      {:error, reason} = error ->
        duration = System.monotonic_time(:millisecond) - start_time

        Logger.warning(
          "Failed to connect to #{host}:#{port} for protocol detection after #{duration}ms: #{inspect(reason)}"
        )

        error
    end
  end

  defp transport_opts(:https, tenant_id, hostname)
       when is_binary(tenant_id) and is_binary(hostname) do
    case CertificateVerifier.get_ssl_options(tenant_id, hostname) do
      {:ok, ssl_opts} ->
        # Merge with ALPN and protocol detection options
        {:ok,
         ssl_opts ++
           [
             versions: [:"tlsv1.2", :"tlsv1.3"],
             # ALPN protocols - this is key for negotiation
             alpn_advertised_protocols: ["h2", "http/1.1"],
             # Don't reuse for test connections
             reuse_sessions: false
           ]}

      {:error, reason} ->
        Logger.error(
          "CertificateVerifier failed for tenant #{tenant_id}, host #{hostname}: #{inspect(reason)}"
        )

        {:error, %Mint.TransportError{reason: {:tls_verification_failed, reason}}}
    end
  end

  defp transport_opts(:https, _tenant_id, _hostname) do
    Logger.warning(
      "Protocol detection HTTPS connection without tenant TLS settings — falling back to verify_none"
    )

    # Fallback when tenant_id or hostname not available
    {:ok,
     [
       verify: :verify_none,
       versions: [:"tlsv1.2", :"tlsv1.3"],
       # ALPN protocols - this is key for negotiation
       alpn_advertised_protocols: ["h2", "http/1.1"],
       # Don't reuse for test connections
       reuse_sessions: false
     ]}
  end

  defp transport_opts(_scheme, _tenant_id, _hostname), do: {:ok, []}

  defp cache_protocol(host, port, protocol, source) do
    now = System.monotonic_time(:millisecond)
    expires_at = now + @cache_ttl_ms

    entry = {protocol, now, expires_at, source}
    :ets.insert(@protocol_cache_table, {{host, port}, entry})

    Logger.debug("Cached protocol #{protocol} for #{host}:#{port} (source: #{source})")
  end
end
