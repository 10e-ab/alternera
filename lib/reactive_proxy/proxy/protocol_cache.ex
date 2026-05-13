defmodule ReactiveProxy.Proxy.ProtocolCache do
  @moduledoc """
  Protocol caching for HTTP/1.1 vs HTTP/2 support.

  On HTTPS cache miss, returns `:http2` optimistically — the real connection
  in MintHttp2Pool (and, after 024, the streaming H2 connector) already
  negotiates ALPN and writes the result back via `store_protocol/6`. The
  existing HTTP/1.1 fallback machinery handles servers that don't support
  HTTP/2.

  Includes blacklisting mechanism for servers that fail with HTTP/2.

  Feature 024 (FR-009) tenant-keyed the cache: ETS keys are now
  `{tenant_id, host, port, scheme}` instead of `{host, port}`. Pre-024
  entries with the old shape are silently ignored on lookup.
  """

  use GenServer
  require Logger

  alias ReactiveProxy.Settings.Defaults

  @protocol_cache_table :http_protocol_cache

  @type scheme :: :http | :https
  @type protocol :: :http1 | :http2

  # TTLs are cached in persistent_term at init for zero-cost reads on the hot path.
  # store_protocol/6 and blacklist_http2/4 are called directly from caller processes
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
  Get the protocol for a `(tenant, host, port, scheme)` target, using cache if available.
  Returns `:http1` or `:http2`.

  On HTTPS cache miss, returns `:http2` optimistically. The real connection
  negotiates ALPN and stores the result back via `store_protocol/6`.

  Options:
    - `:force_http2` — when true and scheme is `:http`, returns `:http2` for h2c
  """
  @spec get_protocol(scheme(), String.t(), non_neg_integer(), String.t(), keyword()) :: protocol()
  def get_protocol(scheme, host, port, tenant_id \\ "default", opts \\ []) do
    force_http2 = Keyword.get(opts, :force_http2, false)

    # HTTP uses HTTP/1.1 by default, unless force_http2 is set (h2c mode) or
    # the cache holds an explicit observation for this tenant.
    cond do
      scheme == :http and not force_http2 ->
        case lookup_cache(tenant_id, host, port, scheme) do
          {:ok, protocol, _source} ->
            protocol

          _ ->
            :http1
        end

      scheme == :http and force_http2 ->
        Logger.debug("Using h2c (HTTP/2 cleartext) for #{host}:#{port} due to force_http2 option")
        :http2

      true ->
        case lookup_cache(tenant_id, host, port, scheme) do
          {:ok, protocol, _source} ->
            protocol

          :not_found ->
            Logger.debug(
              "No cached protocol for #{tenant_id}@#{host}:#{port} (#{scheme}), optimistically trying HTTP/2"
            )

            :http2

          :expired ->
            Logger.debug(
              "Cached protocol expired for #{tenant_id}@#{host}:#{port} (#{scheme}), optimistically trying HTTP/2"
            )

            :http2
        end
    end
  end

  @doc """
  Store the negotiated protocol for a `(tenant, host, port, scheme)` target.

  Called by upstream connectors after ALPN negotiation (or h2c preface
  exchange) on the real connection.
  """
  @spec store_protocol(String.t(), scheme(), String.t(), non_neg_integer(), protocol(), atom()) ::
          :ok
  def store_protocol(tenant_id, scheme, host, port, protocol, source) do
    now = System.monotonic_time(:millisecond)
    expires_at = now + cache_ttl_ms()

    entry = {protocol, now, expires_at, source}
    :ets.insert(@protocol_cache_table, {{tenant_id, host, port, scheme}, entry})

    Logger.debug(
      "Cached protocol #{protocol} for #{tenant_id}@#{host}:#{port} (#{scheme}, source: #{source})"
    )

    :ok
  end

  @doc """
  Blacklist HTTP/2 for a `(tenant, host, port, scheme)` target after repeated failures.
  Forces HTTP/1.1 for the blacklist duration.
  """
  @spec blacklist_http2(String.t(), scheme(), String.t(), non_neg_integer()) :: :ok
  def blacklist_http2(tenant_id, scheme, host, port) do
    Logger.warning(
      "Blacklisting HTTP/2 for #{tenant_id}@#{host}:#{port} (#{scheme}) for #{blacklist_ttl_ms()}ms"
    )

    now = System.monotonic_time(:millisecond)
    entry = {:http1, now, now + blacklist_ttl_ms(), :blacklisted}
    :ets.insert(@protocol_cache_table, {{tenant_id, host, port, scheme}, entry})

    # Update stats asynchronously
    GenServer.cast(__MODULE__, :record_blacklist)
    :ok
  end

  @doc """
  Clear the cache.

  - `clear_cache()` — clear every entry
  - `clear_cache(tenant_id, scheme, host, port)` — clear one entry
  """
  def clear_cache do
    GenServer.call(__MODULE__, :clear_cache_all)
  end

  def clear_cache(tenant_id, scheme, host, port) do
    GenServer.call(__MODULE__, {:clear_cache_one, tenant_id, scheme, host, port})
  end

  @doc "Get cache statistics."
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
  def handle_call(:clear_cache_all, _from, state) do
    :ets.delete_all_objects(@protocol_cache_table)
    {:reply, :ok, state}
  end

  def handle_call({:clear_cache_one, tenant_id, scheme, host, port}, _from, state) do
    :ets.delete(@protocol_cache_table, {tenant_id, host, port, scheme})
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

  defp lookup_cache(tenant_id, host, port, scheme) do
    now = System.monotonic_time(:millisecond)
    key = {tenant_id, host, port, scheme}

    case :ets.lookup(@protocol_cache_table, key) do
      [{^key, {protocol, _detected_at, expires_at, source}}] ->
        if expires_at && now >= expires_at do
          :expired
        else
          GenServer.cast(__MODULE__, {:record_hit})
          {:ok, protocol, source}
        end

      [] ->
        :not_found
    end
  end
end
