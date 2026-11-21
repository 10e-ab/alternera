defmodule AlterneraProxy.Proxy.Streaming.H2AlpnCache do
  @moduledoc """
  Short-TTL negative cache for upstream ALPN discovery.

  An upstream that answers the connector's `["h2", "http/1.1"]` offer with
  http/1.1 (or no ALPN at all), or a cleartext upstream that answers the
  h2c preface with an HTTP/1.x status line (`:h2c_answered_http1`, F14),
  cannot serve the H2 holder path — the codec falls back to the H2→H1
  bridge. Without this cache, EVERY sequential inbound-H2 request to such
  an upstream re-paid a full connect (and TLS handshake) in
  `H2ConnectionHolder.acquire/5` just to rediscover that, and re-logged
  the fallback (the `H2AcquireCoordinator` only dedupes CONCURRENT
  acquires). The holder key carries the scheme, so a host's cleartext and
  TLS answers are remembered apart.

  `H2ConnectionHolder.acquire/5` consults this cache after its holder-
  registry miss (an existing live holder always wins — it proves the
  upstream speaks h2) and returns `{:error, {:alpn_no_h2_cached, reason}}`
  on a hit; it marks entries when a dial fails with an ALPN-shaped reason
  (`no_h2_reason?/1`). Entries expire after `:h2_alpn_no_h2_ttl_ms`
  (default #{60_000}ms) so an upstream that later enables h2 is picked up
  within one TTL rather than never.

  Keys are the holder key (`H2ConnectionHolder.holder_key/5`,
  `{tenant_id, host, port, scheme, dial_class, client_identity_fp,
  generation}`) with a reverse site's `{:site, site_id}` dial class folded
  back to `true`: whether an origin speaks h2 does not depend on which site
  dialed it, so one site's failed dial spares the other sites on the origin.
  The table is a public named ETS owned by this GenServer; readers and
  writers touch ETS directly (no GenServer round-trip on the hot path).
  Reads fail OPEN (`:miss`) when the table is briefly absent during a
  supervisor restart — the cost is one real dial, never a wrong answer.
  """

  use GenServer

  require Logger

  @table :h2_alpn_negative_cache
  @default_ttl_ms 60_000
  @sweep_interval_ms 60_000

  ## ── client API ─────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  `{:hit, original_reason}` when `key` was marked no-h2 within the TTL,
  `:miss` otherwise. Expired entries are deleted lazily here.
  """
  @spec lookup(tuple()) :: {:hit, term()} | :miss
  def lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, reason, expires_at}] ->
        if System.monotonic_time(:millisecond) < expires_at do
          {:hit, reason}
        else
          :ets.delete(@table, key)
          :miss
        end

      [] ->
        :miss
    end
  rescue
    # Table briefly absent (owner restarting) — fail open, dial for real.
    ArgumentError ->
      Logger.warning(
        "[H2AlpnCache] lookup skipped: ETS table #{inspect(@table)} unavailable " <>
          "(owner restarting) — dialing without the negative cache"
      )

      :miss
  end

  @doc "Record that `key`'s upstream refused h2 for `reason`, for one TTL."
  @spec mark_no_h2(tuple(), term()) :: :ok
  def mark_no_h2(key, reason) do
    expires_at = System.monotonic_time(:millisecond) + ttl_ms()
    :ets.insert(@table, {key, reason, expires_at})
    :ok
  rescue
    ArgumentError ->
      Logger.warning(
        "[H2AlpnCache] could not record no-h2 for #{inspect(key)}: ETS table " <>
          "#{inspect(@table)} unavailable (owner restarting) — the next dial " <>
          "re-discovers ALPN"
      )

      :ok
  end

  @doc """
  Whether a connect/acquire error means "the upstream does not speak h2"
  — the shapes `H2HolderCodec.alpn_fallback_eligible?/1` bridges on.
  The cached wrapper itself is NOT one: only fresh discoveries mark.
  """
  @spec no_h2_reason?(term()) :: boolean()
  def no_h2_reason?(:alpn_no_h2), do: true
  def no_h2_reason?({:alpn_negotiated_other, _}), do: true
  def no_h2_reason?({:tls_alert, {:no_application_protocol, _}}), do: true
  def no_h2_reason?(:h2c_answered_http1), do: true
  def no_h2_reason?(_), do: false

  @doc "Drop every entry (tests)."
  @spec clear() :: :ok
  def clear do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError ->
      Logger.warning(
        "[H2AlpnCache] clear skipped: ETS table #{inspect(@table)} unavailable " <>
          "(owner restarting) — it starts empty anyway"
      )

      :ok
  end

  defp ttl_ms do
    Application.get_env(:alternera_proxy, :h2_alpn_no_h2_ttl_ms, @default_ttl_ms)
  end

  ## ── server ─────────────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval_ms)
  end
end
