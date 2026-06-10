defmodule ReactiveProxy.Proxy.Streaming.H1OnlyCache do
  @moduledoc """
  Negative protocol cache: remembers upstreams that demonstrably do NOT
  speak HTTP/2, so `StreamingHttpAdapter` can route `:http2` / `:auto`
  requests straight to the H1 pool instead of paying a full TLS
  handshake (or h2c preface/SETTINGS exchange) that fails on every
  single request.

  Replaces the negative half ("blacklist") of the deleted
  `ReactiveProxy.Proxy.ProtocolCache`: entries are written when an H2
  acquire fails with an ALPN mismatch (TLS) or an h2c handshake failure
  (cleartext), and expire after the TTL so the upstream is re-probed
  periodically — it may have gained H2 support in the meantime.

  Keyed by `{host, port}`; the value is the monotonic expiry timestamp.
  Expired entries are treated as absent and deleted lazily on lookup.

  TTL defaults to 1 hour — same as the old ProtocolCache blacklist TTL
  (`Defaults.protocol_blacklist_ttl_ms`) — overridable via the
  `:h1_only_cache_ttl_ms` application env.

  The ETS table is created lazily on the first `mark_h1_only/2` (no
  supervisor wiring needed). Because ETS named tables die with their
  owning process — and marks happen from transient request/drainer
  processes — the table is owned by a tiny dedicated holder process
  spawned on creation, not by the caller.
  """

  require Logger

  @table :streaming_h1_only_cache
  @default_ttl_ms 3_600_000

  @doc """
  Record that `host:port` does not speak HTTP/2. The entry expires
  after the TTL, after which the next `:http2`/`:auto` request
  re-probes the upstream.
  """
  @spec mark_h1_only(binary(), pos_integer()) :: :ok
  def mark_h1_only(host, port) do
    ensure_table()
    expires_at = System.monotonic_time(:millisecond) + ttl_ms()
    :ets.insert(@table, {{host, port}, expires_at})

    Logger.debug("[H1OnlyCache] cached #{host}:#{port} as H1-only for #{ttl_ms()}ms")

    :ok
  end

  @doc """
  True when `host:port` has an unexpired H1-only entry. Expired
  entries are deleted lazily and treated as absent (natural re-probe).
  """
  @spec h1_only?(binary(), pos_integer()) :: boolean()
  def h1_only?(host, port) do
    case :ets.whereis(@table) do
      :undefined ->
        false

      _ref ->
        key = {host, port}

        case :ets.lookup(@table, key) do
          [{^key, expires_at}] ->
            if System.monotonic_time(:millisecond) < expires_at do
              true
            else
              :ets.delete(@table, key)
              false
            end

          [] ->
            false
        end
    end
  end

  @doc """
  Drop one entry (or every entry when called without arguments).
  Test/ops helper.
  """
  @spec clear() :: :ok
  def clear do
    case :ets.whereis(@table) do
      :undefined -> :ok
      _ref -> :ets.delete_all_objects(@table)
    end

    :ok
  end

  @spec clear(binary(), pos_integer()) :: :ok
  def clear(host, port) do
    case :ets.whereis(@table) do
      :undefined -> :ok
      _ref -> :ets.delete(@table, {host, port})
    end

    :ok
  end

  defp ttl_ms do
    Application.get_env(:reactive_proxy, :h1_only_cache_ttl_ms, @default_ttl_ms)
  end

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined -> create_table()
      _ref -> :ok
    end
  end

  # ETS named tables are destroyed when their owning process exits, and
  # mark_h1_only/2 runs in transient request/drainer processes — so the
  # table is owned by a tiny dedicated holder process instead of the
  # caller. The holder does nothing but sleep; if it ever dies, the next
  # mark simply recreates the table (losing only cached negatives, which
  # repopulate on the next failed H2 probe).
  #
  # Race-safety: two callers can both observe `:undefined` and spawn
  # holders. `:ets.new/2` raises ArgumentError for the loser (the name is
  # already registered by then), whose holder exits without keeping the
  # table — and the winner's table is visible to the loser's caller by
  # the time it returns.
  defp create_table do
    caller = self()
    ready_ref = make_ref()

    {_pid, mref} =
      spawn_monitor(fn ->
        created? =
          try do
            _ =
              :ets.new(@table, [
                :set,
                :public,
                :named_table,
                {:read_concurrency, true},
                {:write_concurrency, true}
              ])

            true
          rescue
            ArgumentError -> false
          end

        send(caller, {ready_ref, :table_ready})

        if created? do
          # Hold the table for the lifetime of the node.
          receive do
            :__h1_only_cache_never_sent__ -> :ok
          end
        end
      end)

    receive do
      {^ready_ref, :table_ready} ->
        Process.demonitor(mref, [:flush])
        :ok

      {:DOWN, ^mref, :process, _pid, reason} ->
        Logger.warning("[H1OnlyCache] table holder died during create: #{inspect(reason)}")
        :ok
    after
      5_000 ->
        Process.demonitor(mref, [:flush])
        Logger.warning("[H1OnlyCache] timed out waiting for table creation")
        :ok
    end
  end
end
