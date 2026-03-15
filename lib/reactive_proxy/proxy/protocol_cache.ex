defmodule ReactiveProxy.Proxy.ProtocolCache do
  @moduledoc """
  Protocol caching for HTTP/1.1 vs HTTP/2 support.

  On HTTPS cache miss, returns `:http2` optimistically — the real connection
  in MintHttp2Pool already negotiates ALPN and writes the result back via
  `store_protocol/4`. The existing HTTP/1.1 fallback machinery in
  `make_http2_request_with_fallback` handles servers that don't support HTTP/2.

  Includes blacklisting mechanism for servers that fail with HTTP/2.
  """

  use GenServer
  require Logger

  alias ReactiveProxy.Settings.Defaults

  @protocol_cache_table :http_protocol_cache

  # TTLs are cached in persistent_term at init for zero-cost reads on the hot path.
  # store_protocol/4 and blacklist_http2/2 are called directly from caller processes
  # (not via GenServer), so GenServer state caching is not an option.
  defp cache_ttl_ms,
    do: :persistent_term.get({__MODULE__, :cache_ttl_ms}, Defaults.protocol_cache_ttl_ms())

  defp blacklist_ttl_ms,
    do:
      :persistent_term.get({__MODULE__, :blacklist_ttl_ms}, Defaults.protocol_blacklist_ttl_ms())

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Get the protocol for a host, using cache if available.
  Returns :http1 or :http2

  On HTTPS cache miss, returns :http2 optimistically. The real connection
  negotiates ALPN and stores the result back via store_protocol/4.

  Options:
    - :force_http2 - When true and scheme is :http, returns :http2 for h2c (HTTP/2 cleartext)
  """
  def get_protocol(scheme, host, port, _tenant_id \\ "default", opts \\ []) do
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
          Logger.debug("No cached protocol for #{host}:#{port}, optimistically trying HTTP/2")
          :http2

        :expired ->
          Logger.debug(
            "Cached protocol expired for #{host}:#{port}, optimistically trying HTTP/2"
          )

          :http2
      end
    end
  end

  @doc """
  Store the negotiated protocol for a host in the cache.
  Called by MintHttp2Pool after ALPN negotiation on the real connection.
  """
  def store_protocol(host, port, protocol, source) do
    now = System.monotonic_time(:millisecond)
    expires_at = now + cache_ttl_ms()

    entry = {protocol, now, expires_at, source}
    :ets.insert(@protocol_cache_table, {{host, port}, entry})

    Logger.debug("Cached protocol #{protocol} for #{host}:#{port} (source: #{source})")
  end

  @doc """
  Blacklist HTTP/2 for a host after repeated failures.
  Forces HTTP/1.1 for the blacklist duration.
  """
  def blacklist_http2(host, port) do
    Logger.warning("Blacklisting HTTP/2 for #{host}:#{port} for #{blacklist_ttl_ms()}ms")

    now = System.monotonic_time(:millisecond)
    entry = {:http1, now, now + blacklist_ttl_ms(), :blacklisted}
    :ets.insert(@protocol_cache_table, {{host, port}, entry})

    # Update stats asynchronously
    GenServer.cast(__MODULE__, :record_blacklist)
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

    # Cache TTLs in persistent_term for zero-cost reads from caller processes
    :persistent_term.put({__MODULE__, :cache_ttl_ms}, Defaults.protocol_cache_ttl_ms())
    :persistent_term.put({__MODULE__, :blacklist_ttl_ms}, Defaults.protocol_blacklist_ttl_ms())

    {:ok, %{hits: 0, blacklists: 0}}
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
  def handle_cast(:record_blacklist, state) do
    {:noreply, %{state | blacklists: state.blacklists + 1}}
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
end
